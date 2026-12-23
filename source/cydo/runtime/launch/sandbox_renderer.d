module cydo.runtime.launch.sandbox_renderer;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;

import std.algorithm : canFind, filter, sort, splitter, startsWith;
import std.array : array;
import std.exception : enforce;
import std.file : exists, isDir, isSymlink, mkdirRecurse, tempDir;
import std.logger : tracef;
import std.path : buildPath, dirName, isAbsolute;
import std.process : environment;
import std.typecons : Nullable;

import cydo.foundation.platform.fs : readLink, realPath;

import cydo.foundation.platform.path : existingPathAttributes;
public import cydo.foundation.platform.process : isExecutableFile, resolveExecutablePath;
import cydo.foundation.platform.process : EnvironmentEntry, ProcessSpec;
import cydo.runtime.config : PathMode;
import cydo.runtime.launch.control_directory : prepareControlDirectory;
version (linux) import cydo.runtime.launch.sandbox_materialization : createGitConfigOverlay, createGroupTempFile,
	createPasswdTempFile, emptyFilePath, globalGitConfigSources;
import cydo.runtime.launch.environment : effectiveChildEnvValue,
	isolatedChildHomeBaseline, resolveNativeHistoryProfile, effectiveNativeProfileHome;
import cydo.runtime.launch.sandbox_paths : PathAccess, PlannedSandboxMount, PlannedSandboxSymlink,
	SandboxPathOrigin, SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.sandbox_resolver : cydoBinaryPath;
version (linux) import cydo.runtime.launch.sandbox_resolver : planMounts;
import cydo.runtime.launch.types : RuntimeDirBase, NativeHistoryProfile, NativeHistoryRule,
	NativeProfileSupportGrant, NativeProfileSupportRequirement, NativeProfileSupportScope, LaunchIsolation,
	LinuxLaunchRecipe, LaunchArtifacts, LaunchLease, ProcessLaunch, ResolvedSandbox;
version (unittest) import cydo.runtime.launch.types : testLaunch;

/// Look up an env value from the prepared launch environment, falling back to
/// the backend process environment when the sandbox did not override it.
string effectiveEnvValue(const string[string] env, string key, string fallback = "")
{
	import cydo.foundation.platform.process : processEnvironmentKey;

	if (auto value = processEnvironmentKey(env, key) in env)
		return *value;
	return environment.get(key, fallback);
}

/// Return directories that must be mounted for an executable path.
/// Includes both the requested path's directory and the final symlink target's
/// directory when they differ.
string[] executableMountPaths(string executablePath)
{
	if (executablePath.length == 0)
		return null;

	string[] mounts;
	bool[string] seen;

	void addMount(string path)
	{
		if (path.length == 0)
			return;
		if (path in seen)
			return;
		seen[path] = true;
		mounts ~= path;
	}

	addMount(dirName(executablePath));
	// Resolve to the physical location: symlink chains with relative targets
	// (e.g. npm's bin/codex -> ../lib/node_modules/.../codex.js) would
	// otherwise yield a '..' spelling, which path registration rejects.
	auto resolved = realPath(executablePath);
	if (resolved != executablePath)
		addMount(dirName(resolved));
	return mounts;
}

/// Prepare command resources before handing the launch to a process owner.
LaunchLease prepareCommandLaunch(ref ResolvedSandbox sandbox, string workDir,
	lazy string prefixTempDir = tempDir())
{
	auto launch = new ProcessLaunch(ResolvedSandbox.init, ResolvedSandbox.init,
		NativeHistoryRule.init, NativeHistoryProfile.init, childSpec(sandbox, workDir),
		launchIsolation(sandbox), null, null, null);
	return renderLaunch(launch, sandbox, prefixTempDir);
}

private LaunchIsolation launchIsolation(const ref ResolvedSandbox sandbox)
{
	version (linux)
		return sandbox.useBwrap ? LaunchIsolation.bubblewrap : LaunchIsolation.disabledByConfig;
	else
		return LaunchIsolation.windowsNative;
}

/// Render the recipe into the launch's own files and hand out its first lease.
private LaunchLease renderLaunch(ProcessLaunch launch, ref ResolvedSandbox sandbox,
	lazy string prefixTempDir)
{
	auto lease = launch.firstLease();
	scope (failure) lease.release();
	launch.recipe = prepareLinuxRecipe(sandbox, launch.artifacts, prefixTempDir);
	assert(launch.isolation != LaunchIsolation.bubblewrap || launch.recipe.bwrapArgs.length);
	return lease;
}

version (linux) version (unittest)
string[] buildCommandPrefix(LaunchArtifacts artifacts, ref ResolvedSandbox sandbox, string workDir)
{
	auto core = childSpec(sandbox, workDir);
	auto recipe = prepareLinuxRecipe(sandbox, artifacts);
	return renderWrapper(recipe, core) ~ sandboxInitArgs(SandboxInitArgs.init);
}

struct ProcessResourceLimits
{
	ulong addressSpace, cpuSeconds, fileSize;
}

struct SandboxInitArgs
{
	Nullable!int execStatusFd;
	bool requireNonInitParent;
	int[] keepFds;
	ProcessResourceLimits resourceLimits;
	Nullable!int envFd;
}

string[] sandboxInitArgs(SandboxInitArgs options)
{
	version (linux)
	{
		import std.conv : to;
		import cydo.foundation.process : inheritedOpenFileSoftLimit;

		string[] args = [cydoBinaryPath, "sandbox-init"];
		if (!options.execStatusFd.isNull)
			args ~= ["--exec-status-fd", options.execStatusFd.get.to!string];
		if (options.requireNonInitParent)
			args ~= "--require-non-init-parent";
		if (!options.envFd.isNull)
			args ~= ["--env-fd", options.envFd.get.to!string];
		foreach (fd; options.keepFds)
			args ~= ["--keep-fd", fd.to!string];
		if (options.resourceLimits.addressSpace)
			args ~= ["--address-space-limit", options.resourceLimits.addressSpace.to!string];
		if (options.resourceLimits.cpuSeconds)
			args ~= ["--cpu-time-limit", options.resourceLimits.cpuSeconds.to!string];
		if (options.resourceLimits.fileSize)
			args ~= ["--file-size-limit", options.resourceLimits.fileSize.to!string];
		return args ~ ["--open-file-limit", inheritedOpenFileSoftLimit().to!string, "--"];
	}
	else
		return null;
}

version (linux)
private string[] buildScopePrefix(const ref ResolvedSandbox sandbox)
{
	import cydo.runtime.launch.agent_scope : agentScopePrefix;

	return agentScopePrefix(sandbox);
}

private EnvironmentEntry[] isolatedLaunchEnvironment()
{
	EnvironmentEntry[] entries = [EnvironmentEntry("HOME", isolatedChildHomeBaseline())];
	auto nixPath = environment.get("NIX_PATH", "");
	if (nixPath.length > 0)
		entries ~= EnvironmentEntry("NIX_PATH", nixPath);
	return entries;
}

private ProcessSpec childSpec(ref ResolvedSandbox sandbox, string workDir)
{
	auto spec = ProcessSpec(env: sandbox.env, cwd: workDir,
		replaceEnvironment: sandbox.isolate_environment, driverEnv: sandbox.driverEnv);
	if (spec.replaceEnvironment)
		spec.baselineEnv = isolatedLaunchEnvironment();
	return spec;
}

package(cydo.runtime.launch) LinuxLaunchRecipe prepareLinuxRecipe(ref ResolvedSandbox sandbox,
	LaunchArtifacts artifacts,
	lazy string prefixTempDir = tempDir())
{
	version (linux)
		return materializeLinuxRecipe(sandbox, artifacts, resolveNixCurrentSystem(), prefixTempDir);
	else
	{
		assert(!sandbox.useBwrap);
		return LinuxLaunchRecipe.init;
	}
}

version (linux)
private LinuxLaunchRecipe materializeLinuxRecipe(ref ResolvedSandbox sandbox, LaunchArtifacts artifacts,
	string currentSystem, lazy string prefixTempDir = tempDir())
{
	LinuxLaunchRecipe recipe;
	recipe.scopeArgs = buildScopePrefix(sandbox);
	if (!sandbox.useBwrap)
		return recipe;

	string[] args;

	args ~= findBwrap(sandbox.bwrapCandidates.isNull
		? systemBwrapCandidates() : sandbox.bwrapCandidates.get);

	// Process isolation — gated on sandbox.isolate_processes
	if (sandbox.isolate_processes)
	{
		args ~= [
			"--unshare-ipc",
			"--unshare-pid",
			"--as-pid-1",
			"--unshare-uts",
			"--unshare-cgroup",
		];
	}

	args ~= "--share-net";
	args ~= "--die-with-parent";

	// A read-only parent mount still permits connecting to Unix sockets.
	auto controlDir = prepareControlDirectory(sandbox.runtimeBase);
	string gitOverlay;
	if (sandbox.isolate_filesystem)
	{
		// Restricted mode: selective bind mounts

		// Host content and symlinks the renderer always provides; planned
		// together with the registry so that every mount lands at its
		// physical path.
		PlannedSandboxSymlink[] builtinSymlinks;
		PathMode[string] builtinMounts;
		PlannedSandboxMount sharedTmpBind;

		// Pseudo-filesystems
		args ~= ["--dev", "/dev"];
		args ~= ["--proc", "/proc"];
		if (sandbox.sharedTmpPath.length > 0)
		{
			args ~= ["--bind", sandbox.sharedTmpPath, "/tmp"];
			sharedTmpBind = PlannedSandboxMount(realPath(sandbox.sharedTmpPath), "/tmp", PathMode.rw);
		}
		else
			args ~= ["--tmpfs", "/tmp"];

		if (currentSystem.length > 0)
		{
			// NixOS: mount nix store, system binaries, and minimal /etc + /run
			// entries needed for DNS, TLS, and bwrap-wrapped binaries.
			static immutable nixPaths = [
				"/nix",
				"/bin",
				"/lib64",
				"/usr/bin",
				"/etc/nix",
				"/etc/static/nix",
				"/etc/resolv.conf",
				"/etc/ssl",
				"/etc/static/ssl",
				"/run/wrappers",
			];
			foreach (p; nixPaths)
				if (exists(p))
					builtinMounts[p] = PathMode.ro;

			args ~= ["--tmpfs", "/run"];
			builtinSymlinks ~= PlannedSandboxSymlink("/run/current-system", currentSystem);
		}
		else
		{
			// non-NixOS: bind-mount system directories so dynamically linked
			// binaries can find shared libraries, the ELF interpreter (ld-linux),
			// DNS resolver (systemd-resolved socket in /run), and CA certificates
			foreach (p; ["/run", "/etc", "/usr"])
				if (exists(p))
					builtinMounts[p] = PathMode.ro;
			if (exists("/lib64") && isSymlink("/lib64"))
				builtinSymlinks ~= PlannedSandboxSymlink("/lib64", readLink("/lib64"));
			else if (exists("/lib64"))
				builtinMounts["/lib64"] = PathMode.ro;
			if (exists("/lib") && isSymlink("/lib"))
				builtinSymlinks ~= PlannedSandboxSymlink("/lib", readLink("/lib"));
			else if (exists("/lib") && !exists("/lib64"))
				builtinMounts["/lib"] = PathMode.ro;
		}

		// Cgroup filesystem
		if (exists("/sys/fs/cgroup"))
			builtinMounts["/sys/fs/cgroup"] = PathMode.rw;

		auto gitSources = globalGitConfigSources(sandbox);
		auto plan = planMounts(sandbox.paths, builtinMounts, builtinSymlinks,
			controlDir, sharedTmpBind, null, gitSources);

		// An empty_dir is populated with child mounts before being made
		// read-only. An empty_file remains a leaf.
		foreach (entry; plan.mounts)
		{
			final switch (entry.mode)
			{
				case PathMode.ro:
					args ~= ["--ro-bind", entry.source, entry.destination];
					break;
				case PathMode.rw:
				case PathMode.always_rw:
					args ~= ["--bind", entry.source, entry.destination];
					break;
				case PathMode.dev:
					args ~= ["--dev-bind", entry.source, entry.destination];
					break;
				case PathMode.tmpfs:
				case PathMode.empty_dir:
					args ~= ["--tmpfs", entry.destination];
					break;
				case PathMode.empty_file:
					args ~= ["--ro-bind", emptyFilePath(sandbox.runtimeBase), entry.destination];
					break;
			}
		}

		// Planned mount destinations are physical paths, which never traverse
		// these symlinks, so creating them after all mounts is order-safe.
		foreach (symlink; plan.symlinks)
			args ~= ["--symlink", symlink.target, symlink.location];

		// /etc/passwd injection
		auto passwdTmp = createPasswdTempFile(sandbox.accountDir, prefixTempDir);
		if (passwdTmp.length > 0)
		{
			artifacts.adopt(passwdTmp);
			args ~= ["--ro-bind", passwdTmp, "/etc/passwd"];
		}

		// /etc/group injection
		auto groupTmp = createGroupTempFile(sandbox.accountDir, prefixTempDir);
		if (groupTmp.length > 0)
		{
			artifacts.adopt(groupTmp);
			args ~= ["--ro-bind", groupTmp, "/etc/group"];
		}

		gitOverlay = createGitConfigOverlay(sandbox.runtimeBase, plan.visibleDefaultReadPaths,
			sandbox.gitName, sandbox.gitEmail);
		artifacts.adopt(gitOverlay);
		args ~= ["--ro-bind", gitOverlay, gitOverlay];

		foreach_reverse (entry; plan.mounts)
			if (entry.mode == PathMode.empty_dir)
				args ~= ["--remount-ro", entry.destination];
	}
	else
	{
		// Unrestricted filesystem: --dev-bind / / gives the child full host
		// filesystem access including device nodes, /proc, etc.
		// bwrap always creates a mount namespace, so this is required.
		args ~= ["--dev-bind", "/", "/"];
		auto destination = realPath(controlDir);
		args ~= ["--tmpfs", destination, "--remount-ro", destination];
	}

	recipe.bwrapArgs = args;
	recipe.gitOverlay = gitOverlay;
	return recipe;
}

version (linux)
private string[] renderSandbox(const ref LinuxLaunchRecipe recipe, ref const ProcessSpec child)
{
	if (recipe.bwrapArgs.length == 0)
		return buildEnvPrefix(child);

	string[] args = recipe.bwrapArgs.dup;
	if (child.replaceEnvironment)
		args ~= "--clearenv";
	if (child.cwd.length > 0)
		args ~= ["--chdir", child.cwd];
	return args ~ "--";
}

/// The child's configured variables, in order; later entries win.
package(cydo.runtime.launch) EnvironmentEntry[] childEnvironment(const ref LinuxLaunchRecipe recipe,
	ref const ProcessSpec child)
{
	EnvironmentEntry[] entries;
	if (child.replaceEnvironment)
		entries ~= child.baselineEnv;
	foreach (name; child.env.keys.sort())
		entries ~= EnvironmentEntry(name, child.env[name]);
	if (recipe.gitOverlay.length > 0)
		entries ~= EnvironmentEntry("GIT_CONFIG_GLOBAL", recipe.gitOverlay);
	entries ~= child.driverEnv;
	return entries;
}

/// The variables sandbox-init sets for the child. They are passed through a
/// descriptor to keep their values off command lines.
package(cydo.runtime.launch) EnvironmentEntry[] transferredEnvironment(const ref LinuxLaunchRecipe recipe,
	ref const ProcessSpec child)
{
	auto entries = childEnvironment(recipe, child);
	// PWD entries are not passed on under bwrap, because bwrap sets PWD itself.
	if (recipe.bwrapArgs.length > 0)
		entries = entries.filter!(entry => entry.name != "PWD").array;
	return entries;
}

package(cydo.runtime.launch) string[] renderWrapper(const ref LinuxLaunchRecipe recipe,
	ref const ProcessSpec child)
{
	version (linux)
		return recipe.scopeArgs ~ renderSandbox(recipe, child);
	else
		throw new Exception("Linux launch wrapper is unsupported on Windows");
}

version (linux) version (unittest)
private string[] buildSandboxPrefix(LaunchArtifacts artifacts, ref ResolvedSandbox sandbox, string workDir,
	string currentSystem, lazy string prefixTempDir = tempDir())
{
	auto core = childSpec(sandbox, workDir);
	auto recipe = materializeLinuxRecipe(sandbox, artifacts, currentSystem, prefixTempDir);
	return renderSandbox(recipe, core);
}

package(cydo.runtime.launch) ProcessSpec resolvedProcessSpec(ProcessLaunch launch, string[] argv)
{
	auto core = launch.core;
	core.argv = argv;
	return core;
}

/// The argv a launch renders to, for tests of the renderer's output.
version (unittest)
package(cydo) string[] commandPrefixForTest(ProcessLaunch launch, bool scoped = true)
{
	version (linux)
		if (launch.isolation != LaunchIsolation.windowsNative)
		{
			auto prefix = scoped ? renderWrapper(launch.recipe, launch.core)
				: renderSandbox(launch.recipe, launch.core);
			return prefix ~ sandboxInitArgs(SandboxInitArgs.init) ~ launch.core.argv;
		}
	return launch.core.argv;
}

/// The variables sandbox-init sets for a launch's command.
version (linux) version (unittest)
package(cydo) EnvironmentEntry[] childEnvironmentForTest(ProcessLaunch launch)
{
	return transferredEnvironment(launch.recipe, launch.core);
}

version (linux) version (unittest)
package(cydo) string[] wrapperForTest(ProcessLaunch launch)
{
	return renderWrapper(launch.recipe, launch.core);
}

/// Materialize a reusable process launch from a resolved sandbox and cwd.
LaunchLease prepareProcessLaunch(ResolvedSandbox sandbox,
	const ref NativeHistoryRule rule, const ref NativeHistoryProfile profile,
	string workDir, string executable = "", string prefixTempDir = null)
{
	auto evaluatedProfile = resolveNativeHistoryProfile(sandbox, rule);
	enforce(profile.driver == rule.driver,
		"Native history profile driver does not match its launch rule");
	enforce(profile == evaluatedProfile,
		"Native history profile does not match the rendered launch sandbox");
	return materializeProcessLaunch(sandbox, rule, profile, workDir, executable, prefixTempDir);
}

private:

LaunchLease materializeProcessLaunch(ResolvedSandbox sandbox,
	const ref NativeHistoryRule rule, const ref NativeHistoryProfile profile,
	string workDir, string executable, string prefixTempDir)
{
	auto preProfile = sandbox;
	preProfile.env = sandbox.env.dup;
	auto materialized = preProfile;
	materialized.env = preProfile.env.dup;

	materializeNativeHistoryProfile(materialized, rule, profile);
	auto core = childSpec(materialized, workDir);
	version (Windows) auto executablePath = resolveExecutablePath(executable, core);
	else auto executablePath = resolveExecutablePath(executable, materialized.env);
	auto launch = new ProcessLaunch(preProfile, materialized,
		NativeHistoryRule(rule.driver, rule.profileEnvName, rule.homeRelativeDefault,
			rule.homeSupportRequirements.dup),
		profile, core, launchIsolation(materialized), executable, executablePath, prefixTempDir);
	return renderLaunch(launch, materialized, prefixTempDir.length ? prefixTempDir : tempDir());
}

void materializeNativeHistoryProfile(ref ResolvedSandbox sandbox,
	const ref NativeHistoryRule rule, const ref NativeHistoryProfile profile)
{
	enforce(profile.root.length > 0 && isAbsolute(profile.root),
		"Native history launch profile root must be an absolute directory: "
		~ profile.root);
	mkdirRecurse(profile.root);
	import cydo.foundation.platform.fs : pathIsDirectory;

	enforce(pathIsDirectory(profile.root),
		"Native history launch profile root is not a directory: " ~ profile.root);
	sandbox.paths.require(profile.root, PathAccess.rw,
		SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
			rule.profileEnvName, "native history profile root"));
	auto rootView = sandbox.paths.exact(profile.root);
	enforce(!rootView.isNull && (rootView.get.effectiveMode == PathMode.rw
		|| rootView.get.effectiveMode == PathMode.always_rw
		|| rootView.get.effectiveMode == PathMode.dev),
		"Native history launch profile root is capped read-only by sandbox configuration: "
		~ profile.root);

	version (Windows) auto home = effectiveNativeProfileHome(sandbox);
	else auto home = effectiveChildEnvValue(sandbox, "HOME").value;
	foreach (requirement; rule.homeSupportRequirements)
	{
		if (profile.rootFromEnv && requirement.scope_ == NativeProfileSupportScope.defaultProfileOnly)
			continue;
		auto path = buildPath(home, requirement.homeRelativePath);
		auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
			rule.profileEnvName, requirement.purpose);
		final switch (requirement.grant)
		{
		case NativeProfileSupportGrant.exact:
			sandbox.paths.require(path, requirement.access, origin);
			break;
		case NativeProfileSupportGrant.readVisibleIfPresent:
			enforce(requirement.access == PathAccess.ro, "Read-visible home support paths require read-only access");
			if (existingPathAttributes(path) != 0)
				sandbox.paths.requireReadVisible(path, origin);
			break;
		}
	}
}

/// Build an env-based command prefix for non-bwrap mode.
version (linux)
private string[] buildEnvPrefix(ref const ProcessSpec child)
{
	bool hasWorkDir = child.cwd.length > 0;

	if (!child.replaceEnvironment && !hasWorkDir)
		return null;

	string[] args = ["env"];

	if (child.replaceEnvironment)
		args ~= "-i";

	if (hasWorkDir)
		args ~= ["-C", child.cwd];

	return args;
}

version (linux)
private string[] systemBwrapCandidates()
{
	string[] candidates = ["/run/wrappers/bin/bwrap", "/usr/bin/bwrap"];
	foreach (dir; environment.get("PATH", "").splitter(':'))
		candidates ~= buildPath(dir, "bwrap");
	return candidates;
}

/// Find the bwrap binary.
version (linux)
package(cydo.runtime.launch) string findBwrap(string[] candidates = systemBwrapCandidates())
{
	foreach (candidate; candidates)
		if (exists(candidate))
			return candidate;

	throw new Exception("bubblewrap (bwrap) is required for process/filesystem "
		~ "sandboxing of spawned agents, which is enabled by default, but the "
		~ "bwrap binary was not found. Looked in "
		~ "/run/wrappers/bin/bwrap, /usr/bin/bwrap, and the backend PATH. "
		~ "Install bubblewrap using your distribution's package manager.");
}

version (linux) unittest
{
	bool thrown;
	try
		findBwrap([]);
	catch (Exception e)
	{
		thrown = true;
		assert(e.msg.canFind("bwrap"), e.msg);
		assert(e.msg.canFind("bubblewrap"), e.msg);
	}
	assert(thrown);
}

/// Resolve /run/current-system symlink target (NixOS).
version (linux)
string resolveNixCurrentSystem()
{
	enum path = "/run/current-system";
	if (exists(path) && isSymlink(path))
	{
		try
			return readLink(path);
		catch (Exception e)
		{
			tracef("nixCurrentSystem: readLink failed: %s", e.msg);
			return "";
		}
	}
	return "";
}

version (linux):

version (unittest) private NativeHistoryRule rendererTestNativeHistoryRule()
{
	import cydo.runtime.config : AgentDriver;

	return NativeHistoryRule(AgentDriver.codex,
		"CYDO_TEST_NATIVE_HISTORY_ROOT", ".cydo-test", null);
}

version (unittest) private NativeHistoryProfile rendererTestNativeHistoryProfile(
	ref ResolvedSandbox sandbox, const ref NativeHistoryRule rule, string root)
{
	if ("HOME" !in sandbox.env)
		sandbox.env["HOME"] = "/tmp";
	sandbox.env[rule.profileEnvName] = root;
	return resolveNativeHistoryProfile(sandbox, rule);
}

version (unittest) private size_t rendererSequenceIndex(const string[] args,
	const string[] sequence)
{
	foreach (i; 0 .. args.length)
		if (i + sequence.length <= args.length
			&& args[i .. i + sequence.length] == sequence)
			return i;
	assert(false, "argument sequence not found");
}

version (unittest) private size_t rendererSequenceCount(const string[] args,
	const string[] sequence)
{
	size_t count;
	foreach (i; 0 .. args.length)
		if (i + sequence.length <= args.length
			&& args[i .. i + sequence.length] == sequence)
			++count;
	return count;
}

version (unittest) private ScopedEnv rendererTestGitEnv(string home = null)
{
	return ScopedEnv(["HOME": home, "XDG_CONFIG_HOME": null, "GIT_CONFIG_GLOBAL": null]);
}

version (unittest)
private string[] expectedLinuxSandboxInitArgv()
{
	import std.conv : to;
	import std.file : thisExePath;
	import cydo.foundation.process : inheritedOpenFileSoftLimit;

	return [thisExePath(), "sandbox-init", "--open-file-limit",
		inheritedOpenFileSoftLimit().to!string, "--"];
}

@("Linux plain launch preserves the sandbox-init argv and optional cwd")
unittest
{
	ResolvedSandbox sandbox;
	auto initArgv = expectedLinuxSandboxInitArgv();
	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	assert(buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "") == initArgv);
	assert(buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "/tmp/task with spaces")
		== ["env", "-C", "/tmp/task with spaces"] ~ initArgv);
}

@("Linux isolated env launch places HOME and NIX_PATH before the HOME override")
unittest
{
	auto backendEnv = ScopedEnv(["HOME": "/tmp/backend home", "NIX_PATH": "nixpkgs=/tmp/nixpkgs"]);
	ResolvedSandbox sandbox;
	sandbox.isolate_environment = true;
	sandbox.env["HOME"] = "/tmp/agent home";

	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	assert(buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "/tmp/task with spaces") == [
		"env", "-i", "-C", "/tmp/task with spaces",
	] ~ expectedLinuxSandboxInitArgv());
	auto launchLease = prepareCommandLaunch(sandbox, "/tmp/task with spaces");
	scope (exit) launchLease.release();
	assert(childEnvironmentForTest(launchLease.launch) == [
		EnvironmentEntry("HOME", "/tmp/backend home"),
		EnvironmentEntry("NIX_PATH", "nixpkgs=/tmp/nixpkgs"),
		EnvironmentEntry("HOME", "/tmp/agent home"),
	]);
}

@("Linux bwrap launch preserves process isolation, environment and cwd argv")
unittest
{
	import std.file : write;

	auto scratch = TestDir("bwrap-argv");
	auto backendEnv = ScopedEnv(["HOME": null, "NIX_PATH": "nixpkgs=/tmp/nixpkgs"]);
	auto bwrap = buildPath(scratch.path, "bwrap");
	write(bwrap, "");
	auto control = buildPath(realPath(scratch.path), "cydo", "control");
	ResolvedSandbox sandbox;
	sandbox.isolate_processes = true;
	sandbox.isolate_environment = true;
	sandbox.bwrapCandidates = [bwrap];
	sandbox.runtimeBase = RuntimeDirBase(scratch.path, "cydo");
	sandbox.env["TOKEN"] = "value with spaces=and equals";

	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	assert(buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "/tmp/task with spaces") == [
		bwrap, "--unshare-ipc", "--unshare-pid", "--as-pid-1", "--unshare-uts", "--unshare-cgroup",
		"--share-net", "--die-with-parent", "--dev-bind", "/", "/",
		"--tmpfs", control, "--remount-ro", control,
		"--clearenv", "--chdir", "/tmp/task with spaces", "--",
	] ~ expectedLinuxSandboxInitArgv());
	auto launchLease = prepareCommandLaunch(sandbox, "/tmp/task with spaces");
	scope (exit) launchLease.release();
	assert(childEnvironmentForTest(launchLease.launch) == [
		EnvironmentEntry("HOME", "/tmp"),
		EnvironmentEntry("NIX_PATH", "nixpkgs=/tmp/nixpkgs"),
		EnvironmentEntry("TOKEN", "value with spaces=and equals"),
	]);
}

unittest
{
	import std.file : exists, rmdirRecurse;

	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = false;
	sandbox.isolate_processes = false;
	sandbox.isolate_environment = false;
	sandbox.env["CYDO_TEST_TOKEN"] = "value";
	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto profileRoot = buildPath(scratch.path, "profile");
	auto rule = rendererTestNativeHistoryRule();
	auto profile = rendererTestNativeHistoryProfile(sandbox, rule, profileRoot);

	auto originalEnv = sandbox.env.dup;
	auto originalPaths = sandbox.paths.snapshot;
	auto launchLease = prepareProcessLaunch(sandbox, rule, profile, "/tmp/cydo-launch");
	scope (exit) launchLease.release();
	auto launch = launchLease.launch;
	assert(launch.workDir == "/tmp/cydo-launch");
	assert(commandPrefixForTest(launch)[0 .. 3] == ["env", "-C", "/tmp/cydo-launch"]);
	assert(childEnvironmentForTest(launch).canFind(EnvironmentEntry("CYDO_TEST_TOKEN", "value")));
	assert(childEnvironmentForTest(launch).canFind(
		EnvironmentEntry("CYDO_TEST_NATIVE_HISTORY_ROOT", profileRoot)));

	assert(sandbox.env == originalEnv && sandbox.paths.snapshot == originalPaths);
	assert(launch.artifacts.files.length == 0);
}

unittest
{
	import std.algorithm : canFind;
	import std.file : exists, mkdirRecurse, remove, symlink, write;
	import std.path : buildPath;
	import cydo.runtime.config : AgentDriver;

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto root = scratch.path;
	auto fakeBwrap = buildPath(root, "bwrap");
	auto home = buildPath(root, "home");
	auto defaultRoot = buildPath(home, ".claude");
	auto relocatedRoot = buildPath(root, "claude-profile");
	auto symlinkRoot = buildPath(root, "claude-link");
	auto stateFile = buildPath(home, ".claude.json");
	auto dataDir = buildPath(home, ".local", "share", "claude");
	mkdirRecurse(dataDir);
	write(fakeBwrap, "");
	write(stateFile, "{}");

	auto rule = NativeHistoryRule(
		AgentDriver.claude,
		"CLAUDE_CONFIG_DIR",
		".claude",
		[
			NativeProfileSupportRequirement(".claude.json", PathAccess.rw,
				"Claude state file", NativeProfileSupportScope.defaultProfileOnly),
			NativeProfileSupportRequirement(".local/share/claude", PathAccess.ro,
				"Claude data directory"),
		],
	);
	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.bwrapCandidates = [fakeBwrap];
	sandbox.isolate_filesystem = true;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.env["HOME"] = home;
	auto scopedEnv = ScopedEnv(["CLAUDE_CONFIG_DIR": null]);
	symlink(defaultRoot, symlinkRoot);
	foreach (configuredRoot; [null, relocatedRoot, defaultRoot, symlinkRoot])
	{
		if (configuredRoot !is null)
			sandbox.env["CLAUDE_CONFIG_DIR"] = configuredRoot;
		auto expectedRoot = configuredRoot is null ? defaultRoot : configuredRoot;
		auto profile = resolveNativeHistoryProfile(sandbox, rule);
		assert(profile.root == expectedRoot);
		assert(profile.rootFromEnv == (configuredRoot !is null));

		auto launchLease = prepareProcessLaunch(sandbox, rule, profile, "");
		scope (exit) launchLease.release();
		auto launch = launchLease.launch;
		assert(launch.nativeHistoryProfile == profile);
		assert(exists(expectedRoot));
		assert(launch.preProfileSandbox.paths.exact(expectedRoot).isNull);
		auto rootView = launch.sandbox.paths.exact(expectedRoot).get;
		assert(rootView.requirement.get.access == PathAccess.rw);
		assert(rootView.effectiveMode == PathMode.rw);
		auto dataView = launch.sandbox.paths.exact(dataDir).get;
		assert(dataView.requirement.get.access == PathAccess.ro);
		assert(dataView.effectiveMode == PathMode.ro);
		auto stateView = launch.sandbox.paths.exact(stateFile);
		if (configuredRoot is null)
		{
			assert(stateView.get.requirement.get.access == PathAccess.rw);
			assert(stateView.get.effectiveMode == PathMode.rw);
		}
		else
			assert(stateView.isNull);
		auto bindRoot = configuredRoot == symlinkRoot ? defaultRoot : expectedRoot;
		assert(commandPrefixForTest(launch).canFind(["--bind", bindRoot, bindRoot]));
		assert(commandPrefixForTest(launch).canFind(["--bind", stateFile, stateFile])
			== (configuredRoot is null));
		assert(commandPrefixForTest(launch).canFind(["--ro-bind", dataDir, dataDir]));
	}
}

unittest
{
	import std.algorithm : canFind;
	import cydo.runtime.config : AgentDriver;

	auto sandboxRuntime = TestDir("rt");
	auto gitEnv = rendererTestGitEnv();
	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = true;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.env["HOME"] = "/tmp/cydo-native-history-invalid-home";
	sandbox.env["CODEX_HOME"] = "cydo-native-history-relative-root";
	auto rule = NativeHistoryRule(AgentDriver.codex, "CODEX_HOME", ".codex", null);
	auto profile = NativeHistoryProfile(AgentDriver.codex,
		"cydo-native-history-relative-root");
	bool thrown;
	try
		prepareProcessLaunch(sandbox, rule, profile, "");
	catch (Exception e)
	{
		thrown = true;
		assert(e.msg.canFind("CODEX_HOME"), e.msg);
	}
	assert(thrown);
}

unittest
{
	import std.exception : assertThrown;
	import std.file : SpanMode, dirEntries, exists, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath;
	import std.process : environment;
	import cydo.runtime.config : AgentDriver;

	auto scratch = TestDir("sr");
	auto root = scratch.path;
	auto fakeBwrap = buildPath(root, "bwrap");
	auto prefixTempDir = buildPath(root, "prefix-temps");
	auto home = buildPath(root, "home");
	auto readOnlyWorktree = buildPath(root, "read-only-worktree");
	mkdirRecurse(prefixTempDir);
	mkdirRecurse(home);
	mkdirRecurse(readOnlyWorktree);
	write(fakeBwrap, "");
	auto gitEnv = rendererTestGitEnv(home);

	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.bwrapCandidates = [fakeBwrap];
	sandbox.isolate_filesystem = true;
	sandbox.gitName = "profile rejection";
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.env["HOME"] = home;
	sandbox.env["CODEX_HOME"] = readOnlyWorktree;
	sandbox.paths.set(readOnlyWorktree, PathMode.rw,
		SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
			"task checkout", "configured writable checkout"));
	sandbox.paths.restrictExactToReadOnly(readOnlyWorktree,
		SandboxPathOrigin(SandboxPathOriginKind.exactReadOnly,
			"task checkout", "read-only active worktree"));
	auto rule = NativeHistoryRule(AgentDriver.codex, "CODEX_HOME", ".codex", null);
	auto profile = resolveNativeHistoryProfile(sandbox, rule);

	bool rejected;
	try
		prepareProcessLaunch(sandbox, rule, profile, "", "", prefixTempDir);
	catch (Exception e)
	{
		rejected = true;
		assert(e.msg.canFind("capped read-only"), e.msg);
	}
	assert(rejected);
	foreach (entry; dirEntries(prefixTempDir, SpanMode.shallow))
		assert(false, "profile writability rejection created prefix temp file: " ~ entry.name);
}

unittest // Clean up prefix and overlay files when writing the overlay fails.
{
	import core.stdc.errno : EFBIG;
	import core.sys.posix.signal : SIG_IGN, SIGXFSZ, sigaction, sigaction_t, sigemptyset;
	import core.sys.posix.sys.resource : RLIMIT_FSIZE, getrlimit, rlimit, setrlimit;
	import cydo.foundation.platform.watcher : BatchWatcher, WatchEvents, WatchId;
	import std.array : replicate;
	import std.exception : ErrnoException, collectException, errnoEnforce;
	import cydo.runtime.launch.sandbox_materialization : runtimeDir;
	import std.file : SpanMode, dirEntries, exists, mkdirRecurse, write;
	import std.path : buildPath;
	import cydo.runtime.config : AgentDriver;

	auto scratch = TestDir("sr");
	auto root = scratch.path;
	auto etc = scratch.sub("etc");
	write(buildPath(etc, "passwd"), "cydo-u5:x:1:1::/:/bin/sh\n");
	auto fakeBwrap = buildPath(root, "bwrap");
	auto prefixTempDir = buildPath(root, "prefix-temps");
	auto hostHome = buildPath(root, "host-home");
	auto childHome = buildPath(root, "child-home");
	auto profileRoot = buildPath(root, "profile");
	auto retainedTemp = buildPath(root, "retained-temp");
	mkdirRecurse(prefixTempDir);
	mkdirRecurse(childHome);
	write(fakeBwrap, "");
	write(retainedTemp, "retained");
	auto siblingLease = testLaunch();
	scope (exit) siblingLease.release();
	siblingLease.launch.artifacts.adopt(retainedTemp);

	auto gitEnv = rendererTestGitEnv(hostHome);
	auto env = ScopedEnv(["USER": "cydo-u5"]);

	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.accountDir = etc;
	sandbox.bwrapCandidates = [fakeBwrap];
	sandbox.isolate_filesystem = true;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.env["HOME"] = childHome;
	sandbox.env["CODEX_HOME"] = profileRoot;
	sandbox.gitName = replicate("a", 8192);
	auto rule = NativeHistoryRule(AgentDriver.codex, "CODEX_HOME", ".codex", null);
	auto profile = resolveNativeHistoryProfile(sandbox, rule);
	// Prepare the control directory before watching for the overlay.
	prepareControlDirectory(sandbox.runtimeBase);
	auto runtime = runtimeDir(sandbox.runtimeBase);

	auto prefixWatch = new BatchWatcher((WatchId, in char[], WatchEvents) {}, () {});
	scope (exit) prefixWatch.close();
	prefixWatch.add(prefixTempDir, WatchEvents.create);
	auto overlayWatch = new BatchWatcher((WatchId, in char[], WatchEvents) {}, () {});
	scope (exit) overlayWatch.close();
	overlayWatch.add(runtime, WatchEvents.create);

	ErrnoException error;
	{
		sigaction_t ignoreSignal, previousSignal;
		ignoreSignal.sa_handler = SIG_IGN;
		sigemptyset(&ignoreSignal.sa_mask);
		errnoEnforce(sigaction(SIGXFSZ, &ignoreSignal, &previousSignal) == 0, "Ignore SIGXFSZ");
		scope (exit)
			errnoEnforce(sigaction(SIGXFSZ, &previousSignal, null) == 0, "Restore SIGXFSZ");

		rlimit previousLimit;
		errnoEnforce(getrlimit(RLIMIT_FSIZE, &previousLimit) == 0, "Read file size limit");
		auto limit = previousLimit;
		limit.rlim_cur = 4096;
		errnoEnforce(setrlimit(RLIMIT_FSIZE, &limit) == 0, "Limit file size for overlay write");
		scope (exit)
			errnoEnforce(setrlimit(RLIMIT_FSIZE, &previousLimit) == 0, "Restore file size limit");

		error = collectException!ErrnoException(
			prepareProcessLaunch(sandbox, rule, profile, "", "", prefixTempDir));
	}

	assert(error !is null, "Expected writing the Git config overlay to fail");
	assert(error.errno == EFBIG && error.msg.canFind(buildPath(runtime, "cydo-gitconfig-")),
		error.msg);
	assert(prefixWatch.pendingBytes() > 0, "Prefix materialization never created a passwd file");
	assert(overlayWatch.pendingBytes() > 0, "Prefix materialization never created a Git config overlay");
	assert(exists(retainedTemp) && siblingLease.launch.artifacts.files == [retainedTemp]);
	foreach (entry; dirEntries(prefixTempDir, SpanMode.shallow))
		assert(false, "failed prefix materialization leaked temp file: " ~ entry.name);
	foreach (entry; dirEntries(runtime, SpanMode.shallow))
		assert(entry.name == buildPath(runtime, "control"),
			"failed prefix materialization leaked runtime file: " ~ entry.name);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import cydo.runtime.config : AgentDriver;

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto root = scratch.path;
	auto firstHome = buildPath(root, "first-home");
	mkdirRecurse(firstHome);

	auto rule = NativeHistoryRule(
		AgentDriver.claude,
		"CLAUDE_CONFIG_DIR",
		".claude",
		[
			NativeProfileSupportRequirement(".claude.json", PathAccess.rw,
				"Claude state file", NativeProfileSupportScope.defaultProfileOnly),
			NativeProfileSupportRequirement(".local/share/claude", PathAccess.ro,
				"Claude data directory"),
		],
	);
	ResolvedSandbox sandbox;
	sandbox.env["HOME"] = firstHome;
	auto sourceProfile = resolveNativeHistoryProfile(sandbox, rule);
	auto sourceLease = prepareProcessLaunch(sandbox, rule, sourceProfile, "");
	scope (exit) sourceLease.release();
	auto source = sourceLease.launch;
	auto oldStateFile = buildPath(firstHome, ".claude.json");
	auto oldDataDir = buildPath(firstHome, ".local", "share", "claude");
	assert(source.preProfileSandbox.paths.exact(sourceProfile.root).isNull);
	assert(source.preProfileSandbox.paths.exact(oldStateFile).isNull);
	assert(source.preProfileSandbox.paths.exact(oldDataDir).isNull);

	assert(source.sandbox.paths.exact(sourceProfile.root).get.effectiveMode == PathMode.rw);
	assert(source.sandbox.paths.exact(oldStateFile).get.effectiveMode == PathMode.rw);
	assert(source.sandbox.paths.exact(oldDataDir).get.effectiveMode == PathMode.ro);
}

unittest
{
	import std.file : mkdirRecurse, write;
	import std.path : buildPath;

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto root = scratch.path;

	auto fakeBwrap = buildPath(root, "bwrap");
	write(fakeBwrap, "");

	auto logicalHostMount = buildPath(root, "logical-host-mount");
	auto logicalSecondHostMount = buildPath(root, "logical-second-host-mount");
	mkdirRecurse(logicalHostMount);
	mkdirRecurse(logicalSecondHostMount);
	string[] plannedMountSubsequence(string[] args, string[] configuredPaths)
	{
		bool isConfiguredPath(string path)
		{
			foreach (configuredPath; configuredPaths)
				if (path == configuredPath)
					return true;
			return false;
		}

		string[] result;
		foreach (i; 0 .. args.length)
		{
			if (args[i] == "--tmpfs" && i + 1 < args.length
				&& isConfiguredPath(args[i + 1]))
				result ~= args[i .. i + 2];
			else if ((args[i] == "--ro-bind" || args[i] == "--bind")
				&& i + 2 < args.length
				&& (isConfiguredPath(args[i + 1])
					|| isConfiguredPath(args[i + 2])))
				result ~= args[i .. i + 3];
		}
		return result;
	}

	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.bwrapCandidates = [fakeBwrap];
	sandbox.isolate_filesystem = true;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.isolate_processes = false;
	sandbox.isolate_environment = false;
	sandbox.env["A"] = "1";
	sandbox.paths.set(logicalHostMount, PathMode.ro,
		SandboxPathOrigin(SandboxPathOriginKind.builtinDefault,
			"derived launch", "logical host mount"));
	sandbox.paths.set(logicalSecondHostMount, PathMode.ro,
		SandboxPathOrigin(SandboxPathOriginKind.builtinDefault,
			"derived launch", "second logical host mount"));

	auto rule = rendererTestNativeHistoryRule();
	auto profile = rendererTestNativeHistoryProfile(sandbox, rule,
		buildPath(root, "profile"));
	auto sourceLease = prepareProcessLaunch(sandbox, rule, profile, "");
	scope (exit) sourceLease.release();
	auto source = sourceLease.launch;

	auto sourcePrefix = commandPrefixForTest(source);
	auto configuredPaths = [logicalHostMount, logicalSecondHostMount];
	auto sourceMounts = plannedMountSubsequence(sourcePrefix, configuredPaths);
	assert(sourceMounts == [
		"--ro-bind", logicalHostMount, logicalHostMount,
		"--ro-bind", logicalSecondHostMount, logicalSecondHostMount,
	]);

	size_t separator = sourcePrefix.length;
	size_t firstMountStart = sourcePrefix.length;
	size_t secondMountStart = sourcePrefix.length;
	foreach (i; 0 .. sourcePrefix.length)
	{
		if (sourcePrefix[i] == "--")
		{
			separator = i;
		}
		else if ((sourcePrefix[i] == "--ro-bind" || sourcePrefix[i] == "--bind")
			&& i + 2 < sourcePrefix.length
			&& sourcePrefix[i + 1] == logicalHostMount
			&& sourcePrefix[i + 2] == logicalHostMount)
			firstMountStart = i;
		else if ((sourcePrefix[i] == "--ro-bind" || sourcePrefix[i] == "--bind")
			&& i + 2 < sourcePrefix.length
			&& sourcePrefix[i + 1] == logicalSecondHostMount
			&& sourcePrefix[i + 2] == logicalSecondHostMount)
			secondMountStart = i;
	}
	assert(separator < sourcePrefix.length);
	assert(firstMountStart < secondMountStart);
	auto divergentFirstPrefix = sourcePrefix[0 .. separator].dup;
	divergentFirstPrefix ~= ["--bind", logicalHostMount, logicalHostMount];
	divergentFirstPrefix ~= sourcePrefix[separator .. $];
	assert(plannedMountSubsequence(divergentFirstPrefix,
		configuredPaths) != sourceMounts);
	auto missingFirstPrefix = sourcePrefix[0 .. firstMountStart].dup;
	missingFirstPrefix ~= sourcePrefix[firstMountStart + 3 .. $];
	assert(plannedMountSubsequence(missingFirstPrefix, configuredPaths) != sourceMounts);
	auto swappedFirstPrefix = sourcePrefix.dup;
	swappedFirstPrefix[firstMountStart .. firstMountStart + 3]
		= sourcePrefix[secondMountStart .. secondMountStart + 3];
	swappedFirstPrefix[secondMountStart .. secondMountStart + 3]
		= sourcePrefix[firstMountStart .. firstMountStart + 3];
	assert(plannedMountSubsequence(swappedFirstPrefix, configuredPaths) != sourceMounts);

	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	auto repeatedSourcePrefix = buildCommandPrefix(prefixLease.launch.artifacts,
		*cast(ResolvedSandbox*) &source.sandbox(), source.workDir);
	assert(plannedMountSubsequence(repeatedSourcePrefix, configuredPaths) == sourceMounts);
}

unittest
{
	import std.file : mkdirRecurse, remove, rmdirRecurse, symlink, write;
	import std.path : buildPath;


	// Paths are added to the sandbox after resolveSandbox (task dir,
	// worktree, git dirs); they must still be mounted at their physical paths
	// with the traversed symlinks recreated, so planning happens at render time.
	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto root = realPath(scratch.path);

	// findBwrap only produces argv[0]; satisfy it in environments without a
	// real bwrap (the Nix build sandbox).
	auto fakeBwrap = buildPath(root, "bwrap");
	write(fakeBwrap, "");

	auto wsRoot = buildPath(root, "ws");
	auto projectDir = buildPath(wsRoot, "project");
	auto hop = buildPath(root, "hop"); // hop → moved
	auto taskDir = buildPath(root, "moved", "tasks", "1");
	auto tasksLink = buildPath(wsRoot, ".cydo", "tasks"); // → hop/tasks
	mkdirRecurse(taskDir);
	mkdirRecurse(projectDir);
	mkdirRecurse(buildPath(wsRoot, ".cydo"));
	symlink("moved", hop);
	symlink(buildPath(hop, "tasks"), tasksLink);

	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.bwrapCandidates = [fakeBwrap];
	sandbox.isolate_filesystem = true;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.isolate_processes = false;
	sandbox.isolate_environment = false;
	sandbox.paths.set(wsRoot, PathMode.ro,
		SandboxPathOrigin(SandboxPathOriginKind.builtinDefault, "renderer test",
			"workspace root"));
	sandbox.paths.set(projectDir, PathMode.rw,
		SandboxPathOrigin(SandboxPathOriginKind.builtinDefault, "renderer test",
			"project"));
	sandbox.paths.set(buildPath(tasksLink, "1"), PathMode.rw,
		SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, "renderer test",
			"task directory"));

	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	auto args = buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "");

	assert(args.canFind(["--ro-bind", wsRoot, wsRoot]));
	assert(args.canFind(["--bind", projectDir, projectDir]));
	assert(args.canFind(["--bind", taskDir, taskDir]));
	assert(!args.canFind(buildPath(tasksLink, "1")));
	// The workspace mount exposes tasksLink itself; only hop is recreated, and
	// only after every mount.
	assert(!args.canFind(["--symlink", buildPath(hop, "tasks"), tasksLink]));
	auto hopIndex = rendererSequenceIndex(args, ["--symlink", "moved", hop]);
	assert(rendererSequenceIndex(args, ["--bind", taskDir, taskDir]) < hopIndex);
}

unittest
{
	import std.file : mkdirRecurse, remove, rmdirRecurse, write;
	import std.process : execute;

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto binDir = scratch.path;
	auto binPath = buildPath(binDir, "cydo-test-exec");
	scope(exit)
	{
		if (exists(binPath))
			remove(binPath);
	}

	write(binPath, "#!/bin/sh\nexit 0\n");
	execute(["chmod", "+x", binPath]);

	ResolvedSandbox sandbox;
	sandbox.env["PATH"] = binDir;

	auto profileRoot = buildPath(binDir, "profile");
	if (exists(profileRoot))
		rmdirRecurse(profileRoot);
	scope (exit)
		if (exists(profileRoot))
			rmdirRecurse(profileRoot);
	auto rule = rendererTestNativeHistoryRule();
	auto profile = rendererTestNativeHistoryProfile(sandbox, rule, profileRoot);
	auto launchLease = prepareProcessLaunch(sandbox, rule, profile, "", "cydo-test-exec");
	scope (exit) launchLease.release();
	auto launch = launchLease.launch;
	assert(launch.executablePath == binPath);
	assert(executableMountPaths(binPath).canFind(binDir));
}

/// Run a command through the lowered launch chain, which sets its environment.
version (linux) version (unittest)
private auto executeLaunch(ProcessLaunch launch, string[] command)
{
	import cydo.foundation.platform.process : inheritReportPipes, ProcessStream;
	import cydo.runtime.launch.invocation : lowerInvocation, SetupPhase, SpawnInvocation,
		TaskSpawnOptions;
	import std.process : execute;

	auto phase = SetupPhase.preparing;
	auto lowered = lowerInvocation(SpawnInvocation.forTask(launch, command,
		TaskSpawnOptions(reportBwrapChild: false)), ProcessStream.inherit, ProcessStream.inherit,
		ProcessStream.inherit, phase);
	scope (exit) lowered.closeReportPipes();
	inheritReportPipes(lowered.childFds);
	return execute(lowered.process.argv, null, lowered.config);
}

version (unittest)
private string resolveTestExecutable(string name)
{
	auto executable = resolveExecutablePath(name, null);
	assert(executable.length, name ~ " is required by the renderer test");
	return executable;
}

version (unittest)
private void registerTestExecutable(ref ResolvedSandbox sandbox, string executable, SandboxPathOrigin origin)
{
	foreach (path; executableMountPaths(executable))
		sandbox.paths.requireReadVisible(path, origin);
}

version (unittest)
private void checkTaskTmpdirRoundTrip(bool isolated, string[] command, string[] executables = null)
{
	import std.file : readText, rmdirRecurse, write;
	import std.process : environment;
	import cydo.runtime.launch.sandbox_materialization : taskTmpAgentPath,
		taskTmpHostPath;

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto root = scratch.path;
	auto sharedTmp = buildPath(root, "shared");
	auto hostTmp = taskTmpHostPath(sharedTmp, 7);
	mkdirRecurse(hostTmp);
	write(buildPath(hostTmp, "input"), "from-host\n");

	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = isolated;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.isolate_processes = false;
	sandbox.isolate_environment = false;
	sandbox.sharedTmpPath = sharedTmp;
	sandbox.env["TMPDIR"] = taskTmpAgentPath(sharedTmp, 7, isolated);
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.agentRequirement,
		"renderer task TMPDIR fixture", "command");
	foreach (executable; executables)
		registerTestExecutable(sandbox, executable, origin);
	auto lease = prepareCommandLaunch(sandbox, "");
	scope (exit) lease.release();

	auto result = executeLaunch(lease.launch, command);
	assert(result.status == 0, result.output);
	assert(result.output == "from-host\n");
	assert(readText(buildPath(hostTmp, "output")) == sandbox.env["TMPDIR"]);
}

unittest // Unsandboxed task TMPDIR round trip.
{
	checkTaskTmpdirRoundTrip(false, ["/bin/sh", "-c",
		"cat \"$TMPDIR/input\" && printf '%s' \"$TMPDIR\" > \"$TMPDIR/output\""]);
}

unittest // Isolated task TMPDIR round trip.
{
	import cydo.foundation.testing : externalTestsEnabled;
	import std.stdio : writeln;

	if (!externalTestsEnabled("real bwrap TMPDIR round trip"))
		return;
	findBwrap();
	auto shell = resolveTestExecutable("bash");
	auto cat = resolveTestExecutable("cat");
	checkTaskTmpdirRoundTrip(true, [shell, "-c",
		"\"$1\" \"$TMPDIR/input\" && printf '%s' \"$TMPDIR\" > \"$TMPDIR/output\"", shell, cat],
		[shell, cat, cydoBinaryPath]);
	writeln("Real bwrap TMPDIR round trip passed");
}

// An executable reached through a symlink with a relative target (npm's
// global-install layout) must resolve to its physical package directory,
// not a '..' spelling, which path registration rejects.
unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, symlink, write;
	import std.process : execute;

	auto scratch = TestDir("sr");
	auto root = scratch.path;

	auto binDir = buildPath(root, "bin");
	auto pkgBinDir = buildPath(root, "lib", "node_modules", "@openai", "codex", "bin");
	mkdirRecurse(binDir);
	mkdirRecurse(pkgBinDir);
	auto script = buildPath(pkgBinDir, "codex.js");
	write(script, "#!/bin/sh\nexit 0\n");
	execute(["chmod", "+x", script]);
	auto link = buildPath(binDir, "codex");
	symlink("../lib/node_modules/@openai/codex/bin/codex.js", link);

	auto mounts = executableMountPaths(link);
	assert(mounts.canFind(binDir));
	assert(mounts.canFind(realPath(pkgBinDir)));
	foreach (mount; mounts)
		assert(!mount.canFind(".."));
}

unittest
{
	import std.file : exists, mkdirRecurse, remove, rmdirRecurse, write;
	import std.path : buildPath;

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto root = scratch.path;

	auto fakeBwrap = buildPath(root, "bwrap");
	write(fakeBwrap, "");

	auto roPath = buildPath(root, "ro");
	auto rwPath = buildPath(root, "rw");
	auto alwaysRwPath = buildPath(root, "always-rw");
	auto tmpfsPath = buildPath(root, "tmpfs");
	auto emptyDirPath_ = buildPath(root, "empty-dir");
	auto emptyFilePath_ = buildPath(root, "empty-file");
	foreach (path; [roPath, rwPath, alwaysRwPath, tmpfsPath, emptyDirPath_])
		mkdirRecurse(path);
	write(emptyFilePath_, "");

	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.bwrapCandidates = [fakeBwrap];
	sandbox.isolate_filesystem = true;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.isolate_processes = false;
	sandbox.isolate_environment = false;
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		"renderer modes", "configured mount");
	sandbox.paths.set(roPath, PathMode.ro, origin);
	sandbox.paths.set(rwPath, PathMode.rw, origin);
	sandbox.paths.set(alwaysRwPath, PathMode.always_rw, origin);
	sandbox.paths.set(tmpfsPath, PathMode.tmpfs, origin);
	sandbox.paths.set(emptyDirPath_, PathMode.empty_dir, origin);
	sandbox.paths.set(emptyFilePath_, PathMode.empty_file, origin);
	auto logicalBefore = sandbox.paths.snapshot;

	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	auto args = buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "");
	auto repeatedArgs = buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "");
	assert(args.canFind(["--ro-bind", roPath, roPath]));
	assert(args.canFind(["--bind", rwPath, rwPath]));
	assert(args.canFind(["--bind", alwaysRwPath, alwaysRwPath]));
	assert(args.canFind(["--tmpfs", tmpfsPath]));
	assert(args.canFind(["--tmpfs", emptyDirPath_]));
	assert(args.canFind(["--remount-ro", emptyDirPath_]));
	assert(args.canFind(["--ro-bind", buildPath(sandboxRuntime.path, "cydo", "empty-file"), emptyFilePath_]));
	assert(repeatedArgs.canFind(["--ro-bind", roPath, roPath]));
	assert(repeatedArgs.canFind(["--bind", rwPath, rwPath]));
	assert(repeatedArgs.canFind(["--bind", alwaysRwPath, alwaysRwPath]));
	assert(repeatedArgs.canFind(["--tmpfs", tmpfsPath]));
	assert(repeatedArgs.canFind(["--tmpfs", emptyDirPath_]));
	assert(repeatedArgs.canFind(["--remount-ro", emptyDirPath_]));
	assert(repeatedArgs.canFind(["--ro-bind", buildPath(sandboxRuntime.path, "cydo", "empty-file"), emptyFilePath_]));

	auto logicalAfter = sandbox.paths.snapshot;
	assert(logicalAfter.length == logicalBefore.length);
	foreach (i, view; logicalBefore)
	{
		assert(logicalAfter[i].path == view.path);
		assert(logicalAfter[i].effectiveMode == view.effectiveMode);
		assert(logicalAfter[i].declaration.get.mode == view.declaration.get.mode);
		assert(logicalAfter[i].declaration.get.origin.kind == view.declaration.get.origin.kind);
		assert(logicalAfter[i].declaration.get.origin.scope_
			== view.declaration.get.origin.scope_);
		assert(logicalAfter[i].declaration.get.origin.detail
			== view.declaration.get.origin.detail);
	}
}

unittest
{
	import std.file : exists, mkdirRecurse, remove, rmdirRecurse, write;
	import std.path : buildPath;

	import cydo.runtime.config : SandboxConfig;
	import cydo.runtime.launch.sandbox_resolver : cydoBinaryDir, resolveSandbox;
	import cydo.runtime.launch.sandbox_paths : SandboxPaths;
	import cydo.runtime.launch.types : AgentSandboxConfig;

	assert(exists("/nix/store"), "renderer /nix mount test requires /nix/store");

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto root = scratch.path;

	auto fakeBwrap = buildPath(root, "bwrap");
	write(fakeBwrap, "");

	auto nixMount = ["--ro-bind", "/nix", "/nix"];
	auto requirementOrigin = SandboxPathOrigin(
		SandboxPathOriginKind.launchRequirement, "renderer nix mount", "required path");
	auto configOrigin = SandboxPathOrigin(
		SandboxPathOriginKind.globalConfig, "renderer nix mount", "user path");

	auto requiredRuntime = TestDir("rt");
	ResolvedSandbox required;
	required.bwrapCandidates = [fakeBwrap];
	required.isolate_filesystem = true;
	required.runtimeBase = RuntimeDirBase(requiredRuntime.path, "cydo");
	required.paths.requireReadVisible("/nix/store", requirementOrigin);
	assert(!required.paths.exact("/nix").isNull);
	auto withoutNixRuntime = TestDir("rt");
	auto nixOsRuntime = TestDir("rt");
	auto configuredRuntime = TestDir("rt");
	auto isolatedRuntime = TestDir("rt");
	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	auto requiredArgs = buildSandboxPrefix(prefixLease.launch.artifacts, required, "", "");
	assert(rendererSequenceCount(requiredArgs, nixMount) == 1);

	ResolvedSandbox withoutNix;
	withoutNix.bwrapCandidates = [fakeBwrap];
	withoutNix.isolate_filesystem = true;
	withoutNix.runtimeBase = RuntimeDirBase(withoutNixRuntime.path, "cydo");
	auto withoutNixArgs = buildSandboxPrefix(prefixLease.launch.artifacts, withoutNix, "", "");
	assert(rendererSequenceCount(withoutNixArgs, nixMount) == 0);

	ResolvedSandbox nixOs;
	nixOs.bwrapCandidates = [fakeBwrap];
	nixOs.isolate_filesystem = true;
	nixOs.runtimeBase = RuntimeDirBase(nixOsRuntime.path, "cydo");
	auto nixOsArgs = buildSandboxPrefix(prefixLease.launch.artifacts, nixOs, "", "/run/current-system");
	assert(rendererSequenceCount(nixOsArgs, nixMount) == 1);

	ResolvedSandbox configured;
	configured.bwrapCandidates = [fakeBwrap];
	configured.isolate_filesystem = true;
	configured.runtimeBase = RuntimeDirBase(configuredRuntime.path, "cydo");
	configured.paths.set("/nix", PathMode.ro, configOrigin);
	configured.paths.requireReadVisible("/nix/store", requirementOrigin);
	auto configuredArgs = buildSandboxPrefix(prefixLease.launch.artifacts, configured, "", "");
	assert(rendererSequenceCount(configuredArgs, nixMount) == 1);

	assert(withoutNixArgs[$ - 1] == "--");

	AgentSandboxConfig agent;
	agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {};
	auto isolated = resolveSandbox(SandboxConfig.init, SandboxConfig.init,
		SandboxConfig.init, agent, "");
	isolated.runtimeBase = RuntimeDirBase(isolatedRuntime.path, "cydo");
	isolated.bwrapCandidates = [fakeBwrap];
	import std.conv : to;
	import cydo.foundation.process : inheritedOpenFileSoftLimit;

	auto initStanza = ["--", cydoBinaryPath, "sandbox-init", "--open-file-limit",
		inheritedOpenFileSoftLimit().to!string, "--"];
	auto isolatedArgs = buildCommandPrefix(prefixLease.launch.artifacts, isolated, "");
	assert(isolatedArgs.canFind(["--unshare-pid", "--as-pid-1"]));
	assert(isolatedArgs[$ - initStanza.length .. $] == initStanza);
	assert(isolatedArgs.canFind(["--ro-bind", cydoBinaryDir(), cydoBinaryDir()]));
	assert(isolated.paths.exact(cydoBinaryDir()).get.requirement.get.access == PathAccess.ro);

	import configy.attributes : SetInfo;
	SandboxConfig fsConfig;
	fsConfig.isolate_processes = SetInfo!bool(false);
	auto fsOnly = resolveSandbox(fsConfig, SandboxConfig.init, SandboxConfig.init, agent, "");
	fsOnly.runtimeBase = isolated.runtimeBase;
	fsOnly.bwrapCandidates = isolated.bwrapCandidates;
	auto fsArgs = buildCommandPrefix(prefixLease.launch.artifacts, fsOnly, "");
	assert(!fsArgs.canFind("--unshare-pid"));
	assert(fsArgs[$ - initStanza.length .. $] == initStanza);
	assert(fsArgs.canFind(["--ro-bind", cydoBinaryDir(), cydoBinaryDir()]));

}

unittest
{
	import std.file : exists, mkdirRecurse, remove, rmdirRecurse, symlink, write;
	import std.path : buildPath;

	import std.file : mkdir, tempDir;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto root = scratch.path;

	auto bin = buildPath(root, "bin");
	auto targetDir = buildPath(root, "store", "package", "bin");
	mkdir(bin);
	mkdirRecurse(targetDir);
	auto bwrap = buildPath(bin, "bwrap");
	write(bwrap, "");
	write(buildPath(targetDir, "shell"), "");
	symlink("../store/package/bin/shell", buildPath(bin, "intermediate"));
	auto executable = buildPath(bin, "shell");
	symlink("intermediate", executable);

	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = true;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	auto origin = SandboxPathOrigin(
		SandboxPathOriginKind.agentRequirement, "renderer executable symlink", "executable");
	foreach (path; executableMountPaths(executable))
		sandbox.paths.requireReadVisible(path, origin);

	auto physicalDir = realPath(targetDir);
	assert(sandbox.paths.exact(physicalDir).get.requirement.get.access == PathAccess.ro);
	sandbox.bwrapCandidates = [bwrap];
	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	auto args = buildSandboxPrefix(prefixLease.launch.artifacts, sandbox, "", "");
	assert(rendererSequenceCount(args, ["--ro-bind", physicalDir, physicalDir]) == 1);

}

unittest
{
	import std.file : exists, mkdirRecurse, remove, rmdirRecurse, write;
	import std.path : buildPath;

	size_t sequenceIndex(string[] args, string[] sequence)
	{
		foreach (i; 0 .. args.length - sequence.length + 1)
			if (args[i .. i + sequence.length] == sequence)
				return i;
		assert(false, "missing renderer argument sequence");
	}

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto root = scratch.path;

	auto fakeBwrap = buildPath(root, "bwrap");
	write(fakeBwrap, "");

	auto parent = buildPath(root, "masked");
	auto alpha = buildPath(parent, "alpha");
	auto bravo = buildPath(parent, "bravo");
	auto cider = buildPath(parent, "cider");
	foreach (path; [alpha, bravo, cider])
		mkdirRecurse(path);
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		"renderer ordering", "configured mount");

	foreach (reverseRegistration; [false, true])
	{
		auto sandboxRuntime = TestDir("rt");
		ResolvedSandbox sandbox;
		sandbox.bwrapCandidates = [fakeBwrap];
		sandbox.isolate_filesystem = true;
		sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
		sandbox.isolate_processes = false;
		sandbox.isolate_environment = false;
		if (reverseRegistration)
		{
			sandbox.paths.set(cider, PathMode.always_rw, origin);
			sandbox.paths.set(bravo, PathMode.rw, origin);
			sandbox.paths.set(alpha, PathMode.ro, origin);
			sandbox.paths.set(parent, PathMode.tmpfs, origin);
		}
		else
		{
			sandbox.paths.set(parent, PathMode.tmpfs, origin);
			sandbox.paths.set(alpha, PathMode.ro, origin);
			sandbox.paths.set(bravo, PathMode.rw, origin);
			sandbox.paths.set(cider, PathMode.always_rw, origin);
		}

		auto prefixLease = testLaunch();
		scope (exit) prefixLease.release();
		auto args = buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "");
		auto parentIndex = sequenceIndex(args, ["--tmpfs", parent]);
		auto alphaIndex = sequenceIndex(args, ["--ro-bind", alpha, alpha]);
		auto bravoIndex = sequenceIndex(args, ["--bind", bravo, bravo]);
		auto ciderIndex = sequenceIndex(args, ["--bind", cider, cider]);
		assert(parentIndex < alphaIndex);
		assert(parentIndex < bravoIndex);
		assert(parentIndex < ciderIndex);
		assert(alphaIndex < bravoIndex);
		assert(bravoIndex < ciderIndex);
	}
}

unittest // Env and direct launches execute the rendered sandbox-init stanza.
{
	auto gitEnv = rendererTestGitEnv();
	auto scratch = TestDir("sr");
	ResolvedSandbox sandbox;
	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	auto direct = buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "");
	import std.conv : to;
	import cydo.foundation.process : inheritedOpenFileSoftLimit;

	assert(direct == [cydoBinaryPath, "sandbox-init", "--open-file-limit",
		inheritedOpenFileSoftLimit().to!string, "--"]);
	auto directLease = prepareCommandLaunch(sandbox, "");
	scope (exit) directLease.release();

	sandbox.env["CYDO_TEST_MARK"] = "value";
	auto env = buildCommandPrefix(prefixLease.launch.artifacts, sandbox, scratch.path);
	assert(env == ["env", "-C", scratch.path] ~ direct);
	auto envLease = prepareCommandLaunch(sandbox, scratch.path);
	scope (exit) envLease.release();

	foreach (launch, mark; [directLease.launch: "unset", envLease.launch: "value"])
		assert(executeLaunch(launch, ["/bin/sh", "-c",
			`test "${CYDO_TEST_MARK-unset}" = "$1" && exit 7`, "probe", mark]).status == 7);
}

unittest // Scope wrapping preserves the sandbox command and survives launch cloning.
{
	import cydo.runtime.config : MemorySize;
	import cydo.runtime.launch.types : AgentScope, AgentScopeHost, MemoryLimits;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : mkdir, remove, rmdirRecurse, setAttributes, tempDir, write;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto bin = scratch.path;
	auto env = ScopedEnv(["PATH": bin]);
	auto systemdRun = buildPath(bin, "systemd-run");
	write(systemdRun, "");
	setAttributes(systemdRun, octal!700);
	auto bwrap = buildPath(bin, "bwrap");
	write(bwrap, "");

	enum slice = "cydo_test.slice";
	auto scopePart = [systemdRun, "--user", "--scope", "--quiet", "--collect",
		"--description=CyDo agent", "--expand-environment=no", "--slice=" ~ slice, "--property=OOMPolicy=continue",
		"--property=MemoryAccounting=yes",
		"--property=BindsTo=cydo.service", "--property=StopPropagatedFrom=cydo.service",
		"--property=Before=cydo.service", "--property=MemoryMax=8589934592", "--property=TasksMax=8192", "--"];
	MemoryLimits limits;
	limits.max = MemorySize.fromString("8G");
	auto agentScope = AgentScope(limits, AgentScopeHost(slice, "cydo.service"));

	auto bwrapSandboxRuntime = TestDir("rt");
	ResolvedSandbox bwrapSandbox;
	bwrapSandbox.bwrapCandidates = [bwrap];
	bwrapSandbox.isolate_processes = true;
	bwrapSandbox.runtimeBase = RuntimeDirBase(bwrapSandboxRuntime.path, "cydo");
	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	auto bwrapPrefix = buildCommandPrefix(prefixLease.launch.artifacts, bwrapSandbox, bin);
	assert(bwrapPrefix[0] == bwrap);
	bwrapSandbox.agentScope = agentScope;
	assert(buildCommandPrefix(prefixLease.launch.artifacts, bwrapSandbox, bin) == scopePart ~ bwrapPrefix);

	ResolvedSandbox envSandbox;
	envSandbox.isolate_environment = true;
	auto rule = rendererTestNativeHistoryRule();
	auto profile = rendererTestNativeHistoryProfile(envSandbox, rule, buildPath(bin, "profile"));
	auto envPrefix = buildCommandPrefix(prefixLease.launch.artifacts, envSandbox, bin);
	assert(envPrefix[0 .. 4] == ["env", "-i", "-C", bin]);
	envSandbox.agentScope = agentScope;
	assert(buildCommandPrefix(prefixLease.launch.artifacts, envSandbox, bin) == scopePart ~ envPrefix);

	auto launchLease = prepareProcessLaunch(envSandbox, rule, profile, bin);
	scope (exit) launchLease.release();
	auto launch = launchLease.launch;

	assert(commandPrefixForTest(launch, false) == envPrefix);
	assert(commandPrefixForTest(launch) == scopePart ~ commandPrefixForTest(launch, false));
	import std.conv : to;
	import cydo.foundation.process : inheritedOpenFileSoftLimit;

	assert(commandPrefixForTest(launch) == wrapperForTest(launch) ~ [cydoBinaryPath, "sandbox-init",
		"--open-file-limit", inheritedOpenFileSoftLimit().to!string, "--"]);

	foreach (unit, propertyValue; ["_cydo.service": "_cydo.service", "-cydo.service": "-cydo.service",
		`cydo@a\x2db.service`: `cydo@a\\x2db.service`])
	{
		envSandbox.agentScope = AgentScope(limits, AgentScopeHost(slice, unit));
		auto args = buildCommandPrefix(prefixLease.launch.artifacts, envSandbox, bin);
		assert(args.canFind("--property=BindsTo=" ~ propertyValue));
		assert(args.canFind("--property=StopPropagatedFrom=" ~ propertyValue));
		assert(args.canFind("--property=Before=" ~ propertyValue));
	}

	remove(systemdRun);
	bwrapSandbox.isolate_filesystem = true;
	bwrapSandbox.gitName = "Scope test";
	bwrapSandbox.gitEmail = "scope@example.invalid";

	auto error = collectException(buildCommandPrefix(prefixLease.launch.artifacts, bwrapSandbox, bin));
	assert(prefixLease.launch.artifacts.files.length == 0);
	assert(error !is null);
	assert(error.msg.canFind("systemd-run") && error.msg.canFind("memory limits"), error.msg);
}

unittest // Replace an explicit global config only after rendering all sandbox environment values.
{
	import cydo.runtime.launch.sandbox_materialization : runtimeDir;
	import std.file : write;

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto fakeBwrap = buildPath(scratch.path, "bwrap");
	auto custom = buildPath(scratch.path, "gitconfig");
	write(fakeBwrap, "");
	write(custom, "");

	ResolvedSandbox sandbox;
	sandbox.bwrapCandidates = [fakeBwrap];
	sandbox.accountDir = scratch.sub("etc");
	sandbox.runtimeBase = RuntimeDirBase(scratch.path, "cydo");
	sandbox.isolate_filesystem = true;
	sandbox.env = ["GIT_CONFIG_GLOBAL": custom, "CYDO_TEST_GIT_CONFIG": "value"];

	auto prefixLease = testLaunch();
	auto core = childSpec(sandbox, "");
	auto recipe = materializeLinuxRecipe(sandbox, prefixLease.launch.artifacts, "", tempDir());
	auto args = renderSandbox(recipe, core);
	assert(prefixLease.launch.artifacts.files.length == 1);
	auto overlay = prefixLease.launch.artifacts.files[0];
	assert(dirName(overlay) == runtimeDir(sandbox.runtimeBase));
	assert(exists(overlay));
	assert(args.canFind(["--ro-bind", overlay, overlay]));
	assert(args.canFind(["--ro-bind", custom, custom]));
	assert(childEnvironment(recipe, core) == [
		EnvironmentEntry("CYDO_TEST_GIT_CONFIG", "value"),
		EnvironmentEntry("GIT_CONFIG_GLOBAL", custom),
		EnvironmentEntry("GIT_CONFIG_GLOBAL", overlay),
	]);

	prefixLease.release();
	assert(!exists(overlay));

	ResolvedSandbox unrestricted;
	unrestricted.bwrapCandidates = sandbox.bwrapCandidates;
	unrestricted.runtimeBase = sandbox.runtimeBase;
	unrestricted.isolate_processes = true;
	auto unrestrictedLease = testLaunch();
	scope (exit) unrestrictedLease.release();
	auto unrestrictedCore = childSpec(unrestricted, "");
	auto unrestrictedRecipe = materializeLinuxRecipe(unrestricted,
		unrestrictedLease.launch.artifacts, "", tempDir());
	auto unrestrictedArgs = renderSandbox(unrestrictedRecipe, unrestrictedCore);
	assert(unrestrictedArgs.canFind(["--dev-bind", "/", "/"]));
	assert(childEnvironment(unrestrictedRecipe, unrestrictedCore).length == 0);
	assert(!unrestrictedArgs.canFind("--ro-bind"));
	assert(unrestrictedLease.launch.artifacts.files.length == 0);
}

unittest // Mount present default global configs at their original paths and skip missing files.
{
	import std.file : write;
	import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

	final class WarningLogger : Logger
	{
		string[] messages;

		this()
		{
			super(LogLevel.warning);
		}

		override protected void writeLogMsg(ref LogEntry entry) @safe
		{
			messages ~= entry.msg;
		}
	}

	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto fakeBwrap = buildPath(scratch.path, "bwrap");
	auto home = scratch.sub("home");
	auto homeConfig = buildPath(home, ".gitconfig");
	auto xdgConfig = buildPath(home, ".config", "git", "config");
	write(fakeBwrap, "");
	write(homeConfig, "");

	auto logger = new WarningLogger;
	auto previousLogger = stdThreadLocalLog;
	stdThreadLocalLog = logger;
	scope (exit) stdThreadLocalLog = previousLogger;

	foreach (present; [false, true])
	{
		if (present)
		{
			mkdirRecurse(dirName(xdgConfig));
			write(xdgConfig, "");
		}
		ResolvedSandbox sandbox;
		sandbox.bwrapCandidates = [fakeBwrap];
		sandbox.accountDir = scratch.sub(present ? "etc-present" : "etc-missing");
		sandbox.runtimeBase = RuntimeDirBase(scratch.path, "cydo");
		sandbox.isolate_filesystem = true;
		sandbox.isolate_environment = true;
		sandbox.env["HOME"] = home;

		auto prefixLease = testLaunch();
		scope (exit) prefixLease.release();
		auto args = buildSandboxPrefix(prefixLease.launch.artifacts, sandbox, "", "");
		assert(args.canFind(["--ro-bind", homeConfig, homeConfig]));
		if (present)
			assert(args.canFind(["--ro-bind", xdgConfig, xdgConfig]));
		else
			assert(!args.canFind(xdgConfig));
	}
	foreach (message; logger.messages)
		assert(!message.canFind("skipping non-existent path") || !message.canFind(xdgConfig),
			message);
}

unittest // Real bwrap starts the command in the explicit cwd and names it in PWD.
{
	import cydo.foundation.testing : externalTestsEnabled;

	if (!externalTestsEnabled("real bwrap working directory"))
		return;
	findBwrap();
	auto shell = resolveTestExecutable("bash");
	auto readlink = resolveTestExecutable("readlink");
	auto grep = resolveTestExecutable("grep");
	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto root = realPath(scratch.path);
	auto explicit = realPath(scratch.sub("explicit"));
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		root, "working directory test");

	foreach (isolate; [false, true])
	{
		ResolvedSandbox sandbox;
		sandbox.isolate_filesystem = true;
		sandbox.isolate_processes = true;
		sandbox.isolate_environment = isolate;
		sandbox.runtimeBase = RuntimeDirBase(root, "cydo");
		sandbox.accountDir = buildPath(root, "etc");
		mkdirRecurse(sandbox.accountDir);
		// The explicit --chdir directory supplies PWD, not the configured value.
		sandbox.env["PWD"] = "/configured/pwd";
		sandbox.paths.set(explicit, PathMode.ro, origin);
		foreach (executable; [cydoBinaryPath, shell, readlink, grep])
			registerTestExecutable(sandbox, executable, origin);

		auto lease = prepareCommandLaunch(sandbox, explicit);
		scope (exit) lease.release();
		auto result = executeLaunch(lease.launch, [shell, "-ec",
			`"$1" /proc/$$/cwd; "$2" -z '^PWD=' /proc/$$/environ; :`, "probe", readlink, grep]);
		assert(result.status == 0, result.output);
		assert(result.output == explicit ~ "\nPWD=" ~ explicit ~ "\0", result.output);
	}
}

unittest // Real Git resolves symlinked global configs and reads the overlay through a symlinked runtime base.
{
	import cydo.foundation.testing : externalTestsEnabled, requiredPin;
	import std.file : symlink, write;
	import std.process : execute;

	if (!externalTestsEnabled("real bwrap Git config overlay"))
		return;
	findBwrap();
	auto shell = resolveTestExecutable("bash");
	auto git = requiredPin("CYDO_TEST_GIT_BIN");
	auto scratch = TestDir("sr");
	auto gitEnv = rendererTestGitEnv();
	auto home = scratch.sub("home");
	auto gitDir = buildPath(home, ".config", "git");
	mkdirRecurse(gitDir);
	auto identity = buildPath(home, "identity.inc");
	auto editor = buildPath(gitDir, "editor.inc");
	// Keep each relative include beside its symlink so using the target path would lose it.
	auto homeConfigTarget = buildPath(scratch.sub("home-config-target"), "config");
	auto xdgConfigTarget = buildPath(scratch.sub("xdg-config-target"), "config");
	symlink(homeConfigTarget, buildPath(home, ".gitconfig"));
	symlink(xdgConfigTarget, buildPath(gitDir, "config"));
	write(homeConfigTarget,
		"\xEF\xBB\xBF[include]\n\tpath = identity.inc\n# caf\xE9\n"
		~ "[commit]\n\tgpgsign = true\n[user]\n\tsigningkey = HOSTKEY\n");
	write(identity, "[user]\n\tname = Included User\n\temail = included@example.invalid\n");
	write(xdgConfigTarget, "\xEF\xBB\xBF[include]\n\tpath = editor.inc\n");
	write(editor, "[core]\n\teditor = included-editor\n");
	auto emptyXdg = scratch.sub("empty-xdg");
	auto runtimeAncestor = scratch.sub("runtime-ancestor");
	auto runtime = buildPath(runtimeAncestor, "runtime");
	auto physicalRuntime = scratch.sub("physical-runtime");
	symlink(physicalRuntime, runtime);
	auto etc = scratch.sub("etc");
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		home, "Git config overlay test");

	foreach (scenario; ["included", "explicit", "custom-xdg"])
	{
		ResolvedSandbox sandbox;
		sandbox.isolate_filesystem = true;
		sandbox.isolate_environment = true;
		sandbox.runtimeBase = RuntimeDirBase(runtime, "cydo");
		sandbox.accountDir = etc;
		sandbox.env = ["HOME": home, "GIT_CONFIG_NOSYSTEM": "1"];
		sandbox.paths.set(runtimeAncestor, PathMode.ro, origin);
		string author = "Included User <included@example.invalid>";
		string expectedEditor = "included-editor";
		if (scenario == "custom-xdg")
		{
			sandbox.paths.set(home, PathMode.ro, origin);
			// Keep the default config readable through the link so reading it would set core.editor.
			sandbox.paths.set(xdgConfigTarget, PathMode.ro, origin);
			sandbox.paths.set(emptyXdg, PathMode.ro, origin);
			sandbox.env["XDG_CONFIG_HOME"] = emptyXdg;
			expectedEditor = "";
		}
		else
		{
			// Git opens these transitive includes itself, through user-declared mounts.
			sandbox.paths.set(identity, PathMode.ro, origin);
			sandbox.paths.set(editor, PathMode.ro, origin);
		}
		if (scenario == "explicit")
		{
			sandbox.gitName = `Override # name; "quoted" \ value`;
			sandbox.gitEmail = "override@example.invalid";
			author = sandbox.gitName ~ " <" ~ sandbox.gitEmail ~ ">";
		}

		registerTestExecutable(sandbox, cydoBinaryPath, origin);
		registerTestExecutable(sandbox, shell, origin);
		registerTestExecutable(sandbox, git, origin);

		auto lease = prepareCommandLaunch(sandbox, "/tmp");
		scope (exit) lease.release();
		auto args = commandPrefixForTest(lease.launch);
		assert(lease.launch.artifacts.files.length == 1);
		auto overlay = lease.launch.artifacts.files[0];
		assert(dirName(overlay) == buildPath(realPath(physicalRuntime), "cydo"), overlay);
		assert(args.canFind(["--ro-bind", overlay, overlay]));
		assert(childEnvironmentForTest(lease.launch).canFind(
			EnvironmentEntry("GIT_CONFIG_GLOBAL", overlay)));
		auto result = executeLaunch(lease.launch, [shell, "-exc", `
			git=$1
			[[ $GIT_CONFIG_GLOBAL == "$4" ]]
			author=$("$git" var GIT_AUTHOR_IDENT)
			[[ $author == "$2 "* ]]
			signing=$("$git" config --get commit.gpgsign)
			[[ $signing == false ]]
			key=$("$git" config --get user.signingkey)
			[[ -z $key ]]
			if [[ -n $3 ]]; then
				editor=$("$git" config --get core.editor)
				[[ $editor == "$3" ]]
			else
				status=0
				"$git" config --get core.editor || status=$?
				[[ $status == 1 ]]
			fi
			"$git" init --quiet /tmp/repo
			"$git" -C /tmp/repo config --local user.name "Repo Local"
			author=$("$git" -C /tmp/repo var GIT_AUTHOR_IDENT)
			[[ $author == "Repo Local <"* ]]
		`, "git-config-probe", git, author, expectedEditor, overlay]);
		assert(result.status == 0, scenario ~ ": " ~ result.output);
	}
}

unittest // Real bwrap keeps Git config and hooks read-only while Git writes succeed.
{
	import std.file : readText, write;
	import std.process : execute;
	import std.string : strip;

	import cydo.foundation.testing : externalTestsEnabled, requiredPin;
	import cydo.runtime.launch.sandbox_resolver : grantGitMetadata;

	if (!externalTestsEnabled("real bwrap Git metadata guards"))
		return;
	findBwrap();
	auto shell = resolveTestExecutable("bash");
	auto git = requiredPin("CYDO_TEST_GIT_BIN");
	auto scratch = TestDir("sr");
	auto home = scratch.sub("home");
	auto gitEnv = rendererTestGitEnv(home);

	string hostGit(string[] args)
	{
		auto result = execute([git] ~ args);
		assert(result.status == 0, result.output);
		return result.output.strip;
	}

	auto repo = scratch.sub("repo");
	auto worktree = buildPath(scratch.path, "wt");
	auto integration = buildPath(scratch.path, "int");
	hostGit(["-C", repo, "init", "--quiet", "--template="]);
	write(buildPath(repo, "tracked"), "initial\n");
	hostGit(["-C", repo, "add", "tracked"]);
	hostGit(["-C", repo, "-c", "user.name=Host Test", "-c", "user.email=host@example.invalid",
		"commit", "-qm", "initial"]);
	hostGit(["-C", repo, "worktree", "add", "--detach", worktree]);
	auto head = hostGit(["-C", worktree, "rev-parse", "HEAD"]);
	auto metadata = buildPath(repo, ".git");
	auto config = buildPath(metadata, "config");
	auto hook = buildPath(metadata, "hooks", "post-commit");
	auto gitfile = buildPath(worktree, ".git");
	auto commondir = buildPath(hostGit(["-C", worktree, "rev-parse", "--absolute-git-dir"]), "commondir");
	auto originalConfig = readText(config);
	auto originalGitfile = readText(gitfile);
	auto originalCommondir = readText(commondir);

	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = true;
	sandbox.isolate_environment = true;
	sandbox.runtimeBase = RuntimeDirBase(scratch.sub("runtime"), "cydo");
	sandbox.accountDir = scratch.sub("etc");
	sandbox.gitName = "Sandbox Test";
	sandbox.gitEmail = "sandbox@example.invalid";
	sandbox.env = ["HOME": home, "GIT_CONFIG_NOSYSTEM": "1"];
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		worktree, "Git metadata guard test");
	sandbox.paths.set(scratch.path, PathMode.rw, origin);
	grantGitMetadata(sandbox.paths, worktree, PathAccess.rw, origin);
	registerTestExecutable(sandbox, cydoBinaryPath, origin);
	registerTestExecutable(sandbox, shell, origin);
	registerTestExecutable(sandbox, git, origin);


	auto lease = prepareCommandLaunch(sandbox, worktree);
	scope (exit) lease.release();
	auto result = executeLaunch(lease.launch, [shell, "-exc", `
		git=$1
		"$git" config core.bare true && exit 1
		[[ $("$git" config --local --get core.bare) == false ]]
		[[ -d ${2%/*} ]]
		: > "$2" && exit 1
		printf '\n' >> "$3" && exit 1
		printf '\n' >> "$4" && exit 1
		"$git" commit --allow-empty -m sandbox
		"$git" worktree add --detach "$5" HEAD
		"$git" worktree remove "$5"
		printf 'modified\n' > tracked
		"$git" stash push
		[[ $(<tracked) == initial ]]
		"$git" stash pop
		[[ $(<tracked) == modified ]]
	`, "git-metadata-probe", git, hook, gitfile, commondir, integration]);
	assert(result.status == 0, result.output);
	assert(readText(config) == originalConfig);
	assert(!exists(hook));
	assert(readText(gitfile) == originalGitfile);
	assert(readText(commondir) == originalCommondir);
	assert(hostGit(["-C", worktree, "rev-parse", "HEAD^"]) == head);
}

unittest // An empty_dir can contain child binds while its own filesystem is read-only.
{
	import cydo.foundation.testing : externalTestsEnabled;
	import std.stdio : writeln;
	import std.file : rmdirRecurse, symlink, tempDir, write;
	import std.process : execute;
	import std.uuid : randomUUID;

	if (!externalTestsEnabled("real bwrap empty_dir read-only bind"))
		return;
	findBwrap();
	auto shell = resolveTestExecutable("bash");
	string[] tools;
	foreach (name; ["ls", "sort", "readlink", "cat", "grep", "node"])
		tools ~= resolveTestExecutable(name);
	auto scratch = TestDir("sr");
	auto root = scratch.path;
	auto gitEnv = rendererTestGitEnv(root);
	auto child = buildPath(root, "child");
	write(child, "child contents");
	auto link = buildPath(root, "linked");
	symlink("child", link);
	write(buildPath(root, "hidden"), "host contents");

	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = true;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.gitName = "Empty directory test";
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, root, "empty_dir test");
	sandbox.paths.set(root, PathMode.empty_dir, origin);
	sandbox.paths.require(link, PathAccess.ro, origin);
	registerTestExecutable(sandbox, cydoBinaryPath, origin);
	registerTestExecutable(sandbox, shell, origin);
	foreach (tool; tools)
		registerTestExecutable(sandbox, tool, origin);
	auto lease = prepareCommandLaunch(sandbox, "");
	scope (exit) lease.release();

	auto result = executeLaunch(lease.launch, [shell, "-ec",
		`test "$("$2" -A "$1" | "$3")" = "$(printf 'child\nlinked')" &&
		test "$("$4" "$1/linked")" = child &&
		test "$("$5" "$1/linked")" = "child contents" &&
		"$6" -q 'name = "Empty directory test"' "$GIT_CONFIG_GLOBAL" &&
		"$7" -e 'const assert = require("node:assert/strict");
			const fs = require("node:fs");
			assert.throws(() => fs.writeFileSync(process.argv[1], ""), { code: "EROFS" });' "$1/new"`,
		"empty-dir-probe", root] ~ tools);
	assert(result.status == 0, result.output);
	writeln("Real bwrap empty_dir read-only bind passed");
}

unittest // Bubblewrap hides the control socket even when its parent is mounted.
// With a shared /tmp, the Git overlay is the only entry at the physical runtime path.
{
	import cydo.foundation.testing : externalTestsEnabled;
	import std.stdio : writeln;
	import core.sys.posix.sys.stat : S_IRWXU;
	import cydo.runtime.launch.sandbox_materialization : runtimeDir;
	import std.exception : collectException;
	import std.file : getAttributes, remove, rmdirRecurse, symlink, write;
	import std.process : execute;
	import std.socket : AddressFamily, Socket, SocketType, UnixAddress;
	import std.typecons : tuple;
	import std.uuid : randomUUID;

	auto external = externalTestsEnabled("real bwrap socket-mask probe");
	string node;
	if (external)
	{
		findBwrap();
		node = resolveTestExecutable("node");
	}

	// The 47-byte /cu-XXXXXX/tmp/-XXXXXX/r/c/control/control.sock suffix leaves 60 bytes for the caller parent.
	auto scratch = TestDir("");
	auto gitEnv = rendererTestGitEnv();
	auto root = scratch.path;
	auto runtimeTarget = scratch.sub("r");
	auto runtimeLink = buildPath(root, "l");

	auto runtimeBase = RuntimeDirBase(runtimeTarget, "c");
	auto runtime = runtimeDir(runtimeBase);
	auto control = buildPath(runtime, "control");
	assert(!exists(control));
	symlink("r", runtimeLink);
	auto mcpPath = buildPath(runtime, "mcp.sock");
	auto controlPath = buildPath(control, "control.sock");

	auto bwrapFixture = buildPath(root, "bwrap");
	write(bwrapFixture, "");
	auto candidates = external ? systemBwrapCandidates() : [bwrapFixture];

	ResolvedSandbox unrestricted;
	unrestricted.runtimeBase = runtimeBase;
	unrestricted.isolate_processes = true;
	unrestricted.bwrapCandidates = candidates;
	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	auto unrestrictedArgs = buildSandboxPrefix(prefixLease.launch.artifacts, unrestricted, "", resolveNixCurrentSystem());
	assert(unrestrictedArgs.canFind(["--dev-bind", "/", "/"]));
	assert(unrestrictedArgs.canFind(["--tmpfs", control]));
	assert(unrestrictedArgs.canFind(["--remount-ro", control]));
	assert((getAttributes(control) & 0x1ff) == S_IRWXU);
	write(buildPath(runtime, "visible"), "runtime contents");

	auto privateFile = buildPath(control, "private");
	write(privateFile, "");
	ResolvedSandbox invalid;
	invalid.runtimeBase = runtimeBase;
	invalid.isolate_filesystem = true;
	invalid.paths.require(privateFile, PathAccess.ro,
		SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, privateFile, "invalid control bind"));
	invalid.bwrapCandidates = candidates;
	auto rejected = collectException(buildSandboxPrefix(prefixLease.launch.artifacts, invalid, "", resolveNixCurrentSystem()));
	assert(rejected !is null && rejected.msg == "Cannot bind a path inside the CyDo control directory: " ~ privateFile);

	foreach (profile; [
		tuple(runtimeTarget, "", PathMode.ro),
		tuple(runtimeTarget, runtime, PathMode.ro),
		tuple(runtimeTarget, runtimeTarget, PathMode.empty_dir),
		tuple(runtimeLink, root, PathMode.empty_dir),
		tuple("/tmp/r", "", PathMode.rw),
	])
	{
		auto sharedTmp = profile[2] == PathMode.rw;
		auto unrestrictedProfile = profile[1].length == 0 && !sharedTmp;
		auto agentRuntime = buildPath(profile[0], "c");
		auto agentMcp = buildPath(agentRuntime, "mcp.sock");
		auto agentControl = buildPath(agentRuntime, "control");
		auto mask = sharedTmp ? agentControl : control;
		auto masked = profile[2] != PathMode.empty_dir;
		ResolvedSandbox sandbox;
		sandbox.runtimeBase = RuntimeDirBase(sharedTmp ? runtimeTarget : profile[0], "c");
		sandbox.isolate_filesystem = !unrestrictedProfile;
		sandbox.isolate_processes = unrestrictedProfile;
		auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, profile[1], "socket parent");
		if (sharedTmp)
			sandbox.sharedTmpPath = root;
		else if (!unrestrictedProfile)
			sandbox.paths.set(profile[1], profile[2], origin);
		Socket mcp;
		scope (exit)
			if (mcp !is null)
			{
				mcp.close();
				remove(mcpPath);
			}
		if (external)
		{
			registerTestExecutable(sandbox, cydoBinaryPath, origin);
			registerTestExecutable(sandbox, node, origin);
			mcp = new Socket(AddressFamily.UNIX, SocketType.STREAM);
			mcp.bind(new UnixAddress(mcpPath));
			mcp.listen(1);
			if (profile[2] == PathMode.empty_dir)
				sandbox.paths.require(agentMcp, PathAccess.ro, origin);
		}
		sandbox.bwrapCandidates = candidates;
		auto args = buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "");

		assert(args.canFind(["--tmpfs", mask]) == masked, profile[0]);
		assert(args.canFind(["--remount-ro", mask]) == masked, profile[0]);
		if (sharedTmp)
			assert(!args.canFind(["--tmpfs", control]));
		if (!external)
			continue;

		auto listener = new Socket(AddressFamily.UNIX, SocketType.STREAM);
		scope (exit) listener.close();
		listener.bind(new UnixAddress(controlPath));
		scope (exit) remove(controlPath);
		listener.listen(1);

		enum probe = `const net = require("node:net");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const [, mcp, control, masked, physicalRuntime] = process.argv;
if (masked === "true") {
    assert.deepEqual(fs.readdirSync(control), []);
    assert.throws(() => fs.writeFileSync(path.join(control, "probe"), ""), { code: "EROFS" });
} else {
    assert.throws(() => fs.statSync(control), { code: "ENOENT" });
}
if (physicalRuntime) {
    const overlay = process.env.GIT_CONFIG_GLOBAL;
    assert.equal(path.dirname(overlay), physicalRuntime);
    assert.deepEqual(fs.readdirSync(physicalRuntime), [path.basename(overlay)]);
    for (const entry of ["control", "mcp.sock", "visible"]) {
        assert.throws(() => fs.statSync(path.join(physicalRuntime, entry)), { code: "ENOENT" });
    }
    assert.equal(fs.readFileSync(path.join(control, "../visible"), "utf8"), "runtime contents");
}
net.createConnection(mcp).on("connect", function () {
    this.destroy();
    net.createConnection(path.join(control, "control.sock"))
        .on("connect", () => assert.fail("control socket reachable in the sandbox"))
        .on("error", error => assert.equal(error.code, "ENOENT"));
});
`;
		auto launchLease = prepareCommandLaunch(sandbox, "");
		scope (exit) launchLease.release();
		auto result = executeLaunch(launchLease.launch, [node, "-e",
			probe, agentMcp, agentControl, masked ? "true" : "false", sharedTmp ? runtime : ""]);
		assert(result.status == 0, profile[0] ~ ": " ~ result.output);
	}
	if (external)
		writeln("Real bwrap socket-mask probe passed");
}

unittest // Helper jails hide the control socket with and without a runtime bind.
{
	import cydo.foundation.testing : externalTestsEnabled;
	import std.stdio : writeln;
	import cydo.runtime.launch.helper_jail : HelperJail, buildHelperJailCommand;
	import cydo.runtime.launch.sandbox_materialization : runtimeDir;
	import std.file : rmdirRecurse, write;
	import cydo.foundation.host_process : executeDetached;
	import std.socket : AddressFamily, Socket, SocketType, UnixAddress;
	import std.uuid : randomUUID;

	if (!externalTestsEnabled("real bwrap helper jail socket launch"))
		return;
	auto bwrap = findBwrap();
	auto node = realPath(resolveTestExecutable("node"));

	// The helper rejects runtime paths under its synthetic /tmp, which may
	// also contain tempDir(). Use a private directory under /dev/shm.
	auto root = buildPath("/dev/shm", "cydo-helper-" ~ randomUUID().toString());
	mkdirRecurse(root);
	scope (exit)
	{
		rmdirRecurse(root);
	}

	auto runtimeBase = RuntimeDirBase(root, "cydo");
	auto runtime = runtimeDir(runtimeBase);
	auto marker = buildPath(runtime, "visible");
	write(marker, "runtime contents");
	auto controlSocket = buildPath(prepareControlDirectory(runtimeBase), "control.sock");
	auto address = new UnixAddress(controlSocket);
	auto listener = new Socket(AddressFamily.UNIX, SocketType.STREAM);
	scope (exit) listener.close();
	listener.bind(address);
	listener.listen(1);
	auto client = new Socket(AddressFamily.UNIX, SocketType.STREAM);
	scope (exit) client.close();
	client.connect(address);
	listener.accept().close();

	enum probe = `const assert = require("node:assert/strict");
const fs = require("node:fs");
const net = require("node:net");
const path = require("node:path");
const [, runtime, visible] = process.argv;
const control = path.join(runtime, "control");
if (visible === "true") {
    assert.equal(fs.readFileSync(path.join(runtime, "visible"), "utf8"), "runtime contents");
    assert.deepEqual(fs.readdirSync(control), []);
    assert.throws(() => fs.writeFileSync(path.join(control, "probe"), ""), { code: "EROFS" });
} else {
    assert.throws(() => fs.statSync(runtime), { code: "ENOENT" });
}
net.createConnection(path.join(control, "control.sock"))
    .on("connect", function () {
        this.destroy();
        assert.fail("control socket reachable in the helper jail");
    })
    .on("error", error => assert.equal(error.code, "ENOENT"));
`;

	foreach (bindRoot; [runtime, root, ""])
	{
		auto jail = HelperJail(SandboxPaths.init, 4096);
		auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
			runtime, "helper runtime bind");
		if (bindRoot.length)
			jail.paths.require(bindRoot, PathAccess.ro, origin);
		jail.paths.require("/nix", PathAccess.ro, origin);
		auto args = buildHelperJailCommand(jail,
			[node, "-e", probe, runtime, bindRoot.length == 0 ? "false" : "true"], bwrap, runtimeBase);
		auto result = executeDetached(args);
		assert(result.status == 0, bindRoot ~ ": " ~ result.output);
	}
	writeln("Real bwrap helper jail socket launch passed");
}

unittest // Re-rendering Git config binds uses the current environment and leaves paths intact.
{
	import std.file : readText, remove, write;
	import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

	final class WarningLogger : Logger
	{
		string[] messages;

		this()
		{
			super(LogLevel.warning);
		}

		override protected void writeLogMsg(ref LogEntry entry) @safe
		{
			messages ~= entry.msg;
		}
	}

	auto scratch = TestDir("git-rerender");
	auto gitEnv = rendererTestGitEnv();
	auto root = realPath(scratch.path);
	auto first = buildPath(root, "first");
	auto second = buildPath(root, "second");
	auto fakeBwrap = buildPath(root, "bwrap");
	write(first, "");
	write(second, "");
	write(fakeBwrap, "");
	auto logger = new WarningLogger;
	auto previousLogger = stdThreadLocalLog;
	stdThreadLocalLog = logger;
	scope (exit) stdThreadLocalLog = previousLogger;

	ResolvedSandbox sandbox;
	sandbox.bwrapCandidates = [fakeBwrap];
	sandbox.accountDir = scratch.sub("etc");
	sandbox.runtimeBase = RuntimeDirBase(root, "cydo");
	sandbox.isolate_filesystem = true;
	sandbox.isolate_environment = true;
	sandbox.env["GIT_CONFIG_GLOBAL"] = first;
	sandbox.paths.set(first, PathMode.empty_file,
		SandboxPathOrigin(SandboxPathOriginKind.globalConfig, "test", first));
	auto before = sandbox.paths.snapshot;


	auto assertFirstMasked = (string[] args) {
		assert(args.canFind(["--ro-bind", emptyFilePath(sandbox.runtimeBase), first]));
		assert(!args.canFind(["--ro-bind", first, first]));
		assert(sandbox.paths.snapshot == before);
	};
	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	auto args = buildSandboxPrefix(prefixLease.launch.artifacts, sandbox, "", "");
	assertFirstMasked(args);
	assert(!readText(prefixLease.launch.artifacts.files[$ - 1]).canFind(first));

	sandbox.env["GIT_CONFIG_GLOBAL"] = second;
	args = buildSandboxPrefix(prefixLease.launch.artifacts, sandbox, "", "");
	assertFirstMasked(args);
	assert(args.canFind(["--ro-bind", second, second]));
	assert(readText(prefixLease.launch.artifacts.files[$ - 1]).canFind(second));

	remove(second);
	args = buildSandboxPrefix(prefixLease.launch.artifacts, sandbox, "", "");
	assertFirstMasked(args);
	assert(!args.canFind(["--ro-bind", second, second]));
	assert(!readText(prefixLease.launch.artifacts.files[$ - 1]).canFind(second));
	foreach (message; logger.messages)
		assert(!message.canFind("skipping non-existent path"), message);
}

unittest // Real Git respects writable targets, unreadable sources and masks.
{
	import core.sys.posix.unistd : getuid;
	import cydo.foundation.testing : externalTestsEnabled, requiredPin;
	import std.file : setAttributes, symlink, write;
	import std.process : execute;

	if (!externalTestsEnabled("real bwrap optional Git config binds"))
		return;
	findBwrap();
	auto git = requiredPin("CYDO_TEST_GIT_BIN");
	auto gitEnv = rendererTestGitEnv();
	foreach (scenario; ["writable", "unreadable", "empty-file", "empty-dir", "tmpfs"])
	{
		if (scenario == "unreadable")
			assert(getuid() != 0, "Unreadable Git fixture requires a non-root test runner");

		auto scratch = TestDir("git-optional-bind");
		auto home = scratch.sub("home");
		auto xdg = scratch.sub("xdg/git");
		auto homeConfig = buildPath(home, ".gitconfig");
		auto target = buildPath(scratch.sub("dotfiles"), "config");
		write(buildPath(xdg, "config"),
			"[user]\nname = XDG User\nemail = xdg@example.invalid\n");
		write(target, "[user]\nname = Home User\nemail = home@example.invalid\n");
		symlink(target, homeConfig);

		auto origin = SandboxPathOrigin(SandboxPathOriginKind.globalConfig, "test", scenario);
		ResolvedSandbox sandbox;
		sandbox.isolate_filesystem = true;
		sandbox.isolate_environment = true;
		sandbox.runtimeBase = RuntimeDirBase(scratch.path, "cydo");
		sandbox.accountDir = scratch.sub("etc");
		sandbox.env = ["HOME": home, "XDG_CONFIG_HOME": dirName(xdg), "GIT_CONFIG_NOSYSTEM": "1"];
		string author = "XDG User <xdg@example.invalid>";
		if (scenario == "writable")
		{
			sandbox.paths.set(target, PathMode.rw, origin);
			author = "Home User <home@example.invalid>";
		}
		else if (scenario == "unreadable")
			setAttributes(target, 0);
		else
			sandbox.paths.set(homeConfig, [
				"empty-file": PathMode.empty_file,
				"empty-dir": PathMode.empty_dir,
				"tmpfs": PathMode.tmpfs,
			][scenario], origin);

		registerTestExecutable(sandbox, cydoBinaryPath, origin);
		registerTestExecutable(sandbox, git, origin);

		auto lease = prepareCommandLaunch(sandbox, "/tmp");
		scope (exit) lease.release();
		if (scenario == "writable")
			assert(commandPrefixForTest(lease.launch).canFind(["--bind", target, target]));
		auto result = executeLaunch(lease.launch, [git, "var", "GIT_AUTHOR_IDENT"]);
		assert(result.status == 0 && result.output.startsWith(author ~ " "),
			scenario ~ ": " ~ result.output);
	}
}

unittest // Selective device mounts render inside the synthetic /dev.
{
	import std.file : write;

	auto scratch = TestDir("sr");
	auto fakeBwrap = buildPath(scratch.path, "bwrap");
	write(fakeBwrap, "");
	enum device = "/dev/null";

	ResolvedSandbox sandbox;
	sandbox.bwrapCandidates = [fakeBwrap];
	sandbox.runtimeBase = RuntimeDirBase(scratch.sub("runtime"), "cydo");
	sandbox.paths.set(device, PathMode.dev,
		SandboxPathOrigin(SandboxPathOriginKind.globalConfig, "renderer", device));
	auto deviceBind = ["--dev-bind", device, device];

	sandbox.isolate_filesystem = true;
	auto prefixLease = testLaunch();
	scope (exit) prefixLease.release();
	auto isolatedArgs = buildSandboxPrefix(prefixLease.launch.artifacts, sandbox, "", "");
	assert(rendererSequenceCount(isolatedArgs, deviceBind) == 1);
	assert(rendererSequenceIndex(isolatedArgs, ["--dev", "/dev"])
		< rendererSequenceIndex(isolatedArgs, deviceBind));
	assert(!isolatedArgs.canFind(["--remount-ro", device]));

	sandbox.isolate_filesystem = false;
	sandbox.isolate_processes = true;
	auto sharedArgs = buildSandboxPrefix(prefixLease.launch.artifacts, sandbox, "", "");
	assert(sharedArgs.canFind(["--dev-bind", "/", "/"]));
	assert(!sharedArgs.canFind(device));
}

unittest // An explicitly device-mounted native history directory stays writable.
{
	auto scratch = TestDir("sr");
	auto profileRoot = scratch.sub("profile");
	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = true;
	auto rule = rendererTestNativeHistoryRule();
	auto profile = rendererTestNativeHistoryProfile(sandbox, rule, profileRoot);
	sandbox.paths.set(profileRoot, PathMode.dev,
		SandboxPathOrigin(SandboxPathOriginKind.globalConfig, "renderer", profileRoot));

	materializeNativeHistoryProfile(sandbox, rule, profile);
	assert(sandbox.paths.exact(profileRoot).get.effectiveMode == PathMode.dev);
}


unittest // Optional read-visible home support preserves an existing writable ancestor.
{
	import std.exception : assertThrown;
	import std.file : remove, symlink;

	auto scratch = TestDir("sr-home-support");
	auto home = scratch.sub("home");
	auto skills = buildPath(home, "x", "skills");
	auto rule = rendererTestNativeHistoryRule();
	rule.homeSupportRequirements = [NativeProfileSupportRequirement("x/skills", PathAccess.ro, "test skills",
		grant: NativeProfileSupportGrant.readVisibleIfPresent)];
	ResolvedSandbox absent;
	absent.env["HOME"] = home;
	auto profile = rendererTestNativeHistoryProfile(absent, rule, scratch.sub("profile"));

	materializeNativeHistoryProfile(absent, rule, profile);
	assert(absent.paths.exact(skills).isNull);

	mkdirRecurse(dirName(skills));
	symlink(buildPath(home, "missing"), skills);
	materializeNativeHistoryProfile(absent, rule, profile);
	assert(absent.paths.exact(skills).isNull);
	remove(skills);

	mkdirRecurse(skills);
	ResolvedSandbox present;
	present.env["HOME"] = home;
	materializeNativeHistoryProfile(present, rule, profile);
	auto view = present.paths.exact(skills).get;
	assert(view.requirement.get.access == PathAccess.ro && view.effectiveMode == PathMode.ro);

	ResolvedSandbox writable;
	writable.env["HOME"] = home;
	writable.paths.set(home, PathMode.rw,
		SandboxPathOrigin(SandboxPathOriginKind.globalConfig, "renderer", home));
	materializeNativeHistoryProfile(writable, rule, profile);
	assert(writable.paths.exact(skills).isNull);

	rule.homeSupportRequirements[0].access = PathAccess.rw;
	assertThrown!Exception(materializeNativeHistoryProfile(writable, rule, profile));
}


unittest // A read-only target grant makes optional linked home support usable.
{
	import std.algorithm : any, find;
	import std.exception : collectException;
	import std.file : symlink;
	import std.range : empty, front;

	auto scratch = TestDir("sr-linked-home-support");
	auto home = realPath(scratch.sub("home"));
	auto target = realPath(scratch.sub("physical-skills"));
	auto skills = buildPath(home, ".agents", "skills");
	mkdirRecurse(dirName(skills));
	symlink(target, skills);
	assert(realPath(skills) == target);

	auto rule = rendererTestNativeHistoryRule();
	rule.homeSupportRequirements = [NativeProfileSupportRequirement(".agents/skills", PathAccess.ro, "test skills",
		grant: NativeProfileSupportGrant.readVisibleIfPresent)];
	ResolvedSandbox sandbox;
	sandbox.env["HOME"] = home;
	auto profile = rendererTestNativeHistoryProfile(sandbox, rule, scratch.sub("profile"));
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.globalConfig, "renderer", "sandbox.paths");
	auto planWithSupport(ResolvedSandbox configured)
	{
		materializeNativeHistoryProfile(configured, rule, profile);
		return planMounts(configured.paths, null, null);
	}

	sandbox.paths.set(target, PathMode.rw, origin);
	auto conflict = collectException(planWithSupport(sandbox));
	assert(conflict !is null && conflict.msg.canFind("sandbox mount planning ambiguity at destination " ~ target));
	// Replace the effective writable declaration at the target itself.
	sandbox.paths.set(target, PathMode.ro, origin);
	auto readonlyTarget = planWithSupport(sandbox);
	auto mount = readonlyTarget.mounts.find!(m => m.destination == target);
	assert(!mount.empty && mount.front.source == target && mount.front.mode == PathMode.ro);
	assert(readonlyTarget.symlinks.canFind(PlannedSandboxSymlink(skills, target)));

	ResolvedSandbox writableHome;
	writableHome.env["HOME"] = home;
	writableHome.paths.set(home, PathMode.rw, origin);
	auto hiddenTarget = planWithSupport(writableHome);
	assert(!hiddenTarget.mounts.any!(m => m.destination == target));
	writableHome.paths.set(target, PathMode.ro, origin);
	auto visibleTarget = planWithSupport(writableHome);
	mount = visibleTarget.mounts.find!(m => m.destination == target);
	assert(!mount.empty && mount.front.source == target && mount.front.mode == PathMode.ro);
	auto homeBind = visibleTarget.mounts.find!(m => m.destination == home);
	assert(!homeBind.empty && homeBind.front.source == home && homeBind.front.mode == PathMode.rw);
	// The HOME bind exposes the host symlink, so no separate link is needed.
	assert(!visibleTarget.symlinks.any!(link => link.location == skills));
	assert(readLink(skills) == target);
}

@("Sandbox init arguments restore the inherited open file limit")
unittest
{
	import std.conv : to;
	import cydo.foundation.process : withRaisedTestOpenFileLimit;

	withRaisedTestOpenFileLimit((ulong inherited, ulong raised) {
		ResolvedSandbox sandbox;
		auto prefixLease = testLaunch();
		scope (exit) prefixLease.release();
		assert(buildCommandPrefix(prefixLease.launch.artifacts, sandbox, "") ==
			[cydoBinaryPath, "sandbox-init", "--open-file-limit", inherited.to!string, "--"]);
	});
}
