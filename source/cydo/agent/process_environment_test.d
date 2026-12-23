module cydo.agent.process_environment_test;

version (unittest):
version (linux):

import std.algorithm : canFind, count, filter, splitter, startsWith;
import std.array : array, replicate;
import std.conv : octal, to;
import std.exception : collectException, ErrnoException;
import std.file : dirEntries, FileException, readLink, readText, remove, setAttributes, SpanMode, thisExePath,
	write;
import std.path : buildPath, dirName;
import std.string : indexOf;

import ae.net.asockets : socketManager;
import cydo.agent.process : AgentProcess, SpawnInvocation, TaskSpawnOptions;
import cydo.agent.terminal : TerminalProcess;
import cydo.foundation.platform.process : EnvironmentEntry, resolveSpawnExecutable;
import cydo.foundation.testing : externalTestsEnabled, ScopedEnv, TestDir;
import cydo.runtime.launch.invocation : SetupPhase, setupFaultForTest;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin, SandboxPathOriginKind;
import cydo.runtime.launch.sandbox_renderer : prepareCommandLaunch;
import cydo.runtime.launch.types : ResolvedSandbox, RuntimeDirBase;

/// Emulate the bwrap options which affect the environment and cwd, then run
/// the command after `--`, which is the inner sandbox-init.
private string writeFakeBwrap(string dir)
{
	auto path = buildPath(dir, "bwrap");
	write(path, "#!" ~ resolveSpawnExecutable("sh") ~ "\n" ~ q"SH
clear=
while [ "$1" != -- ]; do
	[ "$1" = --clearenv ] && clear=1
	[ "$1" = --chdir ] && cd "$2"
	shift
done
shift
export PWD
SH" ~ `[ -z "$clear" ] || exec ` ~ resolveSpawnExecutable("env") ~ ` -i "PWD=$PWD" "$@"` ~ "\n"
		~ `exec "$@"` ~ "\n");
	setAttributes(path, octal!700);
	return path;
}

private size_t openMemoryFiles()
{
	size_t result;
	foreach (entry; dirEntries("/proc/self/fd", SpanMode.shallow))
	{
		// The directory's own descriptor can be gone by the time it is read.
		try
			result += readLink(entry.name).startsWith("/memfd:cydo");
		catch (FileException) {}
	}
	return result;
}

private string[string] parseEnvironment(string environ)
{
	string[string] result;
	foreach (record; environ.splitter('\0').filter!(record => record.length))
	{
		auto separator = record.indexOf('=');
		result[record[0 .. separator]] = record[separator + 1 .. $];
	}
	return result;
}

@("The command receives a large environment with its precedence, and not the descriptor")
unittest
{
	auto scratch = TestDir("environment-spawn");
	auto bin = scratch.sub("bin");
	// Found only through the configured PATH. cp is a child of the shell, so
	// that it copies the environment the shell was started with.
	auto probe = buildPath(bin, "cydo-environment-probe");
	write(probe, "#!" ~ resolveSpawnExecutable("sh") ~ "\n"
		~ resolveSpawnExecutable("cp") ~ ` /proc/$$/environ "$1"` ~ " || exit\n"
		~ resolveSpawnExecutable("ls") ~ ` -l /proc/self/fd > "$2"` ~ "\n");
	setAttributes(probe, octal!700);

	auto backendEnv = ScopedEnv([
		"HOME": "/backend/home",
		"NIX_PATH": "nixpkgs=/backend/nixpkgs",
		"CYDO_TEST_BACKEND_ONLY": "backend",
		"CYDO_TEST_OVERRIDDEN": "backend",
	]);
	// Each string given to execve is limited to 128 KiB.
	string[] large;
	foreach (i; 0 .. 4)
		large ~= replicate(i.to!string, 40_000);
	enum multiline = "line one\nline=two with spaces\n";

	foreach (sandboxed; [false, true])
		foreach (isolateEnvironment; [false, true])
		{
			auto mode = "sandboxed=" ~ sandboxed.to!string ~ " isolate=" ~ isolateEnvironment.to!string;
			ResolvedSandbox sandbox;
			sandbox.isolate_environment = isolateEnvironment;
			if (sandboxed)
			{
				sandbox.isolate_processes = true;
				sandbox.bwrapCandidates = [writeFakeBwrap(scratch.path)];
				sandbox.runtimeBase = RuntimeDirBase(scratch.path, "cydo");
			}
			sandbox.env["PATH"] = bin;
			sandbox.env["HOME"] = "/agent/home";
			sandbox.env["PWD"] = "/configured/pwd";
			sandbox.env["CYDO_TEST_OVERRIDDEN"] = "configured";
			sandbox.env["CYDO_TEST_MULTILINE"] = multiline;
			sandbox.env["CYDO_TEST_EMPTY"] = "";
			sandbox.env["CYDO_TEST_PRECEDENCE"] = "configured";
			foreach (i, value; large)
				sandbox.env["CYDO_TEST_LARGE_" ~ i.to!string] = value;
			sandbox.driverEnv = [EnvironmentEntry("CYDO_TEST_PRECEDENCE", "driver"),
				EnvironmentEntry("CYDO_TEST_DEFAULTED", "driver")];
			auto lease = prepareCommandLaunch(sandbox, scratch.path);
			scope (exit) lease.release();

			auto environPath = buildPath(scratch.path, "environ");
			auto fdsPath = buildPath(scratch.path, "fds");
			auto before = openMemoryFiles();
			auto process = new AgentProcess(SpawnInvocation.forTask(lease.launch,
				["cydo-environment-probe", environPath, fdsPath], TaskSpawnOptions(
					reportBwrapChild: false,
					driverEnvDefaults: [EnvironmentEntry("CYDO_TEST_DEFAULTED", "default"),
						EnvironmentEntry("CYDO_TEST_DEFAULT_ONLY", "default")])));
			assert(openMemoryFiles() == before, mode ~ ": the parent kept the environment file");
			string[] errors;
			process.onStderrLine = (string line) { errors ~= line; };
			int[] exits;
			process.onExit = (int status) { exits ~= status; };
			socketManager.loop();
			assert(exits == [0], mode ~ ": " ~ errors.to!string);

			auto actual = parseEnvironment(readText(environPath));
			// cp gave the copy the read-only mode of its source.
			remove(environPath);
			auto expected = [
				"PATH": bin,
				"HOME": "/agent/home",
				"NIX_PATH": "nixpkgs=/backend/nixpkgs",
				"CYDO_TEST_OVERRIDDEN": "configured",
				"CYDO_TEST_MULTILINE": multiline,
				"CYDO_TEST_EMPTY": "",
				"CYDO_TEST_PRECEDENCE": "driver",
				"CYDO_TEST_DEFAULTED": "driver",
				"CYDO_TEST_DEFAULT_ONLY": "default",
			];
			foreach (i, value; large)
				expected["CYDO_TEST_LARGE_" ~ i.to!string] = value;
			foreach (name, value; expected)
				assert(name in actual && actual[name] == value, mode ~ ": " ~ name);
			assert((("CYDO_TEST_BACKEND_ONLY" in actual) is null) == isolateEnvironment, mode);
			// With --chdir, bwrap sets PWD to that directory; env leaves the configured one.
			assert(actual["PWD"] == (sandboxed ? scratch.path : "/configured/pwd"),
				mode ~ ": " ~ actual["PWD"]);

			auto descriptors = readText(fdsPath);
			assert(descriptors.canFind("->"), descriptors);
			assert(!descriptors.canFind("memfd:"), mode ~ ": " ~ descriptors);
		}
}

@("A sandbox-init supervising as PID 1 applies the environment and closes its descriptor")
unittest
{
	if (!externalTestsEnabled("real bwrap environment transfer"))
		return;
	auto scratch = TestDir("environment-pid1");
	auto backendEnv = ScopedEnv(["CYDO_TEST_BACKEND_ONLY": "backend"]);
	ResolvedSandbox sandbox;
	sandbox.isolate_processes = true;
	sandbox.isolate_environment = true;
	sandbox.runtimeBase = RuntimeDirBase(scratch.path, "cydo");
	sandbox.env["CYDO_TEST_TOKEN"] = "configured";
	// Only an isolated filesystem mounts the namespace's own /proc.
	sandbox.isolate_filesystem = true;
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		"environment transfer", "command");
	foreach (path; ["/nix/store", dirName(thisExePath()), scratch.path])
		sandbox.paths.require(path, PathAccess.ro, origin);
	auto lease = prepareCommandLaunch(sandbox, scratch.path);
	scope (exit) lease.release();

	foreach (requireNonInitParent; [false, true])
	{
		auto mode = "requireNonInitParent=" ~ requireNonInitParent.to!string;
		// The command lists its own descriptors, its supervisor's and PID 1's.
		// It waits for a line so that both supervisors are past their setup.
		auto process = new AgentProcess(SpawnInvocation.forTask(lease.launch, [resolveSpawnExecutable("sh"), "-c",
			`printf '%s %s %s\n' "$PPID" "$CYDO_TEST_TOKEN" "${CYDO_TEST_BACKEND_ONLY-unset}"
			read -r _
			exec "$0" -l /proc/self/fd /proc/$PPID/fd /proc/1/fd`, resolveSpawnExecutable("ls")],
			TaskSpawnOptions(requireNonInitParent: requireNonInitParent)));
		string[] lines, errors;
		process.onStdoutLine = (string line) {
			if (!lines.length)
				process.sendMessage("");
			lines ~= line;
		};
		process.onStderrLine = (string line) { errors ~= line; };
		int[] exits;
		process.onExit = (int status) { exits ~= status; };
		socketManager.loop();

		assert(exits == [0], mode ~ ": " ~ errors.to!string);
		assert(lines[0] == (requireNonInitParent ? "2" : "1") ~ " configured unset",
			mode ~ ": " ~ lines.to!string);
		assert(lines.canFind("/proc/1/fd:"), lines.to!string);
		assert(lines.count!(line => line.canFind("->")) > 6, lines.to!string);
		foreach (line; lines)
			assert(!line.canFind("memfd:"), mode ~ ": " ~ line);
	}
}

@("A terminal launch receives its environment and releases the environment file")
unittest
{
	auto scratch = TestDir("environment-terminal");
	ResolvedSandbox sandbox;
	sandbox.env["CYDO_TEST_TOKEN"] = "configured";
	auto lease = prepareCommandLaunch(sandbox, scratch.path);
	scope (exit) lease.release();

	auto before = openMemoryFiles();
	auto terminal = new TerminalProcess(SpawnInvocation.forTask(lease.launch,
		["/bin/sh", "-c", `printf '%s' "$CYDO_TEST_TOKEN"`]), 1024);
	assert(openMemoryFiles() == before);
	socketManager.loop();
	assert(terminal.exitCode() == 0);
	assert(terminal.output() == "configured", terminal.output());
}

@("The environment file is closed when a launch fails during setup")
unittest
{
	auto scratch = TestDir("environment-setup-fault");
	ResolvedSandbox sandbox;
	sandbox.isolate_processes = true;
	sandbox.bwrapCandidates = [writeFakeBwrap(scratch.path)];
	sandbox.runtimeBase = RuntimeDirBase(scratch.path, "cydo");
	auto lease = prepareCommandLaunch(sandbox, scratch.path);
	scope (exit) lease.release();

	scope (exit) setupFaultForTest = null;
	auto before = openMemoryFiles();
	// The environment file exists from the phase following the exec status pipe.
	for (auto target = SetupPhase.bwrapInfoPipe; ; ++target)
	{
		auto fault = new ErrnoException("injected");
		size_t heldAtFault;
		setupFaultForTest = (SetupPhase phase) {
			if (phase == target)
			{
				heldAtFault = openMemoryFiles() - before;
				throw fault;
			}
		};
		auto failure = collectException(new AgentProcess(
			SpawnInvocation.forTask(lease.launch, ["/bin/true"])));
		assert(failure is fault, target.to!string);
		assert(heldAtFault == 1, target.to!string);
		assert(openMemoryFiles() == before, target.to!string);
		socketManager.loop();
		if (target == SetupPhase.spawning)
			break;
	}
}
