module cydo.runtime.launch.sandbox_init;

version (linux):

import core.stdc.errno : EACCES, EINTR, ENAMETOOLONG, ENOENT, ENOTDIR, errno;
import core.stdc.limits : NAME_MAX, PATH_MAX;
import core.stdc.stdio : perror;
import core.stdc.stdlib : getenv;
import core.stdc.string : strchr;
import core.sys.linux.sys.prctl : PR_SET_PDEATHSIG, prctl;
import core.sys.posix.fcntl : FD_CLOEXEC, F_SETFD, fcntl;
import core.sys.posix.signal;
import core.sys.posix.string : strnlen;
import core.sys.posix.sys.resource : RLIMIT_AS, RLIMIT_CPU, RLIMIT_FSIZE, RLIMIT_NOFILE,
	getrlimit, rlimit, setrlimit;
import core.sys.posix.sys.wait : WEXITSTATUS, WIFEXITED, WIFSIGNALED, WNOHANG,
	WTERMSIG, waitpid;
import core.sys.posix.unistd : _CS_PATH, _exit, close, confstr, execv, fork, getpid,
	getppid, read, write;
import std.algorithm : countUntil;
import std.exception : enforce;
import std.getopt : GetOptException;
import std.process : environment;
import std.string : representation, toStringz;

import cydo.foundation.platform.process : EnvironmentEntry;

struct SandboxInitOptions
{
	int execStatusFd = -1;
	bool requireNonInitParent;
	int[] keepFds;
	ulong openFileLimit, addressSpaceLimit, cpuTimeLimit, fileSizeLimit;
	int envFd = -1;
}

/// The NUL-terminated `NAME=VALUE` records read through `--env-fd`.
package(cydo) string encodeEnvironment(const EnvironmentEntry[] entries)
{
	string records;
	foreach (entry; entries)
	{
		// Values are secrets: name only the variable.
		enforce(entry.name.length && entry.name.representation.countUntil('=') < 0
			&& entry.name.representation.countUntil(0) < 0
			&& entry.value.representation.countUntil(0) < 0,
			"Invalid environment variable: " ~ entry.name);
		records ~= entry.name ~ "=" ~ entry.value ~ "\0";
	}
	return records;
}

private void applyEnvironment(int fd)
{
	const(char)[] records;
	char[4096] buffer;
	while (true)
	{
		auto count = read(fd, buffer.ptr, buffer.length);
		if (count == 0)
			break;
		if (count < 0)
		{
			if (errno == EINTR)
				continue;
			fail("sandbox-init: env-fd", 1);
		}
		records ~= buffer[0 .. count];
	}
	// The command and its descendants must not inherit the descriptor.
	if (close(fd) != 0)
		fail("sandbox-init: env-fd", 1);

	while (records.length)
	{
		auto end = records.representation.countUntil(0);
		enforce(end >= 0, "sandbox-init: unterminated environment record");
		auto record = records[0 .. end];
		auto separator = record.representation.countUntil('=');
		enforce(separator > 0, "sandbox-init: malformed environment record");
		environment[record[0 .. separator]] = record[separator + 1 .. $];
		records = records[end + 1 .. $];
	}
}

private extern (C) long syscall(long, ...) nothrow @nogc;

private void applyLimit(int resource, ulong value, const(char)* diagnostic)
{
	if (value == 0)
		return;
	auto limit = rlimit(value, value);
	if (setrlimit(resource, &limit) != 0)
		fail(diagnostic, 1);
}

void runSandboxInit(SandboxInitOptions options, immutable(string)[] command)
{
	auto execStatusFd = options.execStatusFd;
	enforce!GetOptException(options.keepFds.length == 0 || execStatusFd == -1,
		"Usage: --keep-fd and --exec-status-fd cannot be combined");
	enforce!GetOptException(command.length > 0, "Usage: cydo sandbox-init -- <command> [args…]");
	enforce!GetOptException(execStatusFd >= -1, "Invalid exec status fd");
	enforce!GetOptException(options.envFd >= -1, "Invalid environment fd");
	applyLimit(RLIMIT_AS, options.addressSpaceLimit, "sandbox-init: address-space-limit");
	applyLimit(RLIMIT_CPU, options.cpuTimeLimit, "sandbox-init: cpu-time-limit");
	applyLimit(RLIMIT_FSIZE, options.fileSizeLimit, "sandbox-init: file-size-limit");
	if (options.openFileLimit != 0)
	{
		rlimit limit;
		if (getrlimit(RLIMIT_NOFILE, &limit) != 0)
			fail("sandbox-init: get open-file-limit", 1);
		limit.rlim_cur = options.openFileLimit;
		if (setrlimit(RLIMIT_NOFILE, &limit) != 0)
			fail("sandbox-init: set open-file-limit", 1);
	}

	if (options.keepFds.length != 0)
	{
		enum SYS_close_range = 436;
		enum CLOSE_RANGE_CLOEXEC = 4;
		if (syscall(SYS_close_range, 3u, uint.max, CLOSE_RANGE_CLOEXEC) != 0)
			fail("sandbox-init: close_range", 1);
		foreach (fd; options.keepFds)
			if (fcntl(fd, F_SETFD, 0) < 0)
				fail("sandbox-init: keep-fd", 1);
	}

	if (execStatusFd >= 0 && fcntl(execStatusFd, F_SETFD, FD_CLOEXEC) < 0)
		fail("sandbox-init: exec-status-fd", 1);
	if (options.envFd >= 0)
		applyEnvironment(options.envFd);
	auto argv = new const(char)*[command.length + 1];
	foreach (i, arg; command)
		argv[i] = arg.toStringz;

	if (getpid() != 1)
		execCommand(argv, execStatusFd);
	supervise(argv, execStatusFd, options.requireNonInitParent);
}

private void supervise(const(char)*[] argv, int execStatusFd, bool insertParent)
{
	sigset_t watched;
	sigemptyset(&watched);
	foreach (sig; [SIGCHLD, SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGUSR1, SIGUSR2])
		sigaddset(&watched, sig);
	sigset_t inheritedMask;
	if (sigprocmask(SIG_BLOCK, &watched, &inheritedMask) < 0)
		fail("sandbox-init: sigprocmask", 1);

	// Clear SIG_IGN and SA_NOCLDWAIT so waitpid can collect child statuses.
	sigaction_t disposition;
	disposition.sa_handler = SIG_DFL;
	sigemptyset(&disposition.sa_mask);
	sigaction_t inheritedChld;
	if (sigaction(SIGCHLD, &disposition, &inheritedChld) < 0)
		fail("sandbox-init: sigaction", 1);

	auto parent = getpid();
	auto child = fork();
	if (child < 0)
		fail("sandbox-init: fork", 1);
	if (child == 0)
	{
		// Hand the command the signal state the launcher gave us (e.g. an
		// ignored SIGHUP under nohup), undoing only our own changes.
		if (sigaction(SIGCHLD, &inheritedChld, null) < 0)
			fail("sandbox-init: sigaction", 1);
		if (sigprocmask(SIG_SETMASK, &inheritedMask, null) < 0)
			fail("sandbox-init: sigprocmask", 1);
		if (insertParent)
			supervise(argv, execStatusFd, false);
		else
		{
			// A supervisor below PID 1 can die without tearing down the
			// namespace. Keep its main child tied to its lifetime.
			if (parent != 1)
			{
				if (prctl(PR_SET_PDEATHSIG, cast(ulong) SIGKILL, 0UL, 0UL, 0UL) < 0)
					fail("sandbox-init: prctl", 1);
				if (getppid() != parent)
					_exit(128 + SIGKILL);
			}
			execCommand(argv, execStatusFd);
		}
	}
	if (execStatusFd >= 0)
		close(execStatusFd);

	while (true)
	{
		auto sig = sigwaitinfo(&watched, null);
		if (sig < 0)
		{
			if (errno == EINTR)
				continue;
			fail("sandbox-init: sigwaitinfo", 1);
		}
		if (sig != SIGCHLD)
		{
			// The main child may have exited while this signal was pending.
			kill(child, sig);
			continue;
		}
		// One SIGCHLD can represent several exits.
		while (true)
		{
			int status;
			auto reaped = waitpid(-1, &status, WNOHANG);
			if (reaped < 0)
			{
				if (errno == EINTR)
					continue;
				fail("sandbox-init: waitpid", 1);
			}
			if (reaped == 0)
				break;
			if (reaped == child)
			{
				if (WIFEXITED(status))
					_exit(WEXITSTATUS(status));
				if (WIFSIGNALED(status))
					_exit(128 + WTERMSIG(status));
			}
		}
	}
}

private void execCommand(const(char)*[] argv, int execStatusFd)
{
	auto saved = execWithPath(argv);
	if (execStatusFd >= 0)
		write(execStatusFd, &saved, int.sizeof);
	errno = saved;
	fail(argv[0], 127);
}

// Translated from musl's __execvpe (src/process/execvp.c), which reports
// ENOEXEC without a shell retry. For unset PATH, use confstr(_CS_PATH)
// in place of musl's literal default.
private int execWithPath(const(char)*[] argv)
{
	auto file = argv[0];
	if (*file == '\0')
		return ENOENT;
	if (strchr(file, '/') !is null)
	{
		execv(file, argv.ptr);
		return errno;
	}

	const(char)* path = getenv("PATH");
	if (path is null)
	{
		auto defaultPath = new char[confstr(_CS_PATH, null, 0)];
		confstr(_CS_PATH, defaultPath.ptr, defaultPath.length);
		path = defaultPath.ptr;
	}

	auto k = strnlen(file, NAME_MAX + 1);
	if (k > NAME_MAX)
		return ENAMETOOLONG;
	auto l = strnlen(path, PATH_MAX - 1) + 1;

	bool seenEacces;
	int errorNumber = ENOENT;
	char[PATH_MAX + NAME_MAX + 1] candidate;
	const(char)* z;
	for (auto p = path; ; p = z + 1)
	{
		z = p;
		while (*z != '\0' && *z != ':')
			++z;
		auto length = cast(size_t)(z - p);
		if (length < l)
		{
			candidate[0 .. length] = p[0 .. length];
			candidate[length] = '/';
			auto fileStart = length + (z > p);
			candidate[fileStart .. fileStart + k + 1] = file[0 .. k + 1];
			execv(candidate.ptr, argv.ptr);
			errorNumber = errno;
			switch (errorNumber)
			{
			case EACCES:
				seenEacces = true;
				break;
			case ENOENT, ENOTDIR:
				break;
			default:
				return errorNumber;
			}
		}
		if (*z == '\0')
			break;
	}
	return seenEacces ? EACCES : errorNumber;
}

private void fail(const(char)* message, int status)
{
	perror(message);
	_exit(status);
}


unittest
{
	import std.exception : assertThrown;

	assertThrown(runSandboxInit(SandboxInitOptions(3, false, [4]), ["true"]),
		"Conflicting descriptor options must be rejected before exec");
}
