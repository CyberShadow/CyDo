module cydo.runtime.launch.agent_scope;

version (unittest) import cydo.foundation.testing : TestDir, ScopedEnv;

version (linux):

import core.sys.posix.unistd : getuid;
import cydo.runtime.config : CpuWeight, CydoConfig, SandboxConfig;
import cydo.runtime.launch.sandbox_renderer : resolveExecutablePath;
import cydo.runtime.launch.types : AgentScope, AgentScopeHost, MemoryEventCounts, MemoryLimits, ResolvedSandbox,
	defaultSliceCpuWeight, defaultTaskProcessesMax;
import std.algorithm : canFind, endsWith, startsWith;
import std.conv : to;
import std.digest.sha : sha256Of;
import std.digest : toHexString;
import std.exception : enforce;
import std.file : readText;
import std.path : absolutePath;
import std.process : thisProcessID;
import cydo.foundation.host_process : executeDetached;
import std.string : replace, split, splitLines, strip, toLower;
import std.typecons : Nullable, Tuple;

string agentSliceName(string configDir)
{
	// Use an underscore so systemd places the slice directly under -.slice
	// (sibling of app.slice) rather than nesting it under cydo.slice.
	return "cydo_" ~ sha256Of(configDir).toHexString[0 .. 12].toLower ~ ".slice";
}

Nullable!AgentScope resolveAgentScope(const ref CydoConfig config,
	const ref SandboxConfig agentLayer, const ref SandboxConfig workspaceLayer,
	Nullable!AgentScopeHost host)
{
	if (host.isNull)
		return Nullable!AgentScope.init;

	MemoryLimits memory;
	auto processesMax = defaultTaskProcessesMax;
	Nullable!CpuWeight cpuWeight;
	foreach (layer; [config.sandbox.limits, agentLayer.limits, workspaceLayer.limits])
	{
		if (layer.memory.max.set)
			memory.max = layer.memory.max.value;
		if (layer.memory.high.set)
			memory.high = layer.memory.high.value;
		if (layer.swap.max.set)
			memory.swapMax = layer.swap.max.value;
		if (layer.processes.max.set)
			processesMax = layer.processes.max.value;
		if (layer.cpu.weight.set)
			cpuWeight = layer.cpu.weight.value;
	}

	return Nullable!AgentScope(AgentScope(memory, host.get, processesMax, cpuWeight));
}

string findSystemdRun()
{
	auto executable = resolveExecutablePath("systemd-run", null);
	enforce(executable.length,
		"systemd-run was not found on PATH and is required for agent scopes and memory limits" ~ serviceRemedy);
	return absolutePath(executable);
}

string[] agentScopePrefix(const ref ResolvedSandbox sandbox)
{
	if (sandbox.agentScope.isNull)
		return null;
	const scopeConfig = sandbox.agentScope.get;
	const host = scopeConfig.host;
	const limits = scopeConfig.memory;
	// systemd-run parses dependency values as words and removes one level of escaping.
	auto boundUnit = host.boundUnit.replace(`\`, `\\`);
	string[] args = [findSystemdRun(), "--user", "--scope", "--quiet", "--collect",
		// Without it, systemd-run supplies the whole command line as the
		// description, which the user manager logs.
		"--description=CyDo agent", "--expand-environment=no", "--slice=" ~ host.slice, "--property=OOMPolicy=continue",
		"--property=MemoryAccounting=yes",
		"--property=BindsTo=" ~ boundUnit, "--property=StopPropagatedFrom=" ~ boundUnit,
		"--property=Before=" ~ boundUnit];
	if (!limits.max.isNull)
		args ~= "--property=MemoryMax=" ~ limits.max.get.toSystemd();
	if (!limits.high.isNull)
		args ~= "--property=MemoryHigh=" ~ limits.high.get.toSystemd();
	if (!limits.swapMax.isNull)
		args ~= "--property=MemorySwapMax=" ~ limits.swapMax.get.toSystemd();
	args ~= "--property=TasksMax=" ~ scopeConfig.processesMax.toSystemd();
	if (!scopeConfig.cpuWeight.isNull)
		args ~= "--property=CPUWeight=" ~ scopeConfig.cpuWeight.get.toSystemd();
	return args ~ "--";
}

private enum serviceRemedy = "\nAgent limits and pausing running agents need CyDo to run as a systemd user service, "
	~ "so agents stop when CyDo stops and do not outlive it. Use a user unit "
	~ "(`systemctl --user start cydo`), or `systemd-run --user --unit=cydo "
	~ "[--setenv=VAR …] cydo`. For development: "
	~ "`systemd-run --user --pty --same-dir --wait --collect --unit=cydo-dev "
	~ "--setenv=… ./build/cydo`.";

private string unifiedCgroupPath(string procCgroup, string remedy = null)
{
	auto lines = procCgroup.splitLines();
	enforce(lines.length == 1 && lines[0].startsWith("0::/"),
		"Agent scopes require the cgroup v2 unified hierarchy" ~ remedy);
	return lines[0][3 .. $];
}

string agentScopeCgroupPath(string procPidCgroup, string slice)
{
	auto path = unifiedCgroupPath(procPidCgroup);
	auto components = path.split("/");
	enforce(components.length >= 3 && components[$ - 1].endsWith(".scope")
		&& components[$ - 2] == slice, "Unexpected agent cgroup " ~ path);
	return path;
}

MemoryEventCounts parseMemoryEventsLocal(string contents)
{
	import std.ascii : isDigit;
	import std.algorithm : all;
	import std.string : splitLines;

	ulong[string] counts;
	foreach (line; contents.splitLines())
	{
		auto fields = line.split();
		enforce(fields.length == 2 && fields[1].all!isDigit && fields[0] !in counts,
			"Invalid memory.events.local line: " ~ line);
		counts[fields[0]] = fields[1].to!ulong;
	}
	enforce("oom" in counts && "oom_kill" in counts, "Missing local OOM counters");
	return MemoryEventCounts(counts["oom"], counts["oom_kill"]);
}

string serviceUnitFromCgroup(string procSelfCgroup, uint uid)
{
	auto path = unifiedCgroupPath(procSelfCgroup, serviceRemedy);
	auto components = path.split("/");
	enforce(components.canFind("user@" ~ uid.to!string ~ ".service"),
		"CyDo is not running under your systemd user manager (cgroup " ~ path ~ ")" ~ serviceRemedy);
	auto unit = components[$ - 1];
	// systemd cg_unescape strips exactly one leading underscore.
	if (unit.startsWith("_"))
		unit = unit[1 .. $];
	enforce(unit.endsWith(".service"),
		"CyDo runs in " ~ unit ~ ", which is a scope, not a service" ~ serviceRemedy);
	return unit;
}

private string runSystemctl(string[] args)
{
	auto result = executeDetached(args);
	enforce(result.status == 0, "systemctl failed: " ~ result.output.strip ~ serviceRemedy);
	return result.output;
}

void requireMainProcess(string unit)
{
	auto mainPid = runSystemctl(["systemctl", "--user", "show", "--property=MainPID", "--value", "--", unit]).strip;
	auto pid = thisProcessID.to!string;
	enforce(mainPid == pid, "CyDo PID " ~ pid ~ " is not MainPID " ~ mainPid ~ " of " ~ unit ~ serviceRemedy);
}

private void requireControllersDelegated(string cgroupRoot)
{
	auto group = runSystemctl(["systemctl", "--user", "show", "--property=ControlGroup", "--value"]).strip;
	auto controllers = readText(cgroupRoot ~ group ~ "/cgroup.controllers").split();
	foreach (controller; ["memory", "pids", "cpu"])
		enforce(controllers.canFind(controller),
			"The systemd user manager lacks " ~ controller ~ " controller delegation");
}

private string[] agentSliceSetPropertyArgs(const ref CydoConfig config, string slice)
{
	const limits = config.total_agent_limits;
	return ["systemctl", "--user", "set-property", "--runtime", "--", slice,
		"MemoryMax=" ~ (limits.memory.max.set ? limits.memory.max.value.toSystemd() : "infinity"),
		"MemoryHigh=" ~ (limits.memory.high.set ? limits.memory.high.value.toSystemd() : "infinity"),
		"MemorySwapMax=" ~ (limits.swap.max.set ? limits.swap.max.value.toSystemd() : "infinity"),
		"TasksMax=" ~ (limits.processes.max.set ? limits.processes.max.value.toSystemd() : "infinity"),
		"CPUWeight=" ~ (limits.cpu.weight.set
			? limits.cpu.weight.value.toSystemd() : defaultSliceCpuWeight.toSystemd())];
}

private void requireSupportedSystemd()
{
	import std.algorithm : all;
	import std.ascii : isDigit;

	auto lines = runSystemctl(["systemctl", "--version"]).splitLines();
	enforce(lines.length, "systemctl --version returned no version" ~ serviceRemedy);
	auto fields = lines[0].split();
	enforce(fields.length >= 2 && fields[0] == "systemd" && fields[1].all!isDigit,
		"Unrecognized systemctl --version output: " ~ lines[0] ~ serviceRemedy);
	enforce(fields[1].to!uint >= 254,
		"Agent scopes require systemd 254 or later (found " ~ fields[1] ~ ")" ~ serviceRemedy);
}

struct AgentScopeProbeRequest
{
	string slice;
	string[] setPropertyArgs;
	bool requireHost;
	string procCgroup;
	string cgroupRoot;
}

immutable(AgentScopeProbeRequest) agentScopeProbeRequest(string configDir,
	const ref CydoConfig config, bool requireHost)
{
	auto slice = agentSliceName(configDir);
	return immutable AgentScopeProbeRequest(slice, agentSliceSetPropertyArgs(config, slice).idup,
		requireHost, readText("/proc/self/cgroup"), "/sys/fs/cgroup");
}

Tuple!(Nullable!AgentScopeHost, "host", string, "reason") probeAgentScopeHost(
	immutable AgentScopeProbeRequest request)
{
	typeof(return) result;
	try
	{
		auto unit = serviceUnitFromCgroup(request.procCgroup, getuid());
		findSystemdRun();
		requireSupportedSystemd();
		requireMainProcess(unit);
		requireControllersDelegated(request.cgroupRoot);
		runSystemctl(request.setPropertyArgs.dup);
		result.host = AgentScopeHost(request.slice, unit);
	}
	catch (Exception e)
	{
		if (request.requireHost)
			throw e;
		result.reason = e.msg;
	}
	return result;
}

version (unittest) private immutable(AgentScopeProbeRequest) testProbeRequest(
	const ref CydoConfig config, bool requireHost, string cgroup, string cgroupRoot = "/sys/fs/cgroup")
{
	auto slice = agentSliceName("/config");
	return immutable AgentScopeProbeRequest(slice, agentSliceSetPropertyArgs(config, slice).idup,
		requireHost, cgroup, cgroupRoot);
}

unittest // A session scope permits startup without limits and rejects configured limits.
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : MemorySize;
	import std.exception : collectException;

	auto cgroup = "0::/user.slice/user@" ~ getuid().to!string ~ ".service/run-test.scope";
	CydoConfig config;
	auto probe = probeAgentScopeHost(testProbeRequest(config, false, cgroup));
	assert(probe.host.isNull);
	assert(probe.reason.canFind("scope, not a service"), probe.reason);
	assert(probe.reason.canFind("systemctl --user start cydo"), probe.reason);

	config.sandbox.limits.memory.max = SetInfo!MemorySize(MemorySize.fromString("1G"), true);
	auto error = collectException(probeAgentScopeHost(testProbeRequest(config, true, cgroup)));
	assert(error !is null);
	assert(error.msg.canFind(probe.reason), error.msg);
}

unittest // The scope probe validates the first version line and reconciles the slice before publishing it.
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : MemorySize;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : mkdir, setAttributes, write;
	import std.path : buildPath;

	auto scratch = TestDir("scope-version");
	auto env = ScopedEnv(["PATH": scratch.path]);
	auto systemctl = buildPath(scratch.path, "systemctl");
	auto slice = agentSliceName("/config");
	write(systemctl, "#!/bin/sh\ncase \"$*\" in\n"
		~ "--version) printf '%s\\n' \"$TEST_SYSTEMD_VERSION\";;\n"
		~ "'--user show --property=MainPID --value -- cydo.service') printf '%s\\n' "
		~ thisProcessID.to!string ~ ";;\n"
		~ "'--user show --property=ControlGroup --value') printf '%s\\n' '/user-manager';;\n"
		~ "'--user set-property --runtime -- " ~ slice
		~ " MemoryMax=infinity MemoryHigh=infinity MemorySwapMax=infinity TasksMax=infinity CPUWeight=50') "
		~ "test -z \"$TEST_SYSTEMD_RECONCILE_ERROR\" || "
		~ "{ printf '%s\\n' \"$TEST_SYSTEMD_RECONCILE_ERROR\" >&2; exit 1; };;\n"
		~ "'--user set-property --runtime -- " ~ slice
		~ " MemoryMax=2147483648 MemoryHigh=infinity MemorySwapMax=infinity TasksMax=infinity CPUWeight=50') "
		~ "printf '%s\\n' \"$TEST_SYSTEMD_RECONCILE_ERROR\" >&2; exit 1;;\n"
		~ "*) exit 1;;\nesac\n");
	setAttributes(systemctl, octal!700);
	auto systemdRun = buildPath(scratch.path, "systemd-run");
	write(systemdRun, "");
	setAttributes(systemdRun, octal!700);
	mkdir(buildPath(scratch.path, "user-manager"));
	write(buildPath(scratch.path, "user-manager", "cgroup.controllers"), "cpu memory pids\n");

	auto cgroup = "0::/user.slice/user@" ~ getuid().to!string ~ ".service/cydo.service";
	CydoConfig config;
	foreach (output, diagnostic; [
		"systemd 253 (test)\n+PAM +AUDIT": "require systemd 254 or later (found 253)",
		"\nsystemd 254 (test)": "Unrecognized systemctl --version output",
	])
	{
		auto reportedVersion = ScopedEnv(["TEST_SYSTEMD_VERSION": output]);
		auto probe = probeAgentScopeHost(testProbeRequest(config, false, cgroup, scratch.path));
		assert(probe.host.isNull);
		assert(probe.reason.canFind(diagnostic), probe.reason);
	}
	foreach (systemdVersion; ["254", "259"])
	{
		auto reportedVersion = ScopedEnv(["TEST_SYSTEMD_VERSION":
			"systemd " ~ systemdVersion ~ " (test)\n+PAM +AUDIT"]);
		auto probe = probeAgentScopeHost(testProbeRequest(config, false, cgroup, scratch.path));
		assert(!probe.host.isNull, probe.reason);
		assert(probe.host.get == AgentScopeHost(slice, "cydo.service"));
		assert(probe.reason is null);
	}

	auto failingReconcile = ScopedEnv(["TEST_SYSTEMD_VERSION": "systemd 254 (test)",
		"TEST_SYSTEMD_RECONCILE_ERROR": "Failed to set slice properties"]);
	auto probe = probeAgentScopeHost(testProbeRequest(config, false, cgroup, scratch.path));
	assert(probe.host.isNull);
	assert(probe.reason.canFind("Failed to set slice properties"), probe.reason);

	config.total_agent_limits.memory.max = SetInfo!MemorySize(MemorySize.fromString("2G"), true);
	auto error = collectException(probeAgentScopeHost(testProbeRequest(config, true, cgroup, scratch.path)));
	assert(error !is null);
	assert(error.msg == probe.reason, error.msg);

	import cydo.runtime.config : ProcessCount;
	write(buildPath(scratch.path, "user-manager", "cgroup.controllers"), "cpu memory\n");
	auto okVersion = ScopedEnv(["TEST_SYSTEMD_VERSION": "systemd 254 (test)"]);
	CydoConfig unconfigured;
	auto missingPids = probeAgentScopeHost(testProbeRequest(unconfigured, false, cgroup, scratch.path));
	assert(missingPids.host.isNull);
	assert(missingPids.reason.canFind("pids controller delegation"), missingPids.reason);

	CydoConfig withProcLimit;
	withProcLimit.sandbox.limits.processes.max = SetInfo!ProcessCount(ProcessCount.fromString("4096"), true);
	auto pidsError = collectException(probeAgentScopeHost(testProbeRequest(withProcLimit, true, cgroup, scratch.path)));
	assert(pidsError !is null);
	assert(pidsError.msg.canFind("pids controller delegation"), pidsError.msg);

	write(buildPath(scratch.path, "user-manager", "cgroup.controllers"), "memory pids\n");
	auto missingCpu = probeAgentScopeHost(testProbeRequest(unconfigured, false, cgroup, scratch.path));
	assert(missingCpu.host.isNull);
	assert(missingCpu.reason.canFind("cpu controller delegation"), missingCpu.reason);

	CydoConfig withCpuWeight;
	withCpuWeight.sandbox.limits.cpu.weight = SetInfo!CpuWeight(CpuWeight.weight(200), true);
	auto cpuError = collectException(probeAgentScopeHost(testProbeRequest(withCpuWeight, true, cgroup, scratch.path)));
	assert(cpuError !is null);
	assert(cpuError.msg.canFind("cpu controller delegation"), cpuError.msg);
}

unittest // Scope limits merge field by field, including explicit infinity.
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : MemorySize;

	CydoConfig config;
	SandboxConfig agent, workspace;
	auto host = Nullable!AgentScopeHost(AgentScopeHost("cydo_test.slice", "cydo.service"));

	config.sandbox.limits.memory.max = SetInfo!MemorySize(MemorySize.fromString("8G"), true);
	agent.limits.memory.high = SetInfo!MemorySize(MemorySize.fromString("6G"), true);
	workspace.limits.memory.max = SetInfo!MemorySize(MemorySize.fromString("infinity"), true);
	auto scopeConfig = resolveAgentScope(config, agent, workspace, host);
	assert(!scopeConfig.isNull);
	assert(scopeConfig.get.memory.max.get.toSystemd() == "infinity");
	assert(scopeConfig.get.memory.high.get.toSystemd() == "6442450944");
	assert(scopeConfig.get.memory.swapMax.isNull);
	assert(resolveAgentScope(config, agent, workspace, Nullable!AgentScopeHost.init).isNull);
}

unittest // The leaf service can be a regular or instantiated unit.
{
	enum prefix = "0::/user.slice/user-1000.slice/user@1000.service/app.slice/";
	foreach (leaf, unit; ["cydo.service": "cydo.service", "cydo@prod.service": "cydo@prod.service",
		"__cydo.service": "_cydo.service", "-cydo.service": "-cydo.service"])
		assert(serviceUnitFromCgroup(prefix ~ leaf ~ "\n", 1000) == unit);
}

unittest // Other cgroup placements are rejected with an actionable diagnostic.
{
	import std.exception : collectException;

	foreach (cgroup, diagnostic; [
		"0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-foot-1234.scope":
			"scope, not a service",
		"0::/user.slice/user-1000.slice/user@1000.service/app.slice/run-r1.scope":
			"scope, not a service",
		"0::/user.slice/user-1000.slice/session-3.scope":
			"not running under your systemd user manager",
		"0::/system.slice/cydo.service": "not running under your systemd user manager",
		"0::/user.slice/user-1001.slice/user@1001.service/app.slice/cydo.service":
			"not running under your systemd user manager",
		"2:cpu:/user.slice\n1:memory:/user.slice\n": "cgroup v2",
	])
	{
		auto error = collectException(serviceUnitFromCgroup(cgroup, 1000));
		assert(error !is null, cgroup);
		assert(error.msg.canFind(diagnostic), error.msg);
	}
}

unittest // The user manager must identify this process as MainPID.
{
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : mkdir, rmdirRecurse, setAttributes, tempDir, write;
	import std.path : buildPath;
	import std.process : environment;
	import std.string : splitLines;
	import std.uuid : randomUUID;

	auto scratch = TestDir("ms");
	auto bin = scratch.path;
	auto env = ScopedEnv(["PATH": bin]);
	auto systemctl = buildPath(bin, "systemctl");
	auto argsFile = buildPath(bin, "args");
	auto pid = thisProcessID.to!string;
	auto otherPid = (thisProcessID + 1).to!string;

	void replyWithPid(string value)
	{
		write(systemctl, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \""
			~ argsFile ~ "\"\nprintf '%s\\n' " ~ value ~ "\n");
		setAttributes(systemctl, octal!700);
	}

	replyWithPid(pid);
	foreach (unit; ["_cydo.service", "-cydo.service"])
	{
		requireMainProcess(unit);
		assert(readText(argsFile).splitLines()
			== ["--user", "show", "--property=MainPID", "--value", "--", unit]);
	}

	replyWithPid(otherPid);
	auto error = collectException(requireMainProcess("cydo.service"));
	assert(error !is null);
	assert(error.msg.canFind("CyDo PID " ~ pid ~ " is not MainPID " ~ otherPid), error.msg);
}

unittest // Setting only the aggregate maximum clears the other slice limits.
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : MemorySize, ProcessCount;

	CydoConfig config;
	config.total_agent_limits.memory.max = SetInfo!MemorySize(MemorySize.fromString("24G"), true);
	auto slice = agentSliceName("/config");
	assert(agentSliceSetPropertyArgs(config, slice) == [
		"systemctl", "--user", "set-property", "--runtime", "--", slice,
		"MemoryMax=25769803776", "MemoryHigh=infinity", "MemorySwapMax=infinity",
		"TasksMax=infinity", "CPUWeight=50",
	]);

	config.total_agent_limits.processes.max = SetInfo!ProcessCount(ProcessCount.fromString("16384"), true);
	assert(agentSliceSetPropertyArgs(config, slice)[$ - 2] == "TasksMax=16384");
	assert(agentSliceSetPropertyArgs(config, slice)[$ - 1] == "CPUWeight=50");

	config.total_agent_limits.cpu.weight = SetInfo!CpuWeight(CpuWeight.weight(25), true);
	assert(agentSliceSetPropertyArgs(config, slice)[$ - 1] == "CPUWeight=25");
}

unittest // Scopes without limits enable accounting and apply the default process cap.
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : ProcessCount;
	import std.algorithm : filter;
	import std.array : array;
	import std.conv : octal;
	import std.file : setAttributes, write;
	import std.path : buildPath;

	auto scratch = TestDir("ms");
	auto bin = scratch.path;
	auto env = ScopedEnv(["PATH": bin]);
	auto systemdRun = buildPath(bin, "systemd-run");
	write(systemdRun, "#!/bin/sh\nexit 0\n");
	setAttributes(systemdRun, octal!700);

	assert(AgentScope.init.processesMax == defaultTaskProcessesMax);

	CydoConfig config;
	auto host = Nullable!AgentScopeHost(AgentScopeHost("cydo_test.slice", "cydo.service"));
	SandboxConfig agent, workspace;
	ResolvedSandbox sandbox;
	sandbox.agentScope = resolveAgentScope(config, agent, workspace, host);
	assert(!sandbox.agentScope.isNull);
	const limits = sandbox.agentScope.get.memory;
	assert(limits.max.isNull && limits.high.isNull && limits.swapMax.isNull);
	assert(sandbox.agentScope.get.processesMax == defaultTaskProcessesMax);
	auto args = agentScopePrefix(sandbox);
	assert(args.canFind("--description=CyDo agent"));
	assert(args.canFind("--slice=cydo_test.slice"));
	assert(args.canFind("--property=BindsTo=cydo.service"));
	assert(args.canFind("--property=StopPropagatedFrom=cydo.service"));
	assert(args.canFind("--property=Before=cydo.service"));
	assert(args.filter!(arg => arg.startsWith("--property=Memory")).array
		== ["--property=MemoryAccounting=yes"]);
	assert(args.filter!(arg => arg.startsWith("--property=OOM")).array
		== ["--property=OOMPolicy=continue"]);
	assert(args.filter!(arg => arg.startsWith("--property=TasksMax=")).array
		== ["--property=TasksMax=8192"]);
	assert(args.filter!(arg => arg.startsWith("--property=CPUWeight=")).array.length == 0);

	config.sandbox.limits.processes.max = SetInfo!ProcessCount(ProcessCount.fromString("4096"), true);
	workspace.limits.processes.max = SetInfo!ProcessCount(ProcessCount.fromString("infinity"), true);
	config.sandbox.limits.cpu.weight = SetInfo!CpuWeight(CpuWeight.weight(100), true);
	workspace.limits.cpu.weight = SetInfo!CpuWeight(CpuWeight.weight(250), true);
	sandbox.agentScope = resolveAgentScope(config, agent, workspace, host);
	assert(agentScopePrefix(sandbox).filter!(arg => arg.startsWith("--property=TasksMax=")).array
		== ["--property=TasksMax=infinity"]);
	assert(agentScopePrefix(sandbox).filter!(arg => arg.startsWith("--property=CPUWeight=")).array
		== ["--property=CPUWeight=250"]);

	CydoConfig emptyConfig;
	SandboxConfig agentOnly, emptyWorkspace;
	agentOnly.limits.processes.max = SetInfo!ProcessCount(ProcessCount.fromString("2048"), true);
	sandbox.agentScope = resolveAgentScope(emptyConfig, agentOnly, emptyWorkspace, host);
	assert(agentScopePrefix(sandbox).filter!(arg => arg.startsWith("--property=TasksMax=")).array
		== ["--property=TasksMax=2048"]);
}

unittest // Aggregate limits still place the agent in a scope tied to the service.
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : MemorySize;
	import std.algorithm : filter;
	import std.array : array;
	import std.conv : octal;
	import std.file : mkdir, rmdirRecurse, setAttributes, tempDir, write;
	import std.path : buildPath;
	import std.process : environment;
	import std.uuid : randomUUID;

	auto scratch = TestDir("ms");
	auto bin = scratch.path;
	auto env = ScopedEnv(["PATH": bin]);
	auto systemdRun = buildPath(bin, "systemd-run");
	write(systemdRun, "#!/bin/sh\nexit 0\n");
	setAttributes(systemdRun, octal!700);

	CydoConfig config;
	config.total_agent_limits.memory.max = SetInfo!MemorySize(MemorySize.fromString("24G"), true);
	auto host = Nullable!AgentScopeHost(AgentScopeHost("cydo_test.slice", "cydo.service"));
	SandboxConfig agent, workspace;
	ResolvedSandbox sandbox;
	sandbox.agentScope = resolveAgentScope(config, agent, workspace, host);
	auto args = agentScopePrefix(sandbox);
	assert(args.canFind("--slice=cydo_test.slice"));
	assert(args.canFind("--property=BindsTo=cydo.service"));
	assert(args.canFind("--property=StopPropagatedFrom=cydo.service"));
	assert(args.canFind("--property=Before=cydo.service"));
	assert(args.filter!(arg => arg.startsWith("--property=Memory")).array
		== ["--property=MemoryAccounting=yes"]);
	assert(args.filter!(arg => arg.startsWith("--property=OOM")).array
		== ["--property=OOMPolicy=continue"]);
}

@("Local memory events distinguish scope, ancestor, and userspace kills")
unittest
{
	import std.exception : assertThrown;

	assert(parseMemoryEventsLocal("low 0\nhigh 0\nmax 40\noom 1\noom_kill 1\noom_group_kill 0\n")
		== MemoryEventCounts(1, 1));
	assert(parseMemoryEventsLocal("low 0\nhigh 0\nmax 0\noom 0\noom_kill 1\noom_group_kill 0\n")
		== MemoryEventCounts(0, 1));
	assert(parseMemoryEventsLocal("low 0\nhigh 30\nmax 0\noom 0\noom_kill 0\noom_group_kill 0\n")
		== MemoryEventCounts(0, 0));
	foreach (invalid; ["oom 1\n", "oom 1\noom_kill 1\noom 0\n", "oom 1\noom_kill x\n"])
		assertThrown(parseMemoryEventsLocal(invalid));
}

@("Agent cgroup must be a scope directly under the requested instance slice")
unittest
{
	import std.exception : assertThrown;

	enum slice = "cydo_abc.slice";
	enum parent = "/user.slice/user-1000.slice/user@1000.service/";
	enum path = parent ~ slice ~ "/run-r1.scope";
	assert(agentSliceName("/config").startsWith("cydo_") && !agentSliceName("/config").canFind("-"));
	assert(agentScopeCgroupPath("0::" ~ path ~ "\n", slice) == path);
	foreach (invalid; [
		"0::" ~ parent ~ "cydo_other.slice/run-r1.scope",
		"0::" ~ parent ~ slice ~ "/run-r1.service",
		"0::" ~ parent ~ slice ~ "/deep.slice/run-r1.scope",
		"0::" ~ parent ~ "app.slice/run-r1.scope",
		"2:memory:/agent\n1:name=systemd:/agent\n",
		"0::/",
	])
		assertThrown(agentScopeCgroupPath(invalid, slice));
}

@("The threaded scope probe reconciles the slice and rejects a required host failure")
unittest
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise.concurrency : threadAsync;
	import std.conv : octal;
	import std.file : mkdir, setAttributes, write;
	import std.path : buildPath;

	auto scratch = TestDir("scope-threaded");
	auto argv = buildPath(scratch.path, "argv");
	auto env = ScopedEnv(["PATH": scratch.path, "TEST_SCOPE_ARGV": argv]);
	auto systemctl = buildPath(scratch.path, "systemctl");
	write(systemctl, "#!/bin/sh\ncase \"$*\" in\n"
		~ "--version) printf '%s\\n' 'systemd 254';;\n"
		~ "'--user show --property=MainPID --value -- cydo.service') printf '%s\\n' "
		~ thisProcessID.to!string ~ ";;\n"
		~ "'--user show --property=ControlGroup --value') printf '%s\\n' '/user-manager';;\n"
		~ "'--user set-property --runtime -- '*) printf '%s\\n' \"$0\" \"$@\" > \"$TEST_SCOPE_ARGV\";;\n"
		~ "*) exit 1;;\nesac\n");
	setAttributes(systemctl, octal!700);
	auto systemdRun = buildPath(scratch.path, "systemd-run");
	write(systemdRun, "");
	setAttributes(systemdRun, octal!700);
	mkdir(buildPath(scratch.path, "user-manager"));
	auto controllers = buildPath(scratch.path, "user-manager", "cgroup.controllers");
	write(controllers, "cpu memory pids\n");

	auto cgroup = "0::/user.slice/user@" ~ getuid().to!string ~ ".service/cydo.service";
	CydoConfig config;
	immutable request = testProbeRequest(config, true, cgroup, scratch.path);
	typeof(probeAgentScopeHost(request)) outcome;
	threadAsync(() => probeAgentScopeHost(request))
		.then(result => outcome = result).ignoreResult();
	socketManager.loop();
	assert(!outcome.host.isNull);
	assert(outcome.host.get == AgentScopeHost(request.slice, "cydo.service"));
	assert(outcome.reason is null);
	assert(readText(argv).splitLines() == [systemctl] ~ request.setPropertyArgs[1 .. $]);

	write(controllers, "cpu memory\n");
	Exception failure;
	threadAsync(() => probeAgentScopeHost(request))
		.then((typeof(outcome)) {}, (Exception e) { failure = e; }).ignoreResult();
	socketManager.loop();
	assert(failure !is null);
	assert(failure.msg.canFind("pids controller delegation"), failure.msg);
}
