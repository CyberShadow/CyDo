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


def properties(unit, *names):
    options = " ".join(f"-p {name}" for name in names)
    return dict(line.split("=", 1) for line in value(ctl(f"show {unit} {options}")).splitlines())


def client(*args):
    return json.loads(value(alice(shlex.join([
        "python3", "/etc/cydo-vm/cydo-client.py", "--password", password, *map(str, args)
    ]))))


def service_pid():
    return value(ctl("show cydo.service -p MainPID --value"))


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
