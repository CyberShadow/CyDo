module cydo.runtime.launch.types;

public import cydo.foundation.platform.process : MemoryEventCounts, MemoryKill, MemoryKiller;
import cydo.foundation.platform.process : EnvironmentEntry, ProcessSpec;
version (Posix) public import cydo.foundation.platform.process : classifyMemoryKill;

import cydo.foundation.json : isOwnedJson;
import std.traits : FieldNameTuple;
import std.typecons : Nullable;

import cydo.protocol : TaskOverrides;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.config : AgentDriver, CpuWeight, MemorySize, ProcessCount;

struct AgentSandboxConfig
{
	void delegate(ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) configureSandbox;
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
	EnvironmentEntry[] driverEnv;
	string gitName;
	string gitEmail;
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

struct LinuxLaunchRecipe
{
	string[] scopeArgs;
	string[] bwrapArgs;
	string gitOverlay;
}

/// Temporary files shared by the explicit holders of one rendered launch.
final class LaunchArtifacts
{
	private string[] files_;
	private size_t holders_;
	static assert(isOwnedJson!(typeof(files_)) && isOwnedJson!(typeof(holders_)));

	version (unittest) @property const(string)[] files() const { return files_; }

	void adopt(string path)
	{
		assert(holders_ > 0);
		files_ ~= path;
	}

	private void release()
	{
		import std.file : remove;
		import std.logger : warningf;

		assert(holders_ > 0);
		if (--holders_ == 0)
		{
			foreach (path; files_)
			{
				try
					remove(path);
				catch (Exception error)
					warningf("sandbox: failed to remove temp file %s: %s", path, error.msg);
			}
			files_ = null;
		}
	}
}

final class LaunchLease
{
	private ProcessLaunch launch_;

	private this(ProcessLaunch launch)
	{
		launch_ = launch;
		++launch_.artifacts.holders_;
	}

	@property ProcessLaunch launch()
	{
		assert(launch_.artifacts !is null);
		return launch_;
	}

	void release()
	{
		assert(launch_.artifacts !is null);
		launch_.artifacts.release();
		launch_ = ProcessLaunch.init;
	}
}

static foreach (field; FieldNameTuple!ProcessLaunch)
	static if (field != "artifacts")
		static assert(isOwnedJson!(typeof(__traits(getMember, ProcessLaunch.init, field))));

struct ProcessLaunch
{
	LaunchArtifacts artifacts;

	package(cydo) LaunchLease ownArtifacts()
	{
		assert(artifacts is null);
		artifacts = new LaunchArtifacts;
		return new LaunchLease(this);
	}

	LaunchLease hold()
	{
		assert(artifacts !is null && artifacts.holders_ > 0);
		return new LaunchLease(this);
	}

	ResolvedSandbox preProfileSandbox;
	ResolvedSandbox sandbox;
	NativeHistoryRule nativeHistoryRule;
	NativeHistoryProfile nativeHistoryProfile;
	ProcessSpec core;
	string requestedExecutable;
	string prefixTempDir;
	LinuxLaunchRecipe recipe;
	bool prepared;
	string executablePath;

	@property string workDir() const { return core.cwd; }
	@property void workDir(string value) { core.cwd = value; }

	version (unittest)
	{
		string[] testWrapper;
		string[] testCommand;
		string[] testUnscopedCommand;

		@property string[] cmdPrefix()
		{
			import cydo.runtime.launch.sandbox_renderer : commandPrefixForTest;
			return commandPrefixForTest(this);
		}

		@property void cmdPrefix(string[] value) { testCommand = value; }

		@property string[] sandboxPrefix()
		{
			import cydo.runtime.launch.sandbox_renderer : commandPrefixForTest;
			return commandPrefixForTest(this, false);
		}

		@property void sandboxPrefix(string[] value) { testUnscopedCommand = value; }

		@property string[] wrapperPrefix()
		{
			import cydo.runtime.launch.sandbox_renderer : renderWrapper;
			return testWrapper is null ? renderWrapper(recipe, core) : testWrapper;
		}

		@property void wrapperPrefix(string[] value) { testWrapper = value; }
	}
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
