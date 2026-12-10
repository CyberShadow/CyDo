import json
import re
import shlex

HANG_TIMEOUT = 540

password = "vm-test-password"

start_all()
machine.wait_for_unit("user@1000.service")
machine.wait_for_unit("mock-api.service")
machine.wait_for_open_port(9000)


def alice(command):
    return "su -l alice -c " + shlex.quote(
        "export XDG_RUNTIME_DIR=/run/user/1000; " + command
    )


def ctl(command):
    return alice("systemctl --user " + command)


# QEMU can drop stdout sent over the virtconsole when the host falls behind.
# Read command output through the VM's shared directory.
def redirected(command):
    return "exec >/tmp/shared/stdout; " + command


def stdout():
    return (machine.shared_dir / "stdout").read_bytes()


def output(command):
    machine.succeed(redirected(command))
    return stdout()


def value(command):
    return output(command).decode().strip()


def properties(unit, *names):
    options = " ".join(f"-p {name}" for name in names)
    return dict(line.split("=", 1) for line in value(ctl(f"show {unit} {options}")).splitlines())


def client(*args):
    return json.loads(value(alice(shlex.join([
        "python3", "/etc/cydo-vm/cydo-client.py", "--password", password, *map(str, args)
    ]))))


def journal(*match):
    records = output(shlex.join(["journalctl", "--no-pager", "--all", "-o", "json", *match])).split(b"\n")
    assert records.pop() == b""
    return [json.loads(record) for record in records]


def timestamp(entries, fragment):
    return max(int(entry["__MONOTONIC_TIMESTAMP"]) for entry in entries
               if fragment in str(entry.get("MESSAGE")))


def assert_graceful_shutdown(logs, after, tid):
    entries = journal(logs, f"--after-cursor={after}")
    assert any("shutdown() complete" in str(entry.get("MESSAGE")) for entry in entries)
    assert not any(f"onExit: tid={tid} " in str(entry.get("MESSAGE")) for entry in entries)


def service_pid():
    return value(ctl("show cydo.service -p MainPID --value"))


def wait_scope_collected(scope):
    machine.wait_until_succeeds(
        alice(f'test "$(systemctl --user show {scope} -p LoadState --value)" = not-found'),
        timeout=HANG_TIMEOUT,
    )


def wait_agent_gone(scope, pid):
    wait_scope_collected(scope)
    machine.wait_until_succeeds(f"test ! -d /sys/fs/cgroup{slice_group}/{scope}", timeout=HANG_TIMEOUT)
    machine.fail(f"kill -0 {pid}")


def scope_in_instance_slice(cgroup):
    assert re.fullmatch(re.escape("0::" + slice_group) + r"/run-[^/]+\.scope", cgroup), cgroup
    return cgroup.rsplit("/", 1)[-1]


def session_scope(memory_high="infinity"):
    pid = int(value("pgrep -f '^([^ ]*/)?claude .*--input-format stream-json( |$)'"))
    assert value(f"readlink /proc/{pid}/exe").rsplit("/", 1)[-1] == "claude"
    cgroup = value(f"cat /proc/{pid}/cgroup")
    scope = scope_in_instance_slice(cgroup)
    group = cgroup.removeprefix("0::")
    expected = {
        "MemoryMax": "1073741824",
        "MemoryHigh": memory_high,
        "MemorySwapMax": "0",
        "OOMPolicy": "continue",
        "BindsTo": "cydo.service",
        "StopPropagatedFrom": "cydo.service",
        "Slice": slice_name,
    }
    actual = properties(scope, *expected, "Before")
    assert "cydo.service" in actual.pop("Before").split(), actual
    assert actual == expected, actual
    return pid, group, scope


SCOPE_SNAPSHOT = r"""
import json
from os import readlink
from os.path import basename
from pathlib import Path
import sys

members = {}
for pid in set(Path("/sys/fs/cgroup" + sys.argv[1], "cgroup.procs").read_text().split()):
    proc = Path("/proc", pid)
    try:
        cmdline = (proc / "cmdline").read_bytes()
        # Read exe last to exclude processes that exited during the cmdline read.
        exe = basename(readlink(proc / "exe"))
    except (FileNotFoundError, ProcessLookupError):
        continue
    members[pid] = {
        "exe": exe,
        "argv": [arg.decode(errors="surrogateescape") for arg in cmdline.split(b"\0")[:-1]],
    }
print(json.dumps(members))
"""


def scope_members(group):
    snapshot = value(shlex.join(["python3", "-I", "-c", SCOPE_SNAPSHOT, group]))
    return {int(pid): process for pid, process in json.loads(snapshot).items()}


def scope_holder(members):
    holders = [pid for pid, process in members.items()
               if process["argv"][1:2] == ["scope-holder"]]
    assert len(holders) == 1, members
    return holders[0]


def wait_holder_gone(pid):
    machine.wait_until_succeeds(f"test ! -e /proc/{pid}", timeout=HANG_TIMEOUT)


def assert_no_holders():
    machine.fail("pgrep -f '^[^ ]+/cydo scope-holder$'")


def assert_only_current_holder():
    holder_pattern = "^[^ ]+/cydo scope-holder$"
    main_pid = service_pid()
    machine.wait_until_succeeds(
        shlex.join(["pgrep", "-P", main_pid, "-f", holder_pattern]), timeout=HANG_TIMEOUT,
    )
    _, group, _ = session_scope()
    assert value(shlex.join(["pgrep", "-f", holder_pattern])).splitlines() == [str(scope_holder(scope_members(group)))]


def recovery_messages(tid):
    messages = []
    for event in client("history", tid):
        if event.get("item_type") != "user_message" or event.get("pending"):
            continue
        # Read the native echo, whose text can be in structured content
        # blocks. The pending browser echo is the same submission.
        text = event.get("text") or "\n".join(
            block["text"] for block in event.get("content", []) if block["type"] == "text"
        )
        if "Your agent process was killed for using too much memory" in text:
            messages.append(text)
    return messages


def wait_for_recovery(tid, reason):
    command = alice(shlex.join([
        "python3", "/etc/cydo-vm/cydo-client.py", "--password", password, "history", str(tid),
    ]))
    machine.wait_until_succeeds(
        command + " | grep -Fq " + shlex.quote(reason), timeout=HANG_TIMEOUT,
    )
    machine.wait_until_succeeds(
        shlex.join([
            "sqlite3", "/home/alice/.local/share/cydo/cydo.db",
            f"SELECT status FROM tasks WHERE tid = {tid}",
        ]) + " | grep -Fxq alive",
        timeout=HANG_TIMEOUT,
    )
    messages = [message for message in recovery_messages(tid) if reason in message]
    assert len(messages) == 1, messages
    message, = messages
    assert "Agent killed for memory" in message and "2 more time(s)" in message, message
    assert task_status(tid) != "failed"


def task_status(tid):
    return value(shlex.join([
        "sqlite3", "/home/alice/.local/share/cydo/cydo.db",
        f"SELECT status FROM tasks WHERE tid = {tid}",
    ]))


machine.succeed(alice("""set -eu
mkdir -p ~/.claude ~/.config/cydo ~/ws/proj
cat > ~/.claude/settings.json <<'JSON'
{"hasCompletedOnboarding":true,"theme":"dark","skipDangerousModePermissionPrompt":true,"autoUpdates":false}
JSON
cat /etc/cydo-vm/config-base.yaml > ~/.config/cydo/config.yaml
cat >> ~/.config/cydo/config.yaml <<'YAML'
  memory: {max: 1G, high: 768M, swap_max: 0}
default_agent: claude
log_level: trace
workspaces:
  local:
    root: /home/alice/ws
    sandbox:
      memory: {high: infinity}
total_agent_memory: {max: 3G, high: 2560M}
YAML
cd ~/ws/proj
git init -q
git -c user.name=Test -c user.email=test@test commit -q --allow-empty -m init
"""))

listen_log = "CyDo server listening on"
machine.succeed(alice(f"printf '%s\\n' {shlex.quote(password)} | cydo passwd"))

with subtest("user service and instance slice"):
    assert value("loginctl show-user alice -p Linger") == "Linger=yes"
    machine.succeed(ctl("start cydo.service"))
    machine.wait_for_open_port(3940)
    machine.succeed(ctl("is-active cydo.service"))
    assert value(f"cat /proc/{service_pid()}/cgroup").endswith("app.slice/cydo.service")
    service_logs = "journalctl --no-pager -o cat _SYSTEMD_USER_UNIT=cydo.service"
    listen_line = f"{listen_log} http://localhost:3940"
    machine.wait_until_succeeds(service_logs + " | grep -Fq " + shlex.quote(listen_line), timeout=HANG_TIMEOUT)
    messages = value(service_logs)
    match = re.search(r"Agent memory limits use (cydo-[a-f0-9]{12}\.slice) \(bound to cydo\.service\)", messages)
    assert match, messages
    slice_name = match[1]
    assert properties(slice_name, "MemoryMax", "MemoryHigh", "MemorySwapMax") == {
        "MemoryMax": "3221225472", "MemoryHigh": "2684354560", "MemorySwapMax": "infinity"
    }

with subtest("session and one-shot scopes"):
    literal = "${HOME} $$ vm-ok"
    created = client("create-and-send", "local", "/home/alice/ws/proj", f'reply with "{literal}"')
    tid = created["tid"]
    assert created["assistant_text"] == literal, created
    assert created["title"] == literal, created
    slice_group = properties(slice_name, "ControlGroup")["ControlGroup"]
    assert slice_group.endswith(f"/user@1000.service/cydo.slice/{slice_name}"), slice_group
    pid, group, scope = session_scope()
    members = scope_members(group)
    executables = [process["exe"] for process in members.values()]
    assert executables.count("bwrap") == 1 and "systemd-run" not in executables, executables
    assert pid in members and any(process["argv"][1:2] == ["sandbox-init"]
                                  for process in members.values())
    holder = scope_holder(members)
    assert members[holder]["exe"] == "cydo"
    assert value(f"awk '/^PPid:/ {{print $2}}' /proc/{holder}/status") == service_pid()
    one_shots = created["one_shot_cgroups"]
    assert one_shots.keys() == {"title", "suggestions"}, one_shots
    one_shot_scopes = {scope_in_instance_slice(cgroup) for cgroup in one_shots.values()}
    assert len(one_shot_scopes) == 2 and scope not in one_shot_scopes, one_shots
    for one_shot_scope in sorted(one_shot_scopes):
        wait_scope_collected(one_shot_scope)
        assert not any("scope holder pid" in line and f"/{one_shot_scope} " in line
                       for line in value(service_logs).splitlines()), one_shot_scope
    listed = f"find /sys/fs/cgroup{slice_group} -mindepth 1 -maxdepth 1 -name '*.scope' -printf '%f\\n'"
    machine.wait_until_succeeds(f'test "$({listed})" = {scope}', timeout=HANG_TIMEOUT)


with subtest("OOM containment and live reload"):
    response = client("send", tid,
        'run command head -c 2G /dev/zero | tail -n 1 >/dev/null; echo "hog-exit=$?"')
    assert response["assistant_text"] == "Done.", response
    assert "hog-exit=137" in json.dumps(response["tool_outputs"]), response
    assert session_scope() == (pid, group, scope)
    machine.succeed(ctl(f"is-active {scope}"))
    events = dict(line.split() for line in value(f"cat /sys/fs/cgroup{group}/memory.events").splitlines())
    assert int(events["oom_kill"]) >= 1, events
    assert scope_holder(scope_members(group)) == holder
    assert not recovery_messages(tid)
    assert client("send", tid, 'reply with "still-alive"')["assistant_text"] == "still-alive"
    assert session_scope() == (pid, group, scope)
    logs = "_SYSTEMD_USER_UNIT=cydo.service"
    before_reload = journal(logs)[-1]["__CURSOR"]
    machine.succeed(alice("sed -i 's/max: 3G/max: 2G/' ~/.config/cydo/config.yaml"))
    machine.wait_until_succeeds(
        alice(f'test "$(systemctl --user show {slice_name} -p MemoryMax --value)" = 2147483648'),
        timeout=HANG_TIMEOUT,
    )
    reload_logs = shlex.join([
        "journalctl", "--no-pager", "-o", "cat", logs, f"--after-cursor={before_reload}",
    ])
    machine.wait_until_succeeds(reload_logs + " | grep -q 'Config reloaded successfully'", timeout=HANG_TIMEOUT)
    assert "Config reload rejected" not in value(reload_logs)
    assert properties(scope, "MemoryMax")["MemoryMax"] == "1073741824"

with subtest("kernel OOM of Claude resumes the task"):
    # Let Claude start Bash first so that the allocator inherits Bash's
    # original oom_score_adj. Then raise only Claude's score before allocating.
    marker = "/home/alice/ws/proj/.kernel-oom-started"
    gate = "/home/alice/ws/proj/.kernel-oom-go"
    assert client("kill-and-resume", tid, f"run command touch {marker}; "
                  f"while test ! -e {gate}; do sleep 0.1; done; head -c 2G /dev/zero | tail")["submitted"]
    machine.wait_until_succeeds(f"test -e {marker}", timeout=HANG_TIMEOUT)
    machine.succeed(alice(f"echo 1000 > /proc/{pid}/oom_score_adj; touch {gate}"))
    wait_agent_gone(scope, pid)
    wait_holder_gone(holder)
    wait_for_recovery(tid, "The kernel OOM killer killed your process because "
                          "this session reached its memory limit of 1G")
    old_pid = pid
    pid, group, scope = session_scope()
    assert pid != old_pid
    assert f"Killed process {old_pid} (claude)" in value("journalctl --no-pager -k")
    assert re.search(r"memory kill of claude pid -?\d+: MemoryKill\(kernelTaskLimit,", value(service_logs))
    assert client("send", tid, 'reply with "after-kernel-oom"')["assistant_text"] == "after-kernel-oom"


with subtest("a confirmed idle Claude task recovers from two consecutive memory kills"):
    messages_before_idle = recovery_messages(tid)
    history = alice(shlex.join([
        "python3", "/etc/cydo-vm/cydo-client.py", "--password", password, "history", str(tid),
    ]))
    for attempt in (1, 2):
        assert task_status(tid) == "alive"
        old_pid, old_group, old_scope = session_scope()
        old_holder = scope_holder(scope_members(old_group))
        machine.succeed(alice(f"echo 1000 > /proc/{old_pid}/oom_score_adj"))
        # Allocate inside the idle process's scope without submitting a turn.
        allocator = (
            f"set -e; echo $$ > /sys/fs/cgroup{old_group}/cgroup.procs; "
            + "exec python3 -c " + shlex.quote("data = bytearray(2 * 1024**3)")
        )
        status, _ = machine.execute(redirected("bash -c " + shlex.quote(allocator)))
        assert status == 137, (status, stdout().decode())
        wait_agent_gone(old_scope, old_pid)
        wait_holder_gone(old_holder)
        assert f"Killed process {old_pid} (claude)" in value("journalctl --no-pager -k")
        diagnostic = f"resumed automatically ({attempt} of 3)"
        machine.wait_until_succeeds(history + " | grep -Fq " + shlex.quote(diagnostic), timeout=HANG_TIMEOUT)
        machine.wait_until_succeeds("pgrep -f '^[^ ]+/cydo scope-holder$'", timeout=HANG_TIMEOUT)
        pid, group, scope = session_scope()
        assert pid != old_pid and scope_holder(scope_members(group)) != old_holder
        assert task_status(tid) == "alive"
        messages_after_idle = recovery_messages(tid)
        assert messages_after_idle == messages_before_idle, {
            "before": messages_before_idle, "after": messages_after_idle,
        }


with subtest("graceful stop preserves the task"):
    assert session_scope() == (pid, group, scope)
    members = scope_members(group)
    bwrap, = [member for member, process in members.items() if process["exe"] == "bwrap"]
    sandbox_init = [
        member for member, process in members.items()
        if member != bwrap and process["argv"][1:2] == ["sandbox-init"]
    ]
    assert len(sandbox_init) == 1, (members, sandbox_init)
    status = task_status(tid)
    assert status == "alive", status
    logs = f"_PID={service_pid()}"
    before_stop = journal(logs)[-1]["__CURSOR"]
    machine.succeed(ctl("stop cydo.service"))
    # systemctl waits for the requested service job. With Before=cydo.service,
    # the propagated scope stop is ordered after that service stop job.
    wait_agent_gone(scope, pid)
    assert_no_holders()
    assert task_status(tid) == status
    assert_graceful_shutdown(logs, before_stop, tid)
    messages = "\n".join(str(entry.get("MESSAGE")) for entry in journal(logs, f"--after-cursor={before_stop}"))
    assert re.findall(r"signal SIGTERM to claude pid (\d+)", messages) == [str(sandbox_init[0])], messages
    assert re.findall(r"agent process exited: claude \(pid \d+, status (-?\d+),", messages) == ["143"], messages


with subtest("explicit restart stops the old scope"):
    machine.succeed(ctl("start cydo.service"))
    machine.wait_for_open_port(3940)
    assert client("send", tid, 'reply with "after-restart"')["assistant_text"] == "after-restart"
    pid, group, scope = session_scope()
    old_holder = scope_holder(scope_members(group))
    old_pid = service_pid()
    logs = f"_PID={old_pid}"
    before_restart = journal(logs)[-1]["__CURSOR"]
    machine.succeed(ctl("restart cydo.service"))
    machine.fail(f"kill -0 {pid}")
    machine.fail(ctl(f"is-active -- {scope}"))
    machine.succeed(ctl("is-active cydo.service"))
    assert service_pid() not in ("0", old_pid)
    wait_scope_collected(scope)
    wait_holder_gone(old_holder)
    assert task_status(tid) == status
    assert_graceful_shutdown(logs, before_restart, tid)
    machine.wait_for_open_port(3940)
    assert_only_current_holder()

with subtest("crash stops the bound scope before automatic restart"):
    assert client("send", tid, 'reply with "after-explicit-restart"')["assistant_text"] == "after-explicit-restart"
    pid, group, scope = session_scope()
    old_holder = scope_holder(scope_members(group))
    old_pid = service_pid()
    machine.succeed(ctl("kill --kill-whom=main --signal=SIGKILL cydo.service"))
    wait_agent_gone(scope, pid)
    wait_holder_gone(old_holder)
    machine.wait_for_open_port(3940)
    machine.succeed(ctl("is-active cydo.service"))
    assert service_pid() not in ("0", old_pid)
    # Both entries are from the same user systemd manager.
    scope_stop = timestamp(journal(f"USER_UNIT={scope}"), "Stopped ")
    service_start = timestamp(journal("USER_UNIT=cydo.service"), "Started ")
    assert scope_stop < service_start
    assert_only_current_holder()

with subtest("oomd kills the agent scope and the task resumes"):
    machine.succeed(ctl("stop cydo.service"))
    assert_no_holders()
    machine.succeed(alice("sed -i 's/high: infinity/high: 256M/' ~/.config/cydo/config.yaml"))
    machine.succeed(ctl("start cydo.service"))
    machine.wait_for_open_port(3940)
    assert client("send", tid, 'reply with "ready-for-oomd"')["assistant_text"] == "ready-for-oomd"
    pid, group, scope = session_scope("268435456")
    holder = scope_holder(scope_members(group))
    machine.succeed(ctl(f"set-property --runtime {slice_name} "
                        "ManagedOOMMemoryPressure=kill ManagedOOMMemoryPressureLimit=10%"))
    assert client("kill-and-resume", tid, "run command python3 /etc/static/cydo-vm/memory-churn.py")["submitted"]
    wait_agent_gone(scope, pid)
    wait_holder_gone(holder)
    reason = "systemd-oomd killed every process of this session"
    wait_for_recovery(tid, reason)
    assert f"Killed {group} due to memory pressure" in value("journalctl --no-pager -u systemd-oomd")
    machine.succeed(ctl("stop cydo.service"))
    assert_no_holders()
    machine.wait_until_succeeds(f'test -z "$({listed})"', timeout=HANG_TIMEOUT)

environment = json.loads(value("cat /etc/cydo-vm/environment.json"))
with subtest("limits require a user service"):
    machine.succeed(ctl("stop cydo.service"))
    for prefix, expected in [
        ([], "systemd user service"),
        (["systemd-run", "--user", "--scope"], "scope, not a service"),
    ]:
        status, _ = machine.execute(redirected(alice(shlex.join([
            "timeout", str(HANG_TIMEOUT), *prefix, "env", *environment, "cydo",
        ]) + " 2>&1")))
        diagnostics = stdout().decode()
        assert status not in (0, 124), diagnostics
        assert expected in diagnostics and "systemd-run" in diagnostics, diagnostics
        assert listen_log not in diagnostics, diagnostics
        assert value("ss -H -ltn 'sport = :3940'") == ""

with subtest("transient user service accepts limits"):
    dev_env = [arg for arg in environment if not arg.startswith("CYDO_LISTEN_PORT=")]
    machine.succeed(alice(shlex.join([
        "systemd-run", "--user", "--unit=cydo-dev", "--setenv=CYDO_LISTEN_PORT=3941",
        "--setenv=PATH=/run/current-system/sw/bin",
        *["--setenv=" + arg for arg in dev_env], "cydo",
    ])))
    machine.wait_for_open_port(3941, timeout=HANG_TIMEOUT)
    machine.succeed(ctl("is-active cydo-dev.service"))
    machine.succeed(ctl("stop cydo-dev.service"))


with subtest("all memory scopes are collected after their services stop"):
    assert_no_holders()
    cydo_group = shlex.quote("/sys/fs/cgroup" + slice_group.rsplit("/", 1)[0])
    machine.wait_until_succeeds(
        f"test ! -d {cydo_group} || test -z \"$(find {cydo_group} -mindepth 2 -maxdepth 2 -name 'run-*.scope' -print)\"",
        timeout=HANG_TIMEOUT,
    )
