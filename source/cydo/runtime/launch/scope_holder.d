module cydo.runtime.launch.scope_holder;

version (linux):

import ae.sys.process : asyncWait;
import core.stdc.errno : EINTR, ENODATA, ENODEV, ENOENT, ENOTSUP, ERANGE, errno;
import core.sys.posix.fcntl : AT_FDCWD, O_CLOEXEC, O_DIRECTORY, O_RDONLY, O_WRONLY, open;
import core.sys.posix.signal : SIGKILL;
import core.sys.posix.unistd : _exit, close, read, write;
import cydo.foundation.process : prepareProcessStdio, ProcessSpec, ProcessStream;
import cydo.foundation.host_process : spawnDetached;
import cydo.runtime.launch.agent_scope : agentScopeCgroupPath, parseMemoryEventsLocal;
import cydo.runtime.launch.sandbox_resolver : cydoBinaryPath;
import cydo.runtime.launch.types : classifyMemoryKill, MemoryEventCounts, MemoryKill;
import std.conv : to;
import std.exception : ErrnoException, errnoEnforce;
import std.format : format;
import std.logger : infof, warningf;
import std.process : Pid, wait;
version (unittest) import cydo.foundation.platform.process : spawnAttached;
import std.stdio : File;
import std.string : toStringz;
import std.typecons : Nullable;

private extern (C) int openat(int, const(char)*, int, ...) nothrow @nogc;
private extern (C) ptrdiff_t fgetxattr(int, const(char)*, void*, size_t) nothrow @nogc;
version (unittest) private extern (C) int setxattr(const(char)*, const(char)*, const(void)*, size_t, int);

void runScopeHolder()
{
	char byteRead;
	while (true)
	{
		auto count = read(0, &byteRead, 1);
		if (count < 0 && errno == EINTR)
			continue;
		_exit(count == 0 ? 0 : 1);
	}
}

private string readCgroupFile(int dir, const(char)* name)
{
	auto fd = openat(dir, name, O_RDONLY | O_CLOEXEC);
	errnoEnforce(fd >= 0);
	scope (exit) close(fd);

	string contents;
	char[4096] buffer;
	while (true)
	{
		auto count = read(fd, buffer.ptr, buffer.length);
		if (count < 0 && errno == EINTR)
			continue;
		errnoEnforce(count >= 0);
		if (count == 0)
			return contents;
		contents ~= buffer[0 .. count];
	}
}

private Nullable!ulong parseOomdOoms(const(char)[] value)
{
	import std.algorithm : all;
	import std.ascii : isDigit;
	import std.conv : ConvException;

	if (value.length && value.all!isDigit)
	{
		try
			return Nullable!ulong(value.to!ulong);
		catch (ConvException e)
			return Nullable!ulong.init;
	}
	return Nullable!ulong.init;
}

final class ScopeHolder
{
private:
	enum cgroupRootPath = "/sys/fs/cgroup";
	int dirFd;
	File writer;
	int pid;
	string path;
	MemoryEventCounts baseline;
	ulong baselineOomdOoms;
	version (unittest) bool fixtureCgroup;

public:
	static ScopeHolder attach(int agentPid, string slice, string label)
	{
		string path;
		try
		{
			auto procFile = format("/proc/%d/cgroup", agentPid);
			path = agentScopeCgroupPath(readCgroupFile(AT_FDCWD, procFile.toStringz), slice);
			auto holder = attachAt(cgroupRootPath, path, label);
			infof("scope holder pid %d joined %s for %s pid %d (baseline %s)",
				holder.pid, path, label, agentPid, holder.baseline);
			return holder;
		}
		catch (ErrnoException e)
		{
			throw new ErrnoException(format("%s pid %d cgroup %s: %s", label, agentPid, path, e.msg),
				e.errno);
		}
	}

	package static ScopeHolder attachAt(string cgroupRoot, string path, string label,
		scope void delegate() beforeJoin = null, scope void delegate(int pid, int lifetimeWriter) beforeWait = null)
	{
		auto holder = new ScopeHolder;
		version (unittest) holder.fixtureCgroup = cgroupRoot != cgroupRootPath;
		holder.path = path;
		holder.dirFd = open((cgroupRoot ~ path).toStringz, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
		errnoEnforce(holder.dirFd >= 0, "Open agent scope");
		scope (failure) close(holder.dirFd);

		holder.readMemoryEvents();

		import std.algorithm.mutation : move;

		auto launch = ProcessSpec([cydoBinaryPath, "scope-holder"], cwd: "/",
			replaceEnvironment: true, stdin: ProcessStream.pipe,
			stdout: ProcessStream.discard, stderr: ProcessStream.otherOutput);
		auto io = prepareProcessStdio(launch, closeOnExecInput: true);
		holder.writer = move(io.parentStdin);
		Pid unregisteredChild;
		// The lifetime writer must close before a synchronous wait.
		scope (failure) if (unregisteredChild !is null) wait(unregisteredChild);
		scope (failure) holder.writer = File.init;

		unregisteredChild = spawnDetached(launch, io);
		holder.pid = unregisteredChild.processID;
		version (unittest)
			if (beforeWait !is null)
				beforeWait(holder.pid, holder.writer.fileno);
		asyncWait(unregisteredChild, &holder.onHolderExit);
		unregisteredChild = null;
		io.closeChildStreams();

		version (unittest)
			if (beforeJoin !is null)
				beforeJoin();
		auto procs = openat(holder.dirFd, "cgroup.procs", O_WRONLY | O_CLOEXEC);
		errnoEnforce(procs >= 0, "Open scope cgroup.procs");
		scope (exit) close(procs);
		auto holderPid = holder.pid.to!string;
		errnoEnforce(write(procs, holderPid.ptr, holderPid.length) == holderPid.length,
			"Move holder into agent scope");
		// Exclude kills that occurred while the holder was being spawned.
		holder.baseline = holder.readMemoryEvents();
		holder.baselineOomdOoms = holder.readOomdOoms();
		return holder;
	}

	void setFrozen(bool frozen)
	{
		auto fd = openat(dirFd, "cgroup.freeze", O_WRONLY | O_CLOEXEC);
		errnoEnforce(fd >= 0, "Open scope cgroup.freeze");
		scope (exit) close(fd);
		char value = frozen ? '1' : '0';
		errnoEnforce(write(fd, &value, 1) == 1, "Write scope cgroup.freeze");
	}

	void kill()
	{
		auto fd = openat(dirFd, "cgroup.kill", O_WRONLY | O_CLOEXEC);
		errnoEnforce(fd >= 0, "Open scope cgroup.kill");
		scope (exit) close(fd);
		errnoEnforce(write(fd, "1".ptr, 1) == 1, "Write scope cgroup.kill");
		version (unittest)
			if (afterKill !is null)
				afterKill();
	}

	void release()
	{
		writer = File.init;
		close(dirFd);
	}

	version (unittest) package(cydo) void delegate() afterKill;
	version (unittest) package(cydo) void delegate() beforeRelease;

	Nullable!MemoryKill classifyAndRelease(int agentStatus)
	{
		version (unittest)
			if (beforeRelease !is null)
				beforeRelease();
		scope (exit) release();

		Nullable!MemoryEventCounts delta;
		try
		{
			auto current = readMemoryEvents();
			assert(current.oom >= baseline.oom && current.oomKill >= baseline.oomKill);
			delta = MemoryEventCounts(current.oom - baseline.oom, current.oomKill - baseline.oomKill);
		}
		catch (ErrnoException e)
		{
			if (e.errno != ENOENT && e.errno != ENODEV)
				throw e;
			infof("scope holder pid %d: local memory events unavailable: %s", pid, e.msg);
		}

		auto oomdOoms = agentStatus == -SIGKILL ? readOomdOoms() : 0;
		return classifyMemoryKill(agentStatus, delta, oomdOoms, baselineOomdOoms);
	}

private:
	MemoryEventCounts readMemoryEvents()
	{
		return parseMemoryEventsLocal(readCgroupFile(dirFd, "memory.events.local"));
	}

	ulong readOomdOoms()
	{
		char[20] value;
		auto length = fgetxattr(dirFd, "user.oomd_ooms", value.ptr, value.length);
		if (length >= 0)
		{
			auto oomdOoms = parseOomdOoms(value[0 .. length]);
			if (!oomdOoms.isNull)
				return oomdOoms.get;
			warningf("scope holder pid %d at %s: invalid user.oomd_ooms bytes %(%02x %)",
				pid, path, cast(const(ubyte)[]) value[0 .. length]);
		}
		else if (errno == ERANGE)
			warningf("scope holder pid %d at %s: user.oomd_ooms exceeds %d bytes",
				pid, path, value.length);
		else
		{
			version (unittest)
				if (fixtureCgroup && errno == ENOTSUP)
					return 0;
			errnoEnforce(errno == ENODATA, "Read scope user.oomd_ooms");
		}
		return 0;
	}

	void onHolderExit(int status)
	{
		infof("scope holder pid %d exited with status %d", pid, status);
	}
}

@("Malformed oomd attributes are absent")
unittest
{
	assert(parseOomdOoms("1").get == 1);
	assert(parseOomdOoms("18446744073709551615").get == ulong.max);
	foreach (invalid; ["", "-1", "1\n", "1x", "18446744073709551616"])
		assert(parseOomdOoms(invalid).isNull, invalid);
}

@("Scope holder exits according to its lifetime pipe")
unittest
{
	import ae.net.asockets : socketManager;
	import core.sys.posix.signal : kill;
	import cydo.foundation.testing : HangGuard;

	foreach (sendByte; [false, true])
	{
		auto launch = ProcessSpec([cydoBinaryPath, "scope-holder"], stdin: ProcessStream.pipe,
			stdout: ProcessStream.discard, stderr: ProcessStream.otherOutput);
		auto io = prepareProcessStdio(launch);
		auto child = spawnAttached(launch, io);
		io.closeChildStreams();
		int status;
		auto guard = HangGuard("scope-holder lifetime input", { kill(child.processID, SIGKILL); });
		scope (exit) guard.cancel();
		asyncWait(child, (int result) { status = result; guard.cancel(); });
		if (sendByte)
			io.parentStdin.write("x");
		io.parentStdin.close();
		socketManager.loop();
		guard.assertNotFired();
		assert(status == (sendByte ? 1 : 0));
	}
}

version (unittest) private void assertScopeDescriptorsClosed(string dir, string lifetimePipe, string mode)
{
	import cydo.foundation.testing : openDescriptorTargets;
	import std.algorithm : startsWith;

	foreach (target; openDescriptorTargets())
		assert(target != lifetimePipe && target != dir && !target.startsWith(dir ~ "/"),
			format("%s leaked scope descriptor targeting %s", mode, target));
}

@("Scope attachment accounts for kernel events and reaps the holder on release or rollback")
unittest
{
	import ae.net.asockets : socketManager;
	import core.sys.posix.sched : sched_yield;
	import core.time : MonoTime;
	import core.sys.posix.signal : kill;
	import core.sys.posix.unistd : getpid, getsid;
	import cydo.runtime.launch.types : MemoryKiller;
	import std.logger : Logger;
	import cydo.foundation.testing : HangGuard, hangTimeout, openDescriptorTargets, TestDir;
	import std.algorithm : endsWith;
	import std.algorithm : canFind, count, map;
	import std.array : array;
	import std.exception : collectException;
	import ae.sys.file : realPath;
	import std.file : SpanMode, dirEntries, exists, mkdir, readLink, readText, write;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import std.path : baseName;

	foreach (mode; ["release", "missing events", "missing procs", "holder killed", "pre-join kill"])
	{
		auto fixture = TestDir("scope-holder");
		enum path = "/run-test.scope";
		auto dir = fixture.path ~ path;
		mkdir(dir);
		auto dirTarget = realPath(dir);
		auto events = dir ~ "/memory.events.local";
		auto procs = dir ~ "/cgroup.procs";
		if (mode != "missing events")
			write(events, "oom 7\noom_kill 9\n");
		if (mode != "missing procs")
			write(procs, "");

		auto previousLog = stdThreadLocalLog;
		scope (exit) stdThreadLocalLog = previousLog;
		class HolderExitLog : Logger
		{
			string[] exits;
			void delegate() onHolderExit;
			this() { super(LogLevel.info); }
			override protected void writeLogMsg(ref LogEntry entry) @trusted
			{
				import std.algorithm : startsWith;
				if (entry.msg.startsWith("scope holder pid ") && entry.msg.canFind(" exited with status "))
				{
					exits ~= entry.msg;
					onHolderExit();
				}
			}
		}
		auto log = new HolderExitLog;
		stdThreadLocalLog = log;
		string lifetimePipe;
		const children = readText(format("/proc/self/task/%d/children", getpid()));
		ScopeHolder holder;
		int childPid;
		auto guard = HangGuard(mode, {
			if (childPid > 0) kill(childPid, SIGKILL);
		});
		scope (exit) guard.cancel();
		log.onHolderExit = { guard.cancel(); };

		void beforeJoin()
		{
			write(events, "oom 8\noom_kill 11\n");
			// The Nix unit-test tmpfs can lack user xattrs. Exercise the
			// real xattr when available and always check the kernel baseline.
			auto result = setxattr(dir.toStringz, "user.oomd_ooms", "1".ptr, 1, 0);
			errnoEnforce(result == 0 || errno == ENOTSUP);
		}
		auto failure = collectException!ErrnoException(holder = ScopeHolder.attachAt(fixture.path, path, mode,
			mode == "pre-join kill" ? &beforeJoin : null, beforeWait: (int pid, int lifetimeWriter) {
				lifetimePipe = readLink(format("/proc/self/fd/%d", lifetimeWriter));
			}));
		if (mode == "missing events" || mode == "missing procs")
			assert(failure && failure.errno == ENOENT, mode);
		else
			assert(!failure && holder, mode);
		if (mode != "missing events")
		{
			auto spawned = readText(format("/proc/self/task/%d/children", getpid()));
			import std.string : split;
			foreach (pidText; spawned.split())
				if (!children.split().canFind(pidText))
					childPid = pidText.to!int;
			assert(childPid > 0, mode);
		}
		if (holder)
		{
			auto targets = openDescriptorTargets();
			assert(targets.count(dirTarget) == 1, mode ~ " must hold one scope directory descriptor");
			assert(targets.count(lifetimePipe) == 1, mode ~ " must hold one lifetime pipe descriptor");
			assert(readText(procs).to!int == childPid);
			auto proc = format("/proc/%d", childPid);
			// exec can finish before the dynamic loader has closed its files.
			// Observe the lifetime-pipe read before inspecting the holder's fds.
			auto deadline = MonoTime.currTime + hangTimeout;
			while (!readText(proc ~ "/wchan").endsWith("pipe_read"))
			{
				assert(MonoTime.currTime < deadline, "Scope holder did not block on its lifetime pipe");
				sched_yield();
			}
			auto fds = dirEntries(proc ~ "/fd", SpanMode.shallow)
				.map!(entry => entry.name.baseName).array;
			assert(fds.length == 3 && fds.canFind("0") && fds.canFind("1") && fds.canFind("2"),
				format("%s, fd 3: %s", fds, fds.canFind("3") ? readLink(proc ~ "/fd/3") : "absent"));
			assert(readLink(proc ~ "/fd/0") == lifetimePipe);
			assert(readLink(proc ~ "/fd/1") == "/dev/null" && readLink(proc ~ "/fd/2") == "/dev/null");
			assert(getsid(childPid) == childPid);
			if (mode == "holder killed")
			{
				assert(kill(childPid, SIGKILL) == 0);
				socketManager.loop();
				guard.assertNotFired();
			}
			if (mode == "pre-join kill")
				assert(holder.classifyAndRelease(-SIGKILL).isNull);
			else
			{
				write(events, "oom 8\noom_kill 11\n");
				auto attribution = holder.classifyAndRelease(137);
				assert(attribution.get == MemoryKill(MemoryKiller.kernelTaskLimit, 2));
			}
		}
		if (mode == "missing events")
			guard.cancel();
		socketManager.loop();
		guard.assertNotFired();
		if (childPid)
		{
			assert(log.exits == [format("scope holder pid %d exited with status %d",
				childPid, mode == "holder killed" ? -SIGKILL : 0)], mode);
			assert(!exists(format("/proc/%d", childPid)));
		}
		else
			assert(log.exits.length == 0);
		assertScopeDescriptorsClosed(dirTarget, lifetimePipe, mode);
	}
}

@("Scope holder wait setup failure reaps the child after closing its lifetime writer")
unittest
{
	import core.stdc.errno : ECHILD, EMFILE;
	import core.sys.posix.sys.wait : waitpid, WNOHANG;
	import cydo.foundation.testing : openDescriptorTargets, TestDir;
	import std.algorithm : count;
	import std.exception : collectException;
	import ae.sys.file : realPath;
	import std.file : mkdir, readLink, write;

	auto fixture = TestDir("scope-holder-wait-failure");
	enum path = "/run-test.scope";
	auto dir = fixture.path ~ path;
	mkdir(dir);
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	auto dirTarget = realPath(dir);
	string lifetimePipe;
	int pid;
	auto failure = collectException!ErrnoException(ScopeHolder.attachAt(fixture.path, path,
		"wait failure", beforeWait: (int holderPid, int lifetimeWriter) {
			pid = holderPid;
			lifetimePipe = readLink(format("/proc/self/fd/%d", lifetimeWriter));
			auto targets = openDescriptorTargets();
			assert(targets.count(dirTarget) == 1, "Wait setup must hold one scope directory descriptor");
			// spawnProcess has already closed the parent copy of the child end.
			assert(targets.count(lifetimePipe) == 1, "Wait setup must hold the lifetime pipe writer");
			throw new ErrnoException("Register scope holder wait", EMFILE);
		}));
	assert(failure && failure.errno == EMFILE && pid > 0);
	int status;
	assert(waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD);
	assertScopeDescriptorsClosed(dirTarget, lifetimePipe, "wait failure");
}

version (unittest) package(cydo) ScopeHolder attachScopeHolderFixture(string root, string path)
{
	return ScopeHolder.attachAt(root, path, "test scope");
}

@("Scope holder writes the freeze and thaw values relative to its open directory")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : TestDir;
	import std.file : mkdir, readText, rename, write;

	auto fixture = TestDir("scope-freezer");
	enum path = "/run-test.scope";
	auto dir = fixture.path ~ path;
	mkdir(dir);
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/cgroup.freeze", "0");
	auto holder = ScopeHolder.attachAt(fixture.path, path, "test scope");
	scope (exit)
	{
		holder.classifyAndRelease(0);
		socketManager.loop();
	}

	rename(dir, dir ~ ".moved");
	auto freezer = dir ~ ".moved/cgroup.freeze";
	holder.setFrozen(true);
	assert(readText(freezer) == "1");
	holder.setFrozen(false);
	assert(readText(freezer) == "0");
}
