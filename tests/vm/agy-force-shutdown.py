agent_scope = value(alice("python3 /etc/cydo-vm/agy-pause-client.py --force-shutdown"))
pid = int(service_pid())
assert pid > 0, pid
service_scope = "/sys/fs/cgroup" + value(ctl("show cydo.service -p ControlGroup --value"))
assert service_scope != agent_scope
machine.succeed(f"grep -Fx 'frozen 1' {shlex.quote(agent_scope)}/cgroup.events")

# Queue distinct signals while the backend cannot drain its shutdown self-pipe.
freezer = shlex.quote(service_scope) + "/cgroup.freeze"
machine.succeed(f"echo 1 > {freezer}")
try:
    machine.wait_until_succeeds(
        f"grep -Fx 'frozen 1' {shlex.quote(service_scope)}/cgroup.events", timeout=15
    )
    machine.succeed(f"kill -TERM {pid} && kill -INT {pid}")
finally:
    machine.succeed(f"echo 0 > {freezer}")

machine.wait_until_succeeds(f"test ! -e {shlex.quote(agent_scope)}", timeout=30)
status, _ = machine.execute(
    f"timeout 15s sh -c 'while test -e /proc/{pid}; do sleep .1; done'", timeout=20
)
logs = journal_text("_SYSTEMD_USER_UNIT=cydo.service", f"_PID={pid}")
shutdown_logs = "\n".join(
    line for line in logs.splitlines() if "shutdown" in line
)
print(shutdown_logs)
graceful = logs.index("shutdown() called")
forced = logs.index("forcing shutdown with SIGKILL", graceful)
force_line = logs[forced:].splitlines()[0]
assert re.search(r"\bagy-\d+ \(pid \d+,", force_line), force_line
assert status == 0, f"Antigravity scope collected, but backend PID {pid} did not exit (wait status {status})"
assert "shutdown() complete" in logs
