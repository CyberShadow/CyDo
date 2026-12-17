/// Helpers for unit tests.
module cydo.foundation.testing;

version (unittest):

import core.time : Duration, seconds;
import ae.sys.timing : TimerTask, setTimeout;

enum hangTimeout = 540.seconds;

/// Snapshot the link targets of the descriptors visible in this process.
string[] openDescriptorTargets()
{
	import core.stdc.errno : ENOENT;
	import std.file : FileException, SpanMode, dirEntries, readLink;

	string[] targets;
	foreach (entry; dirEntries("/proc/self/fd", SpanMode.shallow))
	{
		try
			targets ~= readLink(entry.name);
		catch (FileException e)
		{
			// A GC finalizer can close a descriptor between enumeration and readlink.
			if (e.errno != ENOENT)
				throw e;
		}
	}
	return targets;
}

bool fixtureProcessStopped(int pid, bool includePendingKill = false)
{
	import core.stdc.errno : ENOENT, ESRCH;
	import core.sys.posix.signal : SIGKILL;
	import std.conv : parse, to;
	import std.file : FileException, readText;
	import std.string : lastIndexOf, lineSplitter, strip;
	import std.algorithm : startsWith;

	try
	{
		auto proc = "/proc/" ~ pid.to!string;
		if (includePendingKill)
			foreach (line; readText(proc ~ "/status").lineSplitter)
				if (line.startsWith("SigPnd:", "ShdPnd:"))
				{
					auto mask = line["SigPnd:".length .. $].strip();
					if (mask.parse!ulong(16) & (1UL << (SIGKILL - 1)))
						return true;
				}
		auto stat = readText(proc ~ "/stat");
		// The command name is parenthesized and may itself contain ')'.
		return stat[stat.lastIndexOf(") ") + 2] == 'Z';
	}
	catch (FileException e)
	{
		// procfs can return ESRCH if the process is reaped during the read.
		if (e.errno == ENOENT || e.errno == ESRCH)
			return true;
		throw e;
	}
}

/// Cancel at the terminal checkpoint and on scope exit. After the loop,
/// assertNotFired before checking the result. Unblock only releases fixtures.
struct HangGuard
{
	private TimerTask timer;
	private bool* expired;
	private string pending;

	@disable this(this);

	this(string pending, void delegate() unblock, bool daemon = false)
	{
		this(pending, unblock, hangTimeout, daemon);
	}

	package this(string pending, void delegate() unblock, Duration timeout, bool daemon = false)
	{
		this.pending = pending;
		auto expired = new bool;
		this.expired = expired;
		timer = setTimeout({
			*expired = true;
			unblock();
		}, timeout);
		timer.daemon = daemon;
	}

	void cancel()
	{
		if (timer.isWaiting())
			timer.cancel();
	}

	bool fired() const
	{
		return *expired;
	}

	void assertNotFired() const
	{
		assert(!fired, "Timed out waiting for " ~ pending);
	}
}

/// Keep a fixture's release FIFO open so the child can open it without
/// blocking and consume release lines queued before it starts reading.
final class FixtureReleaseGate
{
	private string path_;
	private int fd = -1;

	this(string path)
	{
		import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDWR;
		import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
		import std.exception : errnoEnforce;
		import std.string : toStringz;

		path_ = path;
		auto name = path.toStringz;
		errnoEnforce(mkfifo(name, S_IRUSR | S_IWUSR) == 0);
		fd = open(name, O_RDWR | O_CLOEXEC);
		errnoEnforce(fd >= 0);
	}

	@property string path() const { return path_; }

	void release()
	{
		import core.sys.posix.unistd : write;
		import std.exception : errnoEnforce;

		assert(fd >= 0);
		errnoEnforce(write(fd, "\n".ptr, 1) == 1);
	}

	/// Close the writer so a fixture with the FIFO open can observe EOF.
	void dispose()
	{
		import core.sys.posix.unistd : close;

		if (fd >= 0)
		{
			close(fd);
			fd = -1;
		}
	}
}

/// Wait for both fixture exit and a byte on ackPath, in either order.
final class FixtureExitHandshake
{
	private import ae.net.asockets : DisconnectType, FileConnection;

	private TestDir scratch;
	private string ackPath_;
	private FileConnection acknowledgment;
	private HangGuard guard;
	private bool exitObserved, ackObserved;

	this(string exitCheckpoint, void delegate() unblock)
	{
		this(exitCheckpoint, unblock, hangTimeout);
	}

	private this(string exitCheckpoint, void delegate() unblock, Duration timeout)
	{
		import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDWR;
		import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
		import std.exception : errnoEnforce;
		import std.path : buildPath;
		import std.string : toStringz;
		import ae.sys.data : Data;

		scratch = TestDir("fixture-ack");
		scope (failure) destroy(scratch);
		ackPath_ = buildPath(scratch.path, "ack");
		errnoEnforce(mkfifo(ackPath_.toStringz, S_IRUSR | S_IWUSR) == 0);
		// Keep the FIFO open in both directions so the loop can wait before the fixture opens it.
		auto fd = open(ackPath_.toStringz, O_RDWR | O_CLOEXEC);
		errnoEnforce(fd >= 0);
		// FileConnection owns the descriptor from the constructor call.
		acknowledgment = new FileConnection(fd);
		scope (failure) disconnectAcknowledgment();
		acknowledgment.handleDisconnect = (string, DisconnectType) { acknowledgment = null; };
		acknowledgment.handleReadData = (Data data) {
			assert(data.length == 1);
			recordAcknowledgment();
		};
		guard = HangGuard(exitCheckpoint ~ " and fixture release acknowledgment", {
			disconnectAcknowledgment();
			unblock();
		}, timeout);
	}

	@property string ackPath() const { return ackPath_; }

	void observedExit()
	{
		exitObserved = true;
		if (ackObserved)
			guard.cancel();
	}

	bool fired() const { return guard.fired(); }

	void assertComplete() const
	{
		guard.assertNotFired();
		assert(exitObserved && ackObserved);
	}

	/// Release the connection and directory on scope exit, including when a test fails.
	void dispose()
	{
		guard.cancel();
		disconnectAcknowledgment();
		destroy(scratch);
	}

	private void recordAcknowledgment()
	{
		ackObserved = true;
		disconnectAcknowledgment();
		if (exitObserved)
			guard.cancel();
	}

	private void disconnectAcknowledgment()
	{
		if (acknowledgment !is null)
			acknowledgment.disconnect();
	}
}

package(cydo) bool runExternalTests;
package(cydo) size_t externalTestsSkipped;

bool externalTestsEnabled(string what, string file = __FILE__, size_t line = __LINE__)
{
	import std.stdio : writefln;

	if (runExternalTests)
		return true;
	writefln("SKIP %s:%s: %s (set CYDO_TEST_EXTERNAL=1)", file, line, what);
	++externalTestsSkipped;
	return false;
}

enum PinKind { file, directory }

string requiredPin(string name, PinKind kind = PinKind.file)
{
	import core.sys.posix.sys.stat : S_ISDIR, S_ISREG, stat, stat_t;
	import std.path : isAbsolute;
	import std.process : environment;
	import std.string : toStringz;

	auto path = environment.get(name, "");
	stat_t metadata;
	assert(isAbsolute(path) && stat(path.toStringz, &metadata) == 0
		&& (kind == PinKind.file ? S_ISREG(metadata.st_mode) : S_ISDIR(metadata.st_mode)),
		name ~ " must name an existing absolute " ~ (kind == PinKind.file ? "file" : "directory"));
	return path;
}

/// Run what has been scheduled for the next event-loop tick, and whatever
/// that schedules in turn, without running the event loop itself: promise
/// handlers, in tests that own no sockets or timers.
void drainNextTicks()
{
	import ae.net.asockets : socketManager;

	// Use ae's batch drain so callbacks scheduled during a drain stay queued
	// for the next batch. Tests using this helper intentionally leave I/O alone.
	while (__traits(getMember, socketManager, "nextTickHandlers").length)
		__traits(getMember, socketManager, "nextTickHandlers").drain();
}

/// Drain promise callbacks and run timers already due without waiting for I/O
/// or advancing the clock to a future deadline.
/// Refresh ae's cached clock as its event loop does on wake, so callbacks
/// schedule new deadlines from the current time.
void drainNextTicksAndDueTimers()
{
	import core.time : MonoTime;
	import ae.net.asockets : socketManager;
	import ae.sys.timing : mainTimer;

	do
	{
		socketManager.now = MonoTime.currTime();
		drainNextTicks();
		socketManager.now = MonoTime.currTime();
	} while (mainTimer.prod(socketManager.now));
}

unittest
{
	import core.time : Duration, MonoTime, minutes;

	import ae.net.asockets : socketManager;
	import ae.sys.timing : mainTimer;

	const previousNow = socketManager.now;
	scope (exit) socketManager.now = previousNow;
	socketManager.now = MonoTime.currTime() - 2.minutes;

	bool outerRan, innerRan;
	auto inner = new TimerTask((_, __) { innerRan = true; });
	scope (exit)
		if (inner.isWaiting())
			inner.cancel();

	setTimeout({
		outerRan = true;
		// ae adapters schedule from the cached clock.
		mainTimer.add(inner, socketManager.now + 1.minutes);
	}, Duration.zero);

	drainNextTicksAndDueTimers();
	assert(outerRan, "The due timer did not run");
	assert(!innerRan, "The timer scheduled one minute ahead fired during the drain");
}

@("a next-tick callback schedules timers from the current clock")
unittest
{
	import core.time : MonoTime, minutes;

	import ae.net.asockets : onNextTick, socketManager;
	import ae.sys.timing : mainTimer;

	const previousNow = socketManager.now;
	scope (exit) socketManager.now = previousNow;
	socketManager.now = MonoTime.currTime() - 2.minutes;

	bool scheduled, fired;
	auto task = new TimerTask((_, __) { fired = true; });
	scope (exit)
		if (task.isWaiting())
			task.cancel();

	onNextTick(socketManager, {
		mainTimer.add(task, socketManager.now + 1.minutes);
		scheduled = true;
	});

	drainNextTicksAndDueTimers();
	assert(scheduled, "The next-tick callback did not run");
	assert(!fired, "The timer scheduled one minute ahead fired during the drain");
}

/// An owned temporary directory for fixtures.
struct TestDir
{
	private string root;

	@disable this(this);

	this(string name)
	{
		import core.sys.posix.stdlib : mkdtemp;
		import std.exception : errnoEnforce;
		import std.file : tempDir;
		import std.path : absolutePath, buildPath;

		auto templateName = (buildPath(absolutePath(tempDir()), name ~ "-XXXXXX") ~ '\0').dup;
		errnoEnforce(mkdtemp(templateName.ptr) !is null, "Cannot create test directory");
		root = templateName[0 .. $ - 1].idup;
	}

	string path() const
	{
		assert(root.length);
		return root;
	}

	string sub(string child) const
	{
		import std.file : mkdirRecurse;
		import std.path : buildPath;

		auto result = buildPath(path, child);
		mkdirRecurse(result);
		return result;
	}

	~this()
	{
		import std.file : rmdirRecurse;

		if (root.length)
			rmdirRecurse(root);
	}
}

struct ScopedEnv
{
	private string[string] previous;

	@disable this(this);

	this(string[string] values)
	{
		import std.process : environment;

		foreach (key, value; values)
		{
			previous[key] = environment.get(key);
			if (value is null)
				environment.remove(key);
			else
				environment[key] = value;
		}
	}

	~this()
	{
		import std.process : environment;

		foreach (key, value; previous)
		{
			if (value is null)
				environment.remove(key);
			else
				environment[key] = value;
		}
	}
}

unittest
{
	import std.process : environment;

	enum key = "CYDO_TEST_SCOPED_ENV";
	auto initialEnv = ScopedEnv([key: "original"]);
	{
		auto env = ScopedEnv([key: "temporary"]);
		assert(environment.get(key) == "temporary");
	}
	assert(environment.get(key) == "original");
}

unittest
{
	import std.process : environment;

	enum key = "CYDO_TEST_SCOPED_ENV";
	auto initialEnv = ScopedEnv([key: cast(string) null]);
	{
		auto env = ScopedEnv([key: "temporary"]);
		assert(environment.get(key) == "temporary");
	}
	assert(key !in environment);
}

unittest
{
	import std.process : environment;

	auto initialEnv = ScopedEnv(["HOME": cast(string) null]);
	{
		auto env = ScopedEnv(["HOME": cast(string) null]);
		assert("HOME" !in environment);
	}
	assert("HOME" !in environment);
}

unittest
{
	import std.process : environment;

	enum key = "CYDO_TEST_SCOPED_ENV";
	auto initialEnv = ScopedEnv([key: ""]);
	{
		auto env = ScopedEnv([key: "temporary"]);
		assert(environment.get(key) == "temporary");
	}
	assert(key in environment);
	assert(environment[key].length == 0);
}

string repositoryTestPath(string relativePath)
{
	import std.file : exists, thisExePath;
	import std.path : buildPath, dirName;

	auto directory = dirName(thisExePath());
	while (true)
	{
		auto path = buildPath(directory, relativePath);
		if (exists(path))
			return path;
		auto parent = dirName(directory);
		if (parent == directory)
			break;
		directory = parent;
	}
	assert(false, "Cannot locate repository fixture " ~ relativePath);
}

unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import std.file : chdir, getcwd, mkdir, mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto name = "cydo-decoy-" ~ randomUUID().toString();
	auto scratch = TestDir("f");
	auto root = scratch.path;
	mkdirRecurse(buildPath(root, "defs"));
	auto decoy = buildPath("defs", name);
	write(buildPath(root, decoy), "");
	auto cwd = getcwd();
	chdir(root);
	scope (exit) chdir(cwd);
	assertThrown!AssertError(repositoryTestPath(decoy));
}

string checkedTestGit(string[] args, int expectedStatus = 0)
{
	import std.array : join;
	import std.conv : to;
	import std.process : execute;

	auto result = execute(["git"] ~ args);
	assert(result.status == expectedStatus,
		"git " ~ args.join(" ") ~ " exited " ~ result.status.to!string
		~ ", expected " ~ expectedStatus.to!string ~ ": " ~ result.output);
	return result.output;
}

ScopedEnv testGitEnvironment()
{
	// System attributes are separate from the Git configuration disabled by the runner.
	return ScopedEnv(["GIT_ATTR_NOSYSTEM": "1"]);
}

void requireUnprivilegedTestRunner()
{
	import core.sys.posix.unistd : geteuid;

	assert(geteuid() != 0, "Permission tests need a non-root runner to observe filesystem access denial");
}

void initTestRepo(scope ref const(ScopedEnv) gitEnv, string path, string[] initOptions = [])
{
	checkedTestGit(["-C", path, "init", "-q", "--template=", "-b", "master"] ~ initOptions);
	foreach (key, value; [
		"user.name": "CyDo Test",
		"user.email": "test@example.com",
		"commit.gpgsign": "false",
	])
		checkedTestGit(["-C", path, "config", "--local", key, value]);
}

unittest
{
	import core.time : msecs;
	import std.array : array;

	import ae.sys.timing : mainTimer;

	auto pendingTimers = mainTimer.pendingTasks().array;
	bool unblocked;
	auto guard = HangGuard("cancelled checkpoint", { unblocked = true; }, 1.msecs);
	guard.cancel();

	guard.assertNotFired();
	assert(mainTimer.pendingTasks().array == pendingTimers, "Cancelling HangGuard leaked a timer");
	assert(!unblocked);
}

unittest
{
	import std.array : array;

	import ae.sys.timing : mainTimer;

	auto pendingTimers = mainTimer.pendingTasks().array;
	bool unblocked;
	auto guard = HangGuard("daemon checkpoint", { unblocked = true; }, true);
	scope (exit) guard.cancel();

	assert(!mainTimer.hasNonDaemonTasks(), "Daemon HangGuard would keep the event loop alive");
	assert(mainTimer.pendingTasks().array.length == pendingTimers.length + 1,
		"Daemon HangGuard did not stay armed");
	guard.assertNotFired();

	guard.cancel();
	assert(mainTimer.pendingTasks().array == pendingTimers, "Cancelling daemon HangGuard leaked a timer");
	assert(!unblocked);
}

unittest
{
	import core.exception : AssertError;
	import core.time : MonoTime, msecs;
	import std.algorithm.searching : canFind;

	import ae.sys.timing : mainTimer;

	enum checkpoint = "response received";
	enum timeout = 1.msecs;
	bool unblocked;
	auto guard = HangGuard(checkpoint, { unblocked = true; }, timeout);
	mainTimer.prod(MonoTime.currTime() + timeout);

	assert(unblocked);
	assert(guard.fired);
	try
		guard.assertNotFired();
	catch (AssertError error)
	{
		assert(error.msg.canFind(checkpoint), error.msg);
		return;
	}
	assert(false, "Expired HangGuard did not report its checkpoint");
}

unittest
{
	import core.exception : AssertError;
	import core.sys.posix.fcntl : open, O_CLOEXEC, O_WRONLY;
	import core.sys.posix.unistd : close, write;
	import core.time : MonoTime, msecs;
	import std.array : array;
	import std.exception : errnoEnforce, assertThrown;
	import std.string : toStringz;
	import ae.net.asockets : socketManager;
	import ae.sys.timing : mainTimer;

	auto pendingTimers = mainTimer.pendingTasks().array;
	bool unblocked;
	foreach (firstAck; [false, true])
	{
		auto handshake = new FixtureExitHandshake("fixture exit", { unblocked = true; });
		scope (exit) handshake.dispose();
		if (firstAck)
		{
			handshake.recordAcknowledgment();
			assert(mainTimer.pendingTasks().array != pendingTimers);
			handshake.observedExit();
		}
		else
		{
			handshake.observedExit();
			assert(mainTimer.pendingTasks().array != pendingTimers);
			auto fd = open(handshake.ackPath.toStringz, O_WRONLY | O_CLOEXEC);
			errnoEnforce(fd >= 0);
			scope (exit) close(fd);
			errnoEnforce(write(fd, "x".ptr, 1) == 1);
			socketManager.loop();
		}
		handshake.assertComplete();
		assert(mainTimer.pendingTasks().array == pendingTimers && !unblocked);
	}

	enum timeout = 1.msecs;
	auto missing = new FixtureExitHandshake("fixture exit", { unblocked = true; }, timeout);
	scope (exit) missing.dispose();
	missing.observedExit();
	mainTimer.prod(MonoTime.currTime() + timeout);
	assert(missing.fired && unblocked && mainTimer.pendingTasks().array == pendingTimers);
	assertThrown!AssertError(missing.assertComplete());
}

unittest
{
	import core.sys.posix.fcntl : open, O_CLOEXEC, O_NONBLOCK, O_RDONLY;
	import core.sys.posix.unistd : close, read;
	import std.exception : errnoEnforce;
	import std.path : buildPath;
	import std.string : toStringz;

	auto scratch = TestDir("fixture-release");
	auto gate = new FixtureReleaseGate(buildPath(scratch.path, "release"));
	scope (exit) gate.dispose();
	gate.release();
	auto reader = open(gate.path.toStringz, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
	errnoEnforce(reader >= 0);
	scope (exit) close(reader);
	gate.release();
	char line;
	foreach (i; 0 .. 2)
	{
		errnoEnforce(read(reader, &line, 1) == 1);
		assert(line == '\n');
	}
	gate.dispose();
	assert(read(reader, &line, 1) == 0);
}

version (linux)
{
	import core.atomic : atomicLoad, atomicOp;
	import core.sys.posix.pthread : pthread_atfork;
	import std.process : Config;

	enum phobosPosixSpawn = __traits(hasMember, Config.Flags, "newSession");

	private shared uint forkPrepares;

	private extern (C) void countFork() nothrow @nogc
	{
		atomicOp!"+="(forkPrepares, 1u);
	}

	shared static this()
	{
		assert(pthread_atfork(&countFork, null, null) == 0);
	}

	void assertSpawnPath(scope void delegate() launch)
	{
		auto before = atomicLoad(forkPrepares);
		launch();
		assert(atomicLoad(forkPrepares) - before == (phobosPosixSpawn ? 0u : 1u),
			phobosPosixSpawn ? "Expected posix_spawn without a fork" : "Expected one fork");
	}
}
