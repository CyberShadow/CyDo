prepare_workspace("""default_agent: claude
log_level: trace
workspaces:
  local:
    root: /home/alice/ws
total_agent_memory: {max: 2G}
""")

config_path = "/home/alice/.config/cydo/config.yaml"
slice_limits = ("MemoryMax", "MemoryHigh", "MemorySwapMax")
unlimited = dict.fromkeys(slice_limits, "infinity")


def assert_scoped_turn(text, slice_name):
    created = client("create-and-send", "local", "/home/alice/ws/proj", f'reply with "{text}"')
    assert created["assistant_text"] == text, created

    pattern = (r"^([^ ]*/)?claude .*--input-format stream-json( |$)"
               rf".*/cydo-{created['tid']}\.json( |$)")
    pid = int(value(shlex.join(["pgrep", "-f", pattern])))
    cgroup = value(f"cat /proc/{pid}/cgroup")
    instance = properties(slice_name, "ControlGroup")["ControlGroup"]
    assert instance.endswith(f"/user@1000.service/cydo.slice/{slice_name}"), instance
    assert re.fullmatch(re.escape("0::" + instance) + r"/run-[^/]+\.scope", cgroup), cgroup
    members = scope_members(cgroup.removeprefix("0::"))
    assert members[pid]["exe"] == "claude", members
    assert members[scope_holder(members)]["exe"] == "cydo", members


with subtest("starting without limits clears the previous slice limits"):
    machine.succeed(ctl("start cydo.service"))
    machine.wait_for_open_port(3940)
    service_logs = f"journalctl --no-pager -o cat _SYSTEMD_USER_UNIT=cydo.service _PID={service_pid()}"
    messages = value(service_logs)
    match = re.search(r"Agent memory limits use (cydo-[a-f0-9]{12}\.slice)", messages)
    assert match, messages
    slice_name = match[1]
    assert properties(slice_name, *slice_limits) == (unlimited | {"MemoryMax": "2147483648"})

    machine.succeed(ctl("stop cydo.service"))
    assert properties(slice_name, "MemoryMax") == {"MemoryMax": "2147483648"}
    machine.succeed(alice(f"sed -i '/^total_agent_memory:/d' {config_path}"))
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
    assert_scoped_turn("vm-accounting", slice_name)
