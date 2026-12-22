module cydo.workflow.sessions.condition_probe;

import cydo.foundation.json : isOwnedJson;
version (unittest) import cydo.runtime.launch.types : testLaunch;
import core.time : Duration, MonoTime;
import std.algorithm : min;
import std.datetime : Clock;
import std.encoding : sanitize;
import std.typecons : Nullable;

import ae.net.asockets : onNextTick, socketManager;
import ae.sys.timing : Timer, TimerTask, mainTimer, setTimeout;

import cydo.agent.terminal : TerminalProcess;
import cydo.domain.tasks.model : stdTimeToUnixMillis;
import cydo.runtime.launch.invocation : SpawnInvocation, TaskSpawnOptions;
import cydo.runtime.launch.types : ProcessLaunch;
import cydo.protocol : ConditionCheck, ConditionCheckOutcome;

package(cydo):

struct ProbeResult
{
	ConditionCheck check;
}

static assert(isOwnedJson!ProbeResult);

ConditionCheckOutcome classify(int exitCode, string signal, bool timedOut, bool launchFailed)
{
	if (launchFailed || timedOut || signal.length > 0)
		return ConditionCheckOutcome.error;
	if (exitCode == 0)
		return ConditionCheckOutcome.met;
	if (exitCode == 1)
		return ConditionCheckOutcome.unmet;
	return ConditionCheckOutcome.error;
}

private string capSanitizedOutput(string raw, size_t maxBytes, bool alreadyTruncated, out bool truncated)
{
	auto clean = sanitize(raw);
	if (clean.length <= maxBytes)
	{
		truncated = alreadyTruncated;
		return clean;
	}
	// Walk back from maxBytes to a UTF-8 code-point start byte (not 10xxxxxx).
	size_t cut = maxBytes;
	while (cut > 0 && (clean[cut] & 0xC0) == 0x80)
		--cut;
	truncated = true;
	return clean[0 .. cut];
}

final class ConditionProbe
{
	private TerminalProcess proc;
	private TimerTask timer;
	private void delegate(ProbeResult) done;
	private void delegate() release;
	private size_t maxOutputBytes;
	private bool released;
	private bool timeoutKillSent;
	private bool cancelled;
	private bool settled;

	/// Spawns the command in the task sandbox as its own process group
	/// (TerminalProcess(ownProcessGroup: true), stdout+stderr combined, byte cap),
	/// arms a wall-clock timer that SIGKILLs the group, and fulfils `done` exactly once.
	/// `release` runs exactly once on exit, cancel, or launch failure.
	version (unittest)
	this(string[] prefix, string command, Duration timeout, size_t maxOutputBytes,
		void delegate(ProbeResult) done, void delegate() release = null,
		Nullable!MonoTime deadline = Nullable!MonoTime.init)
	{
		this(testLaunch(unscopedWrapper: prefix).launch, command, timeout, maxOutputBytes, done, release, deadline);
	}

	this(ProcessLaunch launch, string command, Duration timeout, size_t maxOutputBytes,
		void delegate(ProbeResult) done, void delegate() release = null,
		Nullable!MonoTime deadline = Nullable!MonoTime.init)
	{
		assert(timeout > Duration.zero, "ConditionProbe timeout must be positive");
		this.done = done;
		this.release = release;
		this.maxOutputBytes = maxOutputBytes;

		const started = MonoTime.currTime();
		const timeoutAt = started + timeout;
		const expires = deadline.isNull ? timeoutAt : min(timeoutAt, deadline.get);
		if (expires <= started)
		{
			completeWithoutProcess(ConditionCheck(outcome: ConditionCheckOutcome.error,
				finished_at: stdTimeToUnixMillis(Clock.currStdTime), exit_code: -1, timed_out: true));
			return;
		}
		try
		{
			auto invocation = SpawnInvocation.forTask(launch, ["/bin/sh", "-c", command],
				TaskSpawnOptions(reportBwrapChild: false, scoped: false));
			proc = new TerminalProcess(invocation, maxOutputBytes,
				ownProcessGroup: true, killGroupOnLeaderExit: true);
		}
		catch (Exception e)
		{
			completeWithoutProcess(ConditionCheck(outcome: ConditionCheckOutcome.error,
				finished_at: stdTimeToUnixMillis(Clock.currStdTime), exit_code: -1, launch_error: e.msg));
			return;
		}

		proc.onExit = &onProcessExit;
		timer = new TimerTask((Timer, TimerTask) { onTimeout(); });
		mainTimer.add(timer, expires);
	}

	private void completeWithoutProcess(ConditionCheck check)
	{
		runRelease();
		onNextTick(socketManager, {
			if (cancelled)
				return;
			settled = true;
			if (done !is null)
				done(ProbeResult(check));
		});
	}

	version (unittest) @property bool reaped() const { return released; }

	/// SIGKILL the process group; `done` is NOT called afterwards.
	void cancel()
	{
		if (cancelled)
			return;
		cancelled = true;
		cancelTimer();
		if (proc !is null)
			proc.forceKill();
	}

	private void onTimeout()
	{
		if (cancelled || settled)
			return;
		if (proc !is null)
			timeoutKillSent = proc.forceKill();
	}

	private void onProcessExit()
	{
		cancelTimer();
		runRelease();
		if (cancelled || settled)
			return;
		settled = true;
		auto sig = proc.exitSignal();
		const timedOut = timeoutKillSent && sig == "SIGKILL";
		auto failure = proc.execFailure;
		const code = sig.length > 0 || !failure.isNull ? -1 : proc.exitCode();
		bool truncated;
		auto output = capSanitizedOutput(proc.output(), maxOutputBytes, proc.truncated, truncated);
		auto check = ConditionCheck(
			outcome: classify(code, sig, timedOut, !failure.isNull),
			finished_at: stdTimeToUnixMillis(Clock.currStdTime),
			exit_code: code,
			signal: sig,
			timed_out: timedOut,
			output: output,
			truncated: truncated,
			launch_error: failure.isNull ? null : failure.get.description,
		);
		if (done !is null)
			done(ProbeResult(check));
	}

	private void cancelTimer()
	{
		if (timer !is null && timer.isWaiting())
			timer.cancel();
		timer = null;
	}

	private void runRelease()
	{
		if (released)
			return;
		released = true;
		if (release !is null)
			release();
	}
}

version (unittest)
{
	import core.sys.posix.signal : SIGKILL, signalProcess = kill;
	import core.thread : Thread;
	import core.time : MonoTime, msecs, seconds;
	import std.conv : to;
	import std.file : dirEntries, exists, readText, SpanMode;
	import std.path : baseName, buildPath;
	import std.string : lastIndexOf, split, strip;
	import std.utf : validate;

	import ae.sys.timing : setInterval;
	import cydo.foundation.testing : fixtureProcessStopped, hangTimeout, TestDir;

	private bool anyLiveProcessInPgid(int pgid)
	{
		foreach (entry; dirEntries("/proc", SpanMode.shallow))
		{
			auto name = baseName(entry.name);
			if (name.length == 0 || name[0] < '0' || name[0] > '9')
				continue;
			int pid;
			try
				pid = name.to!int;
			catch (Exception)
				continue;
			string statText;
			try
				statText = readText(entry.name ~ "/stat");
			catch (Exception)
				continue;
			auto rparen = statText.lastIndexOf(')');
			if (rparen < 0 || rparen + 2 >= statText.length)
				continue;
			// Fields after ") ": state(0) ppid(1) pgrp(2)
			auto fields = statText[rparen + 2 .. $].split();
			if (fields.length >= 3)
			{
				try
					if (fields[2].to!int == pgid && !fixtureProcessStopped(pid))
						return true;
				catch (Exception) {}
			}
		}
		return false;
	}

	private void waitForGroupStopped(int pgid, int descendantPid)
	{
		auto deadline = MonoTime.currTime + hangTimeout;
		while (!fixtureProcessStopped(descendantPid) || anyLiveProcessInPgid(pgid))
		{
			assert(MonoTime.currTime < deadline,
				"live process remained in probe pgid " ~ pgid.to!string);
			Thread.sleep(10.msecs);
		}
	}
}

@("classify maps exit codes, signals, timeouts and launch failures")
unittest
{
	assert(classify(0, null, false, false) == ConditionCheckOutcome.met);
	assert(classify(1, null, false, false) == ConditionCheckOutcome.unmet);
	assert(classify(2, null, false, false) == ConditionCheckOutcome.error);
	assert(classify(127, null, false, false) == ConditionCheckOutcome.error);
	assert(classify(-1, "SIGKILL", false, false) == ConditionCheckOutcome.error);
	assert(classify(-1, "SIGKILL", true, false) == ConditionCheckOutcome.error);
	assert(classify(-1, null, false, true) == ConditionCheckOutcome.error);
}

@("ConditionProbe classifies exit 0, 1 and 2 with exit_code and single release")
unittest
{
	static struct Case
	{
		int code;
		ConditionCheckOutcome expected;
		string text;
	}

	foreach (c; [
		Case(0, ConditionCheckOutcome.met, "ready"),
		Case(1, ConditionCheckOutcome.unmet, "not yet"),
		Case(2, ConditionCheckOutcome.error, "broken"),
	])
	{
		ProbeResult got;
		int doneCount;
		int releaseCount;
		auto watchdog = setTimeout({ assert(false, "probe timed out"); }, hangTimeout);
		scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

		new ConditionProbe(
			[],
			"printf '%s' '" ~ c.text ~ "'; exit " ~ c.code.to!string,
			hangTimeout,
			1024,
			(ProbeResult r) {
				got = r;
				++doneCount;
				watchdog.cancel();
			},
			() { ++releaseCount; },
		);
		socketManager.loop();

		assert(doneCount == 1);
		assert(releaseCount == 1);
		assert(got.check.outcome == c.expected);
		assert(got.check.exit_code == c.code);
		assert(got.check.signal.length == 0);
		assert(!got.check.timed_out);
		assert(got.check.launch_error.length == 0);
		assert(got.check.output == c.text);
		assert(!got.check.truncated);
		assert(got.check.finished_at > 0);
	}
}

@("ConditionProbe caps sanitized output at maxOutputBytes on UTF-8 boundaries")
unittest
{
	// Pure ASCII over cap: exact cap length.
	{
		ProbeResult got;
		int doneCount;
		auto watchdog = setTimeout({ assert(false, "ascii cap probe timed out"); }, hangTimeout);
		scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

		new ConditionProbe(
			[],
			"printf '0123456789abcdefghij'",
			hangTimeout,
			10,
			(ProbeResult r) {
				got = r;
				++doneCount;
				watchdog.cancel();
			},
		);
		socketManager.loop();

		assert(doneCount == 1);
		assert(got.check.truncated);
		assert(got.check.output.length == 10);
		assert(got.check.output == "0123456789");
	}

	// Split multi-byte UTF-8: cap 7 on "abcdef€zz" must not expand past cap.
	{
		ProbeResult got;
		int doneCount;
		auto watchdog = setTimeout({ assert(false, "utf8 split probe timed out"); }, hangTimeout);
		scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

		new ConditionProbe(
			[],
			`printf 'abcdef\342\202\254zz'`,
			hangTimeout,
			7,
			(ProbeResult r) {
				got = r;
				++doneCount;
				watchdog.cancel();
			},
		);
		socketManager.loop();

		assert(doneCount == 1);
		assert(got.check.truncated);
		assert(got.check.output.length <= 7);
		validate(got.check.output);
		assert(got.check.output == "abcdef");
	}

	// Malformed 1-byte output with cap 1: U+FFFD (3 bytes) exceeds cap, so output is cut to <= cap and truncated=true.
	{
		ProbeResult got;
		int doneCount;
		auto watchdog = setTimeout({ assert(false, "malformed cap probe timed out"); }, hangTimeout);
		scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

		new ConditionProbe(
			[],
			`printf '\377'`,
			hangTimeout,
			1,
			(ProbeResult r) {
				got = r;
				++doneCount;
				watchdog.cancel();
			},
		);
		socketManager.loop();

		assert(doneCount == 1);
		assert(got.check.truncated);
		assert(got.check.output.length <= 1);
		validate(got.check.output);
		assert(got.check.output == "");
	}

	// Malformed byte after ASCII with cap 2: sanitized "a\uFFFD" (4 bytes) cuts cleanly to "a" (1 byte <= 2).
	{
		ProbeResult got;
		int doneCount;
		auto watchdog = setTimeout({ assert(false, "malformed ascii+bad probe timed out"); }, hangTimeout);
		scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

		new ConditionProbe(
			[],
			`printf 'a\377'`,
			hangTimeout,
			2,
			(ProbeResult r) {
				got = r;
				++doneCount;
				watchdog.cancel();
			},
		);
		socketManager.loop();

		assert(doneCount == 1);
		assert(got.check.truncated);
		assert(got.check.output.length <= 2);
		validate(got.check.output);
		assert(got.check.output == "a");
	}
}

@("ConditionProbe timeout SIGKILLs the entire process group with no live survivors")
unittest
{
	auto scratch = TestDir("probe-timeout");
	auto readyFile = buildPath(scratch.path, "ready");
	int pgid;
	int descendantPid;
	bool readyObserved;
	ProbeResult got;
	int doneCount;
	int releaseCount;

	ConditionProbe probe;
	scope (failure)
	{
		if (descendantPid > 0)
			signalProcess(descendantPid, SIGKILL);
		if (probe !is null)
			probe.cancel();
	}

	auto watchdog = setTimeout({ assert(false, "timeout probe watchdog fired"); }, hangTimeout);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

	TimerTask readiness;
	readiness = setInterval({
		if (!exists(readyFile))
			return;
		readiness.cancel();
		auto parts = readText(readyFile).strip().split();
		assert(parts.length == 2, "expected pgid and descendant pid");
		pgid = parts[0].to!int;
		descendantPid = parts[1].to!int;
		assert(pgid > 0 && descendantPid > 0);
		assert(!fixtureProcessStopped(descendantPid), "expected descendant to be running before timeout");
		readyObserved = true;
	}, 10.msecs);
	scope (exit) if (readiness.isWaiting()) readiness.cancel();

	probe = new ConditionProbe(
		[],
		"sleep 1000 & child=$!; printf '%s %s\\n' \"$$\" \"$child\" > '" ~ readyFile
			~ ".tmp' && mv '" ~ readyFile ~ ".tmp' '" ~ readyFile ~ "'; sleep 1000",
		1.seconds,
		1024,
		(ProbeResult r) {
			got = r;
			++doneCount;
			if (readiness.isWaiting())
				readiness.cancel();
			watchdog.cancel();
		},
		() { ++releaseCount; },
	);
	socketManager.loop();

	assert(readyObserved, "descendant was never observed running before timeout");
	assert(doneCount == 1);
	assert(releaseCount == 1);
	assert(got.check.outcome == ConditionCheckOutcome.error);
	assert(got.check.timed_out);
	assert(got.check.exit_code == -1);
	assert(got.check.signal == "SIGKILL");
	waitForGroupStopped(pgid, descendantPid);
}

@("ConditionProbe cancel kills the running group, suppresses done, and runs release once")
unittest
{
	auto scratch = TestDir("probe-cancel");
	auto readyFile = buildPath(scratch.path, "ready");
	int pgid;
	int descendantPid;
	bool readyObserved;
	int doneCount;
	int releaseCount;

	ConditionProbe probe;
	scope (failure)
	{
		if (descendantPid > 0)
			signalProcess(descendantPid, SIGKILL);
		if (probe !is null)
			probe.cancel();
	}

	auto watchdog = setTimeout({ assert(false, "cancel probe watchdog fired"); }, hangTimeout);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

	TimerTask readiness;
	readiness = setInterval({
		if (!exists(readyFile))
			return;
		readiness.cancel();
		auto parts = readText(readyFile).strip().split();
		assert(parts.length == 2, "expected pgid and descendant pid");
		pgid = parts[0].to!int;
		descendantPid = parts[1].to!int;
		assert(pgid > 0 && descendantPid > 0);
		assert(!fixtureProcessStopped(descendantPid), "expected descendant to be running before cancel");
		readyObserved = true;
		probe.cancel();
	}, 10.msecs);
	scope (exit) if (readiness.isWaiting()) readiness.cancel();

	// Redirect the descendant's output so survival checking does not depend on pipe EOF.
	probe = new ConditionProbe(
		[],
		"sleep 1000 >/dev/null 2>&1 & child=$!; printf '%s %s\\n' \"$$\" \"$child\" > '" ~ readyFile
			~ ".tmp' && mv '" ~ readyFile ~ ".tmp' '" ~ readyFile ~ "'; sleep 1000",
		hangTimeout,
		1024,
		(ProbeResult) { ++doneCount; },
		() {
			++releaseCount;
			if (readiness.isWaiting())
				readiness.cancel();
			watchdog.cancel();
		},
	);
	socketManager.loop();

	assert(readyObserved, "descendant was never observed running before cancel");
	assert(doneCount == 0);
	assert(releaseCount == 1);
	waitForGroupStopped(pgid, descendantPid);
}

@("ConditionProbe launch failure reports error and runs release once")
unittest
{
	ProbeResult got;
	int doneCount;
	int releaseCount;
	auto watchdog = setTimeout({ assert(false, "launch failure watchdog fired"); }, hangTimeout);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

	new ConditionProbe(
		["/nonexistent/cydo-probe-binary-does-not-exist"],
		"exit 0",
		hangTimeout,
		1024,
		(ProbeResult r) {
			got = r;
			++doneCount;
			watchdog.cancel();
		},
		() { ++releaseCount; },
	);
	socketManager.loop();

	assert(doneCount == 1);
	assert(releaseCount == 1);
	assert(got.check.outcome == ConditionCheckOutcome.error);
	assert(got.check.exit_code == -1);
	assert(!got.check.timed_out);
	assert(got.check.signal.length == 0);
	assert(got.check.launch_error.length > 0);
}

@("ConditionProbe reports a shell that cannot be executed behind a started wrapper as a launch error")
unittest
{
	Nullable!ConditionCheck check;
	auto watchdog = setTimeout({ assert(false, "exec failure watchdog fired"); }, hangTimeout);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

	// The wrapper runs, then hands sandbox-init a shell that does not exist.
	new ConditionProbe(
		["bash", "-c", `args=("$@"); args[$# - 3]=/nonexistent/cydo-probe-sh; exec "${args[@]}"`,
			"wrapper"],
		"exit 0", hangTimeout, 1024,
		(ProbeResult result) { check = result.check; watchdog.cancel(); });
	socketManager.loop();

	assert(check.get.outcome == ConditionCheckOutcome.error);
	assert(check.get.exit_code == -1);
	assert(!check.get.timed_out);
	assert(check.get.signal.length == 0);
	assert(check.get.launch_error == "/bin/sh: No such file or directory", check.get.launch_error);
}

@("A timeout callback before reap preserves an already exited probe's wait status")
unittest
{
	auto scratch = TestDir("probe-exited-before-timeout");
	auto ready = buildPath(scratch.path, "pid");
	Nullable!ConditionCheck check;
	auto probe = new ConditionProbe([],
		"printf '%s' \"$$\" > '" ~ ready ~ ".tmp' && mv '" ~ ready ~ ".tmp' '" ~ ready ~ "'",
		hangTimeout, 1024, (ProbeResult result) { check = result.check; });
	scope (failure) probe.cancel();
	const until = MonoTime.currTime() + hangTimeout;
	int pid;
	while (MonoTime.currTime() < until)
	{
		if (exists(ready))
			pid = readText(ready).strip.to!int;
		if (pid > 0 && fixtureProcessStopped(pid))
			break;
		Thread.sleep(10.msecs);
	}
	assert(pid > 0 && fixtureProcessStopped(pid));
	assert(check.isNull && probe.proc.alive, "Reap must still be pending in the event loop");
	probe.onTimeout();
	socketManager.loop();
	assert(check.get.outcome == ConditionCheckOutcome.met
		&& check.get.exit_code == 0 && !check.get.timed_out);
}
