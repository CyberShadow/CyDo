module cydo.foundation.process;

import std.process : Config, Pid, ProcessPipes, Redirect, execute, pipeProcess, spawnProcess;
import std.stdio : File, stderr, stdin, stdout;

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

Pid spawnDetached(scope const(char[])[] args, File input = stdin, File output = stdout,
	File errors = stderr, const string[string] env = null, Config config = Config.none,
	scope const(char)[] workDir = null) @safe
{
	return spawnProcess(args, input, output, errors, env, detachedConfig(config), workDir);
}

ProcessPipes pipeDetached(scope const(char[])[] args, Redirect redirect = Redirect.all,
	const string[string] env = null, Config config = Config.none,
	scope const(char)[] workDir = null) @safe
{
	return pipeProcess(args, redirect, env, detachedConfig(config), workDir);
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
		child = spawnDetached(["/bin/sh", "-c", "exit 0"], env: ["PATH": "/bin"],
			config: Config.newEnv, workDir: "/");
	});
	assert(wait(child) == 0);
}
