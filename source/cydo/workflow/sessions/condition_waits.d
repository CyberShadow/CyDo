module cydo.workflow.sessions.condition_waits;

version (unittest) import cydo.runtime.launch.types : testLaunch;
import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm : max, min;
import std.datetime : Clock;
import std.exception : enforce;
import std.format : format;
import std.random : uniform;
import std.typecons : Nullable;

import ae.sys.timing : TimerTask, setTimeout;
import ae.utils.promise : Promise, resolve;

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
import cydo.workflow.worktree_lock : AdmissionOrigin, WorktreeLock;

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
	string delegate() mcpSocketPath;
	void delegate(int, string) wakeFromConditionWait;
	string delegate(int, string[string]) renderWakeMessage;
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
	// Description of the wait a message woke the task from, until a message is
	// accepted. Outlives the wake, which agent activity can commit first.
	private string[int] owedNotices_;
	private WorktreeLock worktreeLock_;
	private void delegate(int) worktreeChanged_;
	private void delegate()[int] pendingWakes_;
	private TimerTask[int] timers;
	private final class ProbeSlot
	{
		ConditionProbe probe;
		bool blocking;
		void delegate() onCancel;
		/// Fulfilled once the command has been reaped and its launch released.
		Promise!void ended;

		this(bool blocking, void delegate() onCancel)
		{
			this.blocking = blocking;
			this.onCancel = onCancel;
			ended = new Promise!void;
		}
	}
	private ProbeSlot[int] probes;
	/// Cancelled commands which have not ended yet.
	private struct Retirement
	{
		size_t count;
		Promise!void blocking;
	}
	private Retirement[int] retiring;
	version (unittest) void delegate(void delegate()) reportCommandExitForTest;
	private long delegate(long) startupJitter;
	private enum attentionErrorStreak = 3;
	/// How long the first run of a blocking command may take before the wait is armed.
	private enum blockingGrace = 5.seconds;

	this(ConditionWaitsHost host, long delegate(long) startupJitter = null)
	{
		this.host = host;
		this.startupJitter = startupJitter is null
			? (long limit) => uniform!"[]"(0L, limit)
			: startupJitter;
	}

	void bindWorktreeLock(WorktreeLock lock, void delegate(int) changed)
	{
		assert(worktreeLock_ is null);
		worktreeLock_ = lock;
		worktreeChanged_ = changed;
	}

	bool commandRetiring(int tid) { return (tid in retiring) !is null; }

	private static long now()
	{
		return stdTimeToUnixMillis(Clock.currStdTime);
	}

	private static long deadline(const ref ConditionWaitState state)
	{
		return state.spec.timeoutSeconds.isNull ? long.max
			: state.startedAt + state.spec.timeoutSeconds.get * 1000;
	}

	ConditionWaitSpec clampSpec(string description, string command, long interval, long timeout,
		bool blocking)
	{
		auto config = &host.currentConfig().wait_until;
		auto effective = interval == 0 ? config.defaultInterval().total!"seconds"
			: max(interval, config.minInterval().total!"seconds");
		return ConditionWaitSpec(description, command, effective,
			timeout == 0 ? Nullable!long.init : Nullable!long(timeout), blocking);
	}

	/// A blocking run waits for the run it replaces to end, so the two never
	/// overlap. `scoped` is set for blocking waits.
	private void startProbe(int tid, string command, Nullable!Duration timeout, bool scoped,
		void delegate(ProbeResult) done, long deadlineAt = long.max,
		void delegate() onExpired = null, void delegate() onCancel = null)
	{
		assert(tid !in probes);
		auto slot = new ProbeSlot(scoped, onCancel);
		probes[tid] = slot;
		void start()
		{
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
				Nullable!MonoTime expires;
				if (!timeout.isNull)
					expires = sampled + timeout.get;
				if (deadlineAt != long.max)
				{
					const atDeadline = sampled + remaining.msecs;
					if (expires.isNull || atDeadline < expires.get)
						expires = atDeadline;
				}
				slot.probe = new ConditionProbe(launch.launch, command, host.mcpSocketPath(), scoped, expires,
					cast(size_t) host.currentConfig().wait_until.max_output_bytes, (ProbeResult result) {
						probes.remove(tid);
						done(result);
					}, () {
						launch.release();
						version (unittest)
							if (reportCommandExitForTest !is null)
							{
								reportCommandExitForTest(() => slot.ended.fulfill());
								return;
							}
						slot.ended.fulfill();
					});
			}, (Exception error) {
				if (probes.get(tid, null) !is slot)
					return;
				probes.remove(tid);
				done(ProbeResult(ConditionCheck(outcome: ConditionCheckOutcome.error,
					finished_at: now(), exit_code: -1, launch_error: error.msg)));
			}).ignoreResult();
		}
		if (auto previous = retiring.get(tid, Retirement.init).blocking)
			previous.then(() {
				// Pause, End or shutdown may have cancelled the restart.
				if (probes.get(tid, null) is slot)
					start();
			}).ignoreResult();
		else
			start();
	}

	version (unittest) void delegate() preflightFulfilledForTest;

	/// Returns null when another check already owns the task's probe slot.
	/// A blocking command that outlives its grace period is killed and reported unmet.
	Promise!ConditionCheck preflight(int tid, const ref ConditionWaitSpec spec,
		ToolCallCancellation cancellation)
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
		const blocking = spec.blocking;
		startProbe(tid, spec.command,
			Nullable!Duration(blocking ? blockingGrace : host.currentConfig().wait_until.checkTimeout()),
			blocking, (ProbeResult probeResult) {
				settled = true;
				auto check = probeResult.check;
				if (blocking && check.timed_out)
					check.outcome = ConditionCheckOutcome.unmet;
				result.fulfill(check);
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
		owedNotices_.remove(tid);
		auto started = now();
		host.persistence.insertConditionWait(tid, spec.description, spec.command,
			spec.intervalSeconds, spec.timeoutSeconds, started, spec.blocking);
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
				ConditionWaitSpec(row.description, row.command, row.intervalSeconds, row.timeoutSeconds,
					row.blocking),
				row.startedAt, row.lastCheckAt, Nullable!long.init, Nullable!long.init, row.checkCount,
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

	/// A blocking command starts at once, except after a check of it has just finished.
	void schedule(int tid, bool startupJitter = false, bool afterCheck = false)
	{
		auto task = host.getTask(tid);
		if (task.status != TaskStatus.sleeping || task.paused || tid in probes
			|| waking(tid) || tid in pendingWakes_ || host.shuttingDown())
			return;
		ConditionWaitState state = task.conditionWait.get();
		if (!state.lastCheck.isNull && state.lastCheck.get.outcome == ConditionCheckOutcome.met)
		{
			finishWait(tid, "met");
			return;
		}
		auto current = now();
		auto interval = state.spec.intervalSeconds * 1000;
		auto next = state.spec.blocking && !afterCheck ? current
			: max(current, state.lastCheckAt.isNull ? state.startedAt + interval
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
			{
				slot.probe.cancel();
				auto retirement = &retiring.require(tid);
				const first = retirement.count++ == 0;
				if (slot.blocking)
					retirement.blocking = slot.ended;
				if (first && worktreeChanged_ !is null)
					worktreeChanged_(tid);
				slot.ended.then(() {
					auto current = tid in retiring;
					assert(current !is null && current.count > 0);
					if (current.blocking is slot.ended)
						current.blocking = null;
					if (--current.count == 0)
					{
						retiring.remove(tid);
						assert(host.getTask(tid) !is null, "A retiring condition command must have a task");
						if (worktreeChanged_ !is null)
							worktreeChanged_(tid);
					}
				}).ignoreResult();
			}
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
			state.checkingSince.nullify();
			task.conditionWait = Nullable!ConditionWaitState(state);
		}
	}

	void onSleepEnded(int tid)
	{
		forget(tid);
	}

	void forget(int tid)
	{
		cancelPendingWake(tid);
		wakes_.remove(tid);
		owedNotices_.remove(tid);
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
		if (waking(tid) || tid in pendingWakes_ || (task.processQueue !is null && task.processQueue.alivePending))
			return "The task is already waking";
		if (task.paused)
			return "Task is paused";
		if (tid in probes)
		{
			if (!task.conditionWait.get.spec.blocking)
				return "A check is already running";
			cancelProbe(tid);
		}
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
		state.checkingSince = now();
		task.conditionWait = Nullable!ConditionWaitState(state);
		auto timeout = state.spec.blocking ? Nullable!Duration.init
			: Nullable!Duration(host.currentConfig().wait_until.checkTimeout());
		startProbe(tid, state.spec.command, timeout, state.spec.blocking,
			(ProbeResult result) => recordCheck(tid, result.check), deadline(state),
			onExpired: () => finishWait(tid, "timeout"));
		host.catalogChanged(tid);
	}

	private void recordCheck(int tid, ConditionCheck check)
	{
		auto task = host.getTask(tid);
		ConditionWaitState state = task.conditionWait.get();
		state.checkingSince.nullify();
		if (check.outcome != ConditionCheckOutcome.met && now() >= deadline(state))
		{
			// The deadline is what ends a blocking command, so its output is the result.
			// It does not count as a check.
			if (state.spec.blocking)
			{
				state.lastCheckAt = check.finished_at;
				state.lastCheck = check;
				host.persistence.recordConditionCheck(tid, check.finished_at, state.checkCount,
					state.consecutiveErrors, toJson(check));
			}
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
		schedule(tid, afterCheck: true);
	}

	bool waking(int tid)
	{
		return (tid in wakes_) !is null;
	}

	/// Description of the wait that the next message cancels or has already woken
	/// the task from, or null if it owes no notice.
	string cancelledWait(int tid)
	{
		auto task = host.getTask(tid);
		if (task.hasPendingWait)
			return task.pendingContinuation.wait.description;
		return owedNotices_.get(tid, null);
	}

	/// An accepted message ends the wait, armed or woken.
	void messageAccepted(int tid)
	{
		host.getTask(tid).dropPendingWait();
		dropOwedNotice(tid);
	}

	void dropOwedNotice(int tid)
	{
		owedNotices_.remove(tid);
	}

	/// `text` is the wake message of a condition wake.
	void beginWake(int tid, WakeOrigin origin, string text = null)
	{
		assert(host.getTask(tid).status == TaskStatus.sleeping && !waking(tid));
		if (origin == WakeOrigin.message)
		{
			owedNotices_[tid] = host.getTask(tid).conditionWait.get.spec.description;
			cancelPendingWake(tid);
		}
		suspend(tid);
		wakes_[tid] = WakeAttempt(origin, text);
		host.catalogChanged(tid);
	}

	private void cancelPendingWake(int tid)
	{
		if (auto cancel = tid in pendingWakes_)
			worktreeLock_.cancel(tid, "wait-ended", *cancel);
	}

	void commitWake(int tid)
	{
		assert(waking(tid));
		const owed = owedNotices_.get(tid, null);
		// Ending the sleep forgets the wait, including the notice it still owes.
		host.applyTransition(tid, [TaskStatus.sleeping], TaskStatus.active, TaskNotificationChange.preserve);
		if (owed !is null)
			owedNotices_[tid] = owed;
		host.catalogChanged(tid);
	}

	void abandonWake(int tid)
	{
		auto attempt = wakes_[tid];
		wakes_.remove(tid);
		owedNotices_.remove(tid);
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
		void wake()
		{
			pendingWakes_.remove(tid);
			auto task = host.getTask(tid);
			if (task is null || task.status != TaskStatus.sleeping || waking(tid) || host.shuttingDown())
				return;
			beginWake(tid, WakeOrigin.condition, body);
			host.wakeFromConditionWait(tid, body);
		}
		if (worktreeLock_ is null)
		{
			wake();
			return;
		}
		suspend(tid);
		void cancel() { pendingWakes_.remove(tid); }
		pendingWakes_[tid] = &cancel;
		// A sleeping holder reenters synchronously. A sleeper that never
		// held the worktree must acquire it before marking a wake.
		worktreeLock_.acquire(tid, AdmissionOrigin.wait, &wake, &cancel);
	}

	private string renderNotice(int tid, const ref ConditionWaitState state, string reason)
	{
		auto output = state.lastCheck.isNull ? "" : state.lastCheck.get.output;
		return host.renderWakeMessage(tid, [
			"reason": reason,
			"blocking": state.spec.blocking ? "yes" : "",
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
	long jitterLimit;
	void delegate() publish;
	void delegate() onAcquire;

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
				if (onAcquire !is null)
					onAcquire();
				if (pending !is null)
					return pending;
				return resolve(testLaunch());
			},
			mcpSocketPath: () => "/test/mcp.sock",
			wakeFromConditionWait: (int id, string body) {
				assert(id == tid && task.status == TaskStatus.sleeping && !task.conditionWait.isNull);
				woke = body;
			},
			renderWakeMessage: (id, vars) => vars["reason"] ~ " " ~ vars["description"] ~ " " ~ vars["output"],
			parkMailbox: (int id) {},
			pump: (int id) { pumped = true; return false; },
			shuttingDown: () => false,
		), (long limit) { jitterLimit = limit; return limit; });
		lifecycle.onSleepEnded = &waits.onSleepEnded;
	}

	void enter(string command, long timeout = 0, bool blocking = false, long interval = 60)
	{
		auto spec = waits.clampSpec("marker", command, interval, timeout, blocking);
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
	f.waits.beginWake(f.tid, WakeOrigin.message);
	assert(published == 2 && f.waits.waking(f.tid));
	f.waits.commitWake(f.tid);
	assert(published == 3);
}

@("Restored condition waits use bounded startup jitter and respect their deadline")
unittest
{
	import std.exception : assertThrown;

	auto f = new ConditionWaitFixture;
	assert(f.waits.checkNow(f.tid) == "Task is not waiting for a condition");
	auto started = stdTimeToUnixMillis(Clock.currStdTime);
	f.persistence.insertConditionWait(f.tid, "marker", "exit 1", 60, Nullable!long(90), started, false);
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
		if (f.task.status == TaskStatus.sleeping && !f.waits.waking(f.tid) && f.task.conditionWait.get.checkingSince.isNull)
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
	f.waits.commitWake(f.tid);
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
	timeout.waits.commitWake(timeout.tid);

}

@("A passed deadline preserves the last result and does not launch a probe")
unittest
{
	import ae.net.asockets : socketManager;
	foreach (scheduled; [false, true])
	{
		auto f = new ConditionWaitFixture;
		const started = stdTimeToUnixMillis(Clock.currStdTime) - 2_000;
		f.persistence.insertConditionWait(f.tid, "marker", "exit 1", 60, Nullable!long(1), started, false);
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
		f.waits.commitWake(f.tid);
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
					f.waits.beginWake(f.tid, WakeOrigin.message);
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
			f.waits.commitWake(f.tid);
	}
}

@("Restarting during a provisional wake restores the waiting row and resumes polling")
unittest
{
	auto f = new ConditionWaitFixture;
	f.enter("exit 1", 90);
	auto before = f.persistence.loadConditionWaits()[0];
	f.waits.beginWake(f.tid, WakeOrigin.message);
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
	assert(f.launches == 1 && !f.task.conditionWait.get.checkingSince.isNull);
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
		auto owner = testLaunch(files: [temp]);
		auto launch = owner.launch.hold();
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
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicks;

	auto pending = new Promise!LaunchLease;
	auto f = new ConditionWaitFixture(pending);
	f.enter("exit 1");
	scope (exit) f.waits.shutdown();
	assert(f.waits.checkNow(f.tid) is null);
	pending.reject(new Exception("Git probe failed"));
	drainNextTicks();

	auto state = f.task.conditionWait.get;
	assert(state.checkingSince.isNull && state.checkCount == 1 && state.consecutiveErrors == 1);
	auto check = state.lastCheck.get;
	assert(check.outcome == ConditionCheckOutcome.error && check.exit_code == -1);
	assert(check.launch_error == "Git probe failed");
	auto stored = f.persistence.loadConditionWaits()[0].lastCheckJson;
	assert(stored.canFind(`"output":""`), stored);
	assert(jsonParse!ConditionCheck(stored) == check);
	// Rows written before toJson wrote null strings as "" hold null.
	auto old = jsonParse!ConditionCheck(`{"outcome":"error","finished_at":1,"exit_code":-1,"output":null}`);
	assert(old.output.length == 0);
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
	auto launch = testLaunch(files: [temp]);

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
	f.waits.commitWake(f.tid);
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
	auto spec = f.waits.clampSpec("marker", "exit 0", 0, 0, false);
	auto result = f.waits.preflight(f.tid, spec, cancellation);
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
	auto launch = testLaunch(files: [temp]);
	pending.fulfill(launch);
	drainNextTicks();
	assert(slot.probe is null && !exists(temp));
}

version (unittest)
{
	/// Run the event loop until `ready` holds, then stop watching, run `observed`
	/// and drop the wait's probe.
	private void runUntil(ConditionWaitFixture f, bool delegate() ready, string what,
		void delegate() observed = null)
	{
		import ae.net.asockets : socketManager;
		import ae.sys.timing : setInterval;
		import cydo.foundation.testing : hangTimeout;

		TimerTask observe;
		auto watchdog = setTimeout({ assert(false, "Timed out waiting for " ~ what); }, hangTimeout);
		observe = setInterval({
			if (!ready())
				return;
			observe.cancel();
			watchdog.cancel();
			if (observed !is null)
				observed();
			f.waits.suspend(f.tid);
		}, 10.msecs);
		socketManager.loop();
		assert(ready(), what);
	}

	/// The process IDs that a command wrote with `echo $$ >> file`.
	private int[] loggedPids(string file)
	{
		import std.algorithm : map;
		import std.array : array;
		import std.conv : to;
		import std.file : exists, readText;
		import std.string : splitLines;

		return exists(file) ? readText(file).splitLines.map!(line => line.to!int).array : null;
	}

	private void waitForStopped(int pid)
	{
		import core.thread : Thread;
		import cydo.foundation.testing : fixtureProcessStopped, hangTimeout;

		const until = MonoTime.currTime + hangTimeout;
		while (!fixtureProcessStopped(pid))
		{
			assert(MonoTime.currTime < until, format("Process %s is still running", pid));
			Thread.sleep(10.msecs);
		}
	}
}

@("A blocking wait starts on entering sleep and again after a restore")
unittest
{
	auto f = new ConditionWaitFixture;
	f.enter("exit 0", 0, true, 3600);
	assert(f.task.conditionWait.get.nextCheckAt.get <= ConditionWaits.now());
	runUntil(f, () => f.woke !is null, "the blocking command to wake the task");
	assert(f.woke == "met marker ");

	auto restoredFixture = new ConditionWaitFixture;
	restoredFixture.enter("exit 1", 0, true, 3600);
	restoredFixture.waits.shutdown();
	restoredFixture.task.conditionWait = Nullable!ConditionWaitState.init;
	auto restored = new ConditionWaits(restoredFixture.waits.host, (long limit) => 0);
	restored.restore();
	assert(restored.host.getTask(restoredFixture.tid).conditionWait.get.spec.blocking);
	restored.schedule(restoredFixture.tid, true);
	assert(restoredFixture.task.conditionWait.get.nextCheckAt.get <= ConditionWaits.now());
	restored.shutdown();
}

@("A blocking condition wakes its sleeping holder synchronously ahead of queued writers")
unittest
{
	import cydo.workflow.worktree_lock : LockTaskState, WorktreeLockHost;
	import cydo.foundation.testing : drainNextTicks;

	auto launch = new Promise!LaunchLease;
	auto f = new ConditionWaitFixture(launch);
	const tid = f.tid;
	const peer = tid + 1;
	auto lock = new WorktreeLock(WorktreeLockHost(
		state: id => LockTaskState(key: tid, writer: true, working: id == tid,
			waitStartedAt: id == tid && !f.task.conditionWait.isNull
				? f.task.conditionWait.get.startedAt : 0),
		tasksForKey: (int) => [tid, peer].dup,
		onNextTick: (void delegate() fn) { import ae.net.asockets : onNextTick, socketManager; onNextTick(socketManager, fn); },
		queueChanged: (int) {},
		unadmitted: (int, int, int, string) {},
	));
	f.waits.bindWorktreeLock(lock, (int) { lock.schedule(tid); });
	f.publish = { lock.schedule(tid); };
	lock.acquire(tid, AdmissionOrigin.child, () {}, { assert(false); });
	f.enter("exit 0", 0, true, 3600);
	lock.acquire(peer, AdmissionOrigin.child, { assert(false, "Sleeper released its grant"); }, () {});
	drainNextTicks();
	assert(f.task.status == TaskStatus.sleeping && f.task.conditionWait.get.spec.blocking);
	assert(lock.holder(tid) == tid && lock.queued(peer));

	f.waits.recordCheck(tid, ConditionCheck(outcome: ConditionCheckOutcome.met,
		finished_at: ConditionWaits.now()));
	assert(f.woke == "met marker " && !lock.queued(tid) && lock.holder(tid) == tid);
	f.waits.commitWake(tid);
	lock.cancel(peer, "test complete");
	drainNextTicks();
	lock.checkQuiet();
}

@("A blocking command is retried after exit 1 or an error only after the interval")
unittest
{
	foreach (code; [1, 2])
	{
		auto f = new ConditionWaitFixture;
		f.enter(format("exit %s", code), 0, true, 3600);
		runUntil(f, () => !f.task.conditionWait.get.lastCheck.isNull, "the first run", {
			auto state = f.task.conditionWait.get;
			assert(state.checkCount == 1 && state.consecutiveErrors == (code == 2 ? 1 : 0));
			assert(state.checkingSince.isNull && f.waits.probes.length == 0);
			assert(f.waits.timers.length == 1);
			assert(state.nextCheckAt.get == state.lastCheckAt.get + 3_600_000);
		});
		assert(f.launches == 1);
	}
}

@("A blocking command outlives the check timeout")
unittest
{
	auto f = new ConditionWaitFixture;
	f.config.wait_until.check_timeout = typeof(f.config.wait_until.check_timeout)(1.seconds, true);
	f.enter("sleep 2", 0, true, 3600);
	runUntil(f, () => f.woke !is null, "the blocking command to finish");
	assert(f.woke == "met marker ");
}

@("The deadline kills a blocking command and the wake message shows its output")
unittest
{
	auto f = new ConditionWaitFixture;
	f.enter("printf blocked-output; sleep 1000", 1, true, 3600);
	runUntil(f, () => f.woke !is null, "the deadline");
	assert(f.woke == "timeout marker blocked-output", f.woke);
	auto row = f.persistence.loadConditionWaits()[0];
	assert(row.checkCount == 0 && jsonParse!ConditionCheck(row.lastCheckJson).output == "blocked-output");
}

@("Check now replaces a running blocking command")
unittest
{
	import std.file : exists;
	import std.path : buildPath;
	import cydo.foundation.testing : fixtureProcessStopped, TestDir;

	auto scratch = TestDir("condition-wait-replace");
	auto log = buildPath(scratch.path, "pids");
	auto f = new ConditionWaitFixture;
	scope (exit) f.waits.shutdown();
	f.enter(format("echo $$ >> '%s'; exec sleep 1000", log), 0, true, 3600);
	// The run being replaced is reaped before its replacement is launched.
	f.onAcquire = {
		foreach (pid; loggedPids(log))
			assert(!exists(format("/proc/%s", pid)), "The replaced command is still there");
	};

	import ae.net.asockets : socketManager;
	import ae.sys.timing : setInterval;
	import cydo.foundation.testing : hangTimeout;

	TimerTask observe;
	bool replaced;
	auto watchdog = setTimeout({ assert(false, "The command was not replaced"); }, hangTimeout);
	observe = setInterval({
		auto pids = loggedPids(log);
		if (!replaced && pids.length == 1)
		{
			assert(!fixtureProcessStopped(pids[0]));
			assert(f.waits.checkNow(f.tid) is null);
			replaced = true;
		}
		else if (pids.length == 2 && fixtureProcessStopped(pids[0]))
		{
			assert(!fixtureProcessStopped(pids[1]));
			assert(!f.task.conditionWait.get.checkingSince.isNull);
			assert(f.task.conditionWait.get.checkCount == 0 && f.task.conditionWait.get.lastCheck.isNull);
			observe.cancel();
			watchdog.cancel();
			f.waits.suspend(f.tid);
		}
	}, 10.msecs);
	socketManager.loop();
	assert(replaced && loggedPids(log).length == 2 && f.launches == 2);
	waitForStopped(loggedPids(log)[1]);
}

@("Pausing, ending or shutting down cancels the restart of a replaced blocking command")
unittest
{
	import ae.net.asockets : socketManager;
	import std.path : buildPath;
	import cydo.foundation.testing : TestDir;

	foreach (cancel; ["suspend", "forget", "shutdown"])
	{
		auto scratch = TestDir("condition-wait-cancel-restart");
		auto log = buildPath(scratch.path, "pids");
		auto f = new ConditionWaitFixture;
		f.enter(format("echo $$ >> '%s'; exec sleep 1000", log), 0, true, 3600);
		f.onAcquire = { assert(f.launches == 1, "A cancelled restart launched"); };
		runUntil(f, () => loggedPids(log).length == 1, "the first run", {
			assert(f.waits.checkNow(f.tid) is null);
			assert(f.launches == 1 && f.waits.probes.length == 1, "The restart did not wait");
			switch (cancel)
			{
				case "suspend": f.waits.suspend(f.tid); break;
				case "forget": f.waits.forget(f.tid); break;
				case "shutdown": f.waits.shutdown(); break;
				default: assert(false);
			}
		});
		assert(f.launches == 1 && f.waits.probes.length == 0 && f.waits.retiring.length == 0, cancel);
	}
}

@("A blocking preflight reports a running command unmet and kills its group")
unittest
{
	import ae.net.asockets : socketManager;
	import std.path : buildPath;
	import cydo.foundation.testing : TestDir;

	auto scratch = TestDir("condition-preflight-grace");
	auto log = buildPath(scratch.path, "pids");
	auto f = new ConditionWaitFixture;
	auto spec = f.waits.clampSpec("marker",
		format("echo $$ >> '%1$s'; sleep 1000 & echo $! >> '%1$s'; wait", log), 0, 0, true);
	Nullable!ConditionCheck check;
	f.waits.preflight(f.tid, spec, new ToolCallCancellation)
		.then((ConditionCheck completed) { check = completed; }).ignoreResult();
	socketManager.loop();
	assert(check.get.outcome == ConditionCheckOutcome.unmet && check.get.timed_out);
	auto pids = loggedPids(log);
	assert(pids.length == 2);
	foreach (pid; pids)
		waitForStopped(pid);
}

@("Cancelling the tool call during the grace period kills a blocking command")
unittest
{
	import ae.net.asockets : socketManager;
	import ae.sys.timing : setInterval;
	import std.path : buildPath;
	import cydo.foundation.testing : fixtureProcessStopped, TestDir;

	auto scratch = TestDir("condition-preflight-cancel");
	auto log = buildPath(scratch.path, "pids");
	auto f = new ConditionWaitFixture;
	auto spec = f.waits.clampSpec("marker", format("echo $$ >> '%s'; exec sleep 1000", log), 0, 0, true);
	auto cancellation = new ToolCallCancellation;
	Nullable!ConditionCheck check;
	f.waits.preflight(f.tid, spec, cancellation)
		.then((ConditionCheck completed) { check = completed; }).ignoreResult();
	TimerTask observe;
	observe = setInterval({
		auto pids = loggedPids(log);
		if (pids.length != 1)
			return;
		assert(!fixtureProcessStopped(pids[0]));
		observe.cancel();
		cancellation.cancel();
	}, 10.msecs);
	socketManager.loop();
	assert(check.get.launch_error == "cancelled by the agent");
	waitForStopped(loggedPids(log)[0]);
}

@("Shutting down a running blocking command records nothing")
unittest
{
	import std.file : write;
	import std.path : buildPath;
	import cydo.foundation.testing : fixtureProcessStopped, TestDir;

	auto scratch = TestDir("condition-wait-shutdown");
	auto marker = buildPath(scratch.path, "block");
	auto log = buildPath(scratch.path, "pids");
	auto f = new ConditionWaitFixture;
	f.enter(format("test -e '%s' || exit 2; echo $$ >> '%s'; exec sleep 1000", marker, log),
		0, true, 3600);
	runUntil(f, () => !f.task.conditionWait.get.lastCheck.isNull, "the failing run");
	auto before = f.persistence.loadConditionWaits()[0];
	assert(before.checkCount == 1 && before.consecutiveErrors == 1);

	write(marker, "");
	assert(f.waits.checkNow(f.tid) is null);
	runUntil(f, () => loggedPids(log).length == 1, "the blocking run", {
		assert(!fixtureProcessStopped(loggedPids(log)[0]));
		f.waits.shutdown();
		assert(f.waits.probes.length == 0 && f.task.conditionWait.get.checkingSince.isNull);
	});
	waitForStopped(loggedPids(log)[0]);
	assert(f.persistence.loadConditionWaits()[0] == before);
}

@("An armed wait owes its notice until it is entered as a new wait")
unittest
{
	auto f = new ConditionWaitFixture;
	scope (exit) f.waits.shutdown();
	assert(f.waits.cancelledWait(f.tid) is null);
	f.task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.waitUntil,
		null, null, null, f.waits.clampSpec("armed marker", "exit 1", 60, 0, false));
	assert(f.waits.cancelledWait(f.tid) == "armed marker");
	f.waits.enter(f.tid);
	assert(f.waits.cancelledWait(f.tid) is null);
}

@("A message wake owes its notice past the commit until a message is accepted")
unittest
{
	auto f = new ConditionWaitFixture;
	scope (exit) f.waits.shutdown();
	f.enter("exit 1");
	f.waits.beginWake(f.tid, WakeOrigin.message);
	assert(f.waits.cancelledWait(f.tid) == "marker");
	f.waits.commitWake(f.tid);
	assert(f.task.status == TaskStatus.active && f.waits.cancelledWait(f.tid) == "marker");
	f.waits.messageAccepted(f.tid);
	assert(f.waits.cancelledWait(f.tid) is null);
}

@("Abandoning, forgetting or replacing a wait drops the owed notice")
unittest
{
	foreach (end; ["abandon", "forget", "enter"])
	{
		auto f = new ConditionWaitFixture;
		scope (exit) f.waits.shutdown();
		f.enter("exit 1");
		f.waits.beginWake(f.tid, WakeOrigin.message);
		switch (end)
		{
			case "abandon":
				f.waits.abandonWake(f.tid);
				break;
			case "forget":
				f.waits.forget(f.tid);
				break;
			case "enter":
				f.waits.commitWake(f.tid);
				f.enter("exit 1");
				break;
			default:
				assert(false);
		}
		assert(f.waits.cancelledWait(f.tid) is null, end);
	}
}

@("A condition wake owes no cancellation notice")
unittest
{
	auto f = new ConditionWaitFixture;
	scope (exit) f.waits.shutdown();
	f.enter("exit 1");
	f.waits.beginWake(f.tid, WakeOrigin.condition, "wake body");
	assert(f.waits.cancelledWait(f.tid) is null);
	f.waits.commitWake(f.tid);
	assert(f.waits.cancelledWait(f.tid) is null);
}
