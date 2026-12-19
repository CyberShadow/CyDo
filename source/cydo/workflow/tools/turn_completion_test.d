module cydo.workflow.tools.turn_completion_test;

version (unittest):

import std.algorithm.searching : canFind;

import std.typecons : Tuple;

import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.domain.tasks.model : CatalogObserver, TaskData, TaskTable, TurnResult;
import cydo.domain.tasks.yield_gate : NaggedYieldGates, YieldGate;
import cydo.protocol : TaskStatus;
import cydo.workflow.tools.backend : WorkflowToolsBackend, WorkflowToolsHost, makeTestWorkflowToolsBackend;

private final class TurnCompletionFixture : CatalogObserver
{
	TaskTable tasks;
	@property ref TaskData task() { return tasks[5]; }
	WorkflowToolsBackend backend;
	bool singleton;
	bool[] persistedAttention;
	NaggedYieldGates[] persistedGates;
	NaggedYieldGates[] gatesBeforePersistence;
	Tuple!(bool, string)[] observedNotifications;

	this()
	{
		tasks[5] = TaskData(5, "local", "/tmp");
		tasks.bindObserver(this);
		task.status = TaskStatus.alive;
		backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: &getTask,
			isSingletonTask: (const TaskData* current) {
				assert(current is &tasks[5]);
				return singleton;
			},
			persistNeedsAttention: (int tid, bool value) {
				assert(tid == task.tid);
				persistedAttention ~= value;
			},
			persistYieldGatesNagged: (int tid, NaggedYieldGates value) {
				assert(tid == task.tid);
				gatesBeforePersistence ~= task.naggedYieldGates;
				persistedGates ~= value;
			},
			transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange notification) {
				assert(tid == task.tid && from.canFind(task.status));
				assert(notification == TaskNotificationChange.preserve);
				task.status = to;
			},
		));
	}

	override void taskChanged(int tid)
	{
		assert(tid == task.tid);
		observedNotifications ~= Tuple!(bool, string)(task.needsAttention, task.notificationBody);
	}

	private TaskData* getTask(int tid)
	{
		assert(tid == task.tid);
		return &tasks[5];
	}

	void complete()
	{
		backend.onTaskTurnCompletedAlive(task.tid);
	}
}

@("Turn completion publishes and persists attention with the appropriate notification")
unittest
{
	import std.array : join;
	import std.range : repeat;

	alias NotificationCase = Tuple!(string, "result", bool, "interrupted", bool, "failed", string, "expected");

	auto prefix = "é".repeat(200).join;
	foreach (testCase; [
		NotificationCase(prefix ~ " extra", true, true, prefix ~ "…"),
		NotificationCase("", true, false, "Turn interrupted"),
		NotificationCase("", false, true, "Turn failed"),
		NotificationCase("", false, false, "Awaiting input"),
	])
	{
		auto f = new TurnCompletionFixture;
		f.task.resultText = testCase.result;
		f.task.observeTurn();
		f.task.recordTurnResult(TurnResult(testCase.failed ? "agent failure" : ""), testCase.interrupted);
		f.complete();

		assert(f.task.notificationBody == testCase.expected, f.task.notificationBody);
		assert(f.task.needsAttention);
		assert(f.persistedAttention == [true]);
		assert(f.observedNotifications[$ - 1] == Tuple!(bool, string)(true, testCase.expected));
	}
}

@("Turn completion leaves singleton attention and its notification untouched")
unittest
{
	auto f = new TurnCompletionFixture;
	f.singleton = true;
	f.task.notificationBody = "Existing notification";
	f.task.resultText = "New result";
	f.complete();

	assert(!f.task.needsAttention);
	assert(f.task.notificationBody == "Existing notification");
	assert(f.persistedAttention.length == 0);
}

@("Turn completion transitions an active task to alive")
unittest
{
	auto f = new TurnCompletionFixture;
	f.task.status = TaskStatus.active;
	f.complete();

	assert(f.task.status == TaskStatus.alive);
}

@("Marking a yield gate preserves prior nags in memory and persistence")
unittest
{
	auto f = new TurnCompletionFixture;
	auto previous = NaggedYieldGates(YieldGate.outputs);
	f.task.naggedYieldGates = previous;
	f.backend.markYieldGateNagged(f.task.tid, YieldGate.worktreeBranch);

	auto expected = NaggedYieldGates(YieldGate.outputs | YieldGate.worktreeBranch);
	assert(f.task.naggedYieldGates == expected);
	assert(f.persistedGates == [expected]);
	assert(f.gatesBeforePersistence == [previous]);
}
