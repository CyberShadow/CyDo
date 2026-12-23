def assert_graceful_shutdown(logs, after, tid):
    entries = journal(logs, f"--after-cursor={after}")
    assert any("shutdown() complete" in str(entry.get("MESSAGE")) for entry in entries)
    assert not any(f"onExit: tid={tid} " in str(entry.get("MESSAGE")) for entry in entries)


def wait_scope_collected(scope):
    retry(lambda _: properties(scope, "LoadState")["LoadState"] == "not-found",
          timeout_seconds=HANG_TIMEOUT)


def wait_agent_gone(scope, members):
    wait_scope_collected(scope)
    assert_scope_cgroup_released(f"{slice_group}/{scope}")
    wait_processes_gone(members)


def session_scope(memory_high="infinity"):
    snapshot, pid = settled_agent()
    group = snapshot[pid]["cgroup"]
    scope = checked_session_scope(group, memory_high)
    return pid, group, scope, scope_members(group, snapshot)


def checked_session_scope(group, memory_high="infinity"):
    assert re.fullmatch(re.escape(slice_group) + r"/run-[^/]+\.scope", group), group
    scope = group.rsplit("/", 1)[-1]
    expected = {
        "MemoryMax": "1073741824",
        "MemoryHigh": memory_high,
        "MemorySwapMax": "0",
        "TasksMax": "256",
        "CPUWeight": "200",
        "OOMPolicy": "continue",
        "BindsTo": "cydo.service",
        "StopPropagatedFrom": "cydo.service",
        "Slice": slice_name,
    }
    actual = properties(scope, *expected, "Before")
    assert "cydo.service" in actual.pop("Before").split(), actual
    assert actual == expected, actual
    return scope


def one_shot_launches(prompt, service_unit, after):
    launches = []
    argv = None
    for entry in journal(service_unit, after):
        message = str(entry.get("MESSAGE"))
        spawn = re.search(r" \[trace\] process\.d:\d+:initialize Spawning agent process: (\[.*)$", message)
        if spawn:
            argv = json.loads(spawn[1])
            if not any(flag == "-p" and text.startswith(prompt) for flag, text in zip(argv, argv[1:])):
                argv = None
            continue
        # The backend is single-threaded, so this is the PID of that spawn.
        spawned = re.search(r"agent process spawned: .* pid (\d+)$", message)
        if spawned and argv is not None:
            launches.append((argv, int(spawned[1])))
            argv = None
    return launches


def one_shot_scope_for_prompt(prompt, service_unit, after, slice_name):
    retry(lambda _: bool(one_shot_launches(prompt, service_unit, after)), timeout_seconds=HANG_TIMEOUT)
    launches = one_shot_launches(prompt, service_unit, after)
    assert len(launches) == 1, (prompt, launches)
    (argv, pid), = launches
    assert argv[1] == "sandbox-init", argv
    scope_argv = argv[argv.index("--") + 1:]
    assert scope_argv[0].rsplit("/", 1)[-1] == "systemd-run", argv
    separator = scope_argv.index("--")
    slice_options = [arg for arg in scope_argv[:separator] if arg == "--slice" or arg.startswith("--slice=")]
    assert slice_options == [f"--slice={slice_name}"], argv

    def matching_starts():
        # The outer sandbox-init execs systemd-run, which names the scope after its PID.
        return [entry for entry in journal(after, UNIT_STARTED)
                if entry.get("MESSAGE") == "Started CyDo agent."
                and re.fullmatch(rf"run-p{pid}-i\d+\.scope", entry.get("USER_UNIT", ""))]

    retry(lambda _: bool(matching_starts()), timeout_seconds=HANG_TIMEOUT)
    starts = matching_starts()
    assert len(starts) == 1, (prompt, pid, starts)
    observed = one_shot_launches(prompt, service_unit, after)
    assert observed == launches, (prompt, observed)
    return starts[0]["USER_UNIT"]


def assert_no_holders():
    assert not process_matches("pgrep -f '^[^ ]+/cydo scope-holder$'")


def assert_only_current_holder():
    snapshot, pid = settled_agent()
    group = snapshot[pid]["cgroup"]
    checked_session_scope(group)
    members = scope_members(group, snapshot)
    holder = scope_holder(members)
    holders = {pid for pid in scope_holders(snapshot) if snapshot[pid]["exe"] == "cydo"}
    assert holders == {holder}, holders
    assert members[holder]["ppid"] == int(service_pid()), members[holder]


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
    retry(lambda _: any(reason in message for message in recovery_messages(tid)),
          timeout_seconds=HANG_TIMEOUT)
    retry(lambda _: task_status(tid) == "alive", timeout_seconds=HANG_TIMEOUT)
    messages = [message for message in recovery_messages(tid) if reason in message]
    assert len(messages) == 1, messages
    message, = messages
    assert "Agent killed for memory" in message and "2 more time(s)" in message, message
    assert task_status(tid) != "failed"


def database(query):
    return value(shlex.join(["sqlite3", "/home/alice/.local/share/cydo/cydo.db", query]))


def task_status(tid):
    return database(f"SELECT status FROM tasks WHERE tid = {tid}")


prepare_workspace("""  limits:
    memory: {max: 1G, high: 768M}
    swap: {max: 0}
    processes: {max: 256}
    cpu: {weight: 200}
default_agent: claude
log_level: trace
workspaces:
  local:
    root: /home/alice/ws
    sandbox:
      allow_privileged_task_overrides: true
      env:
        CYDO_VM_SECRET: cydo-vm-env-sentinel
      limits:
        memory: {high: infinity}
total_agent_limits:
  memory: {max: 3G, high: 2560M}
  processes: {max: 4096}
""")
listen_log = "CyDo server listening on"

with subtest("user service and instance slice"):
    assert value("loginctl show-user alice -p Linger") == "Linger=yes"
    machine.succeed(ctl("start cydo.service"), timeout=HANG_TIMEOUT)
    machine.wait_for_open_port(3940, timeout=HANG_TIMEOUT)
    machine.succeed(ctl("is-active cydo.service"), timeout=HANG_TIMEOUT)
    assert value(f"cat /proc/{service_pid()}/cgroup").endswith("app.slice/cydo.service")
    service_unit = "_SYSTEMD_USER_UNIT=cydo.service"
    listen_line = f"{listen_log} http://localhost:3940"
    retry(lambda _: journal_has(re.escape(listen_line), service_unit), timeout_seconds=HANG_TIMEOUT)
    messages = journal_text(service_unit)
    match = re.search(r"Agent limits use (cydo_[a-f0-9]{12}\.slice) \(bound to cydo\.service\)", messages)
    assert match, messages
    slice_name = match[1]
    assert properties(slice_name, "Slice", "MemoryMax", "MemoryHigh", "MemorySwapMax", "TasksMax", "CPUWeight") == {
        "Slice": "-.slice", "MemoryMax": "3221225472", "MemoryHigh": "2684354560", "MemorySwapMax": "infinity",
        "TasksMax": "4096", "CPUWeight": "50",
    }

with subtest("session and one-shot scopes"):
    literal = "${HOME} $$ vm-ok"
    after = f"--after-cursor={journal_cursor()}"
    created = client("create-and-send", "local", "/home/alice/ws/proj", f'reply with "{literal}"')
    tid = created["tid"]
    assert created["assistant_text"] == literal, created
    assert created["title"] == literal, created
    slice_group = properties(slice_name, "ControlGroup")["ControlGroup"]
    assert slice_group.endswith(f"/user@1000.service/{slice_name}"), slice_group
    pid, group, scope, members = session_scope()
    executables = [process["exe"] for process in members.values()]
    assert executables.count("bwrap") == 1 and "systemd-run" not in executables, executables
    assert any(process["argv"][1:2] == ["sandbox-init"] for process in members.values())
    holder = scope_holder(members)
    assert members[holder]["exe"] == "cydo"
    assert members[holder]["ppid"] == int(service_pid())
    one_shot_scope = one_shot_scope_for_prompt("Generate a concise title", service_unit, after, slice_name)
    assert re.fullmatch(r"run-[^/]+\.scope", one_shot_scope), one_shot_scope
    assert one_shot_scope != scope, one_shot_scope
    wait_scope_collected(one_shot_scope)
    assert_scope_cgroup_released(f"{slice_group}/{one_shot_scope}")
    holder_pattern = rf"scope holder pid .*/{re.escape(one_shot_scope)} "
    assert not journal_has(holder_pattern, service_unit, after), one_shot_scope
    populated = populated_scopes(slice_group)
    assert populated == [scope], populated
    # The agent has the variable; neither the units' descriptions nor the traced
    # command lines do.
    machine.succeed(f"grep -zqx CYDO_VM_SECRET=cydo-vm-env-sentinel /proc/{pid}/environ", timeout=HANG_TIMEOUT)
    assert not journal_has("cydo-vm-env-sentinel")


with subtest("OOM containment and live reload"):
    response = client("send", tid,
        'run command head -c 2G /dev/zero | tail -n 1 >/dev/null; echo "hog-exit=$?"')
    assert response["assistant_text"] == "Done.", response
    assert "hog-exit=137" in json.dumps(response["tool_outputs"]), response
    current_pid, current_group, current_scope, members = session_scope()
    assert (current_pid, current_group, current_scope) == (pid, group, scope)
    machine.succeed(ctl(f"is-active {scope}"), timeout=HANG_TIMEOUT)
    events = dict(line.split() for line in cgroup_file(group, "memory.events").splitlines())
    assert int(events["oom_kill"]) >= 1, events
    assert scope_holder(members) == holder
    assert not recovery_messages(tid)
    assert client("send", tid, 'reply with "still-alive"')["assistant_text"] == "still-alive"
    assert session_scope()[:3] == (pid, group, scope)
    logs = service_unit
    before_reload = journal_cursor(logs)
    machine.succeed(alice("sed -i 's/max: 3G/max: 2G/' ~/.config/cydo/config.yaml"), timeout=HANG_TIMEOUT)
    retry(lambda _: properties(slice_name, "MemoryMax")["MemoryMax"] == "2147483648",
          timeout_seconds=HANG_TIMEOUT)
    reload_match = (logs, f"--after-cursor={before_reload}")
    retry(lambda _: journal_has("Config reloaded successfully", *reload_match), timeout_seconds=HANG_TIMEOUT)
    assert not journal_has("Config reload rejected", *reload_match)
    assert properties(scope, "MemoryMax")["MemoryMax"] == "1073741824"

    machine.succeed(alice("printf '  cpu: {weight: 25}\\n' >> ~/.config/cydo/config.yaml"))
    machine.wait_until_succeeds(
        alice(f'test "$(systemctl --user show {slice_name} -p CPUWeight --value)" = 25'),
        timeout=HANG_TIMEOUT,
    )
    machine.succeed(alice("sed -i '/^  cpu: {weight: 25}$/d' ~/.config/cydo/config.yaml"))
    machine.wait_until_succeeds(
        alice(f'test "$(systemctl --user show {slice_name} -p CPUWeight --value)" = 50'),
        timeout=HANG_TIMEOUT,
    )

with subtest("process limit stops a fork flood without killing the agent"):
    response = client("send", tid, "run command python3 /etc/static/cydo-vm/fork-flood.py")
    assert response["assistant_text"] == "Done.", response
    outputs = json.dumps(response["tool_outputs"])
    assert "fork-failed errno=11" in outputs and "fork-flood-unbounded" not in outputs, response
    assert value(f"cat /sys/fs/cgroup{group}/pids.max") == "256"
    pids_events = dict(line.split() for line in value(f"cat /sys/fs/cgroup{group}/pids.events").splitlines())
    assert int(pids_events["max"]) >= 1, pids_events
    current_pid, current_group, current_scope, members = session_scope()
    assert (current_pid, current_group, current_scope) == (pid, group, scope)
    assert scope_holder(members) == holder
    assert client("send", tid, 'reply with "after-fork-flood"')["assistant_text"] == "after-fork-flood"

# A descendant that leaves the command's process group keeps its output pipe
# open. With process isolation the sandbox's PID namespace also stops it, without
# it only the scope kill does.
def blocking_processes(marker):
    return {
        pid: process for pid, process in process_snapshot().items()
        if any(marker in arg for arg in process["argv"])
    }


def blocking_command_running(tid, marker, sleeps, isolate_processes):
    retry(lambda _: task_status(tid) == "sleeping", timeout_seconds=HANG_TIMEOUT)

    def sleep_arguments(processes):
        return sorted(p["argv"][-1] for p in processes.values() if p["argv"][0].endswith("sleep"))

    retry(lambda _: sleep_arguments(blocking_processes(marker)) == sleeps, timeout_seconds=HANG_TIMEOUT)
    snapshot = process_snapshot()
    processes = blocking_processes(marker)
    assert sleep_arguments(processes) == sleeps, processes
    assert any(p["argv"][-2] == "-c" for p in processes.values()), processes
    group, = {p["cgroup"] for p in processes.values()}
    scope = checked_session_scope(group)
    for process in processes.values():
        isolated = process["pid_namespace"] != snapshot[1]["pid_namespace"]
        if process["argv"][0].endswith("sleep"):
            assert isolated == isolate_processes, process
    return processes, scope


def blocking_command_gone(processes, scope, marker):
    wait_processes_gone(processes)
    wait_scope_collected(scope)
    assert_scope_cgroup_released(f"{slice_group}/{scope}")
    assert not blocking_processes(marker), blocking_processes(marker)


with subtest("a blocking wait command leaves no process behind"):
    for isolate_processes, marker in ((True, "71001"), (False, "72001")):
        sleeps = [marker + "1", marker + "2", marker + "3"]
        command = (
            "python3 -c 'import subprocess; "
            f'subprocess.Popen(["sleep", "{sleeps[2]}"], start_new_session=True)' + "'; "
            f"sleep {sleeps[0]} & sleep {sleeps[1]} & wait"
        )
        wait = {"description": "blocking VM command", "command": command,
                "interval": 3600, "blocking": True}
        options = [] if isolate_processes else ["--no-process-isolation"]
        wait_tid = client("create-and-send", "local", "/home/alice/ws/proj",
                          'reply with "ready"', *options)["tid"]

        def submit(**overrides):
            retry(lambda _: task_status(wait_tid) == "alive", timeout_seconds=HANG_TIMEOUT)
            client("kill-and-resume", wait_tid, "call waituntil " + json.dumps(wait | overrides))

        def arm():
            submit()
            return blocking_command_running(wait_tid, marker, sleeps, isolate_processes)

        processes, scope = arm()
        client("pause", wait_tid)
        blocking_command_gone(processes, scope, marker)
        client("unpause", wait_tid)
        processes, scope = blocking_command_running(wait_tid, marker, sleeps, isolate_processes)

        client("end", wait_tid)
        blocking_command_gone(processes, scope, marker)

        client("resume", wait_tid)
        processes, scope = arm()
        client("kill", wait_tid)
        blocking_command_gone(processes, scope, marker)
        retry(lambda _: task_status(wait_tid) == "failed", timeout_seconds=HANG_TIMEOUT)

        client("resume", wait_tid)
        processes, scope = arm()
        client("kill-and-resume", wait_tid, 'reply with "message-wake"')
        blocking_command_gone(processes, scope, marker)

        # On a slow host the deadline can pass before the test sees the command
        # running, so wait for its wake message instead.
        submit(timeout=60)
        timed_out = "Your wait timed out before the condition was met: blocking VM command"
        retry(lambda _: timed_out in json.dumps(client("history", wait_tid)), timeout_seconds=HANG_TIMEOUT)
        retry(lambda _: task_status(wait_tid) == "alive", timeout_seconds=HANG_TIMEOUT)
        retry(lambda _: not blocking_processes(marker), timeout_seconds=HANG_TIMEOUT)
        # Only the agents of this task and of the first one still have a scope.
        retry(lambda _: len(populated_scopes(slice_group)) == 2, timeout_seconds=HANG_TIMEOUT)

        if not isolate_processes:
            processes, scope = arm()
            logs = f"_PID={service_pid()}"
            before_stop = journal_cursor(logs)
            machine.succeed(ctl("stop cydo.service"), timeout=HANG_TIMEOUT)
            blocking_command_gone(processes, scope, marker)
            assert_graceful_shutdown(logs, before_stop, wait_tid)
            wait_agent_gone(scope, members)
            machine.succeed(ctl("start cydo.service"), timeout=HANG_TIMEOUT)
            machine.wait_for_open_port(3940, timeout=HANG_TIMEOUT)
            client("end", wait_tid)
            retry(lambda _: not blocking_processes(marker), timeout_seconds=HANG_TIMEOUT)
        else:
            # Later subtests expect to find only their own agent.
            retry(lambda _: task_status(wait_tid) == "alive", timeout_seconds=HANG_TIMEOUT)
            client("end", wait_tid)
        retry(lambda _: not session_agents(process_snapshot(), wait_tid, isolate_processes=isolate_processes),
              timeout_seconds=HANG_TIMEOUT)


with subtest("a blocking wait command takes what it leaves behind when it exits"):
    record = "/home/alice/ws/proj/.detached-children"
    command = (
        "python3 -c 'import subprocess; "
        'child = subprocess.Popen(["sleep", "730011"], start_new_session=True); '
        "assert child.poll() is None; "
        f'print(child.pid, open("/proc/self/cgroup").read().strip(), file=open("{record}", "a")); '
        "print(child.pid)'; exit 1"
    )
    wait_tid = client("create-and-send", "local", "/home/alice/ws/proj",
                      'reply with "ready"', "--no-process-isolation")["tid"]
    retry(lambda _: task_status(wait_tid) == "alive", timeout_seconds=HANG_TIMEOUT)
    client("kill-and-resume", wait_tid, "call waituntil " + json.dumps({
        "description": "exiting VM command", "command": command,
        "interval": 3600, "blocking": True,
    }))
    # The first check is not counted. It is killed if it outlives its grace
    # period, possibly before it writes its line. Once the run of the armed wait
    # is counted, both have ended. That run prints its child's PID after writing
    # its line, so its output shows that the record is not only the first's.
    retry(lambda _: database(f"SELECT check_count FROM condition_waits WHERE tid = {wait_tid}") == "1",
          timeout_seconds=HANG_TIMEOUT)
    lines = value(f"cat {record}").splitlines()
    assert len(lines) in (1, 2), lines
    check = json.loads(database(f"SELECT last_check FROM condition_waits WHERE tid = {wait_tid}"))
    assert check["output"].strip() in [line.split()[0] for line in lines], (check, lines)
    for line in lines:
        child, cgroup = line.split()
        group = cgroup.removeprefix("0::")
        assert re.fullmatch(re.escape(slice_group) + r"/run-[^/]+\.scope", group), group
        retry(lambda _: not path_exists(f"/proc/{child}"), timeout_seconds=HANG_TIMEOUT)
        scope = group.rsplit("/", 1)[-1]
        wait_scope_collected(scope)
        assert_scope_cgroup_released(group)
    assert not blocking_processes("730011"), blocking_processes("730011")
    client("end", wait_tid)


with subtest("the test task has an agent again"):
    assert client("send", tid, 'reply with "after-blocking-waits"')["assistant_text"] == "after-blocking-waits"
    pid, group, scope, members = session_scope()


with subtest("kernel OOM of Claude resumes the task"):
    # The kernel adds the score adjustment to RSS, swap and page-table use.
    # Bias both Claude and the allocating pipeline so a smaller Claude RSS
    # cannot make tail the first victim.
    marker = "/home/alice/ws/proj/.kernel-oom-started"
    gate = "/home/alice/ws/proj/.kernel-oom-go"
    assert client("kill-and-resume", tid, f"run command touch {marker}; "
                  f"while test ! -e {gate}; do sleep 0.1; done; head -c 2G /dev/zero | tail")["submitted"]
    retry(lambda _: path_exists(marker), timeout_seconds=HANG_TIMEOUT)
    # The wait loop forks for each sleep. Until it execs, that child has the
    # shell's exe and argv, so select the shell by parentage.
    shells = {
        member: process for member, process in scope_members(group, process_snapshot()).items()
        if process["exe"] == "bash" and any(marker in arg for arg in process["argv"])
    }
    roots = [member for member, process in shells.items() if process["ppid"] not in shells]
    assert len(roots) == 1, shells
    bash_pid = roots[0]
    machine.succeed(f"echo -500 > /proc/{bash_pid}/oom_score_adj", timeout=HANG_TIMEOUT)
    machine.succeed(alice(f"echo 1000 > /proc/{pid}/oom_score_adj; touch {gate}"), timeout=HANG_TIMEOUT)
    wait_agent_gone(scope, members)
    wait_for_recovery(tid, "The kernel OOM killer killed your process because "
                          "this session reached its memory limit of 1G")
    old_pid = pid
    pid, group, scope, members = session_scope()
    assert pid != old_pid
    # The kernel prints the kill record after sending SIGKILL.
    retry(lambda _: journal_has(rf"Killed process {old_pid} \(claude\)", "-k"),
          timeout_seconds=HANG_TIMEOUT)
    # CyDo logs the memory kill at reap, before submitting the recovery turn.
    if not journal_has(r"memory kill of claude pid -?[0-9]+: MemoryKill\(kernelTaskLimit,", service_unit):
        diagnostic_errors: list[Exception] = [AssertionError("Missing kernel task memory-kill journal message")]
        for label, diagnose in (
            ("memory_kills", lambda: journal(message_contains="memory kill of claude pid")),
            ("suppression", lambda: journal("MESSAGE_ID=a596d6fe7bfa4994828e72309e95d61e")),
            ("journal_files", lambda: value("ls -l /var/log/journal/*/")),
        ):
            try:
                print(f"{label}: {diagnose()}", flush=True)
            except Exception as error:
                print(f"{label} failed: {error}", flush=True)
                diagnostic_errors.append(error)
        raise ExceptionGroup("Kernel OOM journal diagnostics", diagnostic_errors)
    assert client("send", tid, 'reply with "after-kernel-oom"')["assistant_text"] == "after-kernel-oom"


with subtest("a confirmed idle Claude task recovers from two consecutive memory kills"):
    messages_before_idle = recovery_messages(tid)
    history = alice(shlex.join([
        "python3", "/etc/cydo-vm/cydo-client.py", "--password", password, "history", str(tid),
    ]))
    for attempt in (1, 2):
        assert task_status(tid) == "alive"
        old_pid, old_group, old_scope, old_members = session_scope()
        old_holder = scope_holder(old_members)
        machine.succeed(alice(f"echo 1000 > /proc/{old_pid}/oom_score_adj"), timeout=HANG_TIMEOUT)
        # Allocate inside the idle process's scope without submitting a turn.
        allocator = (
            f"set -e; echo $$ > /sys/fs/cgroup{old_group}/cgroup.procs; "
            + "exec python3 -c " + shlex.quote("data = bytearray(2 * 1024**3)")
        )
        status, diagnostics = output_result("bash -c " + shlex.quote(allocator))
        assert status == 137, (status, diagnostics.decode())
        wait_agent_gone(old_scope, old_members)
        # The kernel prints the kill record after sending SIGKILL.
        retry(lambda _: journal_has(rf"Killed process {old_pid} \(claude\)", "-k"),
              timeout_seconds=HANG_TIMEOUT)
        diagnostic = f"resumed automatically ({attempt} of 3)"
        retry(lambda _: diagnostic in value(history), timeout_seconds=HANG_TIMEOUT)
        pid, group, scope, members = session_scope()
        assert pid != old_pid and scope_holder(members) != old_holder
        assert task_status(tid) == "alive"
        messages_after_idle = recovery_messages(tid)
        assert messages_after_idle == messages_before_idle, {
            "before": messages_before_idle, "after": messages_after_idle,
        }


with subtest("graceful stop preserves the task"):
    current_pid, current_group, current_scope, members = session_scope()
    assert (current_pid, current_group, current_scope) == (pid, group, scope)
    bwrap, = [member for member, process in members.items() if process["exe"] == "bwrap"]
    sandbox_init = [
        member for member, process in members.items()
        if member != bwrap and process["argv"][1:2] == ["sandbox-init"]
    ]
    assert len(sandbox_init) == 1, (members, sandbox_init)
    status = task_status(tid)
    assert status == "alive", status
    logs = f"_PID={service_pid()}"
    before_stop = journal_cursor(logs)
    machine.succeed(ctl("stop cydo.service"), timeout=HANG_TIMEOUT)
    # systemctl waits for the requested service job. With Before=cydo.service,
    # the propagated scope stop is ordered after that service stop job.
    wait_agent_gone(scope, members)
    assert_no_holders()
    assert task_status(tid) == status
    assert_graceful_shutdown(logs, before_stop, tid)
    messages = "\n".join(str(entry.get("MESSAGE")) for entry in journal(logs, f"--after-cursor={before_stop}"))
    assert re.findall(r"signal SIGTERM to claude pid (\d+)", messages) == [str(sandbox_init[0])], messages
    assert re.findall(r"agent process exited: claude \(pid \d+, status (-?\d+),", messages) == ["143"], messages


with subtest("explicit restart stops the old scope"):
    machine.succeed(ctl("start cydo.service"), timeout=HANG_TIMEOUT)
    machine.wait_for_open_port(3940, timeout=HANG_TIMEOUT)
    assert client("send", tid, 'reply with "after-restart"')["assistant_text"] == "after-restart"
    pid, group, scope, members = session_scope()
    old_pid = service_pid()
    logs = f"_PID={old_pid}"
    before_restart = journal_cursor(logs)
    machine.succeed(ctl("restart cydo.service"), timeout=HANG_TIMEOUT)
    # The propagated scope try-restart runs before CyDo starts and cannot
    # reactivate the scope without PIDs.
    assert properties(scope, "ActiveState")["ActiveState"] != "active", scope
    machine.succeed(ctl("is-active cydo.service"), timeout=HANG_TIMEOUT)
    assert service_pid() not in ("0", old_pid)
    wait_agent_gone(scope, members)
    assert task_status(tid) == status
    assert_graceful_shutdown(logs, before_restart, tid)
    machine.wait_for_open_port(3940, timeout=HANG_TIMEOUT)
    assert_only_current_holder()

with subtest("crash stops the bound scope before automatic restart"):
    assert client("send", tid, 'reply with "after-explicit-restart"')["assistant_text"] == "after-explicit-restart"
    pid, group, scope, members = session_scope()
    old_pid = service_pid()
    log_level = value(ctl("log-level"))
    machine.succeed(ctl("log-level debug"), timeout=HANG_TIMEOUT)
    try:
        after = f"--after-cursor={journal_cursor()}"
        machine.succeed(ctl("kill --kill-whom=main --signal=SIGKILL cydo.service"), timeout=HANG_TIMEOUT)
        wait_agent_gone(scope, members)
        machine.wait_for_open_port(3940, timeout=HANG_TIMEOUT)
        machine.succeed(ctl("is-active cydo.service"), timeout=HANG_TIMEOUT)
        assert service_pid() not in ("0", old_pid)
        # Natural scope death logs no Stopped job message.
        scope_unit = f"USER_UNIT={scope}"
        failures = journal(after, scope_unit, "MESSAGE_ID=d9b373ed55a64feb8242e02dbe79a49c")
        assert not failures, failures
        scope_stop = timestamp(after, scope_unit, "MESSAGE_ID=7ad2d189f7e94e70a38c781354912448")
        service_start = timestamp(after, "USER_UNIT=cydo.service", UNIT_STARTED)
        assert scope_stop < service_start, (scope_stop, service_start)
    finally:
        machine.succeed(ctl(f"log-level {shlex.quote(log_level)}"), timeout=HANG_TIMEOUT)
    assert_only_current_holder()

with subtest("oomd kills the agent scope and the task resumes"):
    machine.succeed(ctl("stop cydo.service"), timeout=HANG_TIMEOUT)
    wait_run_scopes_collected()
    # systemd only collects scopes whose cgroups are empty.
    assert_no_holders()
    machine.succeed(alice("sed -i 's/high: infinity/high: 256M/' ~/.config/cydo/config.yaml"), timeout=HANG_TIMEOUT)
    machine.succeed(ctl("start cydo.service"), timeout=HANG_TIMEOUT)
    machine.wait_for_open_port(3940, timeout=HANG_TIMEOUT)
    assert client("send", tid, 'reply with "ready-for-oomd"')["assistant_text"] == "ready-for-oomd"
    pid, group, scope, members = session_scope("268435456")
    machine.succeed(ctl(f"set-property --runtime {slice_name} "
                        "ManagedOOMMemoryPressure=kill ManagedOOMMemoryPressureLimit=10%"), timeout=HANG_TIMEOUT)
    assert client("kill-and-resume", tid, "run command python3 /etc/static/cydo-vm/memory-churn.py")["submitted"]
    wait_agent_gone(scope, members)
    reason = "systemd-oomd killed every process of this session"
    wait_for_recovery(tid, reason)
    # oomd-manager logs the record after oomd_cgroup_kill returns.
    retry(lambda _: journal_has(re.escape(f"Killed {group} due to memory pressure"), "-u", "systemd-oomd"),
          timeout_seconds=HANG_TIMEOUT)
    machine.succeed(ctl("stop cydo.service"), timeout=HANG_TIMEOUT)
    wait_run_scopes_collected()
    # systemd only collects scopes whose cgroups are empty.
    assert_no_holders()
    populated = populated_scopes(slice_group)
    assert not populated, populated

environment = json.loads(value("cat /etc/cydo-vm/environment.json"))
with subtest("limits require a user service"):
    machine.succeed(ctl("stop cydo.service"), timeout=HANG_TIMEOUT)
    for prefix, expected in [
        ([], "systemd user service"),
        (["systemd-run", "--user", "--scope"], "scope, not a service"),
    ]:
        status, data = output_result(alice(shlex.join([
            "timeout", str(HANG_TIMEOUT), *prefix, "env", *environment, "cydo",
        ]) + " 2>&1"))
        diagnostics = data.decode()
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
    ])), timeout=HANG_TIMEOUT)
    machine.wait_for_open_port(3941, timeout=HANG_TIMEOUT)
    machine.succeed(ctl("is-active cydo-dev.service"), timeout=HANG_TIMEOUT)
    machine.succeed(ctl("stop cydo-dev.service"), timeout=HANG_TIMEOUT)


with subtest("all memory scopes are collected after their services stop"):
    wait_run_scopes_collected()
    # systemd only collects scopes whose cgroups are empty.
    assert_no_holders()
    populated = populated_scopes(slice_group, "run-*.scope")
    assert not populated, populated
