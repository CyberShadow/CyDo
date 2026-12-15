import argparse
import json
import os
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from http.cookiejar import MozillaCookieJar
from pathlib import Path
from threading import Event
from urllib.parse import urlencode
from urllib.request import HTTPCookieProcessor, Request, build_opener

from websockets.sync.client import connect


HANG_TIMEOUT = 540


def receive(ws, deadline, *, allow_exit=False, allow_diagnostic=False, allow_rejection=False):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError("Timed out waiting for a matching CyDo message")
    message = json.loads(ws.recv(timeout=remaining))
    if message.get("type") == "error" or (
        message.get("type") == "cydo/submission_rejected" and not allow_rejection
    ):
        raise RuntimeError(message)
    event = message.get("event", {})
    if (event.get("type") == "process/exit" and not allow_exit) or (
        not allow_diagnostic and event.get("type") == "cydo/task_diagnostic" and event["severity"] == "error"
    ):
        raise RuntimeError(message)
    return message


def wait_for(ws, message_type, **fields):
    deadline = time.monotonic() + HANG_TIMEOUT
    while True:
        message = receive(ws, deadline)
        if message.get("type") == message_type and all(
            message.get(key) == value for key, value in fields.items()
        ):
            return message


def observe_held_death(ws, tid, task, ready):
    def assert_paused(frame):
        if frame.get("type") == "task_updated" and frame["task"]["tid"] == tid:
            current = frame["task"]
            assert current["paused"] and current["status"] == task["status"], current

    assert task["paused"], task
    ready.touch()
    deadline = time.monotonic() + 30
    while True:
        frame = receive(ws, deadline)
        assert_paused(frame)
        event = frame.get("event", {})
        if frame.get("tid") == tid and event.get("type") == "cydo/task_diagnostic":
            if event["subject"] == "Agent process exited while paused; handled on Unpause":
                assert event["severity"] == "info", event
                break

    # Wait longer than the ordinary two-second pipe-drain timeout.
    deadline = time.monotonic() + 5
    while True:
        try:
            assert_paused(receive(ws, deadline))
        except TimeoutError:
            break

    ws.send(json.dumps({"type": "unpause", "tid": tid}))
    deadline = time.monotonic() + 30
    exit_event = None
    failed_task = None
    while exit_event is None or failed_task is None:
        frame = receive(ws, deadline, allow_exit=True, allow_diagnostic=True)
        event = frame.get("event", {})
        if frame.get("tid") == tid and event.get("type") == "process/exit":
            exit_event = event
        if frame.get("type") == "task_updated":
            current = frame["task"]
            if current["tid"] == tid and current["status"] == "failed" and not current["alive"]:
                failed_task = current
    return {"exit": exit_event, "task": failed_task}


def observe_one_shot_cgroups(stop):
    prompts = {
        "title": b"Generate a concise title",
        "suggestions": b"[SUGGESTION MODE:",
    }
    groups = {}
    while not stop.is_set():
        for process in Path("/proc").iterdir():
            if not process.name.isdecimal():
                continue
            try:
                args = (process / "cmdline").read_bytes().split(b"\0")
                if len(args) < 3 or args[0].rsplit(b"/", 1)[-1] != b"claude" or args[1] != b"-p":
                    continue
                for kind, prefix in prompts.items():
                    if kind not in groups and args[2].startswith(prefix):
                        groups[kind] = (process / "cgroup").read_text().strip()
            except (FileNotFoundError, ProcessLookupError, PermissionError):
                # /proc changes as processes exit, and other users' processes may be private.
                continue
        if groups.keys() == prompts.keys():
            return groups
        stop.wait(0.01)
    return groups


def run(args):
    origin = "http://localhost:3940"
    cookie_path = Path(os.environ["XDG_RUNTIME_DIR"]) / "cydo-vm-cookies.txt"
    cookies = MozillaCookieJar(cookie_path)
    if cookie_path.exists():
        cookies.load(ignore_discard=True)
    session = next((cookie for cookie in cookies if cookie.name.startswith("cydo-session-")), None)
    if session is None:
        login = Request(origin + "/_/auth/login",
                        data=urlencode({"password": args.password}).encode(),
                        headers={"Origin": origin})
        with build_opener(HTTPCookieProcessor(cookies)).open(login, timeout=HANG_TIMEOUT):
            session = next(cookie for cookie in cookies if cookie.name.startswith("cydo-session-"))
        cookies.save(ignore_discard=True)
    with connect("ws://localhost:3940/_/ws", origin=origin, open_timeout=HANG_TIMEOUT,
                 additional_headers={"Cookie": f"{session.name}={session.value}"}) as ws:
        tasks = {}
        while True:
            snapshot = wait_for(ws, "tasks_list")
            tasks.update((task["tid"], task) for task in snapshot["tasks"])
            if snapshot["complete"]:
                break
        creating = args.command == "create-and-send"
        if creating:
            correlation_id = str(uuid.uuid4())
            ws.send(json.dumps({
                "type": "create_task",
                "workspace": args.workspace,
                "project_path": args.project,
                "entry_point": "direct",
                "agent_name": "claude",
                "overrides": {"isolate_processes": False} if args.no_process_isolation else {},
                "content": [],
                "correlation_id": correlation_id,
            }))
            tid = wait_for(ws, "task_created", correlation_id=correlation_id)["tid"]
        else:
            tid = args.tid

        if args.command == "snapshot":
            return tasks[tid]
        if args.command == "resume":
            ws.send(json.dumps({"type": "resume", "tid": tid}))
            deadline = time.monotonic() + HANG_TIMEOUT
            while True:
                frame = receive(ws, deadline)
                if frame.get("type") == "task_updated":
                    task = frame["task"]
                    if (task["tid"] == tid and task["alive"] and not task["isProcessing"]
                            and task.get("pause_unavailable") is None):
                        return task
        if args.command in ("pause", "unpause", "kill") and not getattr(args, "wait_turn", False):
            request = {"type": args.command, "tid": tid}
            if args.command == "kill":
                request["scope"] = "task"
            ws.send(json.dumps(request))
            deadline = time.monotonic() + HANG_TIMEOUT
            while True:
                frame = receive(ws, deadline, allow_exit=args.command == "kill")
                if frame.get("type") != "task_updated":
                    continue
                task = frame["task"]
                if (task["tid"] == tid and task["paused"] is (args.command == "pause")
                        and (args.command != "kill" or not task["alive"])):
                    return task

        ws.send(json.dumps({"type": "request_history", "tid": tid}))
        if args.command == "history":
            history = []
            deadline = time.monotonic() + HANG_TIMEOUT
            while True:
                frame = receive(ws, deadline, allow_exit=True, allow_diagnostic=True)
                if frame.get("tid") != tid:
                    continue
                if frame.get("type") == "task_history_end":
                    return history
                if frame.get("event"):
                    history.append(frame["event"])
                if frame.get("unconfirmedUserEvent"):
                    history.append(frame["unconfirmedUserEvent"])
        wait_for(ws, "task_history_end", tid=tid)
        if args.command == "observe-held-death":
            return observe_held_death(ws, tid, tasks[tid], args.ready)
        nonce = str(uuid.uuid4())
        if args.command == "unpause":
            ws.send(json.dumps({"type": "unpause", "tid": tid}))
        else:
            ws.send(json.dumps({
                "type": "message",
                "tid": tid,
                "content": [{"type": "text", "text": args.text}],
                "correlation_id": nonce,
            }))
        if args.command == "expect-paused-rejection":
            deadline = time.monotonic() + HANG_TIMEOUT
            while True:
                frame = receive(ws, deadline, allow_rejection=True)
                if frame.get("type") == "cydo/submission_rejected":
                    assert frame["tid"] == tid and frame["correlation_id"] == nonce, frame
                    assert frame["kind"] == "validation" and frame["reason"] == "Task is paused", frame
                    return frame

        titles = []
        text_items = {}
        assistant = []
        tool_outputs = []
        completed = False
        deadline = time.monotonic() + HANG_TIMEOUT
        while not completed or (creating and len(titles) < 2):
            message = receive(ws, deadline, allow_exit=args.command == "kill-and-resume")
            if message.get("tid") != tid:
                continue
            if message.get("type") == "title_update":
                # The first update contains the provisional title from the prompt.
                titles.append(message["title"])
            event = message.get("event", {})
            if args.command in ("kill-and-resume", "submit"):
                # Wait until this submission has reached the process it is meant to kill.
                sent = message.get("unconfirmedUserEvent", event)
                if sent.get("item_type") == "user_message" and sent.get("text") == args.text:
                    return {"submitted": True}
                continue
            match event.get("type"):
                case "item/started" if event["item_type"] == "text":
                    text_items[event["item_id"]] = event.get("text", "")
                case "item/delta" if event["delta_type"] == "text_delta":
                    text_items[event["item_id"]] += event["content"]
                case "item/completed" if event["item_id"] in text_items:
                    streamed_text = text_items.pop(event["item_id"])
                    assistant.append(event.get("text", streamed_text))
                case "item/result":
                    tool_outputs.append(event["content"])
                case "turn/result":
                    if event["is_error"]:
                        raise RuntimeError(event)
                    completed = True

        result = {"assistant_text": "".join(assistant)}
        if creating:
            result.update(tid=tid, title=titles[-1])
        else:
            result.update(tool_outputs=tool_outputs)
        return result


parser = argparse.ArgumentParser()
parser.add_argument("--password", required=True)
commands = parser.add_subparsers(dest="command", required=True)
create = commands.add_parser("create-and-send")
create.add_argument("workspace")
create.add_argument("project")
create.add_argument("text")
create.add_argument("--no-process-isolation", action="store_true")
send = commands.add_parser("send")
send.add_argument("tid", type=int)
send.add_argument("text")
kill = commands.add_parser("kill-and-resume")
kill.add_argument("tid", type=int)
kill.add_argument("text")
history = commands.add_parser("history")
history.add_argument("tid", type=int)
for mode in ("pause", "unpause", "kill", "resume", "snapshot", "submit", "expect-paused-rejection"):
    command = commands.add_parser(mode)
    command.add_argument("tid", type=int)
    if mode in ("submit", "expect-paused-rejection"):
        command.add_argument("text")
    if mode == "unpause":
        command.add_argument("--wait-turn", action="store_true")
held_death = commands.add_parser("observe-held-death")
held_death.add_argument("tid", type=int)
held_death.add_argument("ready", type=Path)
args = parser.parse_args()
if args.command == "create-and-send":
    stop = Event()
    with ThreadPoolExecutor(max_workers=1) as pool:
        observation = pool.submit(observe_one_shot_cgroups, stop)
        try:
            result = run(args)
            result["one_shot_cgroups"] = observation.result(timeout=HANG_TIMEOUT)
        finally:
            stop.set()
else:
    result = run(args)
print(json.dumps(result))
