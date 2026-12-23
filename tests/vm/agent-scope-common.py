import hashlib
import json
import re
import shlex

HANG_TIMEOUT = 540

password = "vm-test-password"

start_all()
machine.wait_for_unit("user@1000.service", timeout=HANG_TIMEOUT)
machine.wait_for_unit("mock-api.service", timeout=HANG_TIMEOUT)
machine.wait_for_open_port(9000, timeout=HANG_TIMEOUT)


def alice(command):
    return "su -l alice -c " + shlex.quote(
        "export XDG_RUNTIME_DIR=/run/user/1000; " + command
    )


def ctl(command):
    return alice("systemctl --user " + command)


# QEMU can drop stdout sent over the virtconsole when the host falls behind.
# Read command output through the VM's shared directory.
SHARED_STDOUT = "/tmp/shared/stdout"
TRANSPORT_REPORT = "cydo-vm-report"
TRANSPORT_REPORTER = r'''
import hashlib
import json
import os
from pathlib import Path
import sys

path, status = sys.argv[1], int(sys.argv[2])
data = Path(path).read_bytes()

# ENOENT and ESRCH mean that the process or descriptor is gone, so it no
# longer holds the file. Any other error fails the transport.
GONE = (FileNotFoundError, ProcessLookupError)

def holds(proc_fd):
    descriptors = os.open("fd", os.O_RDONLY | os.O_DIRECTORY, dir_fd=proc_fd)
    try:
        for fd in os.listdir(descriptors):
            try:
                if os.readlink(fd, dir_fd=descriptors) == path:
                    return True
            except GONE:
                continue
        return False
    finally:
        os.close(descriptors)

# This snapshot can miss an fd handed off by a fork followed by an exit.
holders = []
for proc in Path("/proc").iterdir():
    if not proc.name.isdecimal():
        continue
    try:
        proc_fd = os.open(proc, os.O_RDONLY | os.O_DIRECTORY)
    except GONE:
        continue
    try:
        try:
            if not holds(proc_fd):
                continue
        except GONE:
            continue
        try:
            with os.fdopen(os.open("cmdline", os.O_RDONLY, dir_fd=proc_fd), "rb") as file:
                cmdline = file.read().decode(errors="surrogateescape").split("\0")[:-1]
        except GONE:
            cmdline = None  # It exited after the scan saw it holding the file.
        holders.append({"pid": int(proc.name), "cmdline": cmdline})
    finally:
        os.close(proc_fd)

report = json.dumps({"status": status, "size": len(data),
                     "sha256": hashlib.sha256(data).hexdigest(), "holders": holders})
print("cydo-vm-report", report, hashlib.sha256(report.encode()).hexdigest())
'''

def redirected(command):
    # Run the payload like the driver does. The outer status check cannot suspend its errexit.
    payload = shlex.quote("set -euo pipefail; " + command)
    return f"""exec 4>{SHARED_STDOUT}
status=0
bash -c {payload} >&4 4>&- || status=$?
exec 4>&- python3 -I -c {shlex.quote(TRANSPORT_REPORTER)} {SHARED_STDOUT} "$status"
"""

def parse_report(command, report):
    frame = re.fullmatch(rf"{TRANSPORT_REPORT} (\{{.*\}}) ([0-9a-f]{{64}})\n", report)
    assert frame and hashlib.sha256(frame[1].encode()).hexdigest() == frame[2], (command, "damaged transport report", report)
    return json.loads(frame[1])

def output_result(command):
    report = machine.succeed(redirected(command), timeout=HANG_TIMEOUT)
    result = parse_report(command, report)
    assert not result["holders"], (command, "shared stdout still open", result["holders"])
    data = (machine.shared_dir / "stdout").read_bytes()
    expected = result["size"], result["sha256"]
    actual = len(data), hashlib.sha256(data).hexdigest()
    assert actual == expected, (command, "shared stdout mismatch", expected, actual)
    return result["status"], data


def output(command):
    status, data = output_result(command)
    assert status == 0, (command, status, data)
    return data


def value(command):
    return output(command).decode().strip()


assert value("cat /sys/devices/system/clocksource/clocksource0/current_clocksource") == "kvm-clock"


def path_exists(path):
    script = """
import os
import sys

try:
    os.stat(sys.argv[1])
except FileNotFoundError:
    print("false")
else:
    print("true")
"""
    return json.loads(value(shlex.join(["python3", "-I", "-c", script, path])))


def process_matches(command):
    status, diagnostic = machine.execute(command, timeout=HANG_TIMEOUT)
    assert status in (0, 1), (status, command, diagnostic)
    return status == 0


def journal_query(*args, message_contains=None):
    query = "journalctl --sync && " + shlex.join(["journalctl", "--no-pager", *args])
    if message_contains is not None:
        # Keep the query status via pipefail, even when the filter finds nothing.
        query += ' | { grep -F -- ' + shlex.quote(message_contains) + ' || test "$?" -eq 1; }'
    return query


def journal(*match, message_contains=None):
    data = output(journal_query("--all", "-o", "json", *match, message_contains=message_contains))
    records = data.split(b"\n")
    assert records.pop() == b"", (match, len(data), data[-200:])
    entries = []
    for index, record in enumerate(records):
        try:
            entries.append(json.loads(record.decode("utf-8")))
        except (json.JSONDecodeError, UnicodeDecodeError) as error:
            offset = (len(error.doc[:error.pos].encode("utf-8"))
                      if isinstance(error, json.JSONDecodeError) else error.start)
            raise AssertionError({
                "query": match,
                "file_size": len(data),
                "record_index": index,
                "offset": offset,
                "record": record[max(0, offset - 1024):offset + 1024],
                "previous": records[index - 1][:200] if index else None,
                "next": records[index + 1][:200] if index + 1 < len(records) else None,
            }) from error
    if message_contains is not None:
        return [entry for entry in entries if message_contains in str(entry.get("MESSAGE"))]
    return entries



def journal_text(*match):
    return value(journal_query("-o", "cat", *match))


def journal_cursor(*match):
    return json.loads(value(journal_query("-n", "1", "-o", "json", *match)))["__CURSOR"]


def journal_has(pattern, *match):
    query = journal_query("-o", "cat", *match)
    command = (
        f'messages=$({query}) || exit 2; '
        f'printf "%s" "$messages" | grep -Ec -- {shlex.quote(pattern)} >/dev/null'
    )
    status, diagnostic = machine.execute(command, timeout=HANG_TIMEOUT)
    assert status in (0, 1), (status, query, pattern, diagnostic)
    return status == 0


def timestamp(*match):
    entries = journal(*match)
    assert len(entries) == 1, (match, entries)
    return int(entries[0]["__MONOTONIC_TIMESTAMP"])


UNIT_STARTED = "MESSAGE_ID=39f53479d3a045ac8e11786248231fbf"


def properties(unit, *names):
    options = " ".join(f"-p {name}" for name in names)
    return dict(line.split("=", 1) for line in value(ctl(f"show {unit} {options}")).splitlines())


def client(*args):
    return json.loads(value(alice(shlex.join([
        "python3", "/etc/cydo-vm/cydo-client.py", "--password", password, *map(str, args)
    ]))))


def service_pid():
    return value(ctl("show cydo.service -p MainPID --value"))


CGROUP_READER = """
import errno
from pathlib import Path
import sys

def read_cgroup_file(path):
    try:
        return path.read_text()
    except OSError as error:
        if error.errno not in (errno.ENOENT, errno.ENODEV):
            raise
        try:
            path.parent.stat()
        except FileNotFoundError:
            return None
        raise
"""


def cgroup_file(group, name):
    script = CGROUP_READER + """
path = Path(sys.argv[1])
contents = read_cgroup_file(path)
assert contents is not None, path
print(contents, end="")
"""
    return value(shlex.join(["python3", "-I", "-c", script, f"/sys/fs/cgroup{group}/{name}"]))


def assert_scope_cgroup_released(group):
    script = CGROUP_READER + """
leaf = Path(sys.argv[1])
events = read_cgroup_file(leaf / "cgroup.events")
assert events is None or "populated 0" in events.splitlines(), (leaf, events)
"""
    leaf = f"/sys/fs/cgroup{group}"
    command = shlex.join(["python3", "-I", "-c", script, leaf])
    status, diagnostic = machine.execute(command + " 2>&1", timeout=HANG_TIMEOUT)
    assert status == 0, (group, diagnostic, [
        (name, machine.execute(shlex.join([
            "python3", "-I", "-c",
            CGROUP_READER + "print(read_cgroup_file(Path(sys.argv[1])))",
            f"{leaf}/{name}",
        ]) + " 2>&1", timeout=HANG_TIMEOUT))
        for name in ("cgroup.procs", "cgroup.events", "cgroup.stat")
    ])


def wait_run_scopes_collected():
    # A propagated scope stop is ordered after the service stop that systemctl waits for.
    retry(lambda _: not value(ctl("list-units --all --plain --no-legend 'run-*.scope'")),
          timeout_seconds=HANG_TIMEOUT)


def populated_scopes(group, pattern="*.scope"):
    script = CGROUP_READER + """
from fnmatch import fnmatchcase
import os

def directories(path):
    try:
        with os.scandir(path) as scan:
            return sorted(Path(entry.path) for entry in scan if entry.is_dir(follow_symlinks=False))
    except FileNotFoundError:
        return []

root = Path(sys.argv[1])
parent_pattern, _, scope_pattern = sys.argv[2].rpartition("/")
parents = [path for path in directories(root) if fnmatchcase(path.name, parent_pattern)] if parent_pattern else [root]
for parent in parents:
    for scope in directories(parent):
        if not fnmatchcase(scope.name, scope_pattern):
            continue
        events = read_cgroup_file(scope / "cgroup.events")
        if events is not None and "populated 1" in events.splitlines():
            print(scope.name)
"""
    return value(shlex.join([
        "python3", "-I", "-c", script, f"/sys/fs/cgroup{group}", pattern,
    ])).splitlines()


PROCESS_SNAPSHOT = r"""
import json
import os
from os.path import basename
from pathlib import Path

def read_file(proc_fd, name):
    with os.fdopen(os.open(name, os.O_RDONLY, dir_fd=proc_fd), "rb") as file:
        return file.read()

processes = {}
for proc in Path("/proc").iterdir():
    if not proc.name.isdecimal():
        continue
    try:
        # Bind every read to this process even if its numeric PID is reused.
        proc_fd = os.open(proc, os.O_RDONLY | os.O_DIRECTORY)
        try:
            stat = read_file(proc_fd, "stat").rsplit(b")", 1)[1].split()
            cgroup = read_file(proc_fd, "cgroup").decode().strip()
            cmdline = read_file(proc_fd, "cmdline")
            pid_namespace = os.readlink("ns/pid", dir_fd=proc_fd)
            exe = basename(os.readlink("exe", dir_fd=proc_fd))
        finally:
            os.close(proc_fd)
    except (FileNotFoundError, ProcessLookupError):
        continue
    assert cgroup.startswith("0::"), (proc, cgroup)
    processes[proc.name] = {
        "ppid": int(stat[1]),
        "cgroup": cgroup.removeprefix("0::"),
        "exe": exe,
        "start_time": stat[19].decode(),
        "pid_namespace": pid_namespace,
        "argv": [arg.decode(errors="surrogateescape") for arg in cmdline.split(b"\0")[:-1]],
    }
print(json.dumps(processes))
"""


def process_snapshot():
    snapshot = value(shlex.join(["python3", "-I", "-c", PROCESS_SNAPSHOT]))
    return {int(pid): process for pid, process in json.loads(snapshot).items()}


def scope_members(group, snapshot):
    return {pid: process for pid, process in snapshot.items() if process["cgroup"] == group}


def task_mcp_config_pattern(tid):
    return rf"/cydo-{tid}-[0-9a-fA-F]{{8}}(-[0-9a-fA-F]{{4}}){{3}}-[0-9a-fA-F]{{12}}\.json"


def session_agents(snapshot, tid, *, isolate_processes):
    claude = {pid: process for pid, process in snapshot.items() if process["exe"] == "claude"}
    agents = []
    for pid, process in claude.items():
        argv = process["argv"]
        if ("--input-format", "stream-json") not in zip(argv, argv[1:]):
            continue
        if tid is not None and not any(
            re.search(task_mcp_config_pattern(tid) + r"\Z", arg) for arg in argv
        ):
            continue
        parent = snapshot.get(process["ppid"])
        if parent is None:
            continue
        if isolate_processes:
            if parent["argv"][1:2] != ["sandbox-init"]:
                continue
        else:
            scope = process["cgroup"].rsplit("/", 1)[-1]
            leader = re.fullmatch(r"run-p(\d+)-i\d+\.scope", scope)
            if not leader or process["ppid"] != int(leader[1]) or parent["cgroup"] != process["cgroup"]:
                continue
        agents.append(pid)
    return agents


def session_agent(snapshot, tid=None, *, isolate_processes=True):
    agents = session_agents(snapshot, tid, isolate_processes=isolate_processes)
    assert len(agents) == 1, (tid, isolate_processes, agents, {
        pid: {**process, "parent": snapshot.get(process["ppid"])}
        for pid, process in snapshot.items() if process["exe"] == "claude"
    })
    return agents[0]


def scope_holders(members):
    return [pid for pid, process in members.items() if process["argv"][1:2] == ["scope-holder"]]


def scope_holder(members):
    holders = scope_holders(members)
    assert len(holders) == 1, members
    return holders[0]


def settled_agent_pid(snapshot, tid, *, isolate_processes, last_try):
    candidates = session_agents(snapshot, tid, isolate_processes=isolate_processes)
    if len(candidates) > 1 or (not candidates and last_try):
        session_agent(snapshot, tid, isolate_processes=isolate_processes)
    if not candidates:
        return None
    pid, = candidates
    members = scope_members(snapshot[pid]["cgroup"], snapshot)
    if scope_holders(members):
        return pid
    assert not last_try, (tid, candidates, members)
    return None


def settled_agent(tid=None, *, isolate_processes=True):
    # ScopeHolder.attach spawns the holder before moving it into the scope.
    # Agent output can arrive before that move.
    matches = []

    def ready(last_try):
        snapshot = process_snapshot()
        pid = settled_agent_pid(snapshot, tid, isolate_processes=isolate_processes, last_try=last_try)
        if pid is None:
            return False
        matches.append((snapshot, pid))
        return True

    retry(ready, timeout_seconds=HANG_TIMEOUT)
    match, = matches
    return match


def wait_processes_gone(members):
    # The kernel can leave unreaped zombies after systemd collects the scope.
    check = """
from pathlib import Path
import json
import sys

for pid, member in json.loads(sys.argv[1]).items():
    try:
        start_time = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[19]
    except (FileNotFoundError, ProcessLookupError):
        continue
    if start_time == member["start_time"]:
        print("false")
        break
else:
    print("true")
"""
    command = shlex.join(["python3", "-I", "-c", check, json.dumps(members)])
    retry(lambda _: json.loads(value(command)), timeout_seconds=HANG_TIMEOUT)


def prepare_workspace(config):
    machine.succeed(alice("""set -eu
mkdir -p ~/.claude ~/.config/cydo ~/ws/proj
cat > ~/.claude/settings.json <<'JSON'
{"hasCompletedOnboarding":true,"theme":"dark","skipDangerousModePermissionPrompt":true,"autoUpdates":false}
JSON
cat /etc/cydo-vm/config-base.yaml > ~/.config/cydo/config.yaml
cat >> ~/.config/cydo/config.yaml <<'YAML'
""" + config + """YAML
cd ~/ws/proj
git init -q
git -c user.name=Test -c user.email=test@test commit -q --allow-empty -m init
"""), timeout=HANG_TIMEOUT)

    machine.succeed(alice(f"printf '%s\\n' {shlex.quote(password)} | cydo passwd"), timeout=HANG_TIMEOUT)
