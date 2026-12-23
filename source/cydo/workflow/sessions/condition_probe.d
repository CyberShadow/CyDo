module cydo.workflow.sessions.condition_probe;

import cydo.foundation.json : isOwnedJson;
version (unittest) import cydo.runtime.launch.types : testLaunch;
import core.time : Duration, MonoTime;
import std.datetime : Clock;
import std.encoding : sanitize;
import std.typecons : Nullable;

import ae.net.asockets : onNextTick, socketManager;
import ae.sys.timing : Timer, TimerTask, mainTimer, setTimeout;

import cydo.agent.terminal : TerminalProcess;
import cydo.domain.tasks.model : stdTimeToUnixMillis;
import cydo.runtime.launch.invocation : SpawnInvocation, TaskSpawnOptions;
import cydo.runtime.launch.types : ProcessLaunch;
import cydo.foundation.platform.process : EnvironmentEntry;
import cydo.runtime.launch.sandbox_renderer : effectiveEnvValue;
import cydo.runtime.launch.sandbox_resolver : cydoBinaryDir;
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
	// A truncated tail can start inside a character, whose up to 3 remaining
	// bytes must not be sanitized into a replacement character.
	if (alreadyTruncated)
		foreach (i; 0 .. 3)
			if (raw.length && (raw[0] & 0xC0) == 0x80)
				raw = raw[1 .. $];
	auto clean = sanitize(raw);
	if (clean.length <= maxBytes)
	{
		truncated = alreadyTruncated;
		return clean;
	}
	// Cut forward from the last maxBytes to a UTF-8 code-point start byte (not 10xxxxxx).
	size_t cut = clean.length - maxBytes;
	while (cut < clean.length && (clean[cut] & 0xC0) == 0x80)
		++cut;
	truncated = true;
	return clean[cut .. $];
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
	/// (TerminalProcess(ownProcessGroup: true), stdout+stderr combined, keeping the
	/// last maxOutputBytes), arms a timer that SIGKILLs the group at `expires`
	/// (none when null), and fulfils `done` exactly once.
	/// `release` runs exactly once on exit, cancel, or launch failure.
	/// A `scoped` command in an agent scope takes the whole scope with it when it
	/// ends.
	version (unittest)
	this(string[] prefix, string command, Duration timeout, size_t maxOutputBytes,
		void delegate(ProbeResult) done, void delegate() release = null)
	{
		assert(timeout > Duration.zero, "ConditionProbe timeout must be positive");
		this(testLaunch(unscopedWrapper: prefix).launch, command, null, false,
			Nullable!MonoTime(MonoTime.currTime() + timeout), maxOutputBytes, done, release);
	}

	this(ProcessLaunch launch, string command, string mcpSocket, bool scoped,
		Nullable!MonoTime expires, size_t maxOutputBytes, void delegate(ProbeResult) done,
		void delegate() release = null)
	{
		this.done = done;
		this.release = release;
		this.maxOutputBytes = maxOutputBytes;

		if (!expires.isNull && expires.get <= MonoTime.currTime())
		{
			completeWithoutProcess(ConditionCheck(outcome: ConditionCheckOutcome.error,
				finished_at: stdTimeToUnixMillis(Clock.currStdTime), exit_code: -1, timed_out: true));
			return;
		}
		try
		{
			// The command can use `cydo wait-task`, run by this server's own binary.
			auto path = effectiveEnvValue(launch.childEnvironment(), "PATH");
			auto invocation = SpawnInvocation.forTask(launch, ["/bin/sh", "-c", command], TaskSpawnOptions(
				reportBwrapChild: false, scoped: scoped,
				memoryScopeSlice: scoped && !launch.sandbox.agentScope.isNull
					? launch.sandbox.agentScope.get.host.slice : null,
				driverEnv: [
					EnvironmentEntry("CYDO_SOCKET", mcpSocket),
					EnvironmentEntry("PATH", cydoBinaryDir() ~ ":" ~ path),
				]));
			proc = new TerminalProcess(invocation, maxOutputBytes,
				ownProcessGroup: true, killGroupOnLeaderExit: true, keepOutputTail: true,
				holdScope: scoped);
		}
		catch (Exception e)
		{
			completeWithoutProcess(ConditionCheck(outcome: ConditionCheckOutcome.error,
				finished_at: stdTimeToUnixMillis(Clock.currStdTime), exit_code: -1, launch_error: e.msg));
			return;
		}

		proc.onExit = &onProcessExit;
		if (!expires.isNull)
		{
			timer = new TimerTask((Timer, TimerTask) { onTimeout(); });
			mainTimer.add(timer, expires.get);
		}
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
		// A command which never started has no result of its own.
		const launchError = failure.isNull ? proc.launchError : failure.get.description;
		const launched = launchError is null;
		const code = sig.length > 0 || !launched ? -1 : proc.exitCode();
		bool truncated;
		auto output = capSanitizedOutput(proc.output(), maxOutputBytes, proc.truncated, truncated);
		auto check = ConditionCheck(
			outcome: classify(code, sig, timedOut, !launched),
			finished_at: stdTimeToUnixMillis(Clock.currStdTime),
			exit_code: code,
			signal: launched ? sig : null,
			timed_out: launched && timedOut,
			output: output,
			truncated: truncated,
			launch_error: launchError,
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
	import std.algorithm : startsWith;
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
		assert(got.check.output == "abcdefghij");
	}

	// Split multi-byte UTF-8: cap 4 on "abcdef€zz" starts inside "€" and must not expand past cap.
	{
		ProbeResult got;
		int doneCount;
		auto watchdog = setTimeout({ assert(false, "utf8 split probe timed out"); }, hangTimeout);
		scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

		new ConditionProbe(
			[],
			`printf 'abcdef\342\202\254zz'`,
			hangTimeout,
			4,
			(ProbeResult r) {
				got = r;
				++doneCount;
				watchdog.cancel();
			},
		);
		socketManager.loop();

		assert(doneCount == 1);
		assert(got.check.truncated);
		assert(got.check.output.length <= 4);
		validate(got.check.output);
		assert(got.check.output == "zz");
	}

	// Cap 4 keeps the last 3 bytes of a 4-byte character: they are dropped, not replaced.
	{
		ProbeResult got;
		auto watchdog = setTimeout({ assert(false, "4-byte utf8 split probe timed out"); }, hangTimeout);
		scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

		new ConditionProbe(
			[],
			`printf 'abc\360\237\230\200!'`,
			hangTimeout,
			4,
			(ProbeResult r) {
				got = r;
				watchdog.cancel();
			},
		);
		socketManager.loop();

		assert(got.check.truncated);
		assert(got.check.output == "!", got.check.output);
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

	// Malformed byte before ASCII with cap 2: sanitized "\uFFFDa" (4 bytes) cuts cleanly to "a" (1 byte <= 2).
	{
		ProbeResult got;
		int doneCount;
		auto watchdog = setTimeout({ assert(false, "malformed ascii+bad probe timed out"); }, hangTimeout);
		scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

		new ConditionProbe(
			[],
			`printf '\377a'`,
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

@("ConditionProbe keeps the last bytes of output read in many chunks")
unittest
{
	ProbeResult got;
	auto watchdog = setTimeout({ assert(false, "chunked output probe timed out"); }, hangTimeout);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

	// Far more than twice the cap, written in separate chunks.
	new ConditionProbe(
		[],
		"i=0; while [ $i -lt 40 ]; do i=$((i+1)); printf 'chunk%03d\\n' $i; sleep 0.005; done",
		hangTimeout,
		20,
		(ProbeResult r) {
			got = r;
			watchdog.cancel();
		},
	);
	socketManager.loop();

	assert(got.check.truncated);
	assert(got.check.output == "k038\nchunk039\nchunk040\n"[$ - 20 .. $]);
}

@("A ConditionProbe without expiry runs until the command exits")
unittest
{
	ProbeResult got;
	auto watchdog = setTimeout({ assert(false, "unexpiring probe timed out"); }, hangTimeout);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

	auto launch = testLaunch().launch;
	auto probe = new ConditionProbe(launch, "sleep 0.1; exit 0", null, false, Nullable!MonoTime.init, 1024,
		(ProbeResult r) {
			got = r;
			watchdog.cancel();
		});
	assert(probe.timer is null);
	socketManager.loop();

	assert(got.check.outcome == ConditionCheckOutcome.met && !got.check.timed_out);
}

@("A condition check gets the CyDo socket and binary on its PATH")
unittest
{
	ProbeResult got;
	auto watchdog = setTimeout({ assert(false, "environment probe timed out"); }, hangTimeout);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();

	auto launch = testLaunch().launch;
	new ConditionProbe(launch, `printf '%s\n%s\n' "$CYDO_SOCKET" "$PATH"`, "/test/mcp.sock", false,
		Nullable!MonoTime.init, 65_536, (ProbeResult r) {
			got = r;
			watchdog.cancel();
		});
	socketManager.loop();

	assert(got.check.output.startsWith("/test/mcp.sock\n" ~ cydoBinaryDir() ~ ":"), got.check.output);
}

@("A check in a scope is an error unless its command was started")
unittest
{
	import cydo.runtime.launch.types : AgentScope, AgentScopeHost, ResolvedSandbox;
	import std.algorithm : canFind;

	auto scratch = TestDir("probe-gate");
	auto marker = buildPath(scratch.path, "ran");

	ConditionCheck check(string[] launcher)
	{
		ResolvedSandbox sandbox;
		sandbox.agentScope = AgentScope(host: AgentScopeHost("cydo_test.slice", "cydo.service"));
		auto launch = testLaunch(sandbox, wrapper: launcher).launch;
		ProbeResult got;
		auto watchdog = setTimeout({ assert(false, "gated probe timed out"); }, hangTimeout);
		new ConditionProbe(launch, "touch '" ~ marker ~ "'; exit 1", null, true,
			Nullable!MonoTime.init, 1024, (ProbeResult r) {
				got = r;
				watchdog.cancel();
			});
		socketManager.loop();
		return got.check;
	}

	// The test is in no agent scope, so no holder can attach.
	auto unheld = check(["/bin/sh", "-c", `exec "$@"`, "launcher"]);
	assert(unheld.outcome == ConditionCheckOutcome.error && unheld.exit_code == -1);
	assert(unheld.launch_error.canFind("Cannot attach the scope holder"), unheld.launch_error);
	assert(unheld.signal.length == 0 && !unheld.timed_out);
	assert(!exists(marker));

	// Like `systemd-run` failing to create the scope. The background child
	// keeps the exec status open until the launcher has been reaped.
	auto failed = check(["/bin/sh", "-c", `echo no scope; sleep 1000 & exit 1`, "launcher"]);
	assert(failed.outcome == ConditionCheckOutcome.error && failed.exit_code == -1);
	assert(failed.launch_error == "The launcher exited before the command started",
		failed.launch_error);
	assert(failed.output == "no scope\n", failed.output);
	assert(!exists(marker));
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
