module cydo.foundation.platform.process;

import std.typecons : Nullable, Tuple;
import std.process : Config, Pid, ProcessPipes, Redirect, execute, pipeProcess, spawnProcess;
import std.stdio : File, stderr, stdin, stdout;

alias EnvironmentEntry = Tuple!(string, "name", string, "value");

enum ProcessStream { inherit, pipe, discard, otherOutput }

struct ProcessSpec
{
	string[] argv;
	string[string] env;
	string cwd;
	bool replaceEnvironment;
	EnvironmentEntry[] baselineEnv;
	/// Driver-required child values, applied after isolation and ordinary environment entries.
	EnvironmentEntry[] driverEnv;
	ProcessStream stdin, stdout, stderr;
}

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

version (Windows)
{
	import core.sys.windows.windef : BOOL, TRUE;
	import core.sys.windows.winnls : CSTR_EQUAL;

	private extern (Windows) int CompareStringOrdinal(const(wchar)*, int, const(wchar)*, int, BOOL)
		nothrow @nogc;

	package(cydo) int compareEnvironmentKeys(wstring left, wstring right) @trusted nothrow
	{
		if (!left.length || !right.length)
			return cast(int) (left.length != 0) - cast(int) (right.length != 0);
		auto order = CompareStringOrdinal(left.ptr, cast(int) left.length, right.ptr, cast(int) right.length, TRUE);
		assert(order != 0, "CompareStringOrdinal failed");
		return order - CSTR_EQUAL;
	}

	void validateProcessEnvironment(const string[string] source,
		string context = "Process environment") @safe
	{
		import std.algorithm : map, sort;
		import std.array : array;
		import std.exception : enforce;
		import std.utf : toUTF16, toUTF8;

		auto names = source.keys.map!(name => name.toUTF16).array;
		names.sort!((left, right) => compareEnvironmentKeys(left, right) < 0);
		foreach (index; 1 .. names.length)
			enforce(compareEnvironmentKeys(names[index - 1], names[index]) != 0,
				context ~ " contains duplicate environment key " ~ names[index].toUTF8
				~ " (Windows environment keys are case-insensitive)");
	}
}

/// Find the stored spelling of a name in an environment map.
string processEnvironmentKey(const string[string] env, string name) @safe
{
	version (Windows)
	{
		import std.utf : toUTF16;

		if (name !in env)
		{
			auto requested = name.toUTF16;
			foreach (key, value; env)
				if (compareEnvironmentKeys(key.toUTF16, requested) == 0)
					return key;
		}
	}
	return name;
}

void setProcessEnvironment(ref string[string] destination, string name, string value) @safe
{
	version (Windows)
	{
		auto previous = processEnvironmentKey(destination, name);
		if (previous != name)
			destination.remove(previous);
	}
	destination[name] = value;
}

string[string] processEnvironmentSnapshot() @safe
{
	version (Windows)
		return inheritedWindowsEnvironment();
	else
	{
		import std.process : environment;

		return environment.toAA();
	}
}

void mergeProcessEnvironment(ref string[string] destination, const string[string] source) @safe
{
	version (Windows)
	{
		validateProcessEnvironment(source);
		foreach (key, value; source)
			setProcessEnvironment(destination, key, value);
	}
	else
		foreach (key, value; source)
			destination[key] = value;
}

const(string[string]) nativeProcessEnvironment(ref const ProcessSpec launch) @safe
{
	version (Windows)
	{
		string[string] env;
		foreach (entry; launch.baselineEnv)
			setProcessEnvironment(env, entry.name, entry.value);
		mergeProcessEnvironment(env, launch.env);
		foreach (entry; launch.driverEnv)
			setProcessEnvironment(env, entry.name, entry.value);
		return env;
	}
	else
	{
		if (launch.baselineEnv.length == 0 && launch.driverEnv.length == 0)
			return launch.env;
		string[string] env;
		foreach (entry; launch.baselineEnv)
			env[entry.name] = entry.value;
		foreach (name, value; launch.env)
			env[name] = value;
		foreach (entry; launch.driverEnv)
			env[entry.name] = entry.value;
		return env;
	}
}

version (Windows) public import cydo.foundation.platform.windows_process;

version (Posix):

public import core.sys.posix.unistd : closeProcessFd = close;

version (linux)
{
	import core.sys.posix.sys.resource : RLIMIT_NOFILE, getrlimit, rlimit, setrlimit;

	// Captured before server startup can raise the soft limit.
	private __gshared rlimit inheritedOpenFileLimit;

	shared static this()
	{
		import std.exception : errnoEnforce;

		errnoEnforce(getrlimit(RLIMIT_NOFILE, &inheritedOpenFileLimit) == 0, "Read open file limit");
	}

	ulong inheritedOpenFileSoftLimit()
	{
		return inheritedOpenFileLimit.rlim_cur;
	}

}

void raiseOpenFileLimit()
{
	version (linux)
	{
		import std.exception : errnoEnforce;
		import std.logger : infof;

		auto limit = inheritedOpenFileLimit;
		limit.rlim_cur = limit.rlim_max;
		errnoEnforce(setrlimit(RLIMIT_NOFILE, &limit) == 0, "Raise open file limit");
		infof("Open file limit (RLIMIT_NOFILE) soft %s -> %s, hard %s",
			inheritedOpenFileLimit.rlim_cur, limit.rlim_cur, limit.rlim_max);
	}
}

version (linux)
	// Linux uapi/linux/fcntl.h defines this as F_LINUX_SPECIFIC_BASE + 6.
	enum F_DUPFD_CLOEXEC = 1030;

/// Resolve an executable using the effective launch PATH.
/// Returns an absolute path, or "" when it cannot be found/executed.
string resolveExecutablePath(string executable, const string[string] env)
{
	import std.algorithm : splitter, startsWith;
	import std.path : buildPath;
	import cydo.foundation.platform.path : expandTilde;
	import std.process : environment;

	if (executable.length == 0)
		return "";

	auto requested = expandTilde(executable);
	if (requested.startsWith("/"))
		return isExecutableFile(requested) ? requested : "";

	auto overridePath = "PATH" in env;
	auto pathVar = overridePath ? *overridePath : environment.get("PATH", "");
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

bool isExecutableFile(string path)
{
	import core.sys.posix.unistd : X_OK, access;
	import std.file : exists, isFile;
	import std.string : toStringz;

	return exists(path) && isFile(path) && access(toStringz(path), X_OK) == 0;
}

/// Resolve a launch target before changing the child's environment or working directory.
version (Posix)
string resolveSpawnExecutable(string executable)
{
	import core.sys.posix.unistd : X_OK, access;
	import std.algorithm : canFind, splitter;
	import std.conv : to;
	import std.path : chainPath;
	import std.process : ProcessException, environment;
	import std.string : toStringz;

	if (executable.canFind('/'))
		return executable;

	auto path = environment.get("PATH");
	if (path.length)
	{
		foreach (dir; path.splitter(':'))
		{
			auto candidate = chainPath(dir, executable).to!string;
			if (access(candidate.toStringz, X_OK) == 0)
				return candidate.canFind('/') ? candidate : "./" ~ candidate;
		}
	}
	throw new ProcessException("Executable file not found: " ~ executable);
}

private Config detachedConfig(Config config) @safe
{
	assert(config.preExecFunction is null && config.preExecDelegate is null,
		"detached spawns take no pre-exec hooks: they would force fork");
	static if (__traits(hasMember, Config.Flags, "newSession"))
		config.flags |= Config.Flags.newSession;
	else version (Posix)
	{
		import core.sys.posix.unistd : setsid;
		config.preExecDelegate = () nothrow @nogc @trusted => setsid() != -1;
	}
	return config;
}

ProcessPipes pipeDetached(scope const(char[])[] args, Redirect redirect = Redirect.all,
	const string[string] env = null, Config config = Config.none,
	scope const(char)[] workDir = null) @safe
{
	// Preserve Phobos' diagnostics for contradictory redirect flags.
	if ((redirect & Redirect.stdout) && (redirect & Redirect.stdoutToStderr)
		|| (redirect & Redirect.stderr) && (redirect & Redirect.stderrToStdout))
		return pipeProcess(args, redirect, env, detachedConfig(config), workDir);

	ProcessSpec launch;
	launch.stdin = redirect & Redirect.stdin ? ProcessStream.pipe : ProcessStream.inherit;
	launch.stdout = redirect & Redirect.stdout ? ProcessStream.pipe
		: redirect & Redirect.stdoutToStderr ? ProcessStream.otherOutput : ProcessStream.inherit;
	launch.stderr = redirect & Redirect.stderr ? ProcessStream.pipe
		: redirect & Redirect.stderrToStdout ? ProcessStream.otherOutput : ProcessStream.inherit;
	return pipeProcess(args, processRedirect(launch), env, detachedConfig(config), workDir);
}

private Redirect processRedirect(ref const ProcessSpec launch) @safe
{
	assert(launch.stdin == ProcessStream.inherit || launch.stdin == ProcessStream.pipe);
	assert(launch.stdout != ProcessStream.discard && launch.stderr != ProcessStream.discard);
	auto redirect = cast(Redirect) 0;
	if (launch.stdin == ProcessStream.pipe) redirect |= Redirect.stdin;
	if (launch.stdout == ProcessStream.pipe) redirect |= Redirect.stdout;
	if (launch.stderr == ProcessStream.pipe) redirect |= Redirect.stderr;
	if (launch.stdout == ProcessStream.otherOutput) redirect |= Redirect.stdoutToStderr;
	if (launch.stderr == ProcessStream.otherOutput) redirect |= Redirect.stderrToStdout;
	return redirect;
}

auto executeDetached(scope const(char[])[] args, const string[string] env = null,
	Config config = Config.none, size_t maxOutput = size_t.max,
	scope const(char)[] workDir = null) @safe
{
	return execute(args, env, detachedConfig(config), maxOutput, workDir);
}

auto executeDetachedSeparateStderr(scope const(char[])[] args, const string[string] env = null)
{
	import core.stdc.errno : EINTR, errno;
	import core.sys.posix.poll : POLLIN, poll, pollfd;
	import core.sys.posix.unistd : read;
	import std.array : Appender;
	import std.exception : errnoEnforce;
	import std.process : wait;
	import std.typecons : tuple;

	auto pipes = pipeDetached(args, Redirect.stdout | Redirect.stderr, env);
	scope (failure)
	{
		pipes.stdout.close();
		pipes.stderr.close();
		wait(pipes.pid);
	}
	pollfd[2] descriptors = [
		pollfd(pipes.stdout.fileno, POLLIN, 0),
		pollfd(pipes.stderr.fileno, POLLIN, 0),
	];
	Appender!string[2] streams;
	size_t remaining = descriptors.length;
	// Either stream can fill its pipe while the other has no data to read.
	while (remaining > 0)
	{
		auto ready = poll(descriptors.ptr, descriptors.length, -1);
		if (ready < 0 && errno == EINTR) continue;
		errnoEnforce(ready >= 0, "Poll child output");
		foreach (index, ref descriptor; descriptors)
		{
			if (descriptor.revents == 0) continue;
			char[4096] buffer;
			auto count = read(descriptor.fd, buffer.ptr, buffer.length);
			if (count < 0 && errno == EINTR) continue;
			errnoEnforce(count >= 0, "Read child output");
			if (count == 0)
			{
				descriptor.fd = -1;
				--remaining;
			}
			else
				streams[index].put(buffer[0 .. count]);
		}
	}
	return tuple!("status", "output", "errors")(
		wait(pipes.pid), streams[0].data, streams[1].data);
}

version (linux)
@("pipeDetached inherits stdin when only stdout and stderr are piped")
unittest
{
	import core.sys.posix.unistd : dup2, STDIN_FILENO;
	import std.exception : errnoEnforce;
	import std.file : write;
	import std.path : buildPath;
	import std.process : wait;
	import cydo.foundation.testing : TestDir;

	auto fixture = TestDir("cydo-detached-stdin");
	auto inputPath = buildPath(fixture.path, "stdin");
	enum token = "inherited stdin token\n";
	write(inputPath, token);
	auto input = File(inputPath, "r");

	ProcessPipes pipes;
	{
		auto savedStdin = dupPipe(STDIN_FILENO, "test stdin");
		scope (exit) closeProcessFd(savedStdin);
		errnoEnforce(dup2(input.fileno, STDIN_FILENO) == STDIN_FILENO, "Install test stdin");
		scope (exit)
			errnoEnforce(dup2(savedStdin, STDIN_FILENO) == STDIN_FILENO, "Restore test stdin");

		// Check the descriptor before reading so a wrongly installed pipe cannot block.
		pipes = pipeDetached(["/bin/sh", "-ec", q"SH
test /proc/self/fd/0 -ef "$1" || exit 42
IFS= read -r line
printf '%s\n' "$line"
SH", "sh", inputPath], Redirect.stdout | Redirect.stderr);
	}

	auto status = wait(pipes.pid);
	assert(status != 42, "Child stdin did not refer to the inherited fixture");
	assert(status == 0, "Child failed to read inherited stdin");
	assert(pipes.stdout.readln() == token);
}

version (linux)
@("executeDetachedSeparateStderr captures both streams with large stderr output")
unittest
{
	import std.algorithm.comparison : equal;
	import std.range : repeat;

	auto result = executeDetachedSeparateStderr(["/bin/sh", "-c", q"SH
printf 'before\n'
printf '%02097152d' 0 >&2 || exit 1
printf 'after\n'
SH"]);
	assert(result.status == 0);
	assert(result.output == "before\nafter\n", result.output);
	assert(result.errors.equal('0'.repeat(2 * 1024 * 1024)));
}

version (linux)
@("executeDetached starts the child in its own session")
unittest
{
	import core.sys.posix.unistd : getsid;
	import std.conv : to;
	import std.string : split;

	auto result = executeDetached(["/bin/sh", "-c", q"SH
IFS=' ' read -r pid comm state ppid pgid sid rest < /proc/self/stat || exit 1
printf '%s %s\n' "$pid" "$sid"
SH"]);
	assert(result.status == 0, result.output);
	auto ids = result.output.split;
	assert(ids.length == 2, result.output);
	auto childPid = ids[0].to!int;
	auto childSession = ids[1].to!int;
	auto parentSession = getsid(0);
	assert(parentSession > 0);
	assert(childSession == childPid && childSession != parentSession, result.output);
}

version (linux) version (unittest)
void withRaisedTestOpenFileLimit(scope void delegate(ulong inherited, ulong raised) test)
{
	import std.algorithm.comparison : min;
	import std.exception : errnoEnforce;

	rlimit originalLimit;
	errnoEnforce(getrlimit(RLIMIT_NOFILE, &originalLimit) == 0, "Read test process open file limit");
	auto originalInheritedLimit = inheritedOpenFileLimit;
	scope (exit)
	{
		inheritedOpenFileLimit = originalInheritedLimit;
		errnoEnforce(setrlimit(RLIMIT_NOFILE, &originalLimit) == 0, "Restore test process open file limit");
	}

	assert(originalLimit.rlim_max > 1);
	inheritedOpenFileLimit = originalLimit;
	inheritedOpenFileLimit.rlim_cur = min(1024, originalLimit.rlim_max - 1);
	errnoEnforce(setrlimit(RLIMIT_NOFILE, &inheritedOpenFileLimit) == 0, "Lower test process open file limit");
	raiseOpenFileLimit();
	test(inheritedOpenFileSoftLimit(), originalLimit.rlim_max);
}

version (linux)
@("executeDetached passes the raised open file limit to helper tools")
unittest
{
	import std.conv : to;
	import std.string : strip;

	withRaisedTestOpenFileLimit((ulong inherited, ulong raised) {
		assert(inherited < raised);
		auto result = executeDetached(["/bin/sh", "-c", "ulimit -n"]);
		assert(result.status == 0, result.output);
		assert(result.output.strip.to!ulong == raised, result.output);
	});
}

@("Detached spawns reject pre-exec hooks")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	assertThrown!AssertError(detachedConfig(Config(preExecDelegate: () nothrow @nogc => true)));
}

version (linux)
@("Detached command helpers use the Phobos spawn path")
unittest
{
	import std.process : wait;
	import cydo.foundation.testing : assertSpawnPath;

	assertSpawnPath({ assert(executeDetached(["true"]).status == 0); });

	ProcessPipes pipes;
	assertSpawnPath({
		pipes = pipeDetached(["true"], Redirect.stdin | Redirect.stdout | Redirect.stderrToStdout);
	});
	pipes.stdin.close();
	pipes.stdout.close();
	assert(wait(pipes.pid) == 0);

	Pid child;
	assertSpawnPath({
		auto launch = ProcessSpec(["/bin/sh", "-c", "exit 0"], ["PATH": "/bin"],
			"/", replaceEnvironment: true);
		child = spawnDetached(launch);
	});
	assert(wait(child) == 0);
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

struct TimedProcessResult
{
	int status;
	string output;
	bool timedOut;
}

TimedProcessResult executeDetachedWithTimeout(string[] argv, int timeoutMs)
{
	import core.stdc.errno : EINTR, errno;
	import core.sys.posix.poll : POLLIN, poll, pollfd;
	import core.sys.posix.signal : SIGKILL;
	import core.sys.posix.unistd : read;
	import core.time : MonoTime, msecs;
	import std.exception : errnoEnforce;
	import std.process : kill, tryWait, wait;

	auto launch = ProcessSpec(argv, stdin: ProcessStream.discard,
		stdout: ProcessStream.pipe, stderr: ProcessStream.pipe);
	auto io = prepareProcessStdio(launch);
	auto pid = spawnDetached(launch, io);
	io.closeChildStreams();
	auto deadline = MonoTime.currTime + timeoutMs.msecs;
	TimedProcessResult result;
	bool finished;
	bool stdoutEOF;
	bool stderrEOF;
	while (!finished || !stdoutEOF || !stderrEOF)
	{
		if (MonoTime.currTime >= deadline)
		{
			if (!finished)
			{
				kill(pid, SIGKILL);
				wait(pid);
			}
			result.timedOut = true;
			break;
		}
		pollfd[2] descriptors = [
			pollfd(stdoutEOF ? -1 : io.parentStdout.fileno, POLLIN, 0),
			pollfd(stderrEOF ? -1 : io.parentStderr.fileno, POLLIN, 0),
		];
		if (poll(descriptors.ptr, descriptors.length, 20) > 0)
		{
			foreach (index, descriptor; descriptors)
			{
				if (descriptor.revents == 0) continue;
				char[4096] buffer;
				auto count = read(descriptor.fd, buffer.ptr, buffer.length);
				if (count > 0)
				{
					if (index == 0) result.output ~= buffer[0 .. count];
				}
				else if (count == 0)
				{
					if (index == 0) stdoutEOF = true;
					else stderrEOF = true;
				}
				else if (errno == EINTR) continue;
				else errnoEnforce(false, "read from nix pipe");
			}
		}
		if (!finished)
		{
			auto state = tryWait(pid);
			if (state.terminated)
			{
				finished = true;
				result.status = state.status;
			}
		}
	}
	io.parentStdout.close();
	io.parentStderr.close();
	return result;
}

string describeOsProcess(int pid)
{
	import core.stdc.errno : errno;
	import core.stdc.string : strerror;
	import core.sys.posix.fcntl : O_CLOEXEC, O_RDONLY, open;
	import core.sys.posix.unistd : close, read;
	import std.exception : errnoEnforce;
	import std.format : format;
	import std.string : fromStringz, lastIndexOf, split, toStringz;

	auto fd = open(format("/proc/%s/stat", pid).toStringz, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return "unavailable: " ~ strerror(errno).fromStringz.idup;
	scope (exit) errnoEnforce(close(fd) == 0, "close process stat");
	char[512] buffer;
	auto count = read(fd, buffer.ptr, buffer.length);
	if (count < 0)
		return "unavailable: " ~ strerror(errno).fromStringz.idup;
	auto stat = buffer[0 .. count];
	auto fields = stat[stat.lastIndexOf(')') + 1 .. $].split();
	return format("state %s ppid %s pgrp %s", fields[0], fields[1], fields[2]);
}

int dupPipe(int fd, string which)
{
	import core.sys.posix.fcntl : fcntl;
	import std.exception : errnoEnforce;

	auto copy = fcntl(fd, F_DUPFD_CLOEXEC, 0);
	errnoEnforce(copy >= 0, "duplicate " ~ which ~ " pipe");
	return copy;
}

version (linux)
private bool terminateBwrapChild(int bwrapChild, int leader)
{
	import core.sys.posix.signal : SIGTERM;
	import core.sys.posix.unistd : close;
	import core.stdc.errno : errno, ENOENT, ESRCH;
	import std.algorithm : startsWith;
	import std.conv : to;
	import std.exception : errnoEnforce;
	import std.file : FileException, readText;
	import std.string : splitLines, strip;

	enum SYS_pidfd_open = 434;
	enum SYS_pidfd_send_signal = 424;
	auto fd = cast(int) syscall(SYS_pidfd_open, bwrapChild, 0u);
	if (fd < 0 && errno == ESRCH)
		return false;
	errnoEnforce(fd >= 0, "Open bwrap child pidfd");
	scope (exit) close(fd);

	// An exec-in-place launcher reports its own PID, which is still
	// unreaped. Otherwise verify that the pinned PID is bwrap's child.
	if (bwrapChild != leader)
	{
		string status;
		try
			status = readText("/proc/" ~ bwrapChild.to!string ~ "/status");
		catch (FileException e)
		{
			if (e.errno == ENOENT || e.errno == ESRCH)
				return false;
			throw e;
		}
		enum prefix = "PPid:";
		int parent;
		foreach (line; status.splitLines())
			if (line.startsWith(prefix))
			{
				parent = line[prefix.length .. $].strip().to!int;
				break;
			}
		if (parent != leader)
			return false;
	}

	auto result = syscall(SYS_pidfd_send_signal, fd, SIGTERM, cast(void*) null, 0u);
	if (result < 0 && errno == ESRCH)
		return false;
	errnoEnforce(result == 0, "Signal bwrap child");
	return true;
}


enum ProcessSignal
{
	terminate = SIGTERM,
	kill = SIGKILL,
}

import core.sys.posix.signal : SIGKILL, SIGTERM;

/// Signal the detached launch. A settled bwrap report scopes cooperative
/// termination to its validated child, or to no target if the report was empty.
bool signalAgentTree(Pid leader, ProcessSignal signal, Nullable!int bwrapChild,
	scope void delegate() beforeLeader)
{
	version (linux)
		if (signal == ProcessSignal.terminate && !bwrapChild.isNull)
			return bwrapChild.get != 0 && terminateBwrapChild(bwrapChild.get, leader.processID);
	import std.process : kill;
	beforeLeader();
	kill(leader, cast(int) signal);
	return true;
}

auto executeDetached(ref ProcessSpec launch, Config config = Config.none) @safe
{
	assert(launch.stdin == ProcessStream.inherit && launch.stdout == ProcessStream.pipe
		&& launch.stderr == ProcessStream.otherOutput);
	if (launch.replaceEnvironment)
		config.flags |= Config.Flags.newEnv;
	return executeDetached(launch.argv, nativeProcessEnvironment(launch), config, size_t.max, launch.cwd);
}

struct PreparedProcessStdio
{
	File parentStdin, parentStdout, parentStderr;
	private File childStdin, childStdout, childStderr;

	void closeChildStreams() @safe
	{
		childStdin = File.init;
		childStdout = File.init;
		childStderr = File.init;
	}

	version (unittest) int outputWriter() { return childStdout.fileno; }
}

PreparedProcessStdio prepareProcessStdio(ref const ProcessSpec launch, bool closeOnExecInput = false) @trusted
{
	import std.process : pipe;

	PreparedProcessStdio io;
	final switch (launch.stdin)
	{
	case ProcessStream.inherit:
		io.childStdin = stdin;
		break;
	case ProcessStream.discard:
		io.childStdin = File("/dev/null");
		break;
	case ProcessStream.pipe:
		version (linux)
			if (closeOnExecInput)
			{
				int[2] ends = createReportPipe("Create scope holder lifetime pipe");
				scope (exit)
					foreach (fd; ends)
						if (fd >= 0) closeProcessFd(fd);
				io.childStdin.fdopen(ends[0]);
				ends[0] = -1;
				io.parentStdin.fdopen(ends[1], "w");
				ends[1] = -1;
				break;
			}
		auto input = pipe();
		io.childStdin = input.readEnd;
		io.parentStdin = input.writeEnd;
		break;
	case ProcessStream.otherOutput:
		assert(false, "Process stdin cannot be redirected to an output stream");
	}
	prepareOutput(launch.stdout, stdout, io.childStdout, io.parentStdout);
	prepareOutput(launch.stderr, stderr, io.childStderr, io.parentStderr);
	if (launch.stdout == ProcessStream.otherOutput && launch.stderr == ProcessStream.otherOutput)
	{
		import std.algorithm.mutation : swap;

		swap(io.childStdout, io.childStderr);
	}
	else if (launch.stdout == ProcessStream.otherOutput)
		io.childStdout = io.childStderr;
	else if (launch.stderr == ProcessStream.otherOutput)
		io.childStderr = io.childStdout;
	return io;
}

private void prepareOutput(ProcessStream policy, File inherited, ref File child, ref File parent) @trusted
{
	import std.process : pipe;

	final switch (policy)
	{
	case ProcessStream.inherit:
	case ProcessStream.otherOutput:
		child = inherited;
		break;
	case ProcessStream.pipe:
		auto output = pipe();
		child = output.writeEnd;
		parent = output.readEnd;
		break;
	case ProcessStream.discard:
		child = File("/dev/null", "w");
		break;
	}
}

Pid spawnAttached(ref ProcessSpec launch, ref PreparedProcessStdio io, Config config = Config.none) @safe
{
	if (launch.replaceEnvironment)
		config.flags |= Config.Flags.newEnv;
	return spawnProcess(launch.argv, io.childStdin, io.childStdout, io.childStderr,
		nativeProcessEnvironment(launch), config, launch.cwd);
}

Pid spawnDetached(ref ProcessSpec launch, ref PreparedProcessStdio io, Config config = Config.none) @safe
{
	return spawnAttached(launch, io, detachedConfig(config));
}

Pid spawnDetached(ref ProcessSpec launch, Config config = Config.none) @safe
{
	assert(launch.stdin != ProcessStream.pipe && launch.stdout != ProcessStream.pipe
		&& launch.stderr != ProcessStream.pipe, "Prepare stdio to own the parent pipe ends");
	auto io = prepareProcessStdio(launch);
	return spawnDetached(launch, io, config);
}

version (linux)
{
	private extern (C) int pipe2(ref int[2], int) nothrow @nogc;
	private extern (C) long syscall(long, ...) nothrow @nogc;

	int[2] createReportPipe(string message)
	{
		import core.sys.linux.fcntl : O_CLOEXEC;
		import std.exception : errnoEnforce;

		int[2] fds;
		errnoEnforce(pipe2(fds, O_CLOEXEC) == 0, message);
		return fds;
	}

	void inheritReportPipes(scope const(int)[] fds)
	{
		import core.sys.posix.fcntl : F_SETFD, fcntl;
		import std.exception : errnoEnforce;

		// Only the event-loop thread uses inheritFDs, and these writers close
		// when the constructor returns. Other launches close extra fds at exec.
		foreach (fd; fds)
			errnoEnforce(fcntl(fd, F_SETFD, 0) == 0, "Inherit launch pipe writer");
	}

	int bufferedPipeBytes(int fd)
	{
		import core.sys.posix.sys.ioctl : FIONREAD, ioctl;
		import std.exception : errnoEnforce;

		int bufferedBytes;
		errnoEnforce(ioctl(fd, FIONREAD, &bufferedBytes) == 0, "agent pipe FIONREAD");
		return bufferedBytes;
	}
}
