module cydo.agent.terminal;

import cydo.foundation.platform.features : Feature, requireFeature;
import cydo.agent.process : ExecFailure;
import cydo.runtime.launch.invocation : SpawnInvocation;
import std.typecons : Nullable;

version (Windows)
{
	import cydo.foundation.platform.process : ProcessSpec;
	import cydo.foundation.platform.features : unsupportedFeatureReason;

	class TerminalProcess
	{
		void delegate() onExit;

		version (unittest)
		{
			this(string[] args, string[string] env, string workDir, size_t outputByteLimit,
				bool ownProcessGroup = false, bool killGroupOnLeaderExit = false)
			{
				this(ProcessSpec(args, env, workDir), outputByteLimit, ownProcessGroup,
					killGroupOnLeaderExit);
			}

			this(ProcessSpec launch, size_t outputByteLimit, bool ownProcessGroup = false,
				bool killGroupOnLeaderExit = false)
			{
				throw unsupported();
			}
		}

		this(SpawnInvocation launch, size_t outputByteLimit, bool ownProcessGroup = false,
			bool killGroupOnLeaderExit = false, bool keepOutputTail = false, bool holdScope = false)
		{
			throw unsupported();
		}

		@property Nullable!ExecFailure execFailure() { throw unsupported(); }
		@property string launchError() { throw unsupported(); }

		string output() { throw unsupported(); }
		@property bool truncated() { throw unsupported(); }
		@property bool alive() { throw unsupported(); }
		@property bool done() { throw unsupported(); }
		int exitCode() { throw unsupported(); }
		string exitSignal() { throw unsupported(); }
		void kill() { throw unsupported(); }
		bool forceKill() { throw unsupported(); }

		private static Exception unsupported()
		{
			return new Exception(unsupportedFeatureReason(Feature.terminal, "terminal"));
		}
	}
}

version (linux):

import core.stdc.config : c_long;
import core.stdc.errno : EINTR, EINVAL, ENODEV, ENOENT, EPIPE, errno, ESRCH;
import core.sys.posix.signal : SIGKILL, SIGTERM, siginfo_t, signalProcess = kill;
import core.sys.posix.fcntl : fcntl;
import core.sys.posix.poll : poll, pollfd, POLLIN;
import core.sys.posix.unistd : close, write;
import core.sys.posix.sys.types : pid_t;

import core.lifetime : move;
import std.exception : ErrnoException, errnoEnforce;
import std.stdio : File;
import cydo.runtime.launch.invocation : withArgv;
import cydo.runtime.launch.scope_holder : ScopeHolder;
import std.process : Pid, wait, killProcess = kill;
version (unittest) import std.process : spawnProcess;
import cydo.foundation.process : F_DUPFD_CLOEXEC, inheritReportPipes, prepareProcessStdio, ProcessSpec, ProcessStream;
import cydo.foundation.host_process : spawnDetached;
import cydo.agent.process : readExecStatus, takeFd;
import cydo.runtime.launch.invocation : LoweredInvocation, SetupPhase, lowerInvocation;
import cydo.runtime.launch.types : LaunchLease;

import ae.net.asockets : DisconnectType, FileConnection;
import ae.sys.data : Data;
import ae.sys.process : asyncWaitPrepared, prepareAsyncWait;

private extern(C) c_long syscall(c_long number, ...) nothrow @nogc;

version (X86_64)
{
	private enum __NR_pidfd_open = 434;
	private enum __NR_pidfd_send_signal = 424;
	version (unittest) private enum __NR_kcmp = 312;
}
else version (AArch64)
{
	private enum __NR_pidfd_open = 434;
	private enum __NR_pidfd_send_signal = 424;
	version (unittest) private enum __NR_kcmp = 272;
}
else
	static assert(0, "Unsupported architecture for pidfd syscalls");

private int pidfd_open(pid_t pid, uint flags) nothrow @nogc
{
	return cast(int) syscall(__NR_pidfd_open, pid, flags);
}

private int pidfd_send_signal(int fd, int sig, siginfo_t* info, uint flags) nothrow @nogc
{
	return cast(int) syscall(__NR_pidfd_send_signal, fd, sig, info, flags);
}

private enum PIDFD_SIGNAL_PROCESS_GROUP = 1u << 2;

// Cleared for good once the kernel rejects PIDFD_SIGNAL_PROCESS_GROUP (added in
// Linux 6.9). This is a property of the kernel, hence one per process; __gshared
// needs no synchronization because only the event loop thread signals terminals.
private __gshared bool pidfdGroupSignalSupported = true;

/// Manages a terminal process: spawns a command with combined stdout+stderr,
/// captures raw output bytes, and ends group supervision once the leader is
/// reaped and output is drained. Callers can opt into killing the group when its leader exits.
class TerminalProcess
{
	private Pid pid;
	private bool ownProcessGroup;
	private bool killGroupOnLeaderExit;
	private bool terminationRequested;
	private int groupFd = -1;
	// Kept separately because reaping the leader clears pid.processID.
	private pid_t processGroup;
	private FileConnection outConn;
	private bool exited;
	private int exitStatus_;
	private bool outputEOF;
	private bool execStatusSettled = true;
	private Nullable!ExecFailure execFailure_;
	private LaunchLease launchLease;
	private bool truncated_;
	private ubyte[] outputBuf;
	private size_t outputByteLimit_;
	private bool keepOutputTail_;
	// Set for a command in a scope that dies with its leader. Its leader waits
	// for a line on `gate`, so it cannot exit or start anything before the
	// holder that kills the scope is in place.
	private string heldScopeSlice;
	private File gate;
	/// Whether the command behind the gate was released.
	private bool gateOpened;
	private string scopeAttachError;
	private ScopeHolder scopeHolder;
	private bool killRequested;

	version (unittest) private static void delegate(int) launchFaultForTest;
	version (unittest) package(cydo) static ScopeHolder delegate() scopeAttachForTest;

	/// Called after the leader is reaped, output is drained, and group supervision ends.
	void delegate() onExit;

	version (unittest)
	{
		this(string[] args, string[string] env, string workDir, size_t outputByteLimit,
			bool ownProcessGroup = false, bool killGroupOnLeaderExit = false)
		{
			this(ProcessSpec(args, env, workDir), outputByteLimit, ownProcessGroup, killGroupOnLeaderExit);
		}

		this(ProcessSpec launch, size_t outputByteLimit, bool ownProcessGroup = false,
			bool killGroupOnLeaderExit = false)
		{
			launch.stdin = ProcessStream.discard;
			launch.stdout = ProcessStream.pipe;
			launch.stderr = ProcessStream.otherOutput;
			auto lowered = LoweredInvocation(process: launch);
			initialize(lowered, outputByteLimit, ownProcessGroup, killGroupOnLeaderExit);
		}
	}

	/// `keepOutputTail` keeps the last `outputByteLimit` bytes instead of the first.
	/// `holdScope` makes a command in a scope take the whole scope with it.
	this(SpawnInvocation launch, size_t outputByteLimit, bool ownProcessGroup = false,
		bool killGroupOnLeaderExit = false, bool keepOutputTail = false, bool holdScope = false)
	{
		keepOutputTail_ = keepOutputTail;
		launchLease = launch.holdLaunch();
		scope (failure)
			if (launchLease !is null)
				launchLease.release();
		assert(!holdScope || killGroupOnLeaderExit);
		const gated = holdScope && launch.hasMemoryScope;
		if (gated)
			// The command keeps its argv and gets the usual empty stdin. A gate
			// closed without a line must not look like exit 1.
			launch = withArgv(launch, ["/bin/sh", "-c",
				`read -r _ || exit 125; exec "$0" "$@" </dev/null`] ~ launch.argv);
		SetupPhase phase;
		auto lowered = lowerInvocation(launch, gated ? ProcessStream.pipe : ProcessStream.discard,
			ProcessStream.pipe, ProcessStream.otherOutput, phase);
		scope (exit) lowered.closeReportPipes();
		assert(lowered.bwrapInfoFd < 0, "Terminals signal their process group");
		if (gated)
		{
			assert(lowered.execStatusFd >= 0);
			heldScopeSlice = lowered.memoryScopeSlice;
		}
		initialize(lowered, outputByteLimit, ownProcessGroup, killGroupOnLeaderExit);
	}

	private void initialize(ref LoweredInvocation lowered, size_t outputByteLimit,
		bool ownProcessGroup, bool killGroupOnLeaderExit)
	{
		requireFeature(Feature.terminal, "terminal");
		assert(!killGroupOnLeaderExit || ownProcessGroup);
		this.ownProcessGroup = ownProcessGroup;
		this.killGroupOnLeaderExit = killGroupOnLeaderExit;
		outputByteLimit_ = outputByteLimit;
		auto reservation = prepareAsyncWait();
		auto launch = lowered.process;
		auto io = prepareProcessStdio(launch, closeOnExecInput: heldScopeSlice.length != 0);

		auto outFd = fcntl(io.parentStdout.fileno, F_DUPFD_CLOEXEC, 0);
		errnoEnforce(outFd >= 0, "Cannot duplicate terminal output descriptor");
		// FileConnection adopts the descriptor even if its constructor throws.
		outConn = new FileConnection(outFd);
		scope (failure) outConn.disconnect("Terminal launch failed", DisconnectType.error);
		io.parentStdout.close();

		outConn.handleReadData = (Data data) {
			if (keepOutputTail_)
			{
				outputBuf ~= cast(ubyte[]) data.toGC();
				if (outputBuf.length > outputByteLimit_)
					truncated_ = true;
				// Trim in batches so that each byte is copied a bounded number of times.
				if (outputBuf.length / 2 > outputByteLimit_)
					outputBuf = outputBuf[$ - outputByteLimit_ .. $].dup;
				return;
			}
			if (truncated_)
				return;
			auto bytes = cast(ubyte[]) data.toGC();
			auto available = outputByteLimit_ - outputBuf.length;
			if (bytes.length > available)
			{
				outputBuf ~= bytes[0 .. available];
				truncated_ = true;
			}
			else
				outputBuf ~= bytes;
		};

		outConn.handleDisconnect = (string reason, DisconnectType type) {
			outputEOF = true;
			tryFireExit();
		};

		version (unittest)
			if (launchFaultForTest !is null)
				launchFaultForTest(io.outputWriter());

		FileConnection execStatusConn;
		if (lowered.execStatusFd >= 0)
		{
			execStatusSettled = false;
			execStatusConn = readExecStatus(takeFd(lowered.execStatusFd), lowered.executable, (failure) {
				execFailure_ = failure;
				execStatusSettled = true;
				if (heldScopeSlice.length)
					openGate();
				tryFireExit();
			});
		}
		scope (failure)
			if (execStatusConn !is null)
			{
				// The handler would act on a launch that does not exist.
				execStatusConn.handleDisconnect = null;
				execStatusConn.disconnect("Terminal launch failed", DisconnectType.error);
			}

		launch.cwd = launch.cwd.length > 0 ? launch.cwd : null;
		inheritReportPipes(lowered.childFds);
		pid = spawnDetached(launch, io, lowered.config);
		scope (failure) abortLaunch(pid, ownProcessGroup);

		if (ownProcessGroup)
		{
			processGroup = pid.processID;
			// Keep a reference to the original group before the reaper can reap its leader.
			groupFd = pidfd_open(pid.processID, 0);
			errnoEnforce(groupFd >= 0, "Cannot open terminal process group pidfd");
		}
		scope (failure) closeGroupFd();

		if (heldScopeSlice.length)
			gate = move(io.parentStdin);
		asyncWaitPrepared(reservation, pid, &onLeaderReaped);
	}

	/// The launch chain has entered the scope and the leader is at the gate.
	private void openGate()
	{
		scope (exit) gate = File.init;
		if (killRequested || exited || !execFailure_.isNull)
			return;
		try
			scopeHolder = attachScope();
		catch (Exception e)
		{
			// Without a holder, nothing could kill what the command leaves behind.
			scopeAttachError = e.msg;
			forceKill();
			return;
		}
		gateOpened = write(gate.fileno, "\n".ptr, 1) == 1;
		// EPIPE: something else has killed the leader.
		errnoEnforce(gateOpened || errno == EPIPE, "Cannot open the scope gate");
	}

	private ScopeHolder attachScope()
	{
		version (unittest)
			if (scopeAttachForTest !is null)
				return scopeAttachForTest();
		return ScopeHolder.attach(processGroup, heldScopeSlice, "condition check");
	}

	/// Kill whatever is left in the held scope, including processes which have
	/// left the group.
	private void killScope()
	{
		if (scopeHolder is null)
			return;
		scope (exit)
		{
			scopeHolder.release();
			scopeHolder = null;
		}
		try
			scopeHolder.kill();
		catch (ErrnoException e)
		{
			// systemd can stop the scope before CyDo does.
			if (e.errno != ENOENT && e.errno != ENODEV)
				throw e;
		}
	}

	private void onLeaderReaped(int status)
	{
		exited = true;
		exitStatus_ = status;
		if (killGroupOnLeaderExit)
		{
			signalGroup(SIGKILL);
			killScope();
		}
		tryFireExit();
	}

	private void closeGroupFd() nothrow @nogc
	{
		if (groupFd >= 0)
		{
			close(groupFd);
			groupFd = -1;
		}
	}

	/// Buffered output as UTF-8 string.
	string output()
	{
		if (outputBuf.length == 0)
			return "";
		return cast(string) (outputBuf.length > outputByteLimit_
			? outputBuf[$ - outputByteLimit_ .. $] : outputBuf);
	}

	/// Whether the output byte limit was reached.
	@property bool truncated() { return truncated_; }

	/// Whether the process is still running.
	@property bool alive() { return !exited; }

	/// Whether the process has fully exited and all output has been drained.
	@property bool done() { return exited && outputEOF && execStatusSettled; }

	@property Nullable!ExecFailure execFailure() { return execFailure_; }

	/// Why the command of a gated launch was never started, unless we killed the
	/// launch or an exec failed (see `execFailure`). Valid once the process is done.
	@property string launchError()
	{
		if (!heldScopeSlice.length || gateOpened || !execFailure_.isNull)
			return null;
		if (scopeAttachError.length)
			return "Cannot attach the scope holder: " ~ scopeAttachError;
		if (killRequested && exitStatus_ == -SIGKILL)
			return null;
		return "The launcher exited before the command started";
	}

	/// Normal exit code (0 if killed by signal).
	int exitCode() { return exitStatus_ >= 0 ? exitStatus_ : 0; }

	/// Signal name if the process was killed by a signal, null otherwise.
	string exitSignal()
	{
		return exitStatus_ < 0 ? signalName(-exitStatus_) : null;
	}

	/// Send SIGTERM. In group mode, completion escalates to SIGKILL if needed.
	void kill()
	{
		if (ownProcessGroup)
		{
			terminationRequested = true;
			signalGroup(SIGTERM);
		}
		else if (pid.processID >= 0)
			killProcess(pid, SIGTERM);
	}

	/// Send SIGKILL immediately. In group mode, supervision ends once SIGKILL
	/// has reached every member CyDo is permitted to signal.
	bool forceKill()
	{
		killRequested = true;
		// After the group, so that the result tells whether the leader was running.
		scope (exit) killScope();
		if (ownProcessGroup)
		{
			if (groupFd < 0)
				return false;
			// A pidfd becomes readable on exit, even before asyncWait delivers the reap.
			pollfd leader = { fd: groupFd, events: POLLIN };
			int ready;
			do
				ready = poll(&leader, 1, 0);
			while (ready < 0 && errno == EINTR);
			errnoEnforce(ready >= 0, "Cannot check terminal process pidfd");
			return signalGroup(SIGKILL) && ready == 0;
		}
		if (pid.processID < 0)
			return false;
		killProcess(pid, SIGKILL);
		return true;
	}

	private bool signalGroup(int signal)
	{
		// Shutdown can request SIGKILL again while a killed group is still draining.
		if (groupFd < 0)
			return false;
		if (sendGroupSignal(signal) == 0)
		{
			if (signal == SIGKILL)
				closeGroupFd();
			return true;
		}
		errnoEnforce(errno == ESRCH, "Cannot signal terminal process group");
		closeGroupFd();
		return false;
	}

	private int sendGroupSignal(int signal)
	{
		if (pidfdGroupSignalSupported)
		{
			auto result = pidfd_send_signal(groupFd, signal, null, PIDFD_SIGNAL_PROCESS_GROUP);
			if (result == 0 || errno != EINVAL)
				return result;
			pidfdGroupSignalSupported = false;
		}
		// Accepted risk on older kernels: unlike the pidfd, a PGID number does not
		// pin the original group. It cannot be reused while any member exists, so
		// a late kill of a survivor still holding the pipe is safe. The only
		// exposure is a narrow race where the group has just emptied and an
		// unrelated process has taken the number as its own group leader.
		return signalProcess(-processGroup, signal);
	}

	private void tryFireExit()
	{
		if (done)
		{
			if (ownProcessGroup)
			{
				if (terminationRequested)
					signalGroup(SIGKILL);
				else
					closeGroupFd();
			}
			if (launchLease !is null)
			{
				launchLease.release();
				launchLease = null;
			}
			if (onExit)
				onExit();
		}
	}
}

private void abortLaunch(Pid pid, bool ownProcessGroup)
{
	// The leader is still unreaped, so its numeric ID cannot be reused.
	auto target = ownProcessGroup ? -pid.processID : pid.processID;
	errnoEnforce(signalProcess(target, SIGKILL) == 0, "Cannot kill terminal after launch failure");
	wait(pid);
}

private string signalName(int sig)
{
	switch (sig)
	{
		case 1:  return "SIGHUP";
		case 2:  return "SIGINT";
		case 3:  return "SIGQUIT";
		case 6:  return "SIGABRT";
		case 9:  return "SIGKILL";
		case 11: return "SIGSEGV";
		case 13: return "SIGPIPE";
		case 15: return "SIGTERM";
		default:
			import std.conv : to;
			return "SIG" ~ to!string(sig);
	}
}

unittest
{
	import core.memory : GC;
	import core.sys.posix.signal : sendSignal = kill;
	import core.time : msecs, seconds;
	import std.conv : to;
	import std.string : indexOf;

	import ae.net.asockets : socketManager;
	import ae.sys.timing : TimerTask, setInterval, setTimeout;

	GC.disable();
	scope (exit) GC.enable();

	// Close the grandchild's output descriptors so the exit callback can
	// fire even if a regression leaves the grandchild running.
	auto terminal = new TerminalProcess([
		"/bin/sh", "-c",
		"sleep 60 >/dev/null 2>&1 & printf '%s\\n' \"$!\"; wait",
	], null, "", 1024, true);
	const pidfd = TerminalPidfd(terminal);
	scope (exit) close(pidfd.reference);
	pidfd.assertCount(1);

	int grandchild;
	bool exited;
	scope (failure)
	{
		if (grandchild > 0)
			sendSignal(grandchild, SIGKILL);
		terminal.forceKill();
	}

	TimerTask readiness;
	readiness = setInterval({
		auto output = terminal.output();
		auto newline = output.indexOf('\n');
		if (newline < 0)
			return;
		readiness.cancel();
		grandchild = output[0 .. newline].to!int;
		assert(grandchild > 0 && !fixtureProcessStopped(grandchild), "expected a running grandchild");
		assert(terminal.alive);
		pidfd.assertCount(1);
		terminal.forceKill();
		assert(!exited);
		pidfd.assertCount(0);
	}, 10.msecs);
	scope (exit) if (readiness.isWaiting()) readiness.cancel();

	auto watchdog = setTimeout({
		assert(false, "timed out waiting for terminal readiness or onExit");
	}, 5.seconds);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();
	terminal.onExit = {
		exited = true;
		watchdog.cancel();
	};
	scope (exit) terminal.onExit = null;
	socketManager.loop();

	assert(exited, "forceKill did not fire onExit");
	assert(grandchild > 0, "terminal exited before reporting its grandchild");
	waitForGrandchildToStop(grandchild);
	terminal.forceKill();
	terminal.kill();
}

version (unittest) private struct TerminalPidfd
{
	private int leader;
	private int reference;

	this(TerminalProcess terminal)
	{
		import std.algorithm : canFind;
		import std.file : readText;
		import std.format : format;
		import std.string : lineSplitter;

		leader = terminal.processGroup;
		auto fd = terminal.groupFd;
		auto info = readText(format("/proc/self/fdinfo/%d", fd));
		assert(info.lineSplitter.canFind(format("Pid:\t%d", leader)),
			format("Expected pidfd %d for terminal leader %d", fd, leader));
		// Pin the open file description across reap and release. A separate
		// pidfd_open may share an inode without sharing this description.
		reference = fcntl(fd, F_DUPFD_CLOEXEC, 0);
		errnoEnforce(reference >= 0, "Cannot duplicate terminal pidfd for comparison");
	}

	void assertCount(size_t expected) const
	{
		import core.stdc.errno : EBADF;
		import core.sys.posix.unistd : getpid;
		import std.conv : to;
		import std.file : dirEntries, SpanMode;
		import std.format : format;
		import std.path : baseName;

		enum KCMP_FILE = 0;
		auto pid = getpid();
		size_t count;
		foreach (entry; dirEntries("/proc/self/fd", SpanMode.shallow))
		{
			auto fd = entry.name.baseName.to!int;
			if (fd == reference)
				continue;
			auto comparison = syscall(__NR_kcmp, pid, pid, KCMP_FILE, cast(c_long) reference, cast(c_long) fd);
			// A GC finalizer can close a descriptor after it was enumerated.
			errnoEnforce(comparison >= 0 || errno == EBADF, "Cannot compare terminal pidfd with " ~ entry.name);
			count += comparison == 0;
		}
		assert(count == expected, format(
			"Terminal leader %d pidfd (reference fd %d): expected %s descriptors, found %s",
			leader, reference, expected, count));
	}
}

version (unittest) import cydo.foundation.testing : fixtureProcessStopped;

version (unittest) private void waitForGrandchildToStop(int grandchild)
{
	import core.thread : Thread;
	import core.time : MonoTime, msecs;
	import cydo.foundation.testing : hangTimeout;

	auto deadline = MonoTime.currTime + hangTimeout;
	while (!fixtureProcessStopped(grandchild))
	{
		assert(MonoTime.currTime < deadline, "the signalled grandchild is still running");
		Thread.sleep(10.msecs);
	}
}

static foreach (forceFallback; [false, true]) unittest
{
	import core.memory : GC;
	import core.time : msecs, seconds;
	import std.conv : to;
	import std.string : indexOf;
	import ae.net.asockets : socketManager;
	import ae.sys.timing : TimerTask, setInterval, setTimeout;

	GC.disable();
	scope (exit) GC.enable();
	auto groupSignalSupported = pidfdGroupSignalSupported;
	scope (exit) pidfdGroupSignalSupported = groupSignalSupported;
	static if (forceFallback)
		pidfdGroupSignalSupported = false;

	// The shell exits, leaving the grandchild holding the output pipe open.
	auto terminal = new TerminalProcess([
		"/bin/sh", "-c", "sleep 60 & printf '%s\\n' \"$!\"",
	], null, "", 1024, true);
	const pidfd = TerminalPidfd(terminal);
	scope (exit) close(pidfd.reference);
	pidfd.assertCount(1);
	int grandchild;
	scope (failure) if (grandchild > 0) signalProcess(grandchild, SIGKILL);

	TimerTask readiness;
	readiness = setInterval({
		auto output = terminal.output();
		auto newline = output.indexOf('\n');
		if (terminal.alive || newline < 0)
			return;
		readiness.cancel();
		grandchild = output[0 .. newline].to!int;
		assert(grandchild > 0 && !fixtureProcessStopped(grandchild));
		assert(!terminal.done, "expected the grandchild to hold the output pipe open");
		pidfd.assertCount(1);
		terminal.forceKill();
		pidfd.assertCount(0);
	}, 10.msecs);
	scope (exit) if (readiness.isWaiting()) readiness.cancel();

	bool exited;
	auto watchdog = setTimeout({
		assert(false, "timed out waiting for onExit after forceKill");
	}, 5.seconds);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();
	terminal.onExit = {
		assert(grandchild > 0, "terminal completed before forceKill");
		exited = true;
		watchdog.cancel();
	};
	scope (exit) terminal.onExit = null;
	socketManager.loop();

	assert(exited && terminal.done, "forceKill did not complete the terminal");
	waitForGrandchildToStop(grandchild);
}

unittest
{
	import core.memory : GC;
	import core.time : msecs;
	import std.array : split;
	import std.conv : to;
	import std.string : indexOf;
	import ae.net.asockets : socketManager;
	import ae.sys.timing : TimerTask, setInterval;
	import cydo.foundation.testing : HangGuard;

	GC.disable();
	scope (exit) GC.enable();

	// Both grandchildren close the output pipe. Only the second ignores SIGTERM.
	// The leader ignores SIGTERM and waits for the sensitive child, so completion
	// requires SIGTERM to reach that child before any escalation can occur.
	auto terminal = new TerminalProcess([
		"/bin/sh", "-c",
		"sleep infinity >/dev/null 2>&1 & sensitive=$!; " ~
		"trap '' TERM; sleep infinity >/dev/null 2>&1 & " ~
		"printf '%s %s\\n' \"$sensitive\" \"$!\"; wait \"$sensitive\"; trap - TERM; kill -TERM \"$$\"",
	], null, "", 1024, true);
	const pidfd = TerminalPidfd(terminal);
	scope (exit) close(pidfd.reference);
	pidfd.assertCount(1);
	int sensitive;
	int grandchild;
	bool killIssued;
	bool readPids()
	{
		auto output = terminal.output();
		auto newline = output.indexOf('\n');
		if (newline < 0)
			return false;
		auto pids = output[0 .. newline].split();
		assert(pids.length == 2);
		sensitive = pids[0].to!int;
		grandchild = pids[1].to!int;
		return true;
	}

	scope (failure)
	{
		terminal.forceKill();
		if (sensitive > 0 && !fixtureProcessStopped(sensitive))
			signalProcess(sensitive, SIGKILL);
		if (grandchild > 0 && !fixtureProcessStopped(grandchild))
			signalProcess(grandchild, SIGKILL);
		if (sensitive > 0)
			waitForGrandchildToStop(sensitive);
		if (grandchild > 0)
			waitForGrandchildToStop(grandchild);
	}

	TimerTask readiness;
	readiness = setInterval({
		if (!readPids())
			return;
		readiness.cancel();
		assert(sensitive > 0 && !fixtureProcessStopped(sensitive));
		assert(grandchild > 0 && !fixtureProcessStopped(grandchild));
		pidfd.assertCount(1);
		terminal.kill();
		killIssued = true;
	}, 10.msecs);
	scope (exit) if (readiness.isWaiting()) readiness.cancel();

	bool exitedAfterKill;
	auto guard = HangGuard("onExit after kill", {
		if (readiness.isWaiting()) readiness.cancel();
		terminal.forceKill();
	});
	scope (exit) guard.cancel();
	terminal.onExit = {
		if (readiness.isWaiting())
		{
			readiness.cancel();
			readPids();
		}
		exitedAfterKill = killIssued;
		guard.cancel();
	};
	scope (exit) terminal.onExit = null;
	socketManager.loop();

	guard.assertNotFired();
	assert(terminal.done && terminal.exitSignal() == "SIGTERM");
	pidfd.assertCount(0);
	assert(sensitive > 0 && grandchild > 0, "the terminal exited before reporting both PIDs");
	assert(exitedAfterKill, "onExit must follow the fixture kill");
	waitForGrandchildToStop(sensitive);
	waitForGrandchildToStop(grandchild);
	terminal.forceKill();
}

unittest
{
	import core.memory : GC;
	import core.thread : Thread;
	import core.time : MonoTime, msecs, seconds;
	import std.conv : to;
	import std.string : strip;
	import ae.net.asockets : socketManager;
	import ae.sys.timing : setTimeout;

	GC.disable();
	scope (exit) GC.enable();

	auto terminal = new TerminalProcess([
		"/bin/sh", "-c", "sleep 60 >/dev/null 2>&1 & printf '%s\\n' \"$!\"",
	], null, "", 1024, true);
	const pidfd = TerminalPidfd(terminal);
	scope (exit) close(pidfd.reference);
	pidfd.assertCount(1);

	int grandchild;
	scope (exit) if (grandchild > 0 && !fixtureProcessStopped(grandchild))
		signalProcess(grandchild, SIGKILL);
	auto watchdog = setTimeout({
		assert(false, "timed out waiting for natural terminal completion");
	}, 5.seconds);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();
	terminal.onExit = {
		grandchild = terminal.output().strip().to!int;
		assert(grandchild > 0);
		pidfd.assertCount(0);
		watchdog.cancel();
	};
	scope (exit) terminal.onExit = null;
	socketManager.loop();

	assert(grandchild > 0 && !fixtureProcessStopped(grandchild));
	terminal.forceKill();
	auto deadline = MonoTime.currTime + 200.msecs;
	do
	{
		Thread.sleep(10.msecs);
		assert(!fixtureProcessStopped(grandchild), "forceKill stopped a released survivor");
	}
	while (MonoTime.currTime < deadline);
}

unittest
{
	import core.memory : GC;
	import core.time : seconds;
	import ae.net.asockets : socketManager;
	import ae.sys.timing : setTimeout;

	GC.disable();
	scope (exit) GC.enable();

	foreach (signal; [0, SIGKILL, SIGTERM])
	{
		foreach (iteration; 0 .. 50)
		{
			auto terminal = new TerminalProcess([
				"/bin/sh", "-c", signal == 0 ? "exit 0" : "exec sleep 60",
			], null, "", 1024, true);
			const pidfd = TerminalPidfd(terminal);
			scope (exit) close(pidfd.reference);
			scope (failure) terminal.forceKill();
			pidfd.assertCount(1);

			bool exited;
			auto watchdog = setTimeout({
				assert(false, "timed out waiting for sequential terminal completion");
			}, 5.seconds);
			scope (exit) if (watchdog.isWaiting()) watchdog.cancel();
			terminal.onExit = {
				exited = true;
				watchdog.cancel();
			};
			scope (exit) terminal.onExit = null;

			if (signal == SIGKILL)
				terminal.forceKill();
			else if (signal == SIGTERM)
				terminal.kill();
			socketManager.loop();

			assert(exited && terminal.done);
			pidfd.assertCount(0);
		}
	}
}

unittest
{
	import core.memory : GC;
	import std.conv : to;
	import std.process : tryWait;
	import std.string : strip;

	GC.disable();
	scope (exit) GC.enable();

	auto launch = ProcessSpec([
		"/bin/sh", "-c", "sleep 60 >/dev/null 2>&1 & printf '%s\\n' \"$!\"; wait",
	], stdin: ProcessStream.discard, stdout: ProcessStream.pipe, stderr: ProcessStream.otherOutput);
	auto io = prepareProcessStdio(launch);
	auto pid = spawnDetached(launch, io);
	io.closeChildStreams();
	auto grandchild = io.parentStdout.readln().strip().to!int;
	assert(grandchild > 0 && !fixtureProcessStopped(grandchild));
	scope (failure) if (!fixtureProcessStopped(grandchild))
		signalProcess(grandchild, SIGKILL);

	abortLaunch(pid, true);
	assert(pid.processID < 0, "rollback returned before reaping the group leader");
	auto result = tryWait(pid);
	assert(result.terminated && result.status == -SIGKILL);
	waitForGrandchildToStop(grandchild);
}

unittest
{
	import core.memory : GC;
	import std.process : tryWait;

	GC.disable();
	scope (exit) GC.enable();

	auto pid = spawnProcess(["sleep", "60"]);
	abortLaunch(pid, false);
	assert(pid.processID < 0, "rollback returned before reaping the child");
	auto result = tryWait(pid);
	assert(result.terminated && result.status == -SIGKILL);
}

version (linux)
@("Terminal setup failure before spawn leaves no child, wait or fd")
unittest
{
	import std.exception : collectException;
	import ae.sys.process : pendingAsyncWaits, prepareAsyncWait;
	import cydo.foundation.testing : openDescriptorTargets;
	import std.algorithm : canFind, count, startsWith;
	import std.file : readLink, readText;
	import std.format : format;

	{ auto reservation = prepareAsyncWait(); }
	enum childrenPath = "/proc/thread-self/children";
	const children = readText(childrenPath);
	auto fault = new Exception("injected terminal launch failure");

	foreach (ownProcessGroup; [false, true])
	{
		string outputPipe;
		TerminalProcess.launchFaultForTest = (int outputWriter) {
			outputPipe = readLink(format("/proc/self/fd/%d", outputWriter));
			assert(outputPipe.startsWith("pipe:[") && openDescriptorTargets().count(outputPipe) == 2,
				"Terminal launch must hold both ends of " ~ outputPipe);
			throw fault;
		};
		scope (exit) TerminalProcess.launchFaultForTest = null;
		auto failure = collectException(new TerminalProcess(
			["/bin/sh", "-c", "exit 0"], null, "", 1024, ownProcessGroup));
		assert(failure is fault);
		assert(readText(childrenPath) == children);
		assert(!openDescriptorTargets().canFind(outputPipe),
			"Terminal setup leaked a descriptor targeting " ~ outputPipe);
		assert(pendingAsyncWaits() == 0);
	}
}

version (linux)
@("Terminal signals skip children waited on before their exit callback")
unittest
{
	import ae.net.asockets : socketManager;
	import core.sys.posix.sys.wait : waitid, idtype_t, WEXITED, WNOWAIT;

	union WaitInfo
	{
		siginfo_t info;
		ubyte[128] storage;
	}

	auto a = new TerminalProcess(["/bin/sh", "-c", "exit 0"], null, "", 1024);
	auto b = new TerminalProcess(["/bin/sh", "-c", "exit 0"], null, "", 1024);
	// Both children must be waitable when the next reaper scan runs.
	foreach (child; [a, b])
	{
		WaitInfo result;
		errnoEnforce(waitid(idtype_t.P_PID, child.pid.processID,
			&result.info, WEXITED | WNOWAIT) == 0, "waitid without collecting terminal");
	}

	int callbacks;
	a.onExit = { b.forceKill(); b.kill(); ++callbacks; };
	b.onExit = { a.forceKill(); a.kill(); ++callbacks; };
	socketManager.loop();
	assert(callbacks == 2);
}

version (linux)
@("A terminal process group can be signaled immediately after launch")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : assertSpawnPath, HangGuard;

	TerminalProcess terminal;
	assertSpawnPath({
		terminal = new TerminalProcess(SpawnInvocation.forUnsandboxedCommand(
			["/bin/sh", "-c", "exec sleep infinity"], ""), 1024, ownProcessGroup: true);
	});
	auto guard = HangGuard("signal terminal process group immediately", { terminal.forceKill(); });
	scope (exit) guard.cancel();
	terminal.onExit = &guard.cancel;
	errnoEnforce(signalProcess(-terminal.processGroup, SIGTERM) == 0,
		"Signal the terminal process group");
	socketManager.loop();
	guard.assertNotFired();
	assert(terminal.exitSignal() == "SIGTERM");
}

version (linux)
@("An unsandboxed terminal command restores the inherited open file limit")
unittest
{
	import ae.net.asockets : socketManager;
	import std.conv : to;
	import cydo.foundation.process : withRaisedTestOpenFileLimit;
	import cydo.foundation.testing : HangGuard;

	withRaisedTestOpenFileLimit((ulong inherited, ulong raised) {
		auto invocation = SpawnInvocation.forUnsandboxedCommand(["/bin/sh", "-c", "ulimit -n"], "");
		auto terminal = new TerminalProcess(invocation, 1024, ownProcessGroup: true);
		auto guard = HangGuard("terminal open file limit", { terminal.forceKill(); });
		scope (exit) guard.cancel();
		terminal.onExit = &guard.cancel;
		socketManager.loop();
		guard.assertNotFired();

		assert(terminal.exitCode() == 0 && terminal.exitSignal() is null);
		assert(terminal.output() == inherited.to!string ~ "\n", terminal.output());
	});
}

version (linux)
@("The terminal wrapper sees the inherited open file limit")
unittest
{
	import ae.net.asockets : socketManager;
	import std.conv : to;
	import cydo.foundation.process : withRaisedTestOpenFileLimit;
	import cydo.foundation.testing : HangGuard;

	withRaisedTestOpenFileLimit((ulong inherited, ulong raised) {
		auto invocation = SpawnInvocation.wrappedForTest(
			["/bin/sh", "-c", `ulimit -n; exec "$@"`, "wrapper"], ["/bin/sh", "-c", "exit 0"]);
		auto terminal = new TerminalProcess(invocation, 1024);
		auto guard = HangGuard("terminal wrapper open file limit", { terminal.forceKill(); });
		scope (exit) guard.cancel();
		terminal.onExit = &guard.cancel;
		socketManager.loop();
		guard.assertNotFired();

		assert(terminal.exitCode() == 0 && terminal.exitSignal() is null);
		assert(terminal.output() == inherited.to!string ~ "\n", terminal.output());
	});
}

version (linux)
@("A missing absolute terminal wrapper fails during construction")
unittest
{
	import std.exception : collectException;
	import std.process : ProcessException;

	enum missing = "/nonexistent/cydo-missing-launch-wrapper";
	auto invocation = SpawnInvocation.wrappedForTest([missing], ["/bin/sh", "-c", "exit 0"]);
	auto failure = collectException!ProcessException(new TerminalProcess(invocation, 1024));
	assert(failure !is null && failure.msg == "Executable file not found: " ~ missing);
}

version (linux)
@("Terminal exit reports distinguish exec failure from exit 127")
unittest
{
	import ae.net.asockets : socketManager;
	import core.stdc.errno : ENOENT;
	import cydo.foundation.testing : HangGuard, TestDir;
	import std.path : buildPath;

	auto scratch = TestDir("terminal-exec");
	auto missing = buildPath(scratch.path, "missing");
	foreach (command; [[missing], ["/bin/sh", "-c", "exit 127"]])
	{
		auto terminal = new TerminalProcess(SpawnInvocation.forUnsandboxedCommand(command, ""), 1024);
		auto guard = HangGuard("terminal exit status", { terminal.forceKill(); });
		scope (exit) guard.cancel();
		int exits;
		terminal.onExit = {
			++exits;
			guard.cancel();
			assert(terminal.exitCode() == 127 && terminal.exitSignal() is null);
			auto failure = terminal.execFailure;
			if (command[0] == missing)
				assert(failure == Nullable!ExecFailure(ExecFailure(missing, ENOENT)));
			else
				assert(failure.isNull);
		};
		socketManager.loop();
		guard.assertNotFired();
		assert(exits == 1);
	}
}

version (linux)
@("The terminal command inherits only standard descriptors")
unittest
{
	import ae.net.asockets : socketManager;
	import core.sys.posix.unistd : pipe;
	import cydo.foundation.testing : HangGuard;

	int[2] unrelated;
	errnoEnforce(pipe(unrelated) == 0, "Create unrelated inheritable pipe");
	scope (exit)
	{
		close(unrelated[0]);
		close(unrelated[1]);
	}

	// The shell closes its glob scan descriptor before the loop body runs.
	auto invocation = SpawnInvocation.forUnsandboxedCommand([
		"/bin/sh", "-c", `
			for fd in /proc/self/fd/*; do
				case "$fd" in
					*/0|*/1|*/2) ;;
					*) if [ -e "$fd" ]; then printf '%s\n' "$fd"; fi ;;
				esac
			done
		`,
	], "");
	auto terminal = new TerminalProcess(invocation, 1024);
	auto guard = HangGuard("terminal descriptor report", { terminal.forceKill(); });
	scope (exit) guard.cancel();
	terminal.onExit = &guard.cancel;
	socketManager.loop();
	guard.assertNotFired();

	assert(terminal.exitCode() == 0 && terminal.exitSignal() is null);
	assert(terminal.output().length == 0, "Unexpected terminal descriptors: " ~ terminal.output());
}

version (linux)
@("A command behind the scope gate runs as it would without one")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard, TestDir;
	import cydo.runtime.launch.scope_holder : attachScopeHolderFixture;
	import std.file : mkdir, readText, write;
	import std.path : buildPath;

	auto scratch = TestDir("terminal-gate");
	enum path = "/run-test.scope";
	auto cgroup = scratch.path ~ path;
	mkdir(cgroup);
	write(buildPath(cgroup, "memory.events.local"), "oom 0\noom_kill 0\n");
	write(buildPath(cgroup, "cgroup.procs"), "");
	write(buildPath(cgroup, "cgroup.kill"), "");
	TerminalProcess.scopeAttachForTest = () => attachScopeHolderFixture(scratch.path, path);
	scope (exit) TerminalProcess.scopeAttachForTest = null;

	auto invocation = SpawnInvocation.wrappedForTest([], ["/bin/sh", "-c", `
			printf '%s|%s|' "$0" "$1"
			readlink /proc/self/fd/0
			for fd in /proc/self/fd/*; do
				case "$fd" in
					*/0|*/1|*/2) ;;
					*) if [ -e "$fd" ]; then printf '%s\n' "$fd"; fi ;;
				esac
			done
			exit 7
		`, "name", "first argument"], memoryScopeSlice: "cydo_test.slice");
	auto terminal = new TerminalProcess(invocation, 1024, ownProcessGroup: true,
		killGroupOnLeaderExit: true, holdScope: true);
	auto guard = HangGuard("gated terminal command", { terminal.forceKill(); });
	scope (exit) guard.cancel();
	terminal.onExit = &guard.cancel;
	socketManager.loop();
	guard.assertNotFired();

	assert(terminal.launchError is null, terminal.launchError);
	assert(terminal.exitCode() == 7 && terminal.exitSignal() is null);
	assert(terminal.output() == "name|first argument|/dev/null\n", terminal.output());
	assert(readText(buildPath(cgroup, "cgroup.procs")).length);
	assert(readText(buildPath(cgroup, "cgroup.kill")) == "1");
}

version (linux)
@("A gated terminal which fails to spawn keeps the spawn error")
unittest
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	TerminalProcess.scopeAttachForTest = () {
		assert(false, "Attached a scope holder for a launch which failed");
	};
	scope (exit) TerminalProcess.scopeAttachForTest = null;
	auto invocation = SpawnInvocation.wrappedForTest([], ["/bin/true"],
		memoryScopeSlice: "cydo_test.slice").withLauncherForTest(null, "/nonexistent/cydo-cwd");
	auto failure = collectException(new TerminalProcess(invocation, 1024, ownProcessGroup: true,
		killGroupOnLeaderExit: true, holdScope: true));
	assert(failure !is null && failure.msg.canFind("working directory"), failure.msg);
}

version (linux)
@("A task terminal keeps launch files until its exit callback")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : FixtureReleaseGate, HangGuard, TestDir;
	import cydo.runtime.launch.types : testLaunch;
	import std.file : exists, write;
	import std.path : buildPath;

	auto scratch = TestDir("terminal-lease");
	auto gate = new FixtureReleaseGate(buildPath(scratch.path, "release"));
	scope (exit) gate.dispose();
	auto path = buildPath(scratch.path, "launch-file");
	write(path, "");
	auto taskLease = testLaunch(wrapper: ["/bin/sh", "-c", `exec "$@"`, "wrapper"], files: [path]);
	auto launch = taskLease.launch;
	scope (failure) if (taskLease !is null) taskLease.release();
	auto invocation = SpawnInvocation.forTask(launch, [
		"/bin/sh", "-c", `read -r release < "$1" && test -f "$2"`, "command", gate.path, path,
	]);
	auto terminal = new TerminalProcess(invocation, 1024);
	auto guard = HangGuard("task terminal launch lease", { terminal.forceKill(); });
	scope (exit) guard.cancel();

	taskLease.release();
	taskLease = null;
	auto retained = exists(path);
	gate.release();
	terminal.onExit = {
		guard.cancel();
		assert(!exists(path), "The terminal must release launch files before onExit");
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(retained, "The terminal must keep launch files after the task releases its lease");
	assert(terminal.exitCode() == 0 && terminal.exitSignal() is null);
}
