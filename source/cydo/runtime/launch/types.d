module cydo.runtime.launch.types;

public import cydo.foundation.platform.process : MemoryEventCounts, MemoryKill, MemoryKiller;
import cydo.foundation.platform.process : EnvironmentEntry, nativeProcessEnvironment, ProcessSpec;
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
		assert(launch_ !is null);
		return launch_;
	}

	void release()
	{
		assert(launch_ !is null);
		launch_.artifacts.release();
		launch_ = null;
	}
}

/// How a launch's processes are confined. Set by the renderer.
enum LaunchIsolation
{
	bubblewrap,
	disabledByConfig,
	windowsNative,
}

/// One rendered launch. Only the launch package can construct one, and only the
/// launch package can turn it into a process; its absence is `null`.
final class ProcessLaunch
{
	private ResolvedSandbox preProfileSandbox_;
	private ResolvedSandbox sandbox_;
	private NativeHistoryRule nativeHistoryRule_;
	private NativeHistoryProfile nativeHistoryProfile_;
	private string requestedExecutable_;
	private string executablePath_;
	private string prefixTempDir_;
	private LaunchArtifacts artifacts_;

	package(cydo.runtime.launch)
	{
		ProcessSpec core;
		LinuxLaunchRecipe recipe;
		LaunchIsolation isolation;
		version (unittest)
		{
			/// Replace the rendered wrapper of scoped and unscoped spawns. Only
			/// the unittest factories set them.
			string[] wrapperOverride;
			string[] unscopedWrapperOverride; /// ditto
		}
	}

	package(cydo.runtime.launch) this(ResolvedSandbox preProfileSandbox, ResolvedSandbox sandbox,
		NativeHistoryRule nativeHistoryRule, NativeHistoryProfile nativeHistoryProfile,
		ProcessSpec core, LaunchIsolation isolation, string requestedExecutable,
		string executablePath, string prefixTempDir)
	{
		preProfileSandbox_ = preProfileSandbox;
		sandbox_ = sandbox;
		nativeHistoryRule_ = nativeHistoryRule;
		nativeHistoryProfile_ = nativeHistoryProfile;
		this.core = core;
		this.isolation = isolation;
		requestedExecutable_ = requestedExecutable;
		executablePath_ = executablePath;
		prefixTempDir_ = prefixTempDir;
		artifacts_ = new LaunchArtifacts;
	}

	/// The lease of whoever rendered the launch.
	package(cydo.runtime.launch) LaunchLease firstLease()
	{
		assert(artifacts_.holders_ == 0);
		return new LaunchLease(this);
	}

	LaunchLease hold()
	{
		assert(artifacts_.holders_ > 0);
		return new LaunchLease(this);
	}

	@property LaunchArtifacts artifacts() { return artifacts_; }
	@property ref const(ResolvedSandbox) sandbox() const { return sandbox_; }
	@property ref const(ResolvedSandbox) preProfileSandbox() const { return preProfileSandbox_; }
	@property ref const(NativeHistoryProfile) nativeHistoryProfile() const { return nativeHistoryProfile_; }
	@property string requestedExecutable() const { return requestedExecutable_; }
	@property string executablePath() const { return executablePath_; }
	@property string prefixTempDir() const { return prefixTempDir_; }
	@property string workDir() const { return core.cwd; }

	/// The rule with its own requirement array.
	@property NativeHistoryRule nativeHistoryRule() const
	{
		return NativeHistoryRule(nativeHistoryRule_.driver, nativeHistoryRule_.profileEnvName,
			nativeHistoryRule_.homeRelativeDefault, nativeHistoryRule_.homeSupportRequirements.dup);
	}

	/// A sandbox to render another launch from, sharing no mutable state with this one.
	ResolvedSandbox copyPreProfileSandbox()
	{
		ResolvedSandbox copy = preProfileSandbox_;
		copy.env = copy.env.dup;
		copy.driverEnv = copy.driverEnv.dup;
		return copy;
	}

	/// The environment the launched command sees.
	const(string[string]) childEnvironment() const { return nativeProcessEnvironment(core); }
	@property bool replacesEnvironment() const { return core.replaceEnvironment; }
	bool setsEnvironment(string name) const { return (name in core.env) !is null; }

	version (unittest)
	{
		@property ResolvedSandbox sandboxCopyForTest()
		{
			ResolvedSandbox copy = sandbox_;
			return copy;
		}
		@property ref const(ProcessSpec) coreForTest() const { return core; }
		@property ref const(LinuxLaunchRecipe) recipeForTest() const { return recipe; }
	}
}

static foreach (field; FieldNameTuple!ProcessLaunch)
	static if (field != "artifacts_")
		static assert(isOwnedJson!(typeof(__traits(getMember, ProcessLaunch, field))));

version (unittest)
{
	/// A launch no renderer made, with its first lease. Without a wrapper or an
	/// isolation, `SpawnInvocation.forTask` spawns `spec` directly. `wrapper`
	/// applies to scoped spawns and `unscopedWrapper` to unscoped ones; a spawn
	/// whose wrapper is null renders `recipe`.
	package(cydo) LaunchLease testLaunch(
		ResolvedSandbox sandbox = ResolvedSandbox.init,
		NativeHistoryProfile profile = NativeHistoryProfile.init,
		NativeHistoryRule rule = NativeHistoryRule.init,
		ProcessSpec spec = ProcessSpec.init,
		string executable = null,
		string[] wrapper = null,
		string[] unscopedWrapper = null,
		string[] files = null,
		LinuxLaunchRecipe recipe = LinuxLaunchRecipe.init,
		LaunchIsolation isolation = LaunchIsolation.windowsNative)
	{
		auto launch = new ProcessLaunch(sandbox, sandbox, rule, profile, spec,
			wrapper is null && unscopedWrapper is null ? isolation : LaunchIsolation.disabledByConfig,
			null, executable, null);
		launch.recipe = recipe;
		launch.wrapperOverride = wrapper;
		launch.unscopedWrapperOverride = unscopedWrapper;
		auto lease = launch.firstLease();
		foreach (file; files)
			launch.artifacts.adopt(file);
		return lease;
	}

	/// `base` with other wrappers (null renders its recipe), executable, sandbox
	/// or profile, sharing its files and leases.
	package(cydo) ProcessLaunch testLaunchVariant(ProcessLaunch base, string[] wrapper,
		string executable = null, ResolvedSandbox* sandbox = null,
		NativeHistoryProfile* profile = null, string[] unscopedWrapper = null)
	{
		auto launch = new ProcessLaunch(base.preProfileSandbox_,
			sandbox is null ? base.sandbox_ : *sandbox, base.nativeHistoryRule_,
			profile is null ? base.nativeHistoryProfile_ : *profile, base.core,
			wrapper is null && unscopedWrapper is null ? base.isolation
				: LaunchIsolation.disabledByConfig,
			base.requestedExecutable_,
			executable is null ? base.executablePath_ : executable, base.prefixTempDir_);
		launch.recipe = base.recipe;
		launch.wrapperOverride = wrapper;
		launch.unscopedWrapperOverride = unscopedWrapper;
		launch.artifacts_ = base.artifacts_;
		return launch;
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

	ResolvedSandbox sandbox;
	sandbox.paths.require(path, PathAccess.ro, sourceOrigin);
	sandbox.env = ["K": "V"];
	sandbox.driverEnv = [EnvironmentEntry("D", "V")];
	auto lease = testLaunch(sandbox);
	scope (exit) lease.release();
	auto source = lease.launch;

	auto constructed = source.copyPreProfileSandbox();
	constructed.paths.require(path, PathAccess.rw, copyOrigin);
	constructed.env["K"] = "copy";
	constructed.driverEnv[0].value = "copy";
	assert(source.preProfileSandbox.paths.exact(path).get.effectiveMode == PathMode.ro);
	assert(constructed.paths.exact(path).get.effectiveMode == PathMode.rw);
	assert(source.preProfileSandbox.env["K"] == "V");
	assert(source.preProfileSandbox.driverEnv[0].value == "V");

	ResolvedSandbox assigned;
	assigned = source.copyPreProfileSandbox();
	assigned.paths.require(path, PathAccess.alwaysRw, copyOrigin);
	assert(source.preProfileSandbox.paths.exact(path).get.effectiveMode == PathMode.ro);
	assert(assigned.paths.exact(path).get.effectiveMode == PathMode.always_rw);
}
