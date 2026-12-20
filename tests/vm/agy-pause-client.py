import errno
import json
import os
import sys
from pathlib import Path
from time import monotonic, sleep
from uuid import uuid4

from websockets.sync.client import connect

HANG_TIMEOUT = 540
project = Path("/home/alice/ws/proj")
scopes = Path("/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service")


def send(kind, **fields):
    ws.send(json.dumps(dict(type=kind, **fields)))


def until(description, predicate):
    deadline = monotonic() + HANG_TIMEOUT
    while (remaining := deadline - monotonic()) > 0:
        frame = json.loads(ws.recv(timeout=remaining))
        if predicate(frame):
            return frame
        if (frame.get("type") == "error"
                or frame.get("type") == "task_write_result" and frame.get("error")
                or frame.get("type") == "draft_updated" and frame.get("op") == "return"):
            raise AssertionError((description, frame))
    raise TimeoutError(description)


def task_update(tid, predicate):
    return until("task update", lambda f: f.get("type") == "task_updated"
                 and f["task"]["tid"] == tid and predicate(f["task"]))["task"]


def seal(tid, revision, prompt):
    send("seal_draft", tid=tid, base_rev=revision, item_id=str(uuid4()),
         text=prompt, image_ids=[], composer="", correlation_id=str(uuid4()))


def turn_result(tid):
    frame = until("turn result", lambda f: f.get("tid") == tid
                  and f.get("event", {}).get("type") == "turn/result")
    assert not frame["event"].get("is_error"), frame


def create_ready(label):
    nonce = str(uuid4())
    send("create_task", workspace="local", project_path=str(project), entry_point="blank",
         agent_name="agy", correlation_id=nonce)
    tid = until("task created", lambda f: f.get("type") == "task_created"
                and f.get("correlation_id") == nonce)["tid"]
    send("request_history", tid=tid)
    until("history", lambda f: f.get("type") == "task_history_end" and f["tid"] == tid)
    seal(tid, 0, f'reply with "{label}"')
    turn_result(tid)
    task = task_update(tid, lambda task: task["alive"] and not task["isProcessing"])
    return tid, task["draft_rev"]


def scope_directories(path, prefix, suffix):
    try:
        with os.scandir(path) as scan:
            return [Path(entry.path) for entry in scan
                    if entry.name.startswith(prefix) and entry.name.endswith(suffix)
                    and entry.is_dir(follow_symlinks=False)]
    except FileNotFoundError:
        return []


def assert_frozen():
    deadline = monotonic() + HANG_TIMEOUT
    while monotonic() < deadline:
        for instance in scope_directories(scopes, "cydo_", ".slice"):
            for scope in scope_directories(instance, "run-", ".scope"):
                try:
                    if "frozen 1" not in (scope / "cgroup.events").read_text().splitlines():
                        continue
                    pids = (scope / "cgroup.procs").read_text().split()
                except OSError as error:
                    if error.errno not in (errno.ENOENT, errno.ENODEV):
                        raise
                    try:
                        scope.stat()
                    except FileNotFoundError:
                        continue
                    raise
                for pid in pids:
                    try:
                        args = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
                    except (FileNotFoundError, ProcessLookupError):
                        continue
                    if b"--acp" in args or b"acp" in args:
                        return scope
        sleep(0.1)
    raise AssertionError("Antigravity worker was not frozen in its scope")


def ws_connect():
    # Keep reading the close reply after the caller stops consuming messages.
    return connect(
        "ws://localhost:3940/_/ws",
        origin="http://localhost:3940",
        open_timeout=HANG_TIMEOUT,
        ping_interval=None,
        ping_timeout=None,
        close_timeout=HANG_TIMEOUT,
        max_queue=None,
    )


with ws_connect() as ws:
    until("initial tasks", lambda f: f.get("type") == "tasks_list" and f["complete"])
    target, _ = create_ready("pause-target-ready")
    force_shutdown = sys.argv[1:] == ["--force-shutdown"]
    if not force_shutdown:
        asker, asker_revision = create_ready("pause-asker-ready")
    send("pause", tid=target)
    paused = task_update(target, lambda task: task["paused"])
    assert paused.get("pause_unavailable") is None, paused
    scope = assert_frozen()
    if force_shutdown:
        print(scope)
        sys.exit(0)
    seal(asker, asker_revision, f"call ask {target} pause-mailbox-question")
    task_update(target, lambda task: task["paused"] and task["isProcessing"])
    with ws_connect() as reader:
        reader.send(json.dumps(dict(type="request_history", tid=target)))
        deadline = monotonic() + HANG_TIMEOUT
        while (remaining := deadline - monotonic()) > 0:
            frame = json.loads(reader.recv(timeout=remaining))
            assert "pause-mailbox-question" not in json.dumps(frame), frame
            if frame.get("type") == "task_history_end" and frame.get("tid") == target:
                break
        else:
            raise TimeoutError("paused target history")
    send("unpause", tid=target)
    task_update(target, lambda task: not task["paused"])
    turn_result(target)
    task_update(target, lambda task: task["alive"] and not task["isProcessing"])
    print("Antigravity scope froze and the buffered mailbox prompt settled after Unpause")
