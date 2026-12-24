module cydo.workflow.worktree_lock;

debug version = WorktreeLockChecking;
else version (unittest) version = WorktreeLockChecking;

import core.time : MonoTime;
import std.logger : infof;

import cydo.domain.tasks.model : CatalogObserver, TaskData;

int lockKey(const TaskData* task) pure
{
	if (task.worktreeTid > 0)
		return task.worktreeTid;
	return task.parentTid == 0 ? task.tid : 0;
}

@("Worktree FIFO passes a blocked holder only after its admitted native call settles")
unittest
{
	LockTaskState[int] states;
	foreach (tid; 1 .. 5)
		states[tid] = LockTaskState(key: 99, writer: true, cause: "native");
	void delegate()[] nextTicks;
	int[] changed, granted, cancelled;
	auto lock = new WorktreeLock(WorktreeLockHost(
		state: tid => states[tid],
		tasksForKey: (int key) => [1, 2, 3, 4],
		onNextTick: (void delegate() fn) { nextTicks ~= fn; },
		unadmitted: (int, int, int, string) {},
		queueChanged: (int tid) { changed ~= tid; },
	));
	void drain()
	{
		while (nextTicks.length)
		{
			auto tick = nextTicks[0];
			nextTicks = nextTicks[1 .. $];
			tick();
		}
	}
	states[1].working = true;
	lock.acquire(1, AdmissionOrigin.child, { granted ~= 1; }, { assert(false); });
	states[1].admittedCall = true;
	lock.acquire(2, AdmissionOrigin.toolGate, { assert(false); }, { cancelled ~= 2; });
	lock.acquire(2, AdmissionOrigin.delivery, {
		granted ~= 2;
		states[2].working = true;
	}, { assert(false); });
	lock.acquire(3, AdmissionOrigin.child, {
		granted ~= 3;
		states[3].working = true;
	}, { assert(false); });
	states[4].working = true;
	states[1].waitingCarrier = true;
	lock.cancelHeldTools(2, "interrupt");
	drain();
	assert(granted == [1] && cancelled == [2] && changed == [2, 3]);
	assert(lock.holder(99) == 1 && lock.queued(2) && lock.queued(3));
	states[1].admittedCall = false;
	lock.schedule(99);
	drain();
	assert(granted == [1, 2] && changed == [2, 3, 2] && lock.holder(99) == 2);
	states[2].working = false;
	lock.schedule(99);
	drain();
	assert(granted == [1, 2, 3] && changed == [2, 3, 2, 3] && lock.holder(99) == 3);
	states[3].working = false;
	lock.schedule(99);
	drain();
	assert(lock.holder(99) == 4);
}

bool writesWorktree(const TaskData* task, bool readOnly) pure
{
	const key = lockKey(task);
	return key > 0 && !task.resource.isVirtual && writesCheckout(readOnly, key == task.tid);
}

@("Every queued worktree action survives pause and runs once when eligible")
unittest
{
	import std.traits : EnumMembers;
	LockTaskState[int] states = [
		1: LockTaskState(key: 99, writer: true, working: true),
		2: LockTaskState(key: 99, writer: true),
		3: LockTaskState(key: 99, writer: true),
	];
	void delegate()[] ticks;
	auto lock = new WorktreeLock(WorktreeLockHost(tid => states[tid],
		(int) => [1, 2, 3], (void delegate() tick) { ticks ~= tick; },
		(int, int, int, string) {}, (int) {}));
	void drain()
	{
		while (ticks.length)
		{
			auto tick = ticks[0];
			ticks = ticks[1 .. $];
			tick();
		}
	}
	lock.acquire(1, AdmissionOrigin.child, () {}, { assert(false); });
	size_t ran;
	foreach (origin; EnumMembers!AdmissionOrigin)
		lock.acquire(2, origin, { ++ran; }, { assert(false); });
	lock.acquire(3, AdmissionOrigin.child, { states[3].working = true; }, { assert(false); });
	states[2].pausedUnmapped = true;
	states[1].working = false;
	drain();
	assert(ran == 0 && lock.holder(99) == 3 && lock.queued(2));
	states[2].pausedUnmapped = false;
	states[3].working = false;
	lock.schedule(99);
	drain();
	assert(ran == EnumMembers!AdmissionOrigin.length && !lock.queued(2));
}

@("Eligible queued writers take priority over adoption after non-writer callbacks")
unittest
{
	LockTaskState[int] states;
	foreach (tid; 1 .. 8)
		states[tid] = LockTaskState(key: 99, writer: true);
	void delegate()[] ticks;
	auto lock = new WorktreeLock(WorktreeLockHost(tid => states[tid],
		(int) => [1, 2, 3, 4, 5, 6, 7], (void delegate() tick) { ticks ~= tick; },
		(int, int, int, string) {}, (int) {}));
	states[1].working = true;
	lock.acquire(1, AdmissionOrigin.child, () {}, { assert(false); });
	int[] ran;
	lock.acquire(2, AdmissionOrigin.child, {
		ran ~= 2;
		lock.cancel(7, "test callback");
	}, { assert(false); });
	lock.acquire(7, AdmissionOrigin.child, { assert(false); }, { ran ~= 7; });
	lock.acquire(3, AdmissionOrigin.child, { assert(false); }, { assert(false); });
	lock.acquire(4, AdmissionOrigin.child, { ran ~= 4; }, { assert(false); });
	lock.acquire(5, AdmissionOrigin.child, {
		ran ~= 5;
		states[5].working = true;
	}, { assert(false); });
	states[2].writer = false;
	states[3].pausedUnmapped = true;
	states[4].writer = false;
	states[6].working = true;
	states[1].working = false;
	ticks[0]();
	assert(ran == [2, 7, 4, 5] && lock.holder(99) == 5 && lock.queued(3));
}

@("Restart seeds a shared worktree with its earliest sleeping writer")
unittest
{
	LockTaskState[int] states = [
		1: LockTaskState(key: 99, writer: true, working: true, waitStartedAt: 20),
		2: LockTaskState(key: 99, writer: true, pausedUnmapped: true, working: true, waitStartedAt: 10),
	];
	auto lock = new WorktreeLock(WorktreeLockHost(tid => states[tid],
		(int) => [1, 2], (void delegate()) {}, (int, int, int, string) {}, (int) {}));
	lock.rebuildLocks([1, 2]);
	assert(lock.holder(99) == 2 && !lock.queued(1));
}

bool writesCheckout(bool readOnly, bool ownsCheckout) pure
{
	return !readOnly || ownsCheckout;
}

bool sharesKey(const TaskData* first, const TaskData* second) pure
{
	const key = lockKey(first);
	return key > 0 && key == lockKey(second);
}

enum AdmissionOrigin : string
{
	child = "child",
	singleton = "singleton",
	continuation = "continuation",
	successor = "successor",
	delivery = "delivery",
	pump = "pump",
	toolGate = "tool-gate",
	restart = "restart",
	oom = "oom",
	wait = "wait",
	diskCleanup = "disk-cleanup",
	gateRetry = "gate-retry",
	endChecks = "end-checks",
	exitChecks = "exit-checks",
	reminder = "reminder",
	launch = "launch",
}

struct LockTaskState
{
	int key;
	bool writer, pausedUnmapped, waitingCarrier, admittedCall, working;
	bool pendingClose; // keeps a grant but takes none
	string cause;
	long waitStartedAt; // nonzero while the task sleeps

	bool blocked() const
	{
		return waitingCarrier && !admittedCall;
	}

	bool active() const
	{
		return writer && (working || pendingClose) && !blocked;
	}

	/// An admitted native call can still write after the task's mode changed.
	bool holds() const { return active || admittedCall; }

	string releaseReason() const
	{
		if (!writer) return "mode";
		if (blocked) return "blocked";
		return "idle";
	}
}

/// Sweeps the changed task's worktree and passes the change on.
final class WorktreeLockObserver : CatalogObserver
{
	private void delegate(int tid) sweep_;
	private CatalogObserver next_;

	this(void delegate(int tid) sweep, CatalogObserver next)
	{
		sweep_ = sweep;
		next_ = next;
	}

	override void taskChanged(int tid)
	{
		sweep_(tid);
		next_.taskChanged(tid);
	}
}

/// The end of an observer chain whose catalog has no subscriber.
version (unittest) final class UnpublishedCatalog : CatalogObserver
{
	override void taskChanged(int tid) {}
}

struct WorktreeLockHost
{
	LockTaskState delegate(int) state;
	int[] delegate(int key) tasksForKey;
	void delegate(void delegate()) onNextTick;
	void delegate(int tid, int key, int holder, string cause) unadmitted;
	void delegate(int tid) queueChanged;
}

final class WorktreeLock
{
	private struct Admission
	{
		AdmissionOrigin origin;
		void delegate() onGrant;
		void delegate() onCancel;
		MonoTime queuedAt;
	}

	private struct Entry
	{
		int tid;
		Admission[] admissions;
	}

	private struct Lock
	{
		int holder;
		MonoTime grantedAt;
		Entry[] queue;
	}

	private WorktreeLockHost host_;
	private Lock[int] locks_;
	private int[int] queuedKeys_;
	private bool[int] scheduled_;
	private bool sweeping_;
	private bool[int] queueChanges_;

	this(WorktreeLockHost host)
	{
		host_ = host;
	}

	int holder(int key) const
	{
		auto lock = key in locks_;
		return lock is null ? 0 : lock.holder;
	}

	void acquire(int tid, AdmissionOrigin origin, void delegate() onGrant, void delegate() onCancel)
	{
		auto state = host_.state(tid);
		if (!state.pausedUnmapped && (!state.writer || holder(state.key) == tid))
		{
			onGrant();
			return;
		}

		auto lock = &locks_.require(state.key);
		auto admission = Admission(origin, onGrant, onCancel, MonoTime.currTime);
		if (!state.pausedUnmapped && !lock.holder && !lock.queue.length)
			grant(state.key, lock, Entry(tid, [admission]));
		else
		{
			foreach (ref entry; lock.queue)
				if (entry.tid == tid)
				{
					entry.admissions ~= admission;
					return;
				}
			queuedKeys_[tid] = state.key;
			lock.queue ~= Entry(tid, [admission]);
			infof("worktree-lock queue k=%d tid=%d origin=%s depth=%d",
				state.key, tid, cast(string) origin, lock.queue.length);
			changedQueue(tid);
		}
		schedule(state.key);
	}

	void cancel(int tid, string reason, void delegate() request = null)
	{
		auto queued = tid in queuedKeys_;
		if (queued is null)
			return;
		auto key = *queued;
		auto lock = stateLock(key);
		foreach (i, ref entry; lock.queue)
			if (entry.tid == tid)
			{
				if (request !is null)
				{
					foreach (j, ref admission; entry.admissions)
						if (admission.onCancel == request)
						{
							auto removed = admission;
							entry.admissions = entry.admissions[0 .. j] ~ entry.admissions[j + 1 .. $];
							if (!entry.admissions.length)
							{
								queuedKeys_.remove(tid);
								lock.queue = lock.queue[0 .. i] ~ lock.queue[i + 1 .. $];
								changedQueue(tid);
							}
							drop(key, Entry(tid, [removed]), reason);
							schedule(key);
							return;
						}
					return;
				}
				queuedKeys_.remove(tid);
				auto removed = entry;
				lock.queue = lock.queue[0 .. i] ~ lock.queue[i + 1 .. $];
				changedQueue(tid);
				drop(key, removed, reason);
				schedule(key);
				return;
			}
		assert(false, "Queued worktree admission missing");
	}

	void cancel(int tid, AdmissionOrigin origin, string reason)
	{
		if (auto key = tid in queuedKeys_)
			foreach (ref entry; stateLock(*key).queue)
				if (entry.tid == tid)
					foreach (admission; entry.admissions)
						if (admission.origin == origin)
						{
							cancel(tid, reason, admission.onCancel);
							return;
						}
	}

	void rebuildLocks(int[] tids)
	{
		import std.algorithm : sort;

		foreach (tid; tids.dup.sort!((a, b) => host_.state(a).waitStartedAt < host_.state(b).waitStartedAt))
		{
			auto state = host_.state(tid);
			if (state.writer && state.waitStartedAt && !holder(state.key))
				grant(state.key, &locks_.require(state.key),
					Entry(tid, [Admission(AdmissionOrigin.wait, () {}, () {}, MonoTime.currTime)]));
		}
	}

	bool tracks(int key) const { return (key in locks_) !is null; }

	bool queued(int tid) const { return (tid in queuedKeys_) !is null; }

	bool queued(int tid, AdmissionOrigin origin)
	{
		import std.algorithm : any;

		if (auto key = tid in queuedKeys_)
			foreach (ref entry; stateLock(*key).queue)
				if (entry.tid == tid)
					return entry.admissions.any!(admission => admission.origin == origin);
		return false;
	}

	void cancelHeldTools(int tid, string reason)
	{
		auto key = tid in queuedKeys_;
		if (key is null)
			return;
		foreach (ref entry; stateLock(*key).queue)
			if (entry.tid == tid)
			{
				foreach (admission; entry.admissions)
					if (admission.origin == AdmissionOrigin.toolGate)
						cancel(tid, reason, admission.onCancel);
				return;
			}
		assert(false, "Queued worktree admission missing");
	}

	void schedule(int key)
	{
		if (key in scheduled_)
			return;
		scheduled_[key] = true;
		host_.onNextTick({
			version (WorktreeLockChecking)
				checkQuiet();
			scheduled_.remove(key);
			sweep(key);
		});
	}

	/// A lock without a scheduled sweep must have nothing for one to do.
	/// Otherwise a change to one of its inputs notified nobody.
	version (WorktreeLockChecking) void checkQuiet()
	{
		import std.format : format;

		foreach (key, ref lock; locks_)
		{
			if (key in scheduled_)
				continue;
			if (lock.holder)
				assert(host_.state(lock.holder).holds,
					format!"Worktree %s stays with idle task %s"(key, lock.holder));
			else
				foreach (ref entry; lock.queue)
					assert(host_.state(entry.tid).pausedUnmapped,
						format!"Worktree %s is free but task %s still waits"(key, entry.tid));
		}
	}

	private Lock* stateLock(int key)
	{
		auto lock = key in locks_;
		assert(lock !is null);
		return lock;
	}

	private void sweep(int key)
	{
		import std.algorithm : countUntil;

		assert(!sweeping_);
		sweeping_ = true;
		scope (exit)
		{
			sweeping_ = false;
			auto changed = queueChanges_.keys;
			queueChanges_ = null;
			foreach (tid; changed)
				host_.queueChanged(tid);
		}
		auto lock = &locks_.require(key);
		if (lock.holder)
		{
			auto state = host_.state(lock.holder);
			if (!state.holds)
			{
				infof("worktree-lock release k=%d tid=%d held_ms=%d reason=%s",
					key, lock.holder, (MonoTime.currTime - lock.grantedAt).total!"msecs",
					state.releaseReason);
				lock.holder = 0;
			}
		}

		// Exhaust eligible queue entries before considering adoption. Start
		// each search afresh because callbacks can change the queue.
		while (true)
		{
			auto index = lock.queue.countUntil!((queued) {
				auto state = host_.state(queued.tid);
				return !state.pausedUnmapped
					&& (!state.writer || !lock.holder || lock.holder == queued.tid);
			});
			if (index < 0)
				break;
			auto entry = lock.queue[index];
			lock.queue = lock.queue[0 .. index] ~ lock.queue[index + 1 .. $];
			queuedKeys_.remove(entry.tid);
			changedQueue(entry.tid);
			schedule(key);
			if (!lock.holder && host_.state(entry.tid).writer)
			{
				grant(key, lock, entry);
				break;
			}
			foreach (admission; entry.admissions)
				admission.onGrant();
		}

		foreach (tid; host_.tasksForKey(key))
		{
			auto state = host_.state(tid);
			if (!state.active || state.pendingClose || tid == lock.holder)
				continue;
			if (!lock.holder)
			{
				lock.holder = tid;
				lock.grantedAt = MonoTime.currTime;
				infof("worktree-lock adopt k=%d tid=%d cause=%s", key, tid, state.cause);
			}
			else
				host_.unadmitted(tid, key, lock.holder, state.cause);
		}
		if (!lock.holder && !lock.queue.length)
			locks_.remove(key);
	}

	private void changedQueue(int tid)
	{
		if (sweeping_)
			queueChanges_[tid] = true;
		else
			host_.queueChanged(tid);
	}

	private void grant(int key, Lock* lock, Entry entry)
	{
		lock.holder = entry.tid;
		lock.grantedAt = MonoTime.currTime;
		foreach (admission; entry.admissions)
		{
			infof("worktree-lock grant k=%d tid=%d origin=%s waited_ms=%d",
				key, entry.tid, cast(string) admission.origin, (lock.grantedAt - admission.queuedAt).total!"msecs");
			admission.onGrant();
		}
	}

	private static void drop(int key, Entry entry, string reason)
	{
		foreach (admission; entry.admissions)
		{
			infof("worktree-lock drop k=%d tid=%d origin=%s reason=%s",
				key, entry.tid, cast(string) admission.origin, reason);
			admission.onCancel();
		}
	}
}
