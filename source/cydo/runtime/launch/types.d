module cydo.runtime.launch.types;

import std.typecons : Nullable;

import cydo.protocol : TaskOverrides;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.config : AgentDriver, CpuWeight, MemorySize, ProcessCount;

struct MemoryEventCounts
{
	ulong oom, oomKill;
}

enum MemoryKiller { kernelTaskLimit, kernelSharedLimit, oomd }

struct MemoryKill
{
	MemoryKiller killer;
	ulong oomKills;
}

Nullable!MemoryKill classifyMemoryKill(int exitStatus, Nullable!MemoryEventCounts delta,
	ulong oomdOoms, ulong baselineOomdOoms) pure
{
	import core.sys.posix.signal : SIGKILL;

	if ((exitStatus == -SIGKILL || exitStatus == 128 + SIGKILL)
		&& !delta.isNull && delta.get.oomKill > 0)
		return Nullable!MemoryKill(MemoryKill(
			delta.get.oom > 0 ? MemoryKiller.kernelTaskLimit : MemoryKiller.kernelSharedLimit,
			delta.get.oomKill));
	if (exitStatus == -SIGKILL && oomdOoms > baselineOomdOoms)
		return Nullable!MemoryKill(MemoryKill(MemoryKiller.oomd));
	return Nullable!MemoryKill.init;
}

struct AgentSandboxConfig
{
	void delegate(ref SandboxPaths paths, ref string[string] env) configureSandbox;
	string gitName;
	string gitEmail;
	string agentName;
	string workspaceName;
}

struct MemoryLimits
{
	Nullable!MemorySize max;
	Nullable!MemorySize high;
	Nullable!MemorySize swapMax;
}

struct AgentScopeHost
{
	string slice;
	string boundUnit;
}

/// Built-in per-scope TasksMax default: covers heavy parallel builds and
/// Playwright runs with headroom while stopping fork bombs before they starve
/// the user session.
enum defaultTaskProcessesMax = ProcessCount.count(8192);

/// Built-in instance-slice CPUWeight default: agents yield CPU to the desktop
/// and CyDo under contention (other units default to 100) while using full CPU
/// when the machine is idle.
enum defaultSliceCpuWeight = CpuWeight.weight(50);

struct AgentScope
{
	MemoryLimits memory;
	AgentScopeHost host;
	ProcessCount processesMax = defaultTaskProcessesMax;
	Nullable!CpuWeight cpuWeight;
}

struct RuntimeDirBase
{
	string parent;
	string name;
}

struct TaskIsolationOverrides
{
	Nullable!bool isolate_filesystem;
	Nullable!bool isolate_processes;
	Nullable!bool isolate_environment;

	this(const TaskOverrides overrides) pure
	{
		isolate_filesystem = overrides.isolate_filesystem;
		isolate_processes = overrides.isolate_processes;
		isolate_environment = overrides.isolate_environment;
	}
}

struct ResolvedSandbox
{
	bool isolate_filesystem;
	bool isolate_processes;
	bool isolate_environment;
	SandboxPaths paths;
	string[string] env;
	string gitName;
	string gitEmail;
	string[] tempFiles;
	string sharedTmpPath;
	RuntimeDirBase runtimeBase;
	Nullable!(string[]) bwrapCandidates;
	/// Directory holding the host passwd and group databases copied into isolated sandboxes.
	string accountDir = "/etc";
	Nullable!AgentScope agentScope;

	@property bool useBwrap() const { return isolate_filesystem || isolate_processes; }
}

enum NativeProfileSupportScope
{
	always,
	/// Applies only when the rule's profile environment variable is unset in the child's effective environment.
	defaultProfileOnly,
}

/// How materialization grants a home support path.
enum NativeProfileSupportGrant
{
	/// Require `access` at the exact path whether or not it exists.
	exact,
	/// Only when the path exists on the host, make it read-visible without
	/// narrowing a writable ancestor. `access` must be `PathAccess.ro`.
	readVisibleIfPresent,
}

struct NativeProfileSupportRequirement
{
	string homeRelativePath;
	PathAccess access;
	string purpose;
	NativeProfileSupportScope scope_;
	NativeProfileSupportGrant grant;
}

struct NativeHistoryRule
{
	AgentDriver driver;
	string profileEnvName;
	string homeRelativeDefault;
	NativeProfileSupportRequirement[] homeSupportRequirements;
}

struct NativeHistoryProfile
{
	AgentDriver driver;
	string root;
	bool rootFromEnv;

	bool sameHistory(const ref NativeHistoryProfile other) const
	{
		return driver == other.driver && root == other.root;
	}
}

struct ProcessLaunch
{
	ResolvedSandbox preProfileSandbox;
	ResolvedSandbox sandbox;
	NativeHistoryRule nativeHistoryRule;
	NativeHistoryProfile nativeHistoryProfile;
	string workDir;
	string requestedExecutable;
	string prefixTempDir;
	string[] wrapperPrefix;
	Nullable!size_t bwrapIndex;
	string[] cmdPrefix;
	string[] sandboxPrefix;
	string executablePath;
}

unittest
{
	import cydo.runtime.config : PathMode;

	auto sourceOrigin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		"copy test", "source");
	auto copyOrigin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		"copy test", "copy");
	enum path = "/tmp/cydo-resolved-sandbox-copy";

	ResolvedSandbox source;
	source.paths.require(path, PathAccess.ro, sourceOrigin);

	auto constructed = source;
	constructed.paths.require(path, PathAccess.rw, copyOrigin);
	assert(source.paths.exact(path).get.effectiveMode == PathMode.ro);
	assert(constructed.paths.exact(path).get.effectiveMode == PathMode.rw);

	ResolvedSandbox assigned;
	assigned = source;
	assigned.paths.require(path, PathAccess.alwaysRw, copyOrigin);
	assert(source.paths.exact(path).get.effectiveMode == PathMode.ro);
	assert(assigned.paths.exact(path).get.effectiveMode == PathMode.always_rw);
}

unittest
{
	import cydo.runtime.config : PathMode;

	auto sourceOrigin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		"copy test", "source");
	auto copyOrigin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		"copy test", "copy");
	enum path = "/tmp/cydo-process-launch-copy";

	ProcessLaunch source;
	source.sandbox.paths.require(path, PathAccess.ro, sourceOrigin);

	auto constructed = source;
	constructed.sandbox.paths.require(path, PathAccess.rw, copyOrigin);
	assert(source.sandbox.paths.exact(path).get.effectiveMode == PathMode.ro);
	assert(constructed.sandbox.paths.exact(path).get.effectiveMode == PathMode.rw);

	ProcessLaunch assigned;
	assigned = source;
	assigned.sandbox.paths.require(path, PathAccess.alwaysRw, copyOrigin);
	assert(source.sandbox.paths.exact(path).get.effectiveMode == PathMode.ro);
	assert(assigned.sandbox.paths.exact(path).get.effectiveMode == PathMode.always_rw);
}

@("Memory kill attribution requires the matching exit status and cgroup evidence")
unittest
{
	alias Counts = Nullable!MemoryEventCounts;
	alias Result = Nullable!MemoryKill;
	struct Case
	{
		int status;
		Counts delta;
		ulong oomd;
		Result expected;
		ulong baselineOomd;
	}
	foreach (probe; [
		Case(-9, Counts(MemoryEventCounts(1, 1)), 1,
			Result(MemoryKill(MemoryKiller.kernelTaskLimit, 1))),
		Case(137, Counts(MemoryEventCounts(0, 1)), 0,
			Result(MemoryKill(MemoryKiller.kernelSharedLimit, 1))),
		Case(-9, Counts(MemoryEventCounts(0, 0))),
		Case(0, Counts(MemoryEventCounts(5, 5))),
		Case(1, Counts(MemoryEventCounts(5, 5))),
		Case(-9, Counts.init, 1, Result(MemoryKill(MemoryKiller.oomd))),
		Case(-9, Counts.init, 4, Result.init, 4),
		Case(-9, Counts.init, 0, Result.init, 4),
		Case(-9, Counts.init, 5, Result(MemoryKill(MemoryKiller.oomd)), 4),
		Case(137, Counts.init, 1),
		Case(-15, Counts(MemoryEventCounts(1, 1))),
	])
		assert(classifyMemoryKill(probe.status, probe.delta, probe.oomd, probe.baselineOomd) == probe.expected);
}
