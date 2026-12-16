import re

import time

prepare_workspace("""default_agent: claude
log_level: trace
workspaces:
  local:
    root: /home/alice/ws
    sandbox:
      allow_privileged_task_overrides: true
total_agent_limits: {memory: {max: 2G}, processes: {max: 4096}}
""")

config_path = "/home/alice/.config/cydo/config.yaml"
slice_limits = ("MemoryMax", "MemoryHigh", "MemorySwapMax", "TasksMax", "CPUWeight")
unlimited = dict.fromkeys(("MemoryMax", "MemoryHigh", "MemorySwapMax", "TasksMax"), "infinity") | {"CPUWeight": "50"}


def assert_scoped_turn(text, slice_name, *, isolate_processes=True):
    options = [] if isolate_processes else ["--no-process-isolation"]
    created = client("create-and-send", "local", "/home/alice/ws/proj",
                     f'reply with "{text}"', *options)
    assert created["assistant_text"] == text, created

    pid, _, _ = task_scope(created["tid"], slice_name)
    if not isolate_processes:
        machine.succeed(f'test "$(readlink /proc/{pid}/ns/pid)" = "$(readlink /proc/1/ns/pid)"')
    return created["tid"]


def task_pattern(tid):
    return shlex.join([
        "pgrep", "-f",
        (r"^([^ ]*/)?claude .*--input-format stream-json( |$)"
         rf".*/cydo-{tid}\.json( |$)"),
    ])


def task_scope(tid, slice_name):
    pid = int(value(task_pattern(tid)))
    cgroup = value(f"cat /proc/{pid}/cgroup")
    instance = properties(slice_name, "ControlGroup")["ControlGroup"]
    assert instance.endswith(f"/user@1000.service/{slice_name}"), instance
    assert re.fullmatch(re.escape("0::" + instance) + r"/run-[^/]+\.scope", cgroup), cgroup
    group = cgroup.removeprefix("0::")
    members = scope_members(group)
    assert members[pid]["exe"] == "claude", members
    holder = scope_holder(members)
    assert members[holder]["exe"] == "cydo", members
    scope = group.rsplit("/", 1)[-1]
    assert properties(scope, "TasksMax") == {"TasksMax": "8192"}
    return pid, group, holder


def gated_turn(tid, name, *, background=False):
    marker = f"/home/alice/ws/proj/.{name}"
    command = ""
    if background:
        loop = (
            f"touch {marker}-background-started; "
            f"while test ! -e {marker}-background-gate; do sleep 0.01; done; "
            f"while :; do touch {marker}-background-heartbeat; sleep 0.01; done"
        )
        detach = ("import subprocess, sys; "
                  "subprocess.Popen(['bash', '-c', sys.argv[1]], start_new_session=True, "
                  "stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)")
        command = shlex.join(["python3", "-c", detach, loop]) + "; "
    command += (
        f"touch {marker}-started; "
        f"while test ! -e {marker}-gate; do sleep 0.01; done; "
        f"touch {marker}-finished"
    )
    assert client("submit", tid, f"run command {command}")["submitted"]
    machine.wait_until_succeeds(f"test -e {marker}-started", timeout=HANG_TIMEOUT)
    if background:
        machine.wait_until_succeeds(f"test -e {marker}-background-started", timeout=HANG_TIMEOUT)
    return marker


def assert_members_gone(members):
    check = """
from pathlib import Path
import json
import sys

for pid, member in json.loads(sys.argv[1]).items():
    try:
        start_time = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[19]
    except (FileNotFoundError, ProcessLookupError):
        continue
    assert start_time != member["start_time"], (pid, member)
"""
    machine.wait_until_succeeds(shlex.join(["python3", "-I", "-c", check,
                                            json.dumps(members)]), timeout=30)


def wait_frozen(group, frozen):
    machine.wait_until_succeeds(
        f"grep -Fx 'frozen {int(frozen)}' /sys/fs/cgroup{group}/cgroup.events",
        timeout=30,
    )


def wait_collected(group):
    scope = group.rsplit("/", 1)[-1]
    machine.wait_until_succeeds(
        alice(f'test "$(systemctl --user show {scope} -p LoadState --value)" = not-found')
        + f" && test ! -e /sys/fs/cgroup{group}", timeout=30,
    )


def completed_turns(tid):
    return [event for event in client("history", tid) if event["type"] == "turn/result"]


def restart_nudges(tid):
    messages = []
    for event in client("history", tid):
        if event.get("item_type") != "user_message" or event.get("pending"):
            continue
        text = event.get("text") or "\n".join(
            block["text"] for block in event.get("content", []) if block["type"] == "text"
        )
        if "Your session was interrupted by a harness restart." in text:
            messages.append(text)
    return messages


with subtest("starting without limits clears the previous slice limits"):
    machine.succeed(ctl("start cydo.service"))
    machine.wait_for_open_port(3940)
    service_logs = f"journalctl --no-pager -o cat _SYSTEMD_USER_UNIT=cydo.service _PID={service_pid()}"
    messages = value(service_logs)
    match = re.search(r"Agent limits use (cydo_[a-f0-9]{12}\.slice)", messages)
    assert match, messages
    slice_name = match[1]
    assert properties(slice_name, "Slice") == {"Slice": "-.slice"}
    assert properties(slice_name, *slice_limits) == (unlimited | {"MemoryMax": "2147483648", "TasksMax": "4096"})

    machine.succeed(ctl("stop cydo.service"))
    assert properties(slice_name, "MemoryMax") == {"MemoryMax": "2147483648"}
    machine.succeed(alice(f"sed -i '/^total_agent_limits:/d' {config_path}"))
    machine.succeed(ctl("start cydo.service"))
    machine.wait_for_open_port(3940)
    assert properties(slice_name, *slice_limits) == unlimited
    assert_scoped_turn("vm-scoped", slice_name)

with subtest("Claude and its holder share a scope when default memory accounting is off"):
    machine.succeed(ctl("stop cydo.service"))
    machine.succeed("mkdir -p /etc/systemd/user.conf.d")
    machine.succeed(
        "printf '[Manager]\nDefaultMemoryAccounting=no\n' "
        "> /etc/systemd/user.conf.d/60-no-accounting.conf"
    )
    machine.succeed("systemctl restart user@1000.service")
    machine.wait_for_unit("user@1000.service")
    assert value(ctl("show -p DefaultMemoryAccounting --value")) == "no"

    machine.succeed(ctl("start cydo.service"))
    machine.wait_for_open_port(3940)
    assert properties(slice_name, *slice_limits) == unlimited
    tid = assert_scoped_turn("vm-accounting", slice_name)

with subtest("pausing freezes an in-flight turn and resuming continues the same process"):
    before = len(completed_turns(tid))
    pid, group, holder = task_scope(tid, slice_name)
    marker = gated_turn(tid, "pause")
    client("pause", tid)
    wait_frozen(group, True)
    machine.succeed(f"touch {marker}-gate")
    machine.succeed("sleep 5")
    machine.fail(f"test -e {marker}-finished")
    assert len(completed_turns(tid)) == before
    prompt = 'reply with "after-pause"'
    client("expect-paused-rejection", tid, prompt)
    assert client("unpause", tid, "--wait-turn")["assistant_text"] == "Done."
    wait_frozen(group, False)
    machine.succeed(f"test -e {marker}-finished")
    assert not client("snapshot", tid)["paused"]
    assert task_scope(tid, slice_name) == (pid, group, holder)
    assert client("send", tid, prompt)["assistant_text"] == "after-pause"

with subtest("graceful restart leaves the interrupted task dormant and paused"):
    pid, group, _ = task_scope(tid, slice_name)
    gated_turn(tid, "restart")
    assert not restart_nudges(tid)
    client("pause", tid)
    wait_frozen(group, True)
    members = scope_members(group)
    bwrap, = [member for member in members if members[member]["exe"] == "bwrap"]
    signal_target, = [member for member in members
                      if member != bwrap and members[member]["argv"][1:2] == ["sandbox-init"]]
    old_pid = service_pid()
    cursor = json.loads(value(f"journalctl --no-pager -n 1 -o json _PID={old_pid}"))["__CURSOR"]
    started = time.monotonic()
    machine.succeed(ctl("restart cydo.service"), timeout=30)
    assert time.monotonic() - started < 30
    wait_collected(group)
    machine.fail(f"test -e /proc/{pid}")
    journal = ["journalctl", "--no-pager", "-o", "cat", f"--after-cursor={cursor}"]
    scope = group.rsplit("/", 1)[-1]
    manager_logs = value(shlex.join(journal + ["USER_UNIT=cydo.service", f"USER_UNIT={scope}"]))
    assert "Stopping timed out" not in manager_logs, manager_logs
    old_logs = value(shlex.join(journal + ["_SYSTEMD_USER_UNIT=cydo.service", f"_PID={old_pid}"]))
    assert "shutdown() complete" in old_logs, old_logs
    assert re.search(rf"signal SIGTERM to claude pid {signal_target}\b", old_logs), old_logs
    assert not re.search(rf"signal SIGKILL to claude pid (?:{bwrap}|{signal_target}|{pid})\b", old_logs), old_logs
    machine.wait_for_open_port(3940)
    snapshot = client("snapshot", tid)
    assert snapshot["paused"] and not snapshot["alive"], snapshot
    assert not restart_nudges(tid)
    machine.fail(task_pattern(tid))

    assert client("unpause", tid, "--wait-turn")["assistant_text"] == "Done."
    assert len(restart_nudges(tid)) == 1
    assert not client("snapshot", tid)["paused"]

with subtest("Kill ends a paused scope without letting the tool or its background process run"):
    tid = assert_scoped_turn("vm-paused-kill", slice_name, isolate_processes=False)
    pid, group, holder = task_scope(tid, slice_name)
    machine.succeed(alice(f"test -f /sys/fs/cgroup{group}/cgroup.kill && "
                          f"test -w /sys/fs/cgroup{group}/cgroup.kill"))
    marker = gated_turn(tid, "paused-kill", background=True)
    client("pause", tid)
    wait_frozen(group, True)
    members = scope_members(group)
    assert pid in members and holder in members, members
    assert any(member["exe"] == "bwrap" for member in members.values()), members
    assert any(f"{marker}-finished" in " ".join(member["argv"])
               for member in members.values()), members
    assert any(f"{marker}-background-heartbeat" in " ".join(member["argv"])
               and f"{marker}-finished" not in " ".join(member["argv"])
               for member in members.values()), members
    machine.succeed(f"touch {marker}-gate {marker}-background-gate")
    snapshot = client("kill", tid)
    wait_collected(group)
    assert_members_gone(members)
    machine.fail(f"test -e {marker}-finished")
    machine.fail(f"test -e {marker}-background-heartbeat")
    assert not snapshot["paused"] and not snapshot["alive"], snapshot

with subtest("Kill also ends a detached background process in an unpaused scope"):
    tid = assert_scoped_turn("vm-running-kill", slice_name, isolate_processes=False)
    _, group, _ = task_scope(tid, slice_name)
    marker = gated_turn(tid, "running-kill", background=True)
    machine.succeed(f"touch {marker}-background-gate")
    machine.wait_until_succeeds(f"test -e {marker}-background-heartbeat", timeout=HANG_TIMEOUT)
    members = {pid: member for pid, member in scope_members(group).items()
               if f"{marker}-background-heartbeat" in " ".join(member["argv"])
               and f"{marker}-finished" not in " ".join(member["argv"])}
    assert members, "Detached background process is missing from the agent scope"
    snapshot = client("kill", tid)
    wait_collected(group)
    assert_members_gone(members)
    assert not snapshot["paused"] and not snapshot["alive"], snapshot

with subtest("an idle resumed Claude task can be paused"):
    tid = assert_scoped_turn("vm-idle-resume", slice_name)
    assert not client("kill", tid)["alive"]
    resumed = client("resume", tid)
    assert resumed["alive"] and not resumed["isProcessing"] and resumed.get("pause_unavailable") is None, resumed
    _, group, _ = task_scope(tid, slice_name)
    paused = client("pause", tid)
    assert paused["paused"], paused
    wait_frozen(group, True)
    snapshot = client("kill", tid)
    wait_collected(group)
    assert not snapshot["paused"] and not snapshot["alive"], snapshot

with subtest("a paused Claude death is reported at reap and processed at Unpause"):
    tid = assert_scoped_turn("vm-held-death", slice_name)
    pid, group, _ = task_scope(tid, slice_name)
    marker = gated_turn(tid, "held-death")
    client("pause", tid)
    wait_frozen(group, True)
    members = scope_members(group)
    bwrap, = [member for member in members if members[member]["exe"] == "bwrap"]

    ready = marker + "-observer-ready"
    cgroup_procs = f"/sys/fs/cgroup{group}/cgroup.procs"
    # The frozen supervisor cannot report its child's death. Kill both
    # verified scope members while the observer is subscribed.
    kill_when_observed = (
        f"while test ! -f {shlex.quote(ready)}; do sleep 0.05; done; "
        f"grep -Fxq {pid} {shlex.quote(cgroup_procs)} && "
        f"grep -Fxq {bwrap} {shlex.quote(cgroup_procs)} && kill -KILL {pid} {bwrap}"
    )
    guest_shell = value("command -v sh")
    guest_timeout = value("command -v timeout")
    guest_path = value('printf "%s" "$PATH"')
    machine.succeed(shlex.join([
        "systemd-run", "--no-block", "--collect", f"--setenv=PATH={guest_path}",
        guest_timeout, "30", guest_shell, "-c", kill_when_observed,
    ]))
    observed = client("observe-held-death", tid, ready)
    assert observed["exit"]["code"] == -9, observed
    assert not observed["task"]["paused"] and not observed["task"]["alive"], observed
    machine.succeed(alice(f"touch {marker}-gate"))
    wait_collected(group)
    machine.fail(task_pattern(tid))

with subtest("--no-resume-tasks pauses an interrupted turn until Unpause"):
    tid = assert_scoped_turn("vm-no-resume", slice_name)
    _, group, _ = task_scope(tid, slice_name)
    marker = gated_turn(tid, "no-resume")
    snapshot = client("snapshot", tid)
    assert snapshot["alive"] and not snapshot["paused"], snapshot

    cydo = value(alice('readlink -f "$(command -v cydo)"'))
    machine.succeed(alice(
        "mkdir -p ~/.config/systemd/user/cydo.service.d && "
        "printf '%s\\n' '[Service]' 'ExecStart=' "
        f"{shlex.quote(f'ExecStart={cydo} server --no-resume-tasks')} "
        "> ~/.config/systemd/user/cydo.service.d/no-resume-tasks.conf"
    ))
    machine.succeed(ctl("daemon-reload"))
    machine.succeed(ctl("restart cydo.service"), timeout=30)
    wait_collected(group)
    machine.wait_for_open_port(3940)

    snapshot = client("snapshot", tid)
    assert snapshot["paused"] and not snapshot["alive"], snapshot
    assert not restart_nudges(tid)
    machine.fail(f"test -e {marker}-finished")
    machine.fail(task_pattern(tid))

    assert client("unpause", tid, "--wait-turn")["assistant_text"] == "Done."
    assert len(restart_nudges(tid)) == 1
    assert not client("snapshot", tid)["paused"]
