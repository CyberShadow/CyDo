module cydo.workflow.sessions.condition_waits;

import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm : max, min;
import std.datetime : Clock;
import std.exception : enforce;
import std.format : format;
import std.random : uniform;
import std.typecons : Nullable;

import ae.sys.timing : TimerTask, setTimeout;
import ae.utils.promise : Promise, resolve;

import cydo.agent.session : AgentSession;
import cydo.domain.storage.persistence : Persistence;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.domain.tasks.model : ConditionWaitSpec, ConditionWaitState, PendingContinuation,
	TaskData, stdTimeToUnixMillis;
import cydo.foundation.json : jsonParse, toJson;
import cydo.mcp : ToolCallCancellation;
import cydo.protocol : ConditionCheck, ConditionCheckOutcome, TaskStatus;
import cydo.runtime.config : CydoConfig;
import cydo.workflow.sessions.condition_probe : ConditionProbe, ProbeResult;
import cydo.runtime.launch.types : LaunchLease, ProcessLaunch;

package(cydo):

enum WakeOrigin { message, condition }

private struct WakeAttempt
{
	WakeOrigin origin;
	string text;
}

struct ConditionWaitsHost
{
	TaskData* delegate(int) getTask;
	int[] delegate() snapshotTaskIds;
	const(CydoConfig)* delegate() currentConfig;
	Persistence* persistence;
	void delegate(int, TaskStatus[], TaskStatus, TaskNotificationChange) applyTransition;
	void delegate(int) catalogChanged;
	void delegate(int, bool) persistNeedsAttention;
	Promise!LaunchLease delegate(int) acquireOperationLaunch;
	void delegate(int, string) wakeFromConditionWait;
	string delegate(int, string[string]) renderWakeMessage;
	void delegate(int, string, string) appendTaskDiagnostic;
	void delegate(int, AgentSession, string) queueWaitEndedNotice;
	void delegate(int, string) conditionWakeFailed;
	void delegate(int) parkMailbox;
	bool delegate(int) pump;
	bool delegate() shuttingDown;
}

string conditionCheckExit(const ref ConditionCheck check)
{
	if (check.launch_error.length)
		return check.launch_error;
	if (check.timed_out)
		return "timed out";
	if (check.signal.length)
		return check.signal;
	return format("exit %s", check.exit_code);
}

string conditionCodeBlock(string content)
{
	import std.array : replicate;

	size_t run, longest;
	foreach (ch; content)
	{
		run = ch == '`' ? run + 1 : 0;
		longest = max(longest, run);
	}
	auto fence = "`".replicate(max(3, longest + 1));
	return fence ~ "\n" ~ content ~ "\n" ~ fence;
}

final class ConditionWaits
{
	private ConditionWaitsHost host;
	private WakeAttempt[int] wakes_;
	private TimerTask[int] timers;
	private final class ProbeSlot
	{
		ConditionProbe probe;
		void delegate() onCancel;

		this(void delegate() onCancel) { this.onCancel = onCancel; }
	}
	private ProbeSlot[int] probes;
	private long delegate(long) startupJitter;
	private enum attentionErrorStreak = 3;

	this(ConditionWaitsHost host, long delegate(long) startupJitter = null)
	{
		this.host = host;
		this.startupJitter = startupJitter is null
			? (long limit) => uniform!"[]"(0L, limit)
			: startupJitter;
	}

	private static long now()
	{
		return stdTimeToUnixMillis(Clock.currStdTime);
	}

	private static long deadline(const ref ConditionWaitState state)
	{
		return state.spec.timeoutSeconds.isNull ? long.max
			: state.startedAt + state.spec.timeoutSeconds.get * 1000;
	}

	ConditionWaitSpec clampSpec(string description, string command, long interval, long timeout)
	{
		auto config = &host.currentConfig().wait_until;
		auto effective = interval == 0 ? config.defaultInterval().total!"seconds"
			: max(interval, config.minInterval().total!"seconds");
		return ConditionWaitSpec(description, command, effective,
			timeout == 0 ? Nullable!long.init : Nullable!long(timeout));
	}

	private void startProbe(int tid, string command, Duration timeout,
		void delegate(ProbeResult) done, long deadlineAt = long.max,
		void delegate() onExpired = null, void delegate() onCancel = null)
	{
		assert(tid !in probes);
		auto slot = new ProbeSlot(onCancel);
		probes[tid] = slot;
		host.acquireOperationLaunch(tid).then((LaunchLease launch) {
			if (probes.get(tid, null) !is slot)
			{
				launch.release();
				return;
			}
			const sampled = MonoTime.currTime();
			const remaining = deadlineAt - now();
			if (remaining <= 0)
			{
				launch.release();
				probes.remove(tid);
				onExpired();
				return;
			}
			auto expires = deadlineAt == long.max ? Nullable!MonoTime.init
				: Nullable!MonoTime(sampled + remaining.msecs);
			slot.probe = new ConditionProbe(launch.launch, command, timeout,
				cast(size_t) host.currentConfig().wait_until.max_output_bytes, (ProbeResult result) {
					probes.remove(tid);
					done(result);
				}, () => launch.release(), expires);
		}, (Exception error) {
			if (probes.get(tid, null) !is slot)
				return;
			probes.remove(tid);
			done(ProbeResult(ConditionCheck(outcome: ConditionCheckOutcome.error,
				finished_at: now(), exit_code: -1, launch_error: error.msg)));
		}).ignoreResult();
	}

	version (unittest) void delegate() preflightFulfilledForTest;

	/// Returns null when another check already owns the task's probe slot.
	Promise!ConditionCheck preflight(int tid, string command, ToolCallCancellation cancellation)
	{
		ConditionCheck cancelled()
		{
			return ConditionCheck(outcome: ConditionCheckOutcome.error,
				finished_at: now(), exit_code: -1, launch_error: "cancelled by the agent");
		}
		if (cancellation.cancelled)
			return resolve(cancelled());
		if (tid in probes)
			return null;

		auto result = new Promise!ConditionCheck;
		bool settled;
		startProbe(tid, command, host.currentConfig().wait_until.checkTimeout(),
			(ProbeResult probeResult) {
				settled = true;
				result.fulfill(probeResult.check);
				version (unittest)
					if (preflightFulfilledForTest !is null)
						preflightFulfilledForTest();
			}, onCancel: {
				settled = true;
				result.fulfill(cancelled());
			});
		cancellation.onCancel({
			if (!settled)
				cancelProbe(tid);
		});
		return result;
	}

	void enter(int tid)
	{
		auto task = host.getTask(tid);
		assert(task.pendingContinuation.kind == PendingContinuation.Kind.waitUntil);
		auto spec = task.pendingContinuation.wait;
		task.pendingContinuation = null;
		auto started = now();
		host.persistence.insertConditionWait(tid, spec.description, spec.command,
			spec.intervalSeconds, spec.timeoutSeconds, started);
		host.applyTransition(tid, [TaskStatus.active, TaskStatus.alive], TaskStatus.sleeping,
			TaskNotificationChange.preserve);
		task.conditionWait = Nullable!ConditionWaitState(ConditionWaitState(spec, started));
		schedule(tid);
		host.pump(tid);
	}

	void restore()
	{
		foreach (row; host.persistence.loadConditionWaits())
		{
			auto task = host.getTask(row.tid);
			enforce(task !is null, "Condition wait has no matching task");
			if (task.status != TaskStatus.sleeping)
			{
				enforce(task.status == TaskStatus.active || task.status == TaskStatus.alive,
					"Condition wait has invalid task status");
				host.applyTransition(row.tid, [TaskStatus.active, TaskStatus.alive],
					TaskStatus.sleeping, TaskNotificationChange.preserve);
			}
			task.conditionWait = Nullable!ConditionWaitState(ConditionWaitState(
				ConditionWaitSpec(row.description, row.command, row.intervalSeconds, row.timeoutSeconds),
				row.startedAt, row.lastCheckAt, Nullable!long.init, false, row.checkCount,
				row.consecutiveErrors, row.lastCheckJson.length == 0 ? Nullable!ConditionCheck.init
					: Nullable!ConditionCheck(jsonParse!ConditionCheck(row.lastCheckJson))));
		}
		foreach (tid; host.snapshotTaskIds())
		{
			auto task = host.getTask(tid);
			enforce(task.status != TaskStatus.sleeping || !task.conditionWait.isNull,
				"Sleeping task has no condition wait");
		}
	}

	void schedule(int tid, bool startupJitter = false)
	{
		auto task = host.getTask(tid);
		if (task.status != TaskStatus.sleeping || task.paused || tid in probes
			|| waking(tid) || host.shuttingDown())
			return;
		ConditionWaitState state = task.conditionWait.get();
		auto current = now();
		auto interval = state.spec.intervalSeconds * 1000;
		auto next = max(current, state.lastCheckAt.isNull ? state.startedAt + interval
			: state.lastCheckAt.get + interval);
		if (startupJitter)
			next += this.startupJitter(min(interval, 60_000));
		next = min(next, deadline(state));
		state.nextCheckAt = next;
		task.conditionWait = Nullable!ConditionWaitState(state);
		assert(tid !in timers);
		timers[tid] = setTimeout({
			timers.remove(tid);
			runCheck(tid);
		}, max(0, next - current).msecs);
		host.catalogChanged(tid);
	}

	private void cancelTimer(int tid)
	{
		if (auto timer = tid in timers)
		{
			(*timer).cancel();
			timers.remove(tid);
		}
	}

	private void cancelProbe(int tid)
	{
		if (auto entry = tid in probes)
		{
			auto slot = *entry;
			probes.remove(tid);
			if (slot.probe !is null)
				slot.probe.cancel();
			if (slot.onCancel !is null)
				slot.onCancel();
		}
	}

	void suspend(int tid)
	{
		cancelTimer(tid);
		cancelProbe(tid);
		auto task = host.getTask(tid);
		if (!task.conditionWait.isNull)
		{
			ConditionWaitState state = task.conditionWait.get();
			state.nextCheckAt.nullify();
			state.checking = false;
			task.conditionWait = Nullable!ConditionWaitState(state);
		}
	}

	void onSleepEnded(int tid)
	{
		forget(tid);
	}

	void forget(int tid)
	{
		wakes_.remove(tid);
		suspend(tid);
		host.getTask(tid).conditionWait = Nullable!ConditionWaitState.init;
	}

	void shutdown()
	{
		foreach (tid; host.snapshotTaskIds())
			suspend(tid);
	}

	string checkNow(int tid)
	{
		auto task = host.getTask(tid);
		if (task.status != TaskStatus.sleeping)
			return "Task is not waiting for a condition";
		if (waking(tid) || (task.processQueue !is null && task.processQueue.alivePending))
			return "The task is already waking";
		if (task.paused)
			return "Task is paused";
		if (tid in probes)
			return "A check is already running";
		cancelTimer(tid);
		runCheck(tid);
		return null;
	}

	private void runCheck(int tid)
	{
		auto task = host.getTask(tid);
		ConditionWaitState state = task.conditionWait.get();
		auto remaining = deadline(state) - now();
		if (remaining <= 0)
		{
			finishWait(tid, "timeout");
			return;
		}
		state.nextCheckAt.nullify();
		state.checking = true;
		task.conditionWait = Nullable!ConditionWaitState(state);
		auto timeout = host.currentConfig().wait_until.checkTimeout();
		startProbe(tid, state.spec.command, timeout,
			(ProbeResult result) => recordCheck(tid, result.check), deadline(state),
			onExpired: () => finishWait(tid, "timeout"));
		host.catalogChanged(tid);
	}

	private void recordCheck(int tid, ConditionCheck check)
	{
		auto task = host.getTask(tid);
		ConditionWaitState state = task.conditionWait.get();
		state.checking = false;
		if (check.outcome != ConditionCheckOutcome.met && now() >= deadline(state))
		{
			task.conditionWait = Nullable!ConditionWaitState(state);
			finishWait(tid, "timeout");
			return;
		}
		state.lastCheckAt = check.finished_at;
		state.lastCheck = check;
		++state.checkCount;
		state.consecutiveErrors = check.outcome == ConditionCheckOutcome.error
			? state.consecutiveErrors + 1 : 0;
		task.conditionWait = Nullable!ConditionWaitState(state);
		host.persistence.recordConditionCheck(tid, check.finished_at, state.checkCount,
			state.consecutiveErrors, toJson(check));
		if (check.outcome == ConditionCheckOutcome.met)
		{
			finishWait(tid, "met");
			return;
		}
		if (state.consecutiveErrors == attentionErrorStreak)
		{
			task.needsAttention = true;
			task.notificationBody = "Wait check failing: " ~ conditionCheckExit(check);
			host.persistNeedsAttention(tid, true);
		}
		schedule(tid);
	}

	bool waking(int tid)
	{
		return (tid in wakes_) !is null;
	}

	Nullable!string messageWakeNotice(int tid)
	{
		return waking(tid) ? Nullable!string.init : Nullable!string(
			renderNotice(tid, host.getTask(tid).conditionWait.get, "cancelled_by_message"));
	}

	string armedCancelNotice(int tid, const ref ConditionWaitSpec spec)
	{
		auto state = ConditionWaitState(spec, now());
		return renderNotice(tid, state, "cancelled_by_message");
	}

	void beginWake(int tid, WakeOrigin origin, string text)
	{
		assert(host.getTask(tid).status == TaskStatus.sleeping && !waking(tid));
		suspend(tid);
		wakes_[tid] = WakeAttempt(origin, text);
		host.catalogChanged(tid);
	}

	void commitWake(int tid, AgentSession target)
	{
		auto attempt = wakes_[tid];
		host.applyTransition(tid, [TaskStatus.sleeping], TaskStatus.active, TaskNotificationChange.preserve);
		host.catalogChanged(tid);
		if (attempt.origin == WakeOrigin.message)
		{
			host.appendTaskDiagnostic(tid, "Wait cancelled", "A message woke the task before its condition was met.");
			host.queueWaitEndedNotice(tid, target, attempt.text);
		}
	}

	void abandonWake(int tid)
	{
		auto attempt = wakes_[tid];
		wakes_.remove(tid);
		if (host.shuttingDown())
			return;
		if (attempt.origin == WakeOrigin.condition)
			failConditionWake(tid, attempt.text);
		else
		{
			host.parkMailbox(tid);
			schedule(tid);
			host.catalogChanged(tid);
		}
	}

	private void failConditionWake(int tid, string body)
	{
		host.applyTransition(tid, [TaskStatus.sleeping], TaskStatus.active, TaskNotificationChange.preserve);
		host.catalogChanged(tid);
		host.conditionWakeFailed(tid, body);
	}

	private void finishWait(int tid, string reason)
	{
		auto state = host.getTask(tid).conditionWait.get();
		string body;
		try
			body = renderNotice(tid, state, reason);
		catch (Exception e)
		{
			failConditionWake(tid, format("Could not render wake message: %s\nDescription: %s\nReason: %s\nCommand: %s\nChecks: %s\nLast output: %s",
				e.msg, state.spec.description, reason, state.spec.command, state.checkCount,
				state.lastCheck.isNull ? "" : state.lastCheck.get.output));
			return;
		}
		beginWake(tid, WakeOrigin.condition, body);
		host.wakeFromConditionWait(tid, body);
	}

	private string renderNotice(int tid, const ref ConditionWaitState state, string reason)
	{
		auto output = state.lastCheck.isNull ? "" : state.lastCheck.get.output;
		return host.renderWakeMessage(tid, [
			"reason": reason,
			"description": state.spec.description,
			"command": state.spec.command,
			"command_block": conditionCodeBlock(state.spec.command),
			"elapsed": format("%s", (max(0, now() - state.startedAt) / 1_000).seconds),
			"checks": format("%s", state.checkCount),
			"exit": state.lastCheck.isNull ? "" : conditionCheckExit(state.lastCheck.get),
			"output": output,
			"output_block": conditionCodeBlock(output),
		]);
	}
}

version (unittest) private final class ConditionWaitFixture
{
	import cydo.domain.storage.persistence : Durability;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;

	Persistence persistence;
	TaskLifecycle lifecycle;
	CydoConfig config;
	TaskData task;
	ConditionWaits waits;
	int tid;
	int attentionWrites;
	int launches;
	bool pumped;
	string woke;
	string[] diagnostics;
	string[] notices;
	long jitterLimit;
	void delegate() publish;

	this(Promise!LaunchLease pending = null)
	{
		persistence = Persistence(":memory:", Durability.fast);
		tid = persistence.createTask("local", "/project");
		task = TaskData(tid, "local", "/project");
		task.status = TaskStatus.active;
		persistence.setStatus(tid, "active");
		lifecycle = TaskLifecycle(getTask: id => &task, persistStatus: &persistence.setLifecycleStatus);
		waits = new ConditionWaits(ConditionWaitsHost(
			getTask: id => &task,
			snapshotTaskIds: () => [tid],
			currentConfig: () => &config,
			persistence: &persistence,
			applyTransition: &lifecycle.applyTransition,
			catalogChanged: (int id) { if (publish !is null) publish(); },
			persistNeedsAttention: (int id, bool value) {
				assert(id == tid && value);
				++attentionWrites;
			},
			acquireOperationLaunch: (int id) {
				++launches;
				if (pending !is null)
					return pending;
				ProcessLaunch launch;
				return resolve(launch.ownArtifacts());
			},
			wakeFromConditionWait: (int id, string body) {
				assert(id == tid && task.status == TaskStatus.sleeping && !task.conditionWait.isNull);
				woke = body;
			},
			renderWakeMessage: (id, vars) => vars["reason"] ~ " " ~ vars["description"] ~ " " ~ vars["output"],
			appendTaskDiagnostic: (int id, string subject, string body) {
				assert(id == tid);
				diagnostics ~= subject;
			},
			queueWaitEndedNotice: (int id, AgentSession target, string text) {
				assert(id == tid);
				notices ~= text;
			},
			pump: (int id) { pumped = true; return false; },
			shuttingDown: () => false,
		), (long limit) { jitterLimit = limit; return limit; });
		lifecycle.onSleepEnded = &waits.onSleepEnded;
	}

	void enter(string command, long timeout = 0)
	{
		auto spec = waits.clampSpec("marker", command, 60, timeout);
		task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.waitUntil,
			null, null, null, spec);
		waits.enter(tid);
	}
}

@("The first sleeping snapshot includes the condition wait and its scheduled check")
unittest
{
	auto f = new ConditionWaitFixture;
	int published;
	f.publish = {
		++published;
		if (f.task.status == TaskStatus.sleeping && !f.waits.waking(f.tid))
		{
			assert(!f.pumped);
			assert(f.persistence.loadConditionWaits().length == 1);
			assert(f.task.conditionWait.get.spec.description == "marker");
			assert(!f.task.conditionWait.get.nextCheckAt.isNull);
		}
		else if (f.task.status == TaskStatus.active)
			assert(f.task.conditionWait.isNull && f.persistence.loadConditionWaits().length == 0);
	};
	f.enter("test -e marker");
	assert(f.pumped && f.task.pendingContinuation is null);
	f.waits.beginWake(f.tid, WakeOrigin.message, "notice");
	assert(published == 2 && f.waits.waking(f.tid));
	f.waits.commitWake(f.tid, null);
	assert(published == 3 && f.diagnostics == ["Wait cancelled"] && f.notices == ["notice"]);
}

@("Restored condition waits use bounded startup jitter and respect their deadline")
unittest
{
	import std.exception : assertThrown;

	auto f = new ConditionWaitFixture;
	assert(f.waits.checkNow(f.tid) == "Task is not waiting for a condition");
	auto started = stdTimeToUnixMillis(Clock.currStdTime);
	f.persistence.insertConditionWait(f.tid, "marker", "exit 1", 60, Nullable!long(90), started);
	f.waits.restore();
	assert(f.task.status == TaskStatus.sleeping);
	assert(f.task.conditionWait.get.nextCheckAt.isNull);
	f.waits.schedule(f.tid, true);
	assert(f.jitterLimit == 60_000);
	assert(f.task.conditionWait.get.nextCheckAt.get == started + 90_000);
	f.waits.shutdown();
	assert(f.task.conditionWait.get.nextCheckAt.isNull && f.waits.timers.length == 0);

	f.task.status = TaskStatus.completed;
	assertThrown!Exception(f.waits.restore());
	f.task.status = TaskStatus.sleeping;
	f.persistence.setStatus(f.tid, "completed");
	f.task.conditionWait = Nullable!ConditionWaitState.init;
	assertThrown!Exception(f.waits.restore());
}

@("Check now records real outcomes, reschedules and wakes on exit zero")
unittest
{
	import ae.net.asockets : socketManager;
	import std.file : write;
	import std.path : buildPath;
	import cydo.foundation.testing : TestDir;

	auto f = new ConditionWaitFixture;
	auto dir = TestDir("condition-wait");
	auto marker = buildPath(dir.path, "ready");
	auto broken = buildPath(dir.path, "broken");
	f.enter(format("if test -e '%s'; then printf ready; exit 0; fi; "
		~ "if test -e '%s'; then printf broken; exit 2; fi; exit 1", marker, broken));
	f.task.paused = true;
	f.waits.suspend(f.tid);
	assert(f.waits.checkNow(f.tid) == "Task is paused");
	f.task.paused = false;
	f.publish = {
		if (f.task.status == TaskStatus.sleeping && !f.waits.waking(f.tid) && !f.task.conditionWait.get.checking)
		{
			auto state = &f.task.conditionWait.get();
			assert(state.nextCheckAt.get == state.lastCheckAt.get + 60_000);
			f.waits.suspend(f.tid);
		}
	};

	void check()
	{
		assert(f.waits.checkNow(f.tid) is null);
		assert(f.waits.checkNow(f.tid) == "A check is already running");
		socketManager.loop();
	}

	write(broken, "");
	foreach (i; 1 .. 5)
	{
		check();
		assert(f.task.conditionWait.get.consecutiveErrors == i);
		assert(f.attentionWrites == (i >= 3 ? 1 : 0));
	}
	import std.file : remove;
	remove(broken);
	check();
	assert(f.task.conditionWait.get.lastCheck.get.outcome == ConditionCheckOutcome.unmet);
	assert(f.task.conditionWait.get.consecutiveErrors == 0);
	write(marker, "");
	check();
	assert(f.woke == "met marker ready");
	f.waits.commitWake(f.tid, null);
	assert(f.task.status == TaskStatus.active && f.persistence.loadConditionWaits().length == 0);
}

@("A naturally finished condition check records its result and stops its background child")
unittest
{
	import ae.net.asockets : socketManager;
	import ae.sys.timing : setInterval;
	import core.sys.posix.signal : kill, SIGKILL;
	import std.conv : to;
	import std.file : exists, readText;
	import std.path : buildPath;
	import std.string : strip;
	import cydo.foundation.testing : fixtureProcessStopped, TestDir;

	auto f = new ConditionWaitFixture;
	auto scratch = TestDir("condition-wait-background-child");
	auto pidFile = buildPath(scratch.path, "pid");
	int childPid;
	scope (exit)
	{
		f.waits.shutdown();
		if (childPid == 0 && exists(pidFile))
			childPid = readText(pidFile).strip.to!int;
		if (childPid > 0 && !fixtureProcessStopped(childPid))
			kill(childPid, SIGKILL);
	}
	f.enter(format("sleep 1000 </dev/null >/dev/null 2>&1 & "
		~ "printf '%%s\\n' \"$!\" > '%1$s.tmp' && mv '%1$s.tmp' '%1$s' && printf 'condition unmet'; exit 1",
		pidFile));
	assert(f.waits.checkNow(f.tid) is null);

	TimerTask observe;
	auto watchdog = setTimeout({ assert(false, "Condition check did not finish and stop its child"); }, 10.seconds);
	scope (exit) if (watchdog.isWaiting()) watchdog.cancel();
	observe = setInterval({
		auto state = &f.task.conditionWait.get();
		if (state.lastCheck.isNull)
			return;
		if (childPid == 0)
		{
			auto check = state.lastCheck.get;
			assert(check.outcome == ConditionCheckOutcome.unmet && check.exit_code == 1);
			assert(check.output == "condition unmet" && check.signal.length == 0 && !check.timed_out);
			f.waits.suspend(f.tid);
			childPid = readText(pidFile).strip.to!int;
			assert(childPid > 0);
		}
		if (fixtureProcessStopped(childPid))
		{
			observe.cancel();
			watchdog.cancel();
		}
	}, 10.msecs);
	scope (exit) if (observe.isWaiting()) observe.cancel();
	socketManager.loop();
	assert(childPid > 0 && fixtureProcessStopped(childPid));
}

@("Condition wait deadline bounds a running probe")
unittest
{
	import ae.net.asockets : socketManager;

	auto timeout = new ConditionWaitFixture;
	timeout.enter("sleep 1000", 1);
	assert(timeout.waits.checkNow(timeout.tid) is null);
	auto watchdog = setTimeout({ assert(false, "The probe outlived its wait deadline"); }, 5.seconds);
	timeout.publish = {
		if (timeout.waits.waking(timeout.tid))
			watchdog.cancel();
	};
	socketManager.loop();
	assert(timeout.woke == "timeout marker ");
	timeout.waits.commitWake(timeout.tid, null);

}

@("A passed deadline preserves the last result and does not launch a probe")
unittest
{
	import ae.net.asockets : socketManager;
	foreach (scheduled; [false, true])
	{
		auto f = new ConditionWaitFixture;
		const started = stdTimeToUnixMillis(Clock.currStdTime) - 2_000;
		f.persistence.insertConditionWait(f.tid, "marker", "exit 1", 60, Nullable!long(1), started);
		auto previous = ConditionCheck(outcome: ConditionCheckOutcome.unmet, finished_at: started,
			exit_code: 1, output: "previous result");
		f.persistence.recordConditionCheck(f.tid, started, 1, 0, toJson(previous));
		f.waits.restore();
		if (scheduled)
			f.waits.schedule(f.tid);
		else
			assert(f.waits.checkNow(f.tid) is null);
		socketManager.loop();
		assert(f.woke == "timeout marker previous result" && f.launches == 0);
		f.waits.commitWake(f.tid, null);
	}
}

@("Message wake and shutdown cancel and reap their live probes before the check timeout")
unittest
{
	import ae.net.asockets : socketManager;
	import ae.sys.timing : setInterval;
	import std.file : exists;
	import std.path : buildPath;
	import cydo.foundation.testing : drainNextTicks, TestDir;

	foreach (shutdown; [false, true])
	{
		auto f = new ConditionWaitFixture;
		auto scratch = TestDir("condition-wait-reap");
		auto ready = buildPath(scratch.path, "ready");
		f.enter("touch '" ~ ready ~ "'; sleep 1000");
		assert(f.waits.checkNow(f.tid) is null);
		drainNextTicks();
		auto probe = f.waits.probes[f.tid].probe;
		assert(probe !is null);
		bool cancelled;
		auto watchdog = setTimeout({ assert(false, "Cancelled probe did not reap"); }, 10.seconds);
		TimerTask observe;
		observe = setInterval({
			if (!cancelled && exists(ready))
			{
				assert(!probe.reaped);
				if (shutdown)
					f.waits.shutdown();
				else
					f.waits.beginWake(f.tid, WakeOrigin.message, "notice");
				cancelled = true;
			}
			if (cancelled && probe.reaped)
			{
				observe.cancel();
				watchdog.cancel();
			}
		}, 10.msecs);
		socketManager.loop();
		assert(cancelled && probe.reaped && f.waits.probes.length == 0 && f.waits.timers.length == 0);
		assert(f.woke is null);
		if (!shutdown)
			f.waits.commitWake(f.tid, null);
	}
}

@("Restarting during a provisional wake restores the waiting row and resumes polling")
unittest
{
	auto f = new ConditionWaitFixture;
	f.enter("exit 1", 90);
	auto before = f.persistence.loadConditionWaits()[0];
	f.waits.beginWake(f.tid, WakeOrigin.message, "notice");
	assert(f.waits.waking(f.tid) && f.task.status == TaskStatus.sleeping);
	assert(f.persistence.loadTasks()[0].status == "sleeping");
	assert(f.persistence.loadConditionWaits()[0] == before);
	assert(f.waits.timers.length == 0);

	f.task.conditionWait = Nullable!ConditionWaitState.init;
	auto restored = new ConditionWaits(f.waits.host, (long) => 0);
	restored.restore();
	assert(!restored.waking(f.tid) && f.task.status == TaskStatus.sleeping);
	assert(f.task.conditionWait.get.startedAt == before.startedAt);
	restored.schedule(f.tid, true);
	assert(restored.timers.length == 1 && !f.task.conditionWait.get.nextCheckAt.isNull);
	restored.shutdown();
}

@("A condition check reserves its slot while launch acquisition is pending")
unittest
{
	auto pending = new Promise!LaunchLease;
	auto f = new ConditionWaitFixture(pending);
	f.enter("exit 1");
	scope (exit) f.waits.shutdown();
	assert(f.waits.checkNow(f.tid) is null);
	assert(f.waits.checkNow(f.tid) == "A check is already running");
	assert(f.launches == 1 && f.task.conditionWait.get.checking);
}

@("Cancelling a pending condition check releases its late launch once without recording a check")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import std.file : exists, write;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import std.path : buildPath;
	import cydo.agent.process : DiagnosticTestLogger;
	import cydo.foundation.testing : drainNextTicks, TestDir;

	auto scratch = TestDir("condition-wait-late-launch");
	auto temp = buildPath(scratch.path, "launch-temp");
	auto log = new DiagnosticTestLogger(LogLevel.warning);
	auto previousLog = stdThreadLocalLog;
	stdThreadLocalLog = log;
	scope (exit) stdThreadLocalLog = previousLog;

	foreach (cancel; ["suspend", "forget", "shutdown"])
	{
		auto pending = new Promise!LaunchLease;
		auto f = new ConditionWaitFixture(pending);
		f.enter("exit 0");
		auto before = f.persistence.loadConditionWaits()[0];
		assert(f.waits.checkNow(f.tid) is null);
		auto slot = f.waits.probes[f.tid];
		switch (cancel)
		{
			case "suspend": f.waits.suspend(f.tid); break;
			case "forget": f.waits.forget(f.tid); break;
			case "shutdown": f.waits.shutdown(); break;
			default: assert(false);
		}

		write(temp, "");
		ProcessLaunch processLaunch;
		auto owner = processLaunch.ownArtifacts();
		processLaunch.artifacts.adopt(temp);
		auto launch = processLaunch.hold();
		owner.release();
		assert(exists(temp), cancel);
		pending.fulfill(launch);
		drainNextTicks();
		assert(slot.probe is null && f.woke is null, cancel);
		assert(!exists(temp) && log.messages.length == 0, cancel);
		assertThrown!AssertError(launch.release());
		assert(f.persistence.loadConditionWaits()[0] == before, cancel);
	}
}

@("A rejected condition launch acquisition records an error check")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto pending = new Promise!LaunchLease;
	auto f = new ConditionWaitFixture(pending);
	f.enter("exit 1");
	scope (exit) f.waits.shutdown();
	assert(f.waits.checkNow(f.tid) is null);
	pending.reject(new Exception("Git probe failed"));
	drainNextTicks();

	auto state = f.task.conditionWait.get;
	assert(!state.checking && state.checkCount == 1 && state.consecutiveErrors == 1);
	auto check = state.lastCheck.get;
	assert(check.outcome == ConditionCheckOutcome.error && check.exit_code == -1);
	assert(check.launch_error == "Git probe failed");
	assert(jsonParse!ConditionCheck(f.persistence.loadConditionWaits()[0].lastCheckJson) == check);
}

@("A condition wait whose deadline passes during launch acquisition wakes with timeout")
unittest
{
	import ae.net.asockets : socketManager;
	import std.file : exists, write;
	import std.path : buildPath;
	import cydo.foundation.testing : TestDir;

	auto pending = new Promise!LaunchLease;
	auto f = new ConditionWaitFixture(pending);
	auto scratch = TestDir("condition-wait-expired-launch");
	auto temp = buildPath(scratch.path, "launch-temp");
	write(temp, "");
	ProcessLaunch processLaunch;
	auto launch = processLaunch.ownArtifacts();
	processLaunch.artifacts.adopt(temp);

	f.enter("exit 0", 1);
	assert(f.waits.checkNow(f.tid) is null);
	auto slot = f.waits.probes[f.tid];
	auto deliver = setTimeout({ pending.fulfill(launch); }, 1.seconds);
	scope (exit)
	{
		if (deliver.isWaiting())
			deliver.cancel();
		f.waits.shutdown();
	}
	socketManager.loop();
	assert(f.woke == "timeout marker " && slot.probe is null && !exists(temp));
	assert(f.persistence.loadConditionWaits()[0].checkCount == 0);
	f.waits.commitWake(f.tid, null);
	assert(f.task.status == TaskStatus.active && f.persistence.loadConditionWaits().length == 0);
}

@("Cancelling preflight during acquisition fulfils the cancellation before the launch arrives")
unittest
{
	import std.file : exists, write;
	import std.path : buildPath;
	import cydo.foundation.testing : drainNextTicks, TestDir;

	auto pending = new Promise!LaunchLease;
	auto f = new ConditionWaitFixture(pending);
	auto cancellation = new ToolCallCancellation;
	auto result = f.waits.preflight(f.tid, "exit 0", cancellation);
	auto slot = f.waits.probes[f.tid];
	Nullable!ConditionCheck check;
	result.then((ConditionCheck completed) { check = completed; }).ignoreResult();

	cancellation.cancel();
	drainNextTicks();
	assert(check.get.outcome == ConditionCheckOutcome.error);
	assert(check.get.launch_error == "cancelled by the agent");

	auto scratch = TestDir("condition-preflight-late-launch");
	auto temp = buildPath(scratch.path, "launch-temp");
	write(temp, "");
	ProcessLaunch processLaunch;
	auto launch = processLaunch.ownArtifacts();
	processLaunch.artifacts.adopt(temp);
	pending.fulfill(launch);
	drainNextTicks();
	assert(slot.probe is null && !exists(temp));
}
