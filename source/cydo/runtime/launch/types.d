module cydo.runtime.launch.types;

import std.typecons : Nullable;

import cydo.protocol : TaskOverrides;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.config : AgentDriver, MemorySize;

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

struct AgentMemoryScope
{
	MemoryLimits limits;
	AgentScopeHost host;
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
	Nullable!AgentMemoryScope memoryScope;

	@property bool useBwrap() const { return isolate_filesystem || isolate_processes; }
}

enum NativeProfileSupportScope
{
	always,
	/// Applies only when the rule's profile environment variable is unset in the child's effective environment.
	defaultProfileOnly,
}

struct NativeProfileSupportRequirement
{
	string homeRelativePath;
	PathAccess access;
	string purpose;
	NativeProfileSupportScope scope_;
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
