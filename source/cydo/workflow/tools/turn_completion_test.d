module cydo.workflow.tools.turn_completion_test;

version (unittest):

import std.algorithm.searching : canFind;
import std.typecons : Tuple;

import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.domain.tasks.model : TaskData, TurnResult;
import cydo.domain.tasks.yield_gate : NaggedYieldGates, YieldGate;
import cydo.protocol : TaskStatus;
import cydo.workflow.tasks.derived_text : DerivedTextJobsHost, makeTestDerivedTextJobs;
import cydo.workflow.tools.backend : WorkflowToolsBackend, WorkflowToolsHost, makeTestWorkflowToolsBackend;

private final class TurnCompletionFixture
{
	TaskData task;
	WorkflowToolsBackend backend;
	bool singleton;
	bool[] persistedAttention;
	NaggedYieldGates[] persistedGates;
	NaggedYieldGates[] gatesBeforePersistence;
	Tuple!(bool, string)[] publishedNotifications;

	this(void delegate() checkSuggestions = null)
	{
		task = TaskData(5, "local", "/tmp");
		task.status = TaskStatus.alive;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: &getTask,
			devMode: () => true,
			suggestionsEnabled: () {
				if (checkSuggestions !is null)
					checkSuggestions();
				return false;
			},
		));
		backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: &getTask,
			derivedTextJobs: () => jobs,
			isSingletonTask: (const TaskData* current) {
				assert(current is &task);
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
			broadcastTaskUpdate: (int tid) {
				assert(tid == task.tid);
				publishedNotifications ~= Tuple!(bool, string)(task.needsAttention, task.notificationBody);
			},
			transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange notification) {
				assert(tid == task.tid && from.canFind(task.status));
				assert(notification == TaskNotificationChange.preserve);
				task.status = to;
			},
		));
	}

	private TaskData* getTask(int tid)
	{
		assert(tid == task.tid);
		return &task;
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
		f.task.turns.observeTurn();
		f.task.turns.turnResult(TurnResult(testCase.failed ? "agent failure" : ""), testCase.interrupted);
		f.complete();

		assert(f.task.notificationBody == testCase.expected, f.task.notificationBody);
		assert(f.task.needsAttention);
		assert(f.persistedAttention == [true]);
		assert(f.publishedNotifications == [Tuple!(bool, string)(true, testCase.expected)]);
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

@("Turn completion logs a suggestion failure and returns normally")
unittest
{
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import cydo.agent.process : DiagnosticTestLogger;

	enum failure = "test suggestion failure";
	auto log = new DiagnosticTestLogger(LogLevel.warning);
	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	stdThreadLocalLog = log;

	auto f = new TurnCompletionFixture(() { throw new Exception(failure); });
	f.complete();

	assert(log.messages.canFind!(message => message.canFind(failure)));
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
