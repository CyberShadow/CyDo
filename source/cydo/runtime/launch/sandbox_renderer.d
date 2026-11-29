module cydo.runtime.launch.sandbox_renderer;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;

import std.algorithm : canFind, splitter, startsWith;
import std.exception : enforce;
import std.file : exists, isDir, isFile, isSymlink, mkdirRecurse, readLink, tempDir;
import std.logger : tracef;
import std.path : buildPath, dirName, expandTilde, isAbsolute;
import std.process : environment;
import std.string : toStringz;
import std.typecons : Nullable;

import core.sys.posix.unistd : X_OK, access;

import ae.sys.file : realPath;

import cydo.runtime.config : PathMode;
import cydo.web.control : prepareControlDirectory;
import cydo.runtime.launch.sandbox_materialization : createGitConfigTempFile, createGroupTempFile,
	createPasswdTempFile, cleanup, emptyFilePath;
import cydo.runtime.launch.environment : effectiveChildEnvValue,
	isolatedChildHomeBaseline, resolveNativeHistoryProfile;
import cydo.runtime.launch.sandbox_paths : PathAccess, PlannedSandboxMount, PlannedSandboxSymlink,
	SandboxPathOrigin, SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.sandbox_resolver : cydoBinaryPath, planMounts;
import cydo.runtime.launch.types : RuntimeDirBase, NativeHistoryProfile, NativeHistoryRule,
	NativeProfileSupportRequirement, ProcessLaunch, ResolvedSandbox;

/// Look up an env value from the prepared launch environment, falling back to
/// the backend process environment when the sandbox did not override it.
string effectiveEnvValue(const string[string] env, string key, string fallback = "")
{
	if (auto value = key in env)
		return *value;
	return environment.get(key, fallback);
}

/// Resolve an executable using the effective launch PATH.
/// Returns an absolute path, or "" when it cannot be found/executed.
string resolveExecutablePath(string executable, const string[string] env)
{
	if (executable.length == 0)
		return "";

	auto requested = expandTilde(executable);
	if (requested.startsWith("/"))
		return isExecutableFile(requested) ? requested : "";

	auto pathVar = effectiveEnvValue(env, "PATH", "");
	foreach (dir; pathVar.splitter(':'))
	{
		if (dir.length == 0)
			continue;
		auto candidate = buildPath(expandTilde(dir), requested);
		if (isExecutableFile(candidate))
			return candidate;
	}
	return "";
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

/// Build the command prefix for an agent, including its memory scope and sandbox.
/// Append the inner command after the returned prefix.
string[] buildCommandPrefix(ref ResolvedSandbox sandbox, string workDir)
{
	return buildWrapperPrefix(sandbox, workDir) ~ sandboxInitArgs(Nullable!int.init);
}

/// Build the memory scope and sandbox wrappers for a per-process launch.
string[] buildWrapperPrefix(ref ResolvedSandbox sandbox, string workDir)
{
	auto scopePrefix = buildScopePrefix(sandbox);
	return scopePrefix ~ buildSandboxPrefix(sandbox, workDir, resolveNixCurrentSystem());
}

string[] sandboxInitArgs(Nullable!int execStatusFd)
{
	version (linux)
	{
		import std.conv : to;

		string[] args = [cydoBinaryPath, "sandbox-init"];
		if (!execStatusFd.isNull)
			args ~= ["--exec-status-fd", execStatusFd.get.to!string];
		return args ~ "--";
	}
	else
		return null;
}

private string[] buildScopePrefix(const ref ResolvedSandbox sandbox)
{
	version (linux)
	{
		import cydo.runtime.launch.memory_scope : memoryScopePrefix;
		return memoryScopePrefix(sandbox);
	}
	else
		return null;
}

private string[] buildSandboxPrefix(ref ResolvedSandbox sandbox, string workDir,
	string currentSystem, string[] bwrapCandidates = systemBwrapCandidates(),
	lazy string prefixTempDir = tempDir())
{
	if (!sandbox.useBwrap)
		return buildEnvPrefix(sandbox, workDir);

	auto originalTemps = sandbox.tempFiles;
	scope (failure)
	{
		ResolvedSandbox prefixTemps;
		prefixTemps.tempFiles = sandbox.tempFiles[originalTemps.length .. $];
		cleanup(prefixTemps);
		sandbox.tempFiles = originalTemps;
	}

	string[] args;

	args ~= findBwrap(bwrapCandidates);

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

		auto plan = planMounts(sandbox.paths, builtinMounts, builtinSymlinks, controlDir, sharedTmpBind);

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
		auto passwdTmp = createPasswdTempFile(prefixTempDir);
		if (passwdTmp.length > 0)
		{
			sandbox.tempFiles ~= passwdTmp;
			args ~= ["--ro-bind", passwdTmp, "/etc/passwd"];
		}

		// /etc/group injection
		auto groupTmp = createGroupTempFile(prefixTempDir);
		if (groupTmp.length > 0)
		{
			sandbox.tempFiles ~= groupTmp;
			args ~= ["--ro-bind", groupTmp, "/etc/group"];
		}

		// Git config injection
		auto gitTmp = createGitConfigTempFile(sandbox.gitName, sandbox.gitEmail, prefixTempDir);
		if (gitTmp.length > 0)
		{
			sandbox.tempFiles ~= gitTmp;
			auto home = environment.get("HOME", "");
			args ~= ["--ro-bind", gitTmp, buildPath(home, ".config/git/config")];
		}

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

	// Environment
	if (sandbox.isolate_environment)
	{
		args ~= "--clearenv";
		args ~= ["--setenv", "HOME", isolatedChildHomeBaseline()];

		auto nixPath = environment.get("NIX_PATH", "");
		if (nixPath.length > 0)
			args ~= ["--setenv", "NIX_PATH", nixPath];
	}

	foreach (k, v; sandbox.env)
		args ~= ["--setenv", k, v];

	// Working directory
	if (workDir.length > 0)
		args ~= ["--chdir", workDir];

	// Separator
	args ~= "--";

	return args;
}

/// Materialize a reusable process launch from a resolved sandbox and cwd.
ProcessLaunch prepareProcessLaunch(ResolvedSandbox sandbox,
	const ref NativeHistoryRule rule, const ref NativeHistoryProfile profile,
	string workDir, string executable = "", lazy string prefixTempDir = tempDir())
{
	auto evaluatedProfile = resolveNativeHistoryProfile(sandbox, rule);
	enforce(profile.driver == rule.driver,
		"Native history profile driver does not match its launch rule");
	enforce(profile.driver == evaluatedProfile.driver && profile.root == evaluatedProfile.root,
		"Native history profile does not match the rendered launch sandbox");
	return materializeProcessLaunch(sandbox, rule, profile, workDir, executable, prefixTempDir);
}

/// Return a launch clone with an additional runtime environment variable.
/// Rebuild the clone from the unmaterialized sandbox so its profile paths,
/// temporary files, executable, and prefix all reflect the overridden child env.
ProcessLaunch withProcessLaunchEnv(ProcessLaunch launch, string key, string value)
{
	auto sandbox = launch.preProfileSandbox;
	sandbox.env = launch.preProfileSandbox.env.dup;
	// The source launch retains ownership of its baseline temporary files.
	// Materialization records only resources created for this clone.
	sandbox.tempFiles = null;
	sandbox.env[key] = value;
	auto profile = resolveNativeHistoryProfile(sandbox, launch.nativeHistoryRule);
	return materializeProcessLaunch(sandbox, launch.nativeHistoryRule, profile,
		launch.workDir, launch.requestedExecutable);
}

private:

ProcessLaunch materializeProcessLaunch(ResolvedSandbox sandbox,
	const ref NativeHistoryRule rule, const ref NativeHistoryProfile profile,
	string workDir, string executable, lazy string prefixTempDir = tempDir())
{
	ProcessLaunch launch;
	launch.preProfileSandbox = sandbox;
	launch.preProfileSandbox.env = sandbox.env.dup;
	launch.preProfileSandbox.tempFiles = sandbox.tempFiles.dup;
	launch.sandbox = launch.preProfileSandbox;
	launch.sandbox.env = launch.preProfileSandbox.env.dup;
	launch.sandbox.tempFiles = launch.preProfileSandbox.tempFiles.dup;
	launch.nativeHistoryRule = NativeHistoryRule(rule.driver, rule.profileEnvName,
		rule.homeRelativeDefault, rule.homeSupportRequirements.dup);
	launch.nativeHistoryProfile = NativeHistoryProfile(profile.driver, profile.root);
	launch.workDir = workDir;
	launch.requestedExecutable = executable;

	materializeNativeHistoryProfile(launch.sandbox, rule, profile);
	launch.executablePath = resolveExecutablePath(executable, launch.sandbox.env);
	auto scopePrefix = buildScopePrefix(launch.sandbox);
	auto sandboxWrapper = buildSandboxPrefix(launch.sandbox, workDir, resolveNixCurrentSystem(),
		systemBwrapCandidates(), prefixTempDir);
	auto initArgs = sandboxInitArgs(Nullable!int.init);
	launch.wrapperPrefix = scopePrefix ~ sandboxWrapper;
	launch.sandboxPrefix = sandboxWrapper ~ initArgs;
	launch.cmdPrefix = launch.wrapperPrefix ~ initArgs;
	return launch;
}

void materializeNativeHistoryProfile(ref ResolvedSandbox sandbox,
	const ref NativeHistoryRule rule, const ref NativeHistoryProfile profile)
{
	enforce(profile.root.length > 0 && isAbsolute(profile.root),
		"Native history launch profile root must be an absolute directory: "
		~ profile.root);
	mkdirRecurse(profile.root);
	enforce(isDir(profile.root),
		"Native history launch profile root is not a directory: " ~ profile.root);
	sandbox.paths.require(profile.root, PathAccess.rw,
		SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
			rule.profileEnvName, "native history profile root"));
	auto rootView = sandbox.paths.exact(profile.root);
	enforce(!rootView.isNull && (rootView.get.effectiveMode == PathMode.rw
		|| rootView.get.effectiveMode == PathMode.always_rw),
		"Native history launch profile root is capped read-only by sandbox configuration: "
		~ profile.root);

	auto home = effectiveChildEnvValue(sandbox, "HOME");
	foreach (requirement; rule.homeSupportRequirements)
		sandbox.paths.require(buildPath(home.value, requirement.homeRelativePath),
			requirement.access,
			SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
				rule.profileEnvName, requirement.purpose));
}

bool isExecutableFile(string path)
{
	return exists(path) && isFile(path) && access(toStringz(path), X_OK) == 0;
}

/// Build an env-based command prefix for non-bwrap mode.
string[] buildEnvPrefix(ref ResolvedSandbox sandbox, string workDir)
{
	bool hasEnv = (sandbox.env !is null && sandbox.env.length > 0) || sandbox.isolate_environment;
	bool hasWorkDir = workDir.length > 0;

	if (!hasEnv && !hasWorkDir)
		return null;

	string[] args = ["env"];

	// Options (-i, -C) must come before KEY=VALUE assignments;
	// GNU env stops option parsing at the first NAME=VALUE argument.
	if (sandbox.isolate_environment)
		args ~= "-i";

	if (hasWorkDir)
		args ~= ["-C", workDir];

	if (sandbox.isolate_environment)
	{
		args ~= "HOME=" ~ isolatedChildHomeBaseline();
		auto nixPath = environment.get("NIX_PATH", "");
		if (nixPath.length > 0)
			args ~= "NIX_PATH=" ~ nixPath;
	}

	foreach (k, v; sandbox.env)
		args ~= k ~ "=" ~ v;

	return args;
}

private string[] systemBwrapCandidates()
{
	string[] candidates = ["/run/wrappers/bin/bwrap", "/usr/bin/bwrap"];
	foreach (dir; environment.get("PATH", "").splitter(':'))
		candidates ~= buildPath(dir, "bwrap");
	return candidates;
}

/// Find the bwrap binary.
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

unittest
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

unittest
{
	import std.file : exists, rmdirRecurse;

	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = false;
	sandbox.isolate_processes = false;
	sandbox.isolate_environment = false;
	sandbox.env["CYDO_TEST_TOKEN"] = "value";
	auto profileRoot = "/tmp/cydo-renderer-basic-profile";
	if (exists(profileRoot))
		rmdirRecurse(profileRoot);
	scope (exit)
		if (exists(profileRoot))
			rmdirRecurse(profileRoot);
	auto rule = rendererTestNativeHistoryRule();
	auto profile = rendererTestNativeHistoryProfile(sandbox, rule, profileRoot);

	auto launch = prepareProcessLaunch(sandbox, rule, profile, "/tmp/cydo-launch");
	assert(launch.workDir == "/tmp/cydo-launch");
	assert(launch.cmdPrefix[0 .. 3] == ["env", "-C", "/tmp/cydo-launch"]);
	assert(launch.cmdPrefix.canFind("CYDO_TEST_TOKEN=value"));
	assert(launch.cmdPrefix.canFind("CYDO_TEST_NATIVE_HISTORY_ROOT=" ~ profileRoot));

	// Preparing a launch should not mutate the caller's sandbox state.
	assert(sandbox.tempFiles.length == 0);
}

unittest
{
	import std.algorithm : canFind;
	import std.file : exists, mkdirRecurse, remove, rmdirRecurse, write;
	import std.path : buildPath;
	import cydo.runtime.config : AgentDriver;

	auto root = buildPath("/tmp", "cydo-launch-native-history-materialization");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto fakeBin = buildPath(root, "bin");
	auto home = buildPath(root, "home");
	auto profileRoot = buildPath(root, "claude-profile");
	auto stateFile = buildPath(home, ".claude.json");
	auto dataDir = buildPath(home, ".local", "share", "claude");
	mkdirRecurse(fakeBin);
	mkdirRecurse(dataDir);
	write(buildPath(fakeBin, "bwrap"), "");
	write(stateFile, "{}");
	auto env = ScopedEnv(["PATH": fakeBin ~ ":" ~ environment.get("PATH", "")]);

	auto rule = NativeHistoryRule(
		AgentDriver.claude,
		"CLAUDE_CONFIG_DIR",
		".claude",
		[
			NativeProfileSupportRequirement(".claude.json", PathAccess.rw,
				"Claude state file"),
			NativeProfileSupportRequirement(".local/share/claude", PathAccess.ro,
				"Claude data directory"),
		],
	);
	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = true;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.env["HOME"] = home;
	sandbox.env["CLAUDE_CONFIG_DIR"] = profileRoot;
	auto profile = resolveNativeHistoryProfile(sandbox, rule);
	assert(!exists(profileRoot));
	assert(sandbox.paths.exact(profileRoot).isNull);

	auto launch = prepareProcessLaunch(sandbox, rule, profile, "");
	scope (exit)
		foreach (tempFile; launch.sandbox.tempFiles)
			if (exists(tempFile))
				remove(tempFile);
	assert(exists(profileRoot));
	assert(launch.preProfileSandbox.paths.exact(profileRoot).isNull);
	auto rootView = launch.sandbox.paths.exact(profileRoot).get;
	assert(rootView.requirement.get.access == PathAccess.rw);
	assert(rootView.effectiveMode == PathMode.rw);
	auto stateView = launch.sandbox.paths.exact(stateFile).get;
	assert(stateView.requirement.get.access == PathAccess.rw);
	assert(stateView.effectiveMode == PathMode.rw);
	auto dataView = launch.sandbox.paths.exact(dataDir).get;
	assert(dataView.requirement.get.access == PathAccess.ro);
	assert(dataView.effectiveMode == PathMode.ro);
	assert(launch.cmdPrefix.canFind(["--bind", profileRoot, profileRoot]));
	assert(launch.cmdPrefix.canFind(["--bind", stateFile, stateFile]));
	assert(launch.cmdPrefix.canFind(["--ro-bind", dataDir, dataDir]));
}

unittest
{
	import std.algorithm : canFind;
	import cydo.runtime.config : AgentDriver;

	auto sandboxRuntime = TestDir("rt");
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

	auto root = buildPath("/tmp", "cydo-launch-native-history-readonly-profile");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto fakeBin = buildPath(root, "bin");
	auto prefixTempDir = buildPath(root, "prefix-temps");
	auto home = buildPath(root, "home");
	auto readOnlyWorktree = buildPath(root, "read-only-worktree");
	mkdirRecurse(fakeBin);
	mkdirRecurse(prefixTempDir);
	mkdirRecurse(home);
	mkdirRecurse(readOnlyWorktree);
	write(buildPath(fakeBin, "bwrap"), "");

	auto env = ScopedEnv([
		"PATH": fakeBin ~ ":" ~ environment.get("PATH", ""),
	]);

	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = true;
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

unittest
{
	import core.stdc.errno : EISDIR;
	import std.exception : collectException;
	import std.file : FileException, SpanMode, dirEntries, exists, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath;
	import std.process : environment;
	import cydo.runtime.config : AgentDriver;

	auto root = buildPath("/tmp", "cydo-launch-native-history-prefix-cleanup");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto fakeBin = buildPath(root, "bin");
	auto prefixTempDir = buildPath(root, "prefix-temps");
	auto hostHome = buildPath(root, "host-home");
	auto childHome = buildPath(root, "child-home");
	auto profileRoot = buildPath(root, "profile");
	auto retainedTemp = buildPath(root, "retained-temp");
	mkdirRecurse(fakeBin);
	mkdirRecurse(prefixTempDir);
	auto gitConfig = buildPath(hostHome, ".config", "git", "config");
	mkdirRecurse(gitConfig);
	mkdirRecurse(childHome);
	write(buildPath(fakeBin, "bwrap"), "");
	write(retainedTemp, "retained");

	auto env = ScopedEnv([
		"HOME": hostHome,
		"PATH": fakeBin ~ ":" ~ environment.get("PATH", ""),
		"USER": "root",
	]);

	auto sandboxRuntime = TestDir("rt");
	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = true;
	sandbox.runtimeBase = RuntimeDirBase(sandboxRuntime.path, "cydo");
	sandbox.gitName = "prefix cleanup";
	sandbox.env["HOME"] = childHome;
	sandbox.env["CODEX_HOME"] = profileRoot;
	sandbox.tempFiles = [retainedTemp];
	auto rule = NativeHistoryRule(AgentDriver.codex, "CODEX_HOME", ".codex", null);
	auto profile = resolveNativeHistoryProfile(sandbox, rule);
	auto error = collectException!FileException(
		prepareProcessLaunch(sandbox, rule, profile, "", "", prefixTempDir));
	assert(error !is null, "Expected reading the Git config directory to fail");
	assert(error.errno == EISDIR && error.msg.startsWith(gitConfig ~ ":"), error.msg);
	assert(exists(retainedTemp));
	foreach (entry; dirEntries(prefixTempDir, SpanMode.shallow))
		assert(false, "failed prefix materialization leaked temp file: " ~ entry.name);
}

unittest
{
	import std.file : exists, rmdirRecurse;

	ResolvedSandbox sandbox;
	sandbox.isolate_filesystem = false;
	sandbox.isolate_processes = false;
	sandbox.isolate_environment = false;
	sandbox.env["A"] = "1";
	auto profileRoot = "/tmp/cydo-renderer-clone-profile";
	if (exists(profileRoot))
		rmdirRecurse(profileRoot);
	scope (exit)
		if (exists(profileRoot))
			rmdirRecurse(profileRoot);
	auto rule = rendererTestNativeHistoryRule();
	auto profile = rendererTestNativeHistoryProfile(sandbox, rule, profileRoot);

	auto source = prepareProcessLaunch(sandbox, rule, profile, "/tmp/cydo-launch");
	source.sandbox.tempFiles = ["/tmp/original-temp"];
	auto sourcePaths = source.sandbox.paths.snapshot;
	auto sourceTempFiles = source.sandbox.tempFiles.dup;
	auto sourceEnv = source.sandbox.env.dup;
	auto sourcePrefix = source.cmdPrefix.dup;

	auto first = withProcessLaunchEnv(source, "B", "2");
	auto second = withProcessLaunchEnv(source, "C", "3");
	assert(source.sandbox.paths.snapshot == sourcePaths);
	assert(source.sandbox.tempFiles == sourceTempFiles);
	assert(source.sandbox.env == sourceEnv);
	assert(source.cmdPrefix == sourcePrefix);
	assert(("B" in source.sandbox.env) is null);
	assert(("C" in source.sandbox.env) is null);
	assert(first.sandbox.env["A"] == "1");
	assert(first.sandbox.env["B"] == "2");
	assert(second.sandbox.env["A"] == "1");
	assert(second.sandbox.env["C"] == "3");
	assert(first.sandbox.tempFiles.length == 0);
	assert(second.sandbox.tempFiles.length == 0);
	assert(first.cmdPrefix[0 .. 3] == ["env", "-C", "/tmp/cydo-launch"]);
	assert(second.cmdPrefix[0 .. 3] == ["env", "-C", "/tmp/cydo-launch"]);
	assert(first.cmdPrefix.canFind("A=1"));
	assert(first.cmdPrefix.canFind("B=2"));
	assert(second.cmdPrefix.canFind("A=1"));
	assert(second.cmdPrefix.canFind("C=3"));
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import cydo.runtime.config : AgentDriver;

	auto root = buildPath("/tmp", "cydo-launch-native-history-clone");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto firstHome = buildPath(root, "first-home");
	auto secondHome = buildPath(root, "second-home");
	auto explicitProfile = buildPath(root, "explicit-profile");
	mkdirRecurse(firstHome);
	mkdirRecurse(secondHome);

	auto rule = NativeHistoryRule(
		AgentDriver.claude,
		"CLAUDE_CONFIG_DIR",
		".claude",
		[
			NativeProfileSupportRequirement(".claude.json", PathAccess.rw,
				"Claude state file"),
			NativeProfileSupportRequirement(".local/share/claude", PathAccess.ro,
				"Claude data directory"),
		],
	);
	ResolvedSandbox sandbox;
	sandbox.env["HOME"] = firstHome;
	auto sourceProfile = resolveNativeHistoryProfile(sandbox, rule);
	auto source = prepareProcessLaunch(sandbox, rule, sourceProfile, "");
	auto sourcePaths = source.sandbox.paths.snapshot;
	auto sourceEnv = source.sandbox.env.dup;
	auto sourcePrefix = source.cmdPrefix.dup;
	auto oldStateFile = buildPath(firstHome, ".claude.json");
	auto oldDataDir = buildPath(firstHome, ".local", "share", "claude");
	assert(source.preProfileSandbox.paths.exact(sourceProfile.root).isNull);
	assert(source.preProfileSandbox.paths.exact(oldStateFile).isNull);
	assert(source.preProfileSandbox.paths.exact(oldDataDir).isNull);

	auto homeOverride = withProcessLaunchEnv(source, "HOME", secondHome);
	auto secondProfileRoot = buildPath(secondHome, ".claude");
	assert(homeOverride.nativeHistoryProfile.root == secondProfileRoot);
	assert(exists(secondProfileRoot));
	assert(homeOverride.sandbox.paths.exact(sourceProfile.root).isNull);
	assert(homeOverride.sandbox.paths.exact(oldStateFile).isNull);
	assert(homeOverride.sandbox.paths.exact(oldDataDir).isNull);
	assert(homeOverride.sandbox.paths.exact(secondProfileRoot).get.effectiveMode == PathMode.rw);
	assert(homeOverride.sandbox.paths.exact(buildPath(secondHome, ".claude.json"))
		.get.effectiveMode == PathMode.rw);
	assert(homeOverride.sandbox.paths.exact(buildPath(secondHome, ".local", "share", "claude"))
		.get.effectiveMode == PathMode.ro);

	auto profileOverride = withProcessLaunchEnv(source, "CLAUDE_CONFIG_DIR", explicitProfile);
	assert(profileOverride.nativeHistoryProfile.root == explicitProfile);
	assert(exists(explicitProfile));
	assert(profileOverride.sandbox.paths.exact(sourceProfile.root).isNull);
	assert(profileOverride.sandbox.paths.exact(oldStateFile).get.effectiveMode == PathMode.rw);
	assert(profileOverride.sandbox.paths.exact(oldDataDir).get.effectiveMode == PathMode.ro);

	assert(source.nativeHistoryProfile.root == sourceProfile.root);
	assert(source.sandbox.paths.snapshot == sourcePaths);
	assert(source.sandbox.env == sourceEnv);
	assert(source.cmdPrefix == sourcePrefix);
	assert(source.sandbox.paths.exact(sourceProfile.root).get.effectiveMode == PathMode.rw);
	assert(source.sandbox.paths.exact(oldStateFile).get.effectiveMode == PathMode.rw);
	assert(source.sandbox.paths.exact(oldDataDir).get.effectiveMode == PathMode.ro);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import cydo.runtime.config : AgentDriver;

	auto root = buildPath("/tmp", "cydo-launch-native-history-profile-overrides");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto home = buildPath(root, "home");
	mkdirRecurse(home);
	NativeHistoryRule[] rules = [
		NativeHistoryRule(AgentDriver.codex, "CODEX_HOME", ".codex", null),
		NativeHistoryRule(AgentDriver.copilot, "COPILOT_HOME", ".copilot", null),
	];

	foreach (rule; rules)
	{
		auto sourceRoot = buildPath(root, rule.profileEnvName ~ "-source");
		auto overrideRoot = buildPath(root, rule.profileEnvName ~ "-override");
		ResolvedSandbox sandbox;
		sandbox.env["HOME"] = home;
		sandbox.env[rule.profileEnvName] = sourceRoot;
		auto sourceProfile = resolveNativeHistoryProfile(sandbox, rule);
		auto source = prepareProcessLaunch(sandbox, rule, sourceProfile, "");
		auto sourcePaths = source.sandbox.paths.snapshot;
		auto sourceEnv = source.sandbox.env.dup;
		auto sourceTempFiles = source.sandbox.tempFiles.dup;
		auto sourcePrefix = source.cmdPrefix.dup;

		auto clone = withProcessLaunchEnv(source, rule.profileEnvName, overrideRoot);
		assert(clone.nativeHistoryProfile.root == overrideRoot);
		assert(exists(overrideRoot));
		assert(clone.sandbox.paths.exact(sourceRoot).isNull);
		assert(clone.sandbox.paths.exact(overrideRoot).get.effectiveMode == PathMode.rw);
		assert(source.sandbox.paths.exact(overrideRoot).isNull);
		assert(source.nativeHistoryProfile.root == sourceRoot);
		assert(source.sandbox.paths.snapshot == sourcePaths);
		assert(source.sandbox.env == sourceEnv);
		assert(source.sandbox.tempFiles == sourceTempFiles);
		assert(source.cmdPrefix == sourcePrefix);
	}
}

unittest
{
	import std.file : exists, mkdirRecurse, remove, rmdirRecurse, write;
	import std.path : buildPath;
	import cydo.runtime.launch.sandbox_paths : PathAccess;

	auto root = buildPath("/tmp", "cydo-renderer-derived-launch");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);

	auto fakeBin = buildPath(root, "bin");
	mkdirRecurse(fakeBin);
	write(buildPath(fakeBin, "bwrap"), "");
	auto env = ScopedEnv(["PATH": fakeBin ~ ":" ~ environment.get("PATH", "")]);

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
	auto source = prepareProcessLaunch(sandbox, rule, profile, "");
	auto sourcePaths = source.sandbox.paths.snapshot;
	auto sourceTempFiles = source.sandbox.tempFiles.dup;
	auto sourceEnv = source.sandbox.env.dup;
	auto sourcePrefix = source.cmdPrefix.dup;
	auto configuredPaths = [logicalHostMount, logicalSecondHostMount];
	auto sourceMounts = plannedMountSubsequence(sourcePrefix, configuredPaths);
	assert(sourceMounts == [
		"--ro-bind", logicalHostMount, logicalHostMount,
		"--ro-bind", logicalSecondHostMount, logicalSecondHostMount,
	]);

	auto first = withProcessLaunchEnv(source, "B", "2");
	auto second = withProcessLaunchEnv(source, "C", "3");
	scope (exit)
	{
		foreach (tempFile; source.sandbox.tempFiles)
			if (exists(tempFile))
				remove(tempFile);
		foreach (tempFile; first.sandbox.tempFiles)
			if (exists(tempFile))
				remove(tempFile);
		foreach (tempFile; second.sandbox.tempFiles)
			if (exists(tempFile))
				remove(tempFile);
	}

	assert(source.sandbox.paths.snapshot == sourcePaths);
	assert(source.sandbox.tempFiles == sourceTempFiles);
	assert(source.sandbox.env == sourceEnv);
	assert(source.cmdPrefix == sourcePrefix);
	assert(first.sandbox.paths.snapshot == sourcePaths);
	assert(second.sandbox.paths.snapshot == sourcePaths);
	assert(first.sandbox.env["A"] == "1");
	assert(first.sandbox.env["B"] == "2");
	assert(second.sandbox.env["A"] == "1");
	assert(second.sandbox.env["C"] == "3");
	assert(first.cmdPrefix.canFind(["--setenv", "A", "1"]));
	assert(first.cmdPrefix.canFind(["--setenv", "B", "2"]));
	assert(second.cmdPrefix.canFind(["--setenv", "A", "1"]));
	assert(second.cmdPrefix.canFind(["--setenv", "C", "3"]));
	assert(plannedMountSubsequence(first.cmdPrefix, configuredPaths) == sourceMounts);
	assert(plannedMountSubsequence(second.cmdPrefix, configuredPaths) == sourceMounts);
	size_t separator = first.cmdPrefix.length;
	size_t firstMountStart = first.cmdPrefix.length;
	size_t secondMountStart = first.cmdPrefix.length;
	foreach (i; 0 .. first.cmdPrefix.length)
	{
		if (first.cmdPrefix[i] == "--")
		{
			separator = i;
		}
		else if ((first.cmdPrefix[i] == "--ro-bind" || first.cmdPrefix[i] == "--bind")
			&& i + 2 < first.cmdPrefix.length
			&& first.cmdPrefix[i + 1] == logicalHostMount
			&& first.cmdPrefix[i + 2] == logicalHostMount)
			firstMountStart = i;
		else if ((first.cmdPrefix[i] == "--ro-bind" || first.cmdPrefix[i] == "--bind")
			&& i + 2 < first.cmdPrefix.length
			&& first.cmdPrefix[i + 1] == logicalSecondHostMount
			&& first.cmdPrefix[i + 2] == logicalSecondHostMount)
			secondMountStart = i;
	}
	assert(separator < first.cmdPrefix.length);
	assert(firstMountStart < secondMountStart);
	auto divergentFirstPrefix = first.cmdPrefix[0 .. separator].dup;
	divergentFirstPrefix ~= ["--bind", logicalHostMount, logicalHostMount];
	divergentFirstPrefix ~= first.cmdPrefix[separator .. $];
	assert(plannedMountSubsequence(divergentFirstPrefix,
		configuredPaths) != sourceMounts);
	auto missingFirstPrefix = first.cmdPrefix[0 .. firstMountStart].dup;
	missingFirstPrefix ~= first.cmdPrefix[firstMountStart + 3 .. $];
	assert(plannedMountSubsequence(missingFirstPrefix, configuredPaths) != sourceMounts);
	auto swappedFirstPrefix = first.cmdPrefix.dup;
	swappedFirstPrefix[firstMountStart .. firstMountStart + 3]
		= first.cmdPrefix[secondMountStart .. secondMountStart + 3];
	swappedFirstPrefix[secondMountStart .. secondMountStart + 3]
		= first.cmdPrefix[firstMountStart .. firstMountStart + 3];
	assert(plannedMountSubsequence(swappedFirstPrefix, configuredPaths) != sourceMounts);

	auto repeatedSourcePrefix = buildCommandPrefix(source.sandbox, source.workDir);
	auto repeatedFirstPrefix = buildCommandPrefix(first.sandbox, first.workDir);
	auto repeatedSecondPrefix = buildCommandPrefix(second.sandbox, second.workDir);
	assert(plannedMountSubsequence(repeatedSourcePrefix, configuredPaths) == sourceMounts);
	assert(plannedMountSubsequence(repeatedFirstPrefix, configuredPaths) == sourceMounts);
	assert(plannedMountSubsequence(repeatedSecondPrefix, configuredPaths) == sourceMounts);
	assert(source.sandbox.paths.snapshot == sourcePaths);
	assert(first.sandbox.paths.snapshot == sourcePaths);
	assert(second.sandbox.paths.snapshot == sourcePaths);

	auto sourceTempFilesBeforeMutation = source.sandbox.tempFiles.dup;
	auto sourceEnvBeforeMutation = source.sandbox.env.dup;
	auto secondTempFilesBeforeMutation = second.sandbox.tempFiles.dup;
	auto secondEnvBeforeMutation = second.sandbox.env.dup;
	auto derivedTempFile = buildPath(root, "derived-temp");
	write(derivedTempFile, "");
	first.sandbox.env["DERIVED_ONLY"] = "present";
	first.sandbox.tempFiles ~= derivedTempFile;
	first.sandbox.paths.require(logicalHostMount, PathAccess.rw,
		SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
			"derived launch", "derived write"));
	assert(("B" in source.sandbox.env) is null);
	assert(("C" in source.sandbox.env) is null);
	assert(("DERIVED_ONLY" in source.sandbox.env) is null);
	assert(source.sandbox.tempFiles == sourceTempFilesBeforeMutation);
	assert(source.sandbox.env == sourceEnvBeforeMutation);
	assert(second.sandbox.tempFiles == secondTempFilesBeforeMutation);
	assert(second.sandbox.env == secondEnvBeforeMutation);
	assert(first.sandbox.tempFiles.canFind(derivedTempFile));
	assert(source.sandbox.paths.snapshot == sourcePaths);
	assert(second.sandbox.paths.snapshot == sourcePaths);
	assert(source.sandbox.paths.exact(logicalHostMount).get.effectiveMode == PathMode.ro);
	assert(second.sandbox.paths.exact(logicalHostMount).get.effectiveMode == PathMode.ro);
	assert(first.sandbox.paths.exact(logicalHostMount).get.effectiveMode == PathMode.rw);
}

unittest
{
	import std.file : mkdirRecurse, remove, rmdirRecurse, symlink, write;
	import std.path : buildPath;

	import ae.sys.file : realPath;

	// Paths are added to the sandbox after resolveSandbox (task dir,
	// worktree, git dirs); they must still be mounted at their physical paths
	// with the traversed symlinks recreated, so planning happens at render time.
	auto root = buildPath(realPath("/tmp"), "cydo-renderer-symlink");
	if (exists(root))
		rmdirRecurse(root);
	scope(exit)
		if (exists(root))
			rmdirRecurse(root);

	// findBwrap only produces argv[0]; satisfy it in environments without a
	// real bwrap (the Nix build sandbox).
	auto fakeBin = buildPath(root, "bin");
	mkdirRecurse(fakeBin);
	write(buildPath(fakeBin, "bwrap"), "");
	auto env = ScopedEnv(["PATH": fakeBin ~ ":" ~ environment.get("PATH", "")]);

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

	auto args = buildCommandPrefix(sandbox, "");
	scope(exit)
		foreach (tempFile; sandbox.tempFiles)
			remove(tempFile);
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

	auto binDir = buildPath("/tmp", "cydo-launch-bin");
	auto binPath = buildPath(binDir, "cydo-test-exec");
	mkdirRecurse(binDir);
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
	auto launch = prepareProcessLaunch(sandbox, rule, profile, "", "cydo-test-exec");
	assert(launch.executablePath == binPath);
	assert(executableMountPaths(binPath).canFind(binDir));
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
	import std.process : execute, environment;
	import cydo.runtime.launch.sandbox_materialization : taskTmpAgentPath,
		taskTmpHostPath;

	auto root = buildPath("/tmp", "cydo-renderer-task-tmp");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto sharedTmp = buildPath(root, "shared");
	auto hostTmp = taskTmpHostPath(sharedTmp, 7);
	mkdirRecurse(hostTmp);
	write(buildPath(hostTmp, "input"), "from-host\n");

	auto env = ScopedEnv(["TMPDIR": buildPath(root, "inherited")]);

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
	auto prefix = buildCommandPrefix(sandbox, "");
	scope (exit) cleanup(sandbox);
	auto result = execute(prefix ~ command);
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

	auto root = buildPath("/tmp", "cydo-launch-npm-layout");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);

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

	auto root = buildPath("/tmp", "cydo-renderer-all-modes");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);

	auto fakeBin = buildPath(root, "bin");
	mkdirRecurse(fakeBin);
	write(buildPath(fakeBin, "bwrap"), "");
	auto env = ScopedEnv(["PATH": fakeBin ~ ":" ~ environment.get("PATH", "")]);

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

	auto args = buildCommandPrefix(sandbox, "");
	auto repeatedArgs = buildCommandPrefix(sandbox, "");
	scope (exit)
		foreach (tempFile; sandbox.tempFiles)
			if (exists(tempFile))
				remove(tempFile);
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

	auto root = buildPath("/tmp", "cydo-renderer-nix-mount");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
	{
		if (exists(root))
			rmdirRecurse(root);
	}

	auto fakeBin = buildPath(root, "bin");
	mkdirRecurse(fakeBin);
	write(buildPath(fakeBin, "bwrap"), "");
	auto env = ScopedEnv(["PATH": fakeBin ~ ":" ~ environment.get("PATH", "")]);

	auto nixMount = ["--ro-bind", "/nix", "/nix"];
	auto requirementOrigin = SandboxPathOrigin(
		SandboxPathOriginKind.launchRequirement, "renderer nix mount", "required path");
	auto configOrigin = SandboxPathOrigin(
		SandboxPathOriginKind.globalConfig, "renderer nix mount", "user path");

	auto requiredRuntime = TestDir("rt");
	ResolvedSandbox required;
	required.isolate_filesystem = true;
	required.runtimeBase = RuntimeDirBase(requiredRuntime.path, "cydo");
	required.paths.requireReadVisible("/nix/store", requirementOrigin);
	assert(!required.paths.exact("/nix").isNull);
	auto requiredArgs = buildSandboxPrefix(required, "", "");
	assert(rendererSequenceCount(requiredArgs, nixMount) == 1);

	auto withoutNixRuntime = TestDir("rt");
	ResolvedSandbox withoutNix;
	withoutNix.isolate_filesystem = true;
	withoutNix.runtimeBase = RuntimeDirBase(withoutNixRuntime.path, "cydo");
	auto withoutNixArgs = buildSandboxPrefix(withoutNix, "", "");
	assert(rendererSequenceCount(withoutNixArgs, nixMount) == 0);

	auto nixOsRuntime = TestDir("rt");
	ResolvedSandbox nixOs;
	nixOs.isolate_filesystem = true;
	nixOs.runtimeBase = RuntimeDirBase(nixOsRuntime.path, "cydo");
	auto nixOsArgs = buildSandboxPrefix(nixOs, "", "/run/current-system");
	assert(rendererSequenceCount(nixOsArgs, nixMount) == 1);

	auto configuredRuntime = TestDir("rt");
	ResolvedSandbox configured;
	configured.isolate_filesystem = true;
	configured.runtimeBase = RuntimeDirBase(configuredRuntime.path, "cydo");
	configured.paths.set("/nix", PathMode.ro, configOrigin);
	configured.paths.requireReadVisible("/nix/store", requirementOrigin);
	auto configuredArgs = buildSandboxPrefix(configured, "", "");
	assert(rendererSequenceCount(configuredArgs, nixMount) == 1);

	assert(withoutNixArgs[$ - 1] == "--");

	AgentSandboxConfig agent;
	agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env) {};
	auto isolated = resolveSandbox(SandboxConfig.init, SandboxConfig.init,
		SandboxConfig.init, agent, "");
	auto isolatedRuntime = TestDir("rt");
	isolated.runtimeBase = RuntimeDirBase(isolatedRuntime.path, "cydo");
	auto isolatedArgs = buildCommandPrefix(isolated, "");
	assert(isolatedArgs.canFind(["--unshare-pid", "--as-pid-1"]));
	assert(isolatedArgs[$ - 4 .. $] == ["--", cydoBinaryPath, "sandbox-init", "--"]);
	assert(isolatedArgs.canFind(["--ro-bind", cydoBinaryDir(), cydoBinaryDir()]));
	assert(isolated.paths.exact(cydoBinaryDir()).get.requirement.get.access == PathAccess.ro);

	import configy.attributes : SetInfo;
	SandboxConfig fsConfig;
	fsConfig.isolate_processes = SetInfo!bool(false);
	auto fsOnly = resolveSandbox(fsConfig, SandboxConfig.init, SandboxConfig.init, agent, "");
	fsOnly.runtimeBase = isolated.runtimeBase;
	auto fsArgs = buildCommandPrefix(fsOnly, "");
	assert(!fsArgs.canFind("--unshare-pid"));
	assert(fsArgs[$ - 4 .. $] == ["--", cydoBinaryPath, "sandbox-init", "--"]);
	assert(fsArgs.canFind(["--ro-bind", cydoBinaryDir(), cydoBinaryDir()]));

	foreach (sandbox; [required, withoutNix, configured, isolated, fsOnly])
		foreach (tempFile; sandbox.tempFiles)
			if (exists(tempFile))
				remove(tempFile);
}

unittest
{
	import std.file : exists, mkdirRecurse, remove, rmdirRecurse, symlink, write;
	import std.path : buildPath;

	import std.file : mkdir, tempDir;
	import std.uuid : randomUUID;

	auto root = buildPath(tempDir(), "cydo-renderer-executable-" ~ randomUUID().toString());
	mkdir(root);
	scope (exit) rmdirRecurse(root);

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
	auto args = buildSandboxPrefix(sandbox, "", "", [bwrap]);
	assert(rendererSequenceCount(args, ["--ro-bind", physicalDir, physicalDir]) == 1);

	foreach (tempFile; sandbox.tempFiles)
		if (exists(tempFile))
			remove(tempFile);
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

	auto root = buildPath("/tmp", "cydo-renderer-tmpfs-children");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);

	auto fakeBin = buildPath(root, "bin");
	mkdirRecurse(fakeBin);
	write(buildPath(fakeBin, "bwrap"), "");
	auto env = ScopedEnv(["PATH": fakeBin ~ ":" ~ environment.get("PATH", "")]);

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

		auto args = buildCommandPrefix(sandbox, "");
		scope (exit)
			foreach (tempFile; sandbox.tempFiles)
				if (exists(tempFile))
					remove(tempFile);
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

version (linux) unittest // Env and direct launches execute the rendered sandbox-init stanza.
{
	import std.process : execute;

	ResolvedSandbox sandbox;
	auto direct = buildCommandPrefix(sandbox, "");
	assert(direct == [cydoBinaryPath, "sandbox-init", "--"]);

	sandbox.env["CYDO_TEST_MARK"] = "value";
	auto env = buildCommandPrefix(sandbox, "");
	assert(env == ["env", "CYDO_TEST_MARK=value", cydoBinaryPath, "sandbox-init", "--"]);

	foreach (prefix; [direct, env])
		assert(execute(prefix ~ ["/bin/sh", "-c", "exit 7"]).status == 7);
}

version (linux) unittest // Scope wrapping preserves the sandbox command and survives launch cloning.
{
	import cydo.runtime.config : MemorySize;
	import cydo.runtime.launch.types : AgentMemoryScope, AgentScopeHost, MemoryLimits;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : mkdir, remove, rmdirRecurse, setAttributes, tempDir, write;
	import std.uuid : randomUUID;

	auto bin = buildPath(tempDir(), "cydo-scope-prefix-" ~ randomUUID().toString());
	mkdir(bin);
	scope (exit) rmdirRecurse(bin);
	auto env = ScopedEnv(["PATH": bin]);
	auto systemdRun = buildPath(bin, "systemd-run");
	write(systemdRun, "");
	setAttributes(systemdRun, octal!700);
	write(buildPath(bin, "bwrap"), "");

	enum slice = "cydo-test.slice";
	auto scopePart = [systemdRun, "--user", "--scope", "--quiet", "--collect",
		"--expand-environment=no", "--slice=" ~ slice, "--property=OOMPolicy=continue",
		"--property=BindsTo=cydo.service", "--property=StopPropagatedFrom=cydo.service",
		"--property=Before=cydo.service", "--property=MemoryMax=8589934592", "--"];
	MemoryLimits limits;
	limits.max = MemorySize.fromString("8G");
	auto memoryScope = AgentMemoryScope(limits, AgentScopeHost(slice, "cydo.service"));

	auto bwrapSandboxRuntime = TestDir("rt");
	ResolvedSandbox bwrapSandbox;
	bwrapSandbox.isolate_processes = true;
	bwrapSandbox.runtimeBase = RuntimeDirBase(bwrapSandboxRuntime.path, "cydo");
	auto bwrapPrefix = buildCommandPrefix(bwrapSandbox, bin);
	assert(bwrapPrefix[0] == findBwrap());
	bwrapSandbox.memoryScope = memoryScope;
	assert(buildCommandPrefix(bwrapSandbox, bin) == scopePart ~ bwrapPrefix);

	ResolvedSandbox envSandbox;
	envSandbox.isolate_environment = true;
	auto rule = rendererTestNativeHistoryRule();
	auto profile = rendererTestNativeHistoryProfile(envSandbox, rule, buildPath(bin, "profile"));
	auto envPrefix = buildCommandPrefix(envSandbox, bin);
	assert(envPrefix[0 .. 4] == ["env", "-i", "-C", bin]);
	envSandbox.memoryScope = memoryScope;
	assert(buildCommandPrefix(envSandbox, bin) == scopePart ~ envPrefix);

	auto launch = prepareProcessLaunch(envSandbox, rule, profile, bin);
	scope (exit) cleanup(launch.sandbox);
	assert(launch.sandboxPrefix == envPrefix);
	assert(launch.cmdPrefix == scopePart ~ launch.sandboxPrefix);
	assert(launch.cmdPrefix == launch.wrapperPrefix ~ [cydoBinaryPath, "sandbox-init", "--"]);
	auto clone = withProcessLaunchEnv(launch, "MARK", "clone");
	scope (exit) cleanup(clone.sandbox);
	assert(clone.sandboxPrefix.canFind("MARK=clone"));
	assert(!clone.sandboxPrefix.canFind(systemdRun));
	assert(clone.cmdPrefix == scopePart ~ clone.sandboxPrefix);
	assert(clone.cmdPrefix == clone.wrapperPrefix ~ [cydoBinaryPath, "sandbox-init", "--"]);
	assert(!clone.cmdPrefix.canFind("--exec-status-fd"));

	foreach (unit, propertyValue; ["_cydo.service": "_cydo.service", "-cydo.service": "-cydo.service",
		`cydo@a\x2db.service`: `cydo@a\\x2db.service`])
	{
		envSandbox.memoryScope = AgentMemoryScope(limits, AgentScopeHost(slice, unit));
		auto args = buildCommandPrefix(envSandbox, bin);
		assert(args.canFind("--property=BindsTo=" ~ propertyValue));
		assert(args.canFind("--property=StopPropagatedFrom=" ~ propertyValue));
		assert(args.canFind("--property=Before=" ~ propertyValue));
	}

	remove(systemdRun);
	bwrapSandbox.isolate_filesystem = true;
	bwrapSandbox.gitName = "Scope test";
	bwrapSandbox.gitEmail = "scope@example.invalid";
	scope (exit) cleanup(bwrapSandbox);
	auto error = collectException(buildCommandPrefix(bwrapSandbox, bin));
	assert(bwrapSandbox.tempFiles.length == 0);
	assert(error !is null);
	assert(error.msg.canFind("systemd-run") && error.msg.canFind("memory limits"), error.msg);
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
	auto root = buildPath(tempDir(), "cydo-empty-" ~ randomUUID().toString());
	mkdirRecurse(root);
	scope (exit) rmdirRecurse(root);
	auto env = ScopedEnv(["HOME": root]);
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
	auto args = buildCommandPrefix(sandbox, "");
	scope (exit) cleanup(sandbox);
	auto result = execute(args ~ [shell, "-ec",
		`test "$("$2" -A "$1" | "$3")" = "$(printf '.config\nchild\nlinked')" &&
		test "$("$4" "$1/linked")" = child &&
		test "$("$5" "$1/linked")" = "child contents" &&
		"$6" -q 'name = Empty directory test' "$1/.config/git/config" &&
		"$7" -e 'const assert = require("node:assert/strict");
			const fs = require("node:fs");
			assert.throws(() => fs.writeFileSync(process.argv[1], ""), { code: "EROFS" });' "$1/new"`,
		"empty-dir-probe", root] ~ tools);
	assert(result.status == 0, result.output);
	writeln("Real bwrap empty_dir read-only bind passed");
}

unittest // Bubblewrap hides the control socket even when its parent is mounted.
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

	// Keep the fixture below the Unix socket path length limit regardless of TMPDIR.
	auto root = buildPath("/tmp", "c6-" ~ randomUUID().toString()[0 .. 8]);
	mkdirRecurse(root);
	auto runtimeTarget = buildPath(root, "runtime-target");
	auto runtimeLink = buildPath(root, "runtime-link");
	scope (exit)
	{
		rmdirRecurse(root);
	}

	auto runtimeBase = RuntimeDirBase(runtimeTarget, "cydo");
	auto runtime = runtimeDir(runtimeBase);
	auto control = buildPath(runtime, "control");
	assert(!exists(control));
	symlink("runtime-target", runtimeLink);
	auto mcpPath = buildPath(runtime, "mcp.sock");
	auto controlPath = buildPath(control, "control.sock");

	auto bwrapFixture = buildPath(root, "bwrap");
	write(bwrapFixture, "");
	auto candidates = external ? systemBwrapCandidates() : [bwrapFixture];

	ResolvedSandbox unrestricted;
	unrestricted.runtimeBase = runtimeBase;
	unrestricted.isolate_processes = true;
	auto unrestrictedArgs = buildSandboxPrefix(unrestricted, "", resolveNixCurrentSystem(), candidates);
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
	auto rejected = collectException(buildSandboxPrefix(invalid, "", resolveNixCurrentSystem(), candidates));
	assert(rejected !is null && rejected.msg == "Cannot bind a path inside the CyDo control directory: " ~ privateFile);

	foreach (profile; [
		tuple(runtimeTarget, "", PathMode.ro),
		tuple(runtimeTarget, runtime, PathMode.ro),
		tuple(runtimeTarget, runtimeTarget, PathMode.empty_dir),
		tuple(runtimeLink, root, PathMode.empty_dir),
		tuple("/tmp/runtime-target", "", PathMode.rw),
	])
	{
		auto sharedTmp = profile[2] == PathMode.rw;
		auto unrestrictedProfile = profile[1].length == 0 && !sharedTmp;
		auto agentRuntime = buildPath(profile[0], "cydo");
		auto agentMcp = buildPath(agentRuntime, "mcp.sock");
		auto agentControl = buildPath(agentRuntime, "control");
		auto mask = sharedTmp ? agentControl : control;
		auto masked = profile[2] != PathMode.empty_dir;
		ResolvedSandbox sandbox;
		sandbox.runtimeBase = RuntimeDirBase(sharedTmp ? runtimeTarget : profile[0], "cydo");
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
		auto args = buildSandboxPrefix(sandbox, "", resolveNixCurrentSystem(), candidates);
		scope (exit) cleanup(sandbox);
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
    assert.throws(() => fs.statSync(physicalRuntime), { code: "ENOENT" });
    assert.equal(fs.readFileSync(path.join(control, "../visible"), "utf8"), "runtime contents");
}
net.createConnection(mcp).on("connect", function () {
    this.destroy();
    net.createConnection(path.join(control, "control.sock"))
        .on("connect", () => assert.fail("control socket reachable in the sandbox"))
        .on("error", error => assert.equal(error.code, "ENOENT"));
});
`;
		auto result = execute(args ~ [node, "-e",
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
	import std.process : execute;
	import std.socket : AddressFamily, Socket, SocketType, UnixAddress;
	import std.uuid : randomUUID;

	if (!externalTestsEnabled("real bwrap helper jail socket launch"))
		return;
	auto bwrap = findBwrap();
	auto node = realPath(resolveTestExecutable("node"));

	// The helper mounts its own /tmp, so put the host fixture outside it.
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
		auto result = execute(args);
		assert(result.status == 0, bindRoot ~ ": " ~ result.output);
	}
	writeln("Real bwrap helper jail socket launch passed");
}
