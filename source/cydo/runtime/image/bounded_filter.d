module cydo.runtime.image.bounded_filter;

version (unittest) import cydo.foundation.testing : TestDir;

import core.time : Duration, MonoTime, seconds;

import ae.utils.promise : Promise;
import cydo.agent.process : ProcessResourceLimits;

enum FilterFailureKind { failed, timedOut, tooLarge, multiImage, reconfigured }

final class FilterFailure : Exception
{
	immutable FilterFailureKind kind;
	immutable string diagnostic;

	this(FilterFailureKind kind, string diagnostic = null)
	{
		super(["conversion failed", "timed out", "result too large",
			"multi-image HEIC is not supported", "image converter reconfigured; resubmit"][kind]);
		this.kind = kind;
		this.diagnostic = diagnostic;
	}
}

struct FilterLimits
{
	ProcessResourceLimits resources;
	MonoTime deadline;
	size_t outputBytes;
}

struct FilterOutput
{
	immutable(ubyte)[] bytes;
	string stderr;
}

string filterExitDiagnostic(int status, string stderr)
{
	import std.conv : to;

	auto diagnostic = "exit status " ~ status.to!string;
	if (stderr.length)
		diagnostic ~= ": " ~ stderr;
	return diagnostic;
}

version (Posix)
Promise!FilterOutput runBoundedFilter(string[] command,
	immutable(ubyte)[] input, FilterLimits limits, bool allowEmptyOutput = false)
{
	import ae.sys.timing : setTimeout;
	import std.algorithm : max, min;
	import std.array : appender;
	import std.logger : warningf;
	import cydo.agent.process : AgentProcess, FramingMode, ProcessPurpose, SandboxInitLaunch;

	auto result = new Promise!FilterOutput;
	if (limits.deadline <= MonoTime.currTime)
	{
		result.reject(new FilterFailure(FilterFailureKind.timedOut));
		return result;
	}

	AgentProcess process;
	try
	{
		import cydo.foundation.process : resolveSpawnExecutable;

		auto resolvedCommand = [resolveSpawnExecutable(command[0])] ~ command[1 .. $];
		process = new AgentProcess(SandboxInitLaunch([], resolvedCommand, resourceLimits: limits.resources),
			mode: FramingMode.raw, rawStderr: true,
			purpose: ProcessPurpose.statelessImageFilter);
	}
	catch (Exception e)
	{
		warningf("Could not start filter: %s", e.msg);
		result.reject(new FilterFailure(FilterFailureKind.failed));
		return result;
	}

	auto output = appender!(immutable(ubyte)[]);
	auto diagnostics = appender!string();
	FilterFailureKind failure;
	void stop(FilterFailureKind kind)
	{
		failure = kind;
		// An automatic deadline kill is OK for a process without persisted state.
		// HEIC conversion has no persisted state.
		process.kill();
		process.disconnectReadPipes("bounded filter limit exceeded");
	}
	auto deadline = setTimeout({ stop(FilterFailureKind.timedOut); }, max(0.seconds, limits.deadline - MonoTime.currTime));
	deadline.daemon = true;

	process.onStdoutLine = (string chunk) {
		if (chunk.length > limits.outputBytes - output.data.length)
		{
			deadline.cancel();
			return stop(FilterFailureKind.tooLarge);
		}
		output.put(cast(immutable(ubyte)[]) chunk);
	};
	process.onStderrLine = (string chunk) {
		diagnostics.put(chunk[0 .. min(chunk.length, 4096 - diagnostics.data.length)]);
	};
	process.onExit = (int status) {
		if (deadline.isWaiting)
			deadline.cancel();
		if (failure == FilterFailureKind.failed && status == 0
			&& (output.data.length || allowEmptyOutput))
			result.fulfill(FilterOutput(output.data, diagnostics.data));
		else
		{
			if (diagnostics.data.length)
				warningf("Filter stderr: %s", diagnostics.data);
			result.reject(new FilterFailure(failure, filterExitDiagnostic(status, diagnostics.data)));
		}
	};
	process.sendMessage(cast(string) input);
	process.closeInput();
	return result;
}

version (Posix) version (unittest)
{
	import ae.utils.promise.await : awaitSync;
	import core.sys.posix.signal : kill, SIGKILL;
	import core.sys.posix.sys.types : pid_t;
	import core.time : Duration, msecs;
	import cydo.foundation.testing : fixtureProcessStopped, HangGuard, hangTimeout;
	import std.exception : collectException;
	import std.typecons : Nullable, nullable;

	private enum size_t testOutputBytes = 32 * 1024 * 1024;

	private FilterLimits testLimits()
	{
		return FilterLimits(ProcessResourceLimits.init, MonoTime.currTime + hangTimeout, testOutputBytes);
	}

	unittest
	{
		auto limits = testLimits;
		limits.deadline = MonoTime.currTime;
		auto failure = collectException!FilterFailure(
			runBoundedFilter(["/nonexistent/cydo-filter"], null, limits).awaitSync());
		assert(failure !is null && failure.kind == FilterFailureKind.timedOut);
	}

	unittest
	{
		import std.exception : assumeUnique;

		auto input = new ubyte[20 * 1024 * 1024];
		foreach (i, ref byteValue; input)
			byteValue = cast(ubyte) (i ^ (i >> 8) ^ (i >> 16));

		auto bytes = input.assumeUnique;
		assert(runBoundedFilter(["cat"], bytes, testLimits).awaitSync().bytes == bytes);
	}

	unittest
	{
		// Nonempty stdout would succeed if the filter ignored the exit status.
		auto failure = collectException!FilterFailure(
			runBoundedFilter(["sh", "-c", "printf partial; exit 3"], null, testLimits).awaitSync());
		assert(failure !is null && failure.kind == FilterFailureKind.failed);
	}

	// Keep the report FIFO open until both lines are written. The descendant must
	// not inherit the writer or the read cannot reach EOF.
	private enum reportLeader = `exec 4>"$1"; printf '%s\n' "$$" >&4 || exit; `;
	private enum reportDescendant = `printf '%s\n' "$!" >&4 || exit; exec 4>&-; `;

	private void killFixtureGroup(ref pid_t processGroup)
	{
		auto ownedGroup = processGroup;
		processGroup = 0;
		if (ownedGroup > 0)
			kill(-ownedGroup, SIGKILL);
	}

	private Promise!FilterOutput startFilterWithPidHandshake(string script,
		immutable(ubyte)[] input, Duration timeout, size_t outputBytes, ref pid_t[2] pids)
	{
		import core.stdc.errno : EAGAIN, EINTR, errno;
		import core.sys.posix.fcntl : open, O_CLOEXEC, O_NONBLOCK, O_RDONLY;
		import core.sys.posix.poll : poll, pollfd, POLLIN;
		import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
		import core.sys.posix.unistd : close, getpgid, read;
		import std.conv : to;
		import std.exception : errnoEnforce;
		import std.path : buildPath;
		import std.string : indexOf, splitLines, toStringz;
		auto scratch = TestDir("bf");
		auto pidFifo = buildPath(scratch.path, "pids");
		auto path = pidFifo.toStringz;
		errnoEnforce(mkfifo(path, S_IRUSR | S_IWUSR) == 0, "creating the filter PID FIFO");
		auto fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
		errnoEnforce(fd >= 0, "opening the filter PID FIFO");
		scope (exit) close(fd);

		auto result = runBoundedFilter(["sh", "-c", reportLeader ~ script, "test", pidFifo], input,
			FilterLimits(ProcessResourceLimits.init, MonoTime.currTime + timeout, outputBytes));
		scope (failure)
		{
			import ae.net.asockets : socketManager;

			result.ignoreResult();
			killFixtureGroup(pids[0]);
			socketManager.loop();
		}
		// The ae kill timer can fire once the event loop starts. Read the PIDs first.
		auto deadline = MonoTime.currTime + hangTimeout;
		pollfd reader = {fd: fd, events: POLLIN};
		char[] report;
		char[64] buffer;
		while (true)
		{
			auto remaining = (deadline - MonoTime.currTime).total!"msecs";
			auto ready = poll(&reader, 1, remaining > 0 ? cast(int) remaining : 0);
			if (ready < 0 && errno == EINTR)
				continue;
			errnoEnforce(ready >= 0, "polling the filter PID FIFO");
			assert(ready > 0, "timed out waiting for the filter PID FIFO");
			auto count = read(fd, buffer.ptr, buffer.length);
			if (count < 0 && (errno == EAGAIN || errno == EINTR))
				continue;
			errnoEnforce(count >= 0, "reading the filter PID FIFO");
			if (count == 0)
				break;
			report ~= buffer[0 .. count];
			if (pids[0] == 0)
			{
				auto newline = report.indexOf('\n');
				if (newline >= 0)
				{
					auto leader = report[0 .. newline].to!pid_t;
					assert(leader > 0 && getpgid(leader) == leader, "the filter must report its group leader");
					pids[0] = leader;
				}
			}
		}
		auto lines = report.splitLines;
		assert(lines.length == 2 && pids[0] > 0, "the filter must report exactly two PIDs");
		auto descendant = lines[1].to!pid_t;
		assert(descendant > 0 && descendant != pids[0] && getpgid(descendant) == pids[0],
			"the reported descendant must belong to the filter group");
		pids[1] = descendant;
		return result;
	}

	private void assertStopsWithInheritedPipes(string workload, FilterFailureKind expected,
		Duration timeout = hangTimeout, size_t outputBytes = testOutputBytes)
	{
		import core.stdc.errno : errno, ESRCH;

		pid_t[2] pids;
		scope (exit) killFixtureGroup(pids[0]);

		enum setup = `sleep infinity 4>&- & ` ~ reportDescendant;
		auto result = startFilterWithPidHandshake(setup ~ workload, null, timeout, outputBytes, pids);
		auto observation = observeFilter(result, pids[0]);
		auto failure = cast(FilterFailure) observation.failure;
		assert(failure !is null && failure.kind == expected);
		assert(kill(pids[0], 0) == -1 && errno == ESRCH, "the launched child must be reaped");
		assert(!fixtureProcessStopped(pids[1], includePendingKill: true), "the descendant must outlive the filter");
	}

	unittest
	{
		assertStopsWithInheritedPipes("head -c 40M /dev/zero && exec sleep infinity",
			FilterFailureKind.tooLarge, outputBytes: 1024 * 1024);
	}

	unittest
	{
		assertStopsWithInheritedPipes("exec sleep infinity", FilterFailureKind.timedOut, timeout: 200.msecs);
	}

	private struct FilterObservation
	{
		immutable(ubyte)[] output;
		Exception failure;
	}

	private FilterObservation observeFilter(Promise!FilterOutput result, ref pid_t processGroup)
	{
		import ae.net.asockets : socketManager;

		auto guard = HangGuard("the filter to settle and drain",
			{ killFixtureGroup(processGroup); }, daemon: true);
		scope (exit) guard.cancel();

		FilterObservation observation;
		bool settled;
		result.then((FilterOutput output) {
			observation.output = output.bytes;
			settled = true;
		}).except((Exception failure) {
			observation.failure = failure;
			settled = true;
		}).ignoreResult();
		socketManager.loop();
		guard.assertNotFired();
		assert(settled, "the filter must settle before the event loop drains");
		return observation;
	}

	private void assertStopsWithDescendant(string workload, string descendantRedirections,
		Nullable!FilterFailureKind expected, Duration timeout = hangTimeout,
		size_t outputBytes = testOutputBytes)
	{
		import core.stdc.errno : errno, ESRCH;

		pid_t[2] pids;
		scope (exit) killFixtureGroup(pids[0]);

		auto script = "exec 3<&0; sleep infinity <&3 3<&-"
			~ descendantRedirections
			~ ` 4>&- & ` ~ reportDescendant ~ workload;
		auto input = new immutable(ubyte)[4 * 1024 * 1024];
		auto result = startFilterWithPidHandshake(script, input, timeout, outputBytes, pids);
		auto observation = observeFilter(result, pids[0]);
		if (expected.isNull)
			assert(observation.failure is null && cast(string) observation.output == "ok");
		else
		{
			auto failure = cast(FilterFailure) observation.failure;
			assert(failure !is null && failure.kind == expected.get);
		}
		assert(kill(pids[0], 0) == -1 && errno == ESRCH, "the launched child must be reaped");
		assert(!fixtureProcessStopped(pids[1], includePendingKill: true), "the descendant must outlive the filter");
	}

	unittest
	{
		assertStopsWithDescendant("head -c 8192 /dev/zero; exec sleep infinity", "",
			nullable(FilterFailureKind.tooLarge), outputBytes: 1024);
	}

	unittest
	{
		assertStopsWithDescendant("exec sleep infinity", "",
			nullable(FilterFailureKind.timedOut), timeout: 300.msecs);
	}

	unittest
	{
		assertStopsWithDescendant("printf ok", " >/dev/null 2>&1", Nullable!FilterFailureKind.init);
	}

	unittest
	{
		import ae.sys.timing : mainTimer;
		import std.array : array;

		// Daemon timers do not keep the loop alive, so also inspect the timer queue.
		auto pendingTimers = mainTimer.pendingTasks().array;
		assertStopsWithDescendant("printf ok", " </dev/null >/dev/null", Nullable!FilterFailureKind.init);
		assert(mainTimer.pendingTasks().array == pendingTimers, "stderr drain fallback leaked a timer");
	}

	unittest
	{
		auto scratch = TestDir("bf");
		pid_t noGroup;
		auto observation = observeFilter(runBoundedFilter([scratch.path ~ "/missing-filter"],
			new immutable(ubyte)[4 * 1024 * 1024], testLimits), noGroup);
		auto failure = cast(FilterFailure) observation.failure;
		assert(failure !is null && failure.kind == FilterFailureKind.failed);
	}

	unittest
	{
		enum script = `v=$(head -c 200000000 /dev/zero | tr '\0' x) &&
			[ "${#v}" -eq 200000000 ] && printf '%s' "${#v}"`;
		auto command = ["sh", "-c", script];
		auto limits = FilterLimits(ProcessResourceLimits(64 * 1024 * 1024, 0, 0),
			MonoTime.currTime + hangTimeout, testLimits.outputBytes);
		auto failure = collectException!FilterFailure(
			runBoundedFilter(command, null, limits).awaitSync());
		assert(failure !is null && failure.kind == FilterFailureKind.failed);

		limits = testLimits();
		assert(cast(string) runBoundedFilter(command, null, limits).awaitSync().bytes == "200000000");
	}

	@("Bounded filter applies CPU time and file size limits")
	unittest
	{
		auto limits = testLimits;
		limits.resources = ProcessResourceLimits(0, 30, 1024 * 1024);
		import cydo.foundation.testing : assertSpawnPath;

		Promise!FilterOutput result;
		assertSpawnPath({
			result = runBoundedFilter(["sh", "-c", "ulimit -t; ulimit -f"], null, limits);
		});
		auto output = result.awaitSync();
		assert(cast(string) output.bytes == "30\n2048\n", cast(string) output.bytes);
	}

	unittest
	{
		auto failure = collectException!FilterFailure(runBoundedFilter(
			["sh", "-c", "printf 'private converter diagnostic\\n' >&2; exit 3"],
			null, testLimits).awaitSync());
		assert(failure !is null && failure.msg == "conversion failed");
	}
}
