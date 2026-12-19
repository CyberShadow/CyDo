import json
from pathlib import Path
import re
import subprocess
import sys
from time import monotonic, sleep
from uuid import uuid4

from websockets.sync.client import connect

HANG_TIMEOUT = 540
project = Path("/home/alice/ws/proj")
cgroup_root = Path("/sys/fs/cgroup")


def send(kind, **fields):
    ws.send(json.dumps(dict(type=kind, **fields)))


task_rows = {}
task_details = {}


def until(description, predicate):
    deadline = monotonic() + HANG_TIMEOUT
    while (remaining := deadline - monotonic()) > 0:
        frame = json.loads(ws.recv(timeout=remaining))
        kind = frame.get("type")
        if kind in ("task_updated", "task_catalog_updated"):
            row = frame["task"]
            task_rows[row["tid"]] = row
            if kind == "task_updated":
                task_details[row["tid"]] = frame["details"]
        elif kind == "task_details":
            task_details[frame["tid"]] = frame["details"]
        if predicate(frame):
            return frame
        if (frame.get("type") == "error"
                or frame.get("type") == "task_write_result" and frame.get("error")
                or frame.get("type") == "draft_updated" and frame.get("op") == "return"):
            raise AssertionError((description, frame))
    raise TimeoutError(description)


def task_update(tid, predicate):
    # A row can arrive before the turn result that the caller just consumed.
    if not predicate(task_rows[tid]):
        until(f"task {tid} update", lambda f: predicate(task_rows[tid]))
    return task_rows[tid]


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
    task = task_update(tid, lambda task: task.get("alive", False) and not task.get("isProcessing", False))
    return tid, task.get("draft_rev", 0)


def wait_for_task_scope(tid, previous=None):
    attachment = re.compile(rf"scope holder pid \d+ joined (/.+\.scope) for agy-{tid} pid \d+ ")
    deadline = monotonic() + HANG_TIMEOUT
    while monotonic() < deadline:
        journal = subprocess.check_output(
            ["journalctl", "--boot", "--output=cat", "_SYSTEMD_USER_UNIT=cydo.service"],
            text=True,
        )
        matches = attachment.findall(journal)
        if matches:
            scope = cgroup_root / matches[-1].removeprefix("/")
            if scope != previous:
                return scope
        sleep(0.1)
    raise AssertionError(f"No scope attachment for Antigravity task {tid} after {previous}")


def assert_frozen(scope):
    deadline = monotonic() + HANG_TIMEOUT
    while monotonic() < deadline:
        if "frozen 1" in (scope / "cgroup.events").read_text().splitlines():
            return
        sleep(0.1)
    raise AssertionError(f"Antigravity scope did not freeze: {scope}")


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


def ready(task, details):
    return (task.get("alive", False) and not task.get("isProcessing", False) and not task.get("paused", False)
            and details.get("pause_unavailable") is None and task["status"] != "failed")


with ws_connect() as ws:
    until("initial tasks", lambda f: f.get("type") == "tasks_list" and f["complete"])
    target, _ = create_ready("pause-target-ready")
    scope = wait_for_task_scope(target)
    force_shutdown = sys.argv[1:] == ["--force-shutdown"]
    if not force_shutdown:
        asker, asker_revision = create_ready("pause-asker-ready")
    send("pause", tid=target)
    task_update(target, lambda task: task.get("paused", False))
    details = task_details[target]
    assert details.get("pause_unavailable") is None, details
    assert_frozen(scope)
    if force_shutdown:
        print(scope)
        sys.exit(0)
    seal(asker, asker_revision, f"call ask {target} pause-mailbox-question")
    task_update(target, lambda task: task.get("paused", False) and task.get("isProcessing", False))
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
    task_update(target, lambda task: not task.get("paused", False))
    turn_result(target)
    task_update(target, lambda task: task.get("alive", False) and not task.get("isProcessing", False))
    print("Antigravity scope froze and the buffered mailbox prompt settled after Unpause")

    # Charge the allocator to the idle agent's limited cgroup. Group OOM
    # ensures the worker itself is reaped.
    assert int((scope / "memory.max").read_text()) == 512 * 1024**2
    (scope / "memory.oom.group").write_text("1")
    allocator = subprocess.run(
        ["sh", "-ec", 'echo $$ > "$1/cgroup.procs"; exec python3 -c "bytearray(1024**3)"',
         "allocator", str(scope)],
        timeout=30,
    )
    assert allocator.returncode == -9, allocator.returncode

    task_update(target, lambda task: not task.get("alive", False))
    live = task_update(target, lambda task: task["status"] == "failed" or ready(task, task_details[target]))
    with ws_connect() as reader:
        snapshots = {}
        deadline = monotonic() + HANG_TIMEOUT
        while (remaining := deadline - monotonic()) > 0:
            frame = json.loads(reader.recv(timeout=remaining))
            if frame.get("type") == "tasks_list":
                snapshots.update((task["tid"], task) for task in frame["tasks"])
                if frame["complete"]:
                    break
        else:
            raise TimeoutError("fresh task snapshot")
        reader.send(json.dumps(dict(type="request_history", tid=target)))
        deadline = monotonic() + HANG_TIMEOUT
        while (remaining := deadline - monotonic()) > 0:
            frame = json.loads(reader.recv(timeout=remaining))
            if frame.get("type") == "task_details" and frame["tid"] == target:
                fresh_details = frame["details"]
                break
        else:
            raise TimeoutError("fresh task details")
    fresh = snapshots[target]
    assert ready(live, task_details[target]) and ready(fresh, fresh_details), (live, fresh)
    replacement = wait_for_task_scope(target, previous=scope)
    send("pause", tid=target)
    task_update(target, lambda task: task.get("paused", False))
    assert_frozen(replacement)
    print(f"Antigravity resumed after kernel OOM and Pause froze {replacement}")
