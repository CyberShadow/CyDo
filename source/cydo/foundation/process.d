module cydo.foundation.process;

import std.process : Config, Pid, ProcessPipes, Redirect, execute, pipeProcess, spawnProcess;
import std.stdio : File, stderr, stdin, stdout;

version (linux)
	// Linux uapi/linux/fcntl.h defines this as F_LINUX_SPECIFIC_BASE + 6.
	enum F_DUPFD_CLOEXEC = 1030;

private Config detachedConfig(Config config) @safe
{
	version (Posix)
	{
		auto preExecFunction = config.preExecFunction;
		auto preExecDelegate = config.preExecDelegate;
		config.preExecFunction = null;
		config.preExecDelegate = delegate() nothrow @nogc @trusted {
			import core.sys.posix.unistd : setsid;

			return setsid() != -1
				&& (preExecFunction is null || preExecFunction())
				&& (preExecDelegate is null || preExecDelegate());
		};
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
