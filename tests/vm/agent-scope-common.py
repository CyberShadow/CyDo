import json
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


def journal_query(*args, message_contains=None):
    query = "journalctl --sync && " + shlex.join(["journalctl", "--no-pager", *args])
    if message_contains is not None:
        # Keep the query status via pipefail, even when the filter finds nothing.
        query += ' | { grep -F -- ' + shlex.quote(message_contains) + ' || test "$?" -eq 1; }'
    return query


def journal(*match, message_contains=None):
    records = output(journal_query("--all", "-o", "json", *match, message_contains=message_contains)).split(b"\n")
    assert records.pop() == b""
    entries = [json.loads(record) for record in records]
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


def timestamp(fragment, *match):
    entries = journal(*match)
    times = [int(entry["__MONOTONIC_TIMESTAMP"]) for entry in entries
             if fragment in str(entry.get("MESSAGE"))]
    assert times, (fragment, match, entries)
    return max(times)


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
        start_time = (proc / "stat").read_text().rsplit(")", 1)[1].split()[19]
        # Read exe last to exclude processes that exited during the cmdline read.
        exe = basename(readlink(proc / "exe"))
    except (FileNotFoundError, ProcessLookupError):
        continue
    members[pid] = {
        "exe": exe,
        "start_time": start_time,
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
"""))

    machine.succeed(alice(f"printf '%s\\n' {shlex.quote(password)} | cydo passwd"))
