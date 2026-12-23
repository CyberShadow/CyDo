module cydo.runtime.launch.invocation;

import cydo.foundation.json : isOwnedJson;
import std.traits : FieldNameTuple;
import cydo.foundation.platform.process : ProcessSpec, ProcessStream, EnvironmentEntry;
import cydo.runtime.launch.sandbox_renderer : ProcessResourceLimits, childEnvironment,
	renderWrapper, resolvedProcessSpec, transferredEnvironment;
import cydo.runtime.launch.types : LaunchIsolation, LaunchLease, LinuxLaunchRecipe, ProcessLaunch;
import std.process : Config;
import std.typecons : Nullable;
version (linux) import cydo.foundation.platform.process : closeProcessFd, createMemoryFile,
	createReportPipe, isExecutableFile, resolveSpawnExecutable;
version (linux) import cydo.runtime.launch.sandbox_renderer : SandboxInitArgs, sandboxInitArgs;
version (linux) import cydo.runtime.launch.sandbox_init : encodeEnvironment;

struct TaskSpawnOptions
{
	string memoryScopeSlice;
	bool requireNonInitParent;
	bool reportBwrapChild = true;
	EnvironmentEntry[] driverEnv;
	bool useChildEnvForLauncher;
	bool useChildCwdForLauncher;
	bool scoped = true;
	bool mergeStderr;
	EnvironmentEntry[] driverEnvDefaults;
}

enum SetupPhase
{
	preparing, execStatusPipe, bwrapInfoPipe, waitPrepared, pipesDuplicated,
	parentEndsClosed, transportBuilt, execStatusReader, bwrapReportReader, spawning,
}

version (unittest) package(cydo) void delegate(SetupPhase) setupFaultForTest;

package(cydo) void advanceSetupPhase(ref SetupPhase phase, SetupPhase next)
{
	phase = next;
	version (unittest)
		if (setupFaultForTest !is null)
			setupFaultForTest(phase);
}

final class SpawnInvocation
{
	private ProcessLaunch processLaunch;
	private string[] wrapper;
	private Nullable!LinuxLaunchRecipe recipe;
	private bool wrapped;
	private ProcessSpec core;
	private string[string] launcherEnv;
	private string launcherCwd;
	private Nullable!size_t bwrapIndex;
	private string memoryScopeSlice;
	private bool requireNonInitParent;
	private ProcessResourceLimits resourceLimits;

	static foreach (field; FieldNameTuple!SpawnInvocation)
		static if (field != "processLaunch")
			static assert(isOwnedJson!(typeof(__traits(getMember, SpawnInvocation, field))));

	private this(ProcessSpec core)
	{
		this.core = core;
	}

	static SpawnInvocation forTask(ProcessLaunch launch, string[] argv,
		TaskSpawnOptions options = TaskSpawnOptions.init)
	{
		assert(launch !is null, "A task process needs a launch");
		auto core = resolvedProcessSpec(launch, argv);
		core.driverEnv = options.driverEnvDefaults ~ core.driverEnv ~ options.driverEnv;
		if (options.mergeStderr)
			core.stderr = ProcessStream.otherOutput;
		auto invocation = new SpawnInvocation(core);
		final switch (launch.isolation)
		{
		case LaunchIsolation.bubblewrap:
		case LaunchIsolation.disabledByConfig:
			version (linux)
			{
				invocation.wrapped = true;
				invocation.processLaunch = launch;
				auto recipe = launch.recipe;
				if (!options.scoped)
					recipe.scopeArgs = null;
				invocation.recipe = recipe;
				version (unittest)
					invocation.wrapper = options.scoped ? launch.wrapperOverride
						: launch.unscopedWrapperOverride;
				invocation.memoryScopeSlice = options.memoryScopeSlice;
				invocation.requireNonInitParent = options.requireNonInitParent;
				if (options.reportBwrapChild && recipe.bwrapArgs.length)
					invocation.bwrapIndex = recipe.scopeArgs.length;
				if (options.useChildEnvForLauncher)
				{
					invocation.launcherEnv = core.env.dup;
					foreach (entry; core.driverEnv)
						invocation.launcherEnv[entry.name] = entry.value;
				}
				if (options.useChildCwdForLauncher)
					invocation.launcherCwd = core.cwd;
			}
			break;
		case LaunchIsolation.windowsNative:
			break;
		}
		return invocation;
	}

	static SpawnInvocation forImageHelper(string[] command, ProcessResourceLimits limits)
	{
		auto invocation = new SpawnInvocation(ProcessSpec(command));
		invocation.wrapped = true;
		invocation.resourceLimits = limits;
		return invocation;
	}

	static SpawnInvocation forUnsandboxedCommand(string[] argv, string cwd)
	{
		auto invocation = forImageHelper(argv, ProcessResourceLimits.init);
		invocation.launcherCwd = cwd;
		return invocation;
	}

	version (unittest) static SpawnInvocation directForTest(ProcessSpec core)
	{
		return new SpawnInvocation(core);
	}

	version (unittest) static SpawnInvocation wrappedForTest(string[] wrapper, ProcessSpec core,
		Nullable!size_t bwrapIndex = Nullable!size_t.init, string memoryScopeSlice = null,
		bool requireNonInitParent = false, ProcessResourceLimits resourceLimits = ProcessResourceLimits.init)
	{
		auto invocation = new SpawnInvocation(core);
		invocation.wrapped = true;
		invocation.wrapper = wrapper;
		invocation.bwrapIndex = bwrapIndex;
		invocation.memoryScopeSlice = memoryScopeSlice;
		invocation.requireNonInitParent = requireNonInitParent;
		invocation.resourceLimits = resourceLimits;
		return invocation;
	}

	version (unittest) static SpawnInvocation wrappedForTest(string[] wrapper, string[] argv,
		Nullable!size_t bwrapIndex = Nullable!size_t.init, string memoryScopeSlice = null,
		bool requireNonInitParent = false, ProcessResourceLimits resourceLimits = ProcessResourceLimits.init)
	{
		return wrappedForTest(wrapper, ProcessSpec(argv), bwrapIndex, memoryScopeSlice,
			requireNonInitParent, resourceLimits);
	}

	version (unittest) SpawnInvocation withLauncherForTest(string[string] env, string cwd)
	{
		auto invocation = withArgv(this, core.argv);
		invocation.launcherEnv = env;
		invocation.launcherCwd = cwd;
		return invocation;
	}

	private string[] wrapperArgs()
	{
		return wrapper is null && !recipe.isNull ? renderWrapper(recipe.get, core) : wrapper;
	}

	@property inout(string[]) argv() inout { return core.argv; }
	@property bool hasMemoryScope() const { return memoryScopeSlice.length != 0; }

	version (unittest) @property ProcessSpec coreForTest() { return core; }
	version (unittest) @property bool isWrappedForTest() const { return wrapped; }
	version (unittest) string[] wrapperArgvForTest() { return wrapperArgs() ~ core.argv; }

	package(cydo) LaunchLease holdLaunch()
	{
		return processLaunch is null ? null : processLaunch.hold();
	}
}

const(string[]) invocationArgv(ref const SpawnInvocation invocation)
{
	return invocation.argv;
}

SpawnInvocation withArgv(SpawnInvocation launch, string[] argv)
{
	auto invocation = new SpawnInvocation(launch.core);
	invocation.core.argv = argv;
	invocation.processLaunch = launch.processLaunch;
	invocation.wrapper = launch.wrapper;
	invocation.recipe = launch.recipe;
	invocation.wrapped = launch.wrapped;
	invocation.launcherEnv = launch.launcherEnv;
	invocation.launcherCwd = launch.launcherCwd;
	invocation.bwrapIndex = launch.bwrapIndex;
	invocation.memoryScopeSlice = launch.memoryScopeSlice;
	invocation.requireNonInitParent = launch.requireNonInitParent;
	invocation.resourceLimits = launch.resourceLimits;
	return invocation;
}

/// Identity of every field used to spawn, excluding descriptors allocated per
/// child and stdio set by the process owner.
string invocationIdentity(ref SpawnInvocation launch)
{
	import cydo.foundation.platform.process : nativeProcessEnvironment;
	import cydo.foundation.json : toJson;
	import std.algorithm : sort;

	string configuration(string[] argv, const string[string] env, string cwd)
	{
		string[][] sortedEnv;
		foreach (name; env.keys.sort())
			sortedEnv ~= [name, env[name]];
		return toJson(argv) ~ "\n" ~ toJson(sortedEnv) ~ "\n" ~ toJson(cwd);
	}

	if (!launch.wrapped)
	{
		auto spec = launch.core;
		return "direct\n" ~ configuration(spec.argv, nativeProcessEnvironment(spec), spec.cwd)
			~ "\n" ~ toJson(spec.replaceEnvironment);
	}
	string[][] childEnv;
	if (!launch.recipe.isNull)
		foreach (entry; childEnvironment(launch.recipe.get, launch.core))
			childEnv ~= [entry.name, entry.value];
	return "wrapped\n" ~ configuration(launch.wrapperArgs() ~ launch.core.argv,
		launch.launcherEnv, launch.launcherCwd)
		~ "\n" ~ toJson(launch.bwrapIndex)
		~ "\n" ~ toJson(launch.memoryScopeSlice)
		~ "\n" ~ toJson(launch.requireNonInitParent)
		~ "\n" ~ toJson(launch.resourceLimits)
		~ "\n" ~ toJson(childEnv);
}

package(cydo) struct LoweredInvocation
{
	ProcessSpec process;
	Config config;
	int[] childFds;
	int execStatusFd = -1;
	int bwrapInfoFd = -1;
	string memoryScopeSlice;
	string executable;

	void closeReportPipes()
	{
		version (linux)
		{
			foreach (fd; childFds)
				closeProcessFd(fd);
			if (execStatusFd >= 0)
				closeProcessFd(execStatusFd);
			if (bwrapInfoFd >= 0)
				closeProcessFd(bwrapInfoFd);
		}
	}
}

package(cydo) LoweredInvocation lowerInvocation(SpawnInvocation launch, ProcessStream stdin,
	ProcessStream stdout, ProcessStream stderr, ref SetupPhase phase)
{
	LoweredInvocation result;
	scope (failure) result.closeReportPipes();
	auto core = launch.core;
	core.stdin = stdin;
	core.stdout = stdout;
	if (core.stderr != ProcessStream.otherOutput)
		core.stderr = stderr;
	if (!launch.wrapped)
	{
		result.process = core;
		return result;
	}

	assert(!launch.recipe.isNull || launch.wrapper !is null
		|| (core.env.length == 0 && core.cwd.length == 0 && core.baselineEnv.length == 0
			&& core.driverEnv.length == 0 && !core.replaceEnvironment),
		"SpawnInvocation needs a wrapper to apply the core environment and cwd");
	auto wrapper = launch.wrapperArgs();
	version (linux)
	{
		import std.conv : to;
		import std.path : buildPath, isAbsolute;
		import std.process : ProcessException;

		if (wrapper.length)
		{
			auto executable = resolveSpawnExecutable(wrapper[0]);
			auto checkedPath = isAbsolute(executable) ? executable : buildPath(launch.launcherCwd, executable);
			if (!isExecutableFile(checkedPath))
				throw new ProcessException("Executable file not found: " ~ wrapper[0]);
			wrapper = [executable] ~ wrapper[1 .. $];
		}

		result.memoryScopeSlice = launch.memoryScopeSlice;
		advanceSetupPhase(phase, SetupPhase.execStatusPipe);
		auto execFds = createReportPipe("Create exec status pipe");
		result.execStatusFd = execFds[0];
		result.childFds = [execFds[1]];
		Nullable!int envFd;
		if (!launch.recipe.isNull)
		{
			envFd = createMemoryFile(encodeEnvironment(transferredEnvironment(launch.recipe.get, core)),
				"Create child environment file");
			result.childFds ~= envFd.get;
		}
		if (!launch.bwrapIndex.isNull)
		{
			advanceSetupPhase(phase, SetupPhase.bwrapInfoPipe);
			auto index = launch.bwrapIndex.get + 1;
			auto infoFds = createReportPipe("Create bwrap info pipe");
			result.bwrapInfoFd = infoFds[0];
			result.childFds ~= infoFds[1];
			wrapper = wrapper[0 .. index] ~ ["--info-fd", infoFds[1].to!string] ~ wrapper[index .. $];
		}
		auto command = wrapper
			~ sandboxInitArgs(SandboxInitArgs(Nullable!int(execFds[1]), launch.requireNonInitParent,
				envFd: envFd))
			~ core.argv;
		if (!wrapper.length)
			command[0] = resolveSpawnExecutable(command[0]);
		wrapper = sandboxInitArgs(SandboxInitArgs(keepFds: result.childFds,
			resourceLimits: launch.resourceLimits)) ~ command;
		result.config = Config.inheritFDs;
		result.executable = core.argv[0];
	}
	else
		wrapper ~= core.argv;
	result.process = ProcessSpec(wrapper, launch.launcherEnv, launch.launcherCwd,
		stdin: core.stdin, stdout: core.stdout, stderr: core.stderr);
	return result;
}
