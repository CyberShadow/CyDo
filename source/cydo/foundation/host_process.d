module cydo.foundation.host_process;

/// Detached spawns of host helper tools. They take a bare argv, outside any
/// launch, so only the modules `scripts/layering/layers.txt` lists may import
/// this one.

import std.process : Config;

version (Windows)
{
	import cydo.foundation.platform.process : ProcessSpec, ProcessStream;
	import cydo.foundation.platform.windows_process : capture, captureSpec;

	auto executeDetached(scope const(char[])[] args, const string[string] env = null,
		Config config = Config.none, size_t maxOutput = size_t.max,
		scope const(char)[] workDir = null) @trusted
	{
		import std.typecons : tuple;

		auto launch = captureSpec(args, env, config, workDir, ProcessStream.otherOutput);
		auto result = capture(launch, maxOutput);
		return tuple!("status", "output")(result.status, result.output);
	}

	auto executeDetached(ref ProcessSpec launch, Config config = Config.none) @trusted
	{
		import std.typecons : tuple;

		assert(config == Config.none);
		assert(launch.stdin == ProcessStream.inherit && launch.stdout == ProcessStream.pipe
			&& launch.stderr == ProcessStream.otherOutput);
		auto result = capture(launch, size_t.max);
		return tuple!("status", "output")(result.status, result.output);
	}

	auto executeDetachedSeparateStderr(scope const(char[])[] args, const string[string] env = null)
	{
		auto launch = captureSpec(args, env, Config.none, null, ProcessStream.pipe);
		return capture(launch, size_t.max);
	}
}

version (Posix):

import std.process : Pid, ProcessPipes, Redirect, execute, pipeProcess;
import std.stdio : File;

import cydo.foundation.platform.process : closeProcessFd, dupPipe, nativeProcessEnvironment,
	PreparedProcessStdio, prepareProcessStdio, ProcessSpec, ProcessStream, spawnAttached;
version (unittest) import cydo.foundation.platform.process : raiseOpenFileLimit,
	withRaisedTestOpenFileLimit;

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

auto executeDetached(ref ProcessSpec launch, Config config = Config.none) @safe
{
	assert(launch.stdin == ProcessStream.inherit && launch.stdout == ProcessStream.pipe
		&& launch.stderr == ProcessStream.otherOutput);
	if (launch.replaceEnvironment)
		config.flags |= Config.Flags.newEnv;
	return executeDetached(launch.argv, nativeProcessEnvironment(launch), config, size_t.max, launch.cwd);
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
