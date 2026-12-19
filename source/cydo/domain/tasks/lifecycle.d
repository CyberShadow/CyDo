module cydo.domain.tasks.lifecycle;

import cydo.domain.tasks.model : TurnLedger;

version (unittest) import cydo.foundation.testing : TestDir;

import cydo.domain.task_types.definition : TaskTypeDef, TaskOverrideCarry, TaskTemplateDefaults,
	carryOverridesToType, resolvePromptSource, resolveSystemPromptSource, taskTemplateAmendments;
import cydo.protocol : TaskOverrides, TaskStatus;
import cydo.domain.tasks.model : TaskData, TaskTable;

struct TaskTypeChange
{
	private string destination;
	TaskOverrideCarry carry;

	this(TaskOverrides overrides, const TaskTypeDef previousType, const TaskTypeDef type,
		string[] dirs, string previousEntryTemplate, string entryTemplate, bool usesPromptTemplate = true)
	{
		destination = type.name;
		auto storedPrompt = overrides.prompt_template;
		if (!usesPromptTemplate)
			overrides.prompt_template.nullify();
		auto amendments = taskTemplateAmendments(overrides);
		TaskTemplateDefaults previous;
		TaskTemplateDefaults next;
		if (!overrides.prompt_template.isNull)
		{
			if (!amendments.prompt_template)
				previous.prompt_template = resolvePromptSource(previousType, dirs, previousEntryTemplate).text;
			auto sameInput = previousEntryTemplate == entryTemplate;
			next.prompt_template = !amendments.prompt_template && sameInput ? previous.prompt_template
				: resolvePromptSource(type, dirs, entryTemplate).text;
		}
		if (!overrides.system_prompt_template.isNull)
		{
			if (!amendments.system_prompt_template)
				previous.system_prompt_template = resolveSystemPromptSource(previousType, dirs).text;
			next.system_prompt_template = !amendments.system_prompt_template
				&& previousType.system_prompt_template == type.system_prompt_template
				? previous.system_prompt_template : resolveSystemPromptSource(type, dirs).text;
		}
		carry = carryOverridesToType(overrides, type, previous, next, amendments);
		if (!usesPromptTemplate)
			carry.kept.prompt_template = storedPrompt;
	}

	void commit(TaskData* task, int tid, void delegate(int, string) persistType,
		void delegate(int, TaskOverrides) persistOverrides, void delegate(int) publish)
	{
		task.taskType = destination;
		persistType(tid, destination);
		if (carry.dropped.length)
		{
			task.overrides = carry.kept;
			persistOverrides(tid, carry.kept);
		}
		publish(tid);
	}
}

unittest // Amendments depend only on the destination default.
{
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("lc");
	auto root = scratch.path;
	write(buildPath(root, "invalid.md"), "{{ default }}");
	write(buildPath(root, "destination.md"), "Destination default");

	auto source = TaskTypeDef(name: "previous", system_prompt_template: "invalid.md");
	auto destination = TaskTypeDef(name: "destination", system_prompt_template: "destination.md");
	TaskOverrides overrides;
	overrides.prompt_template = "{{ default | upper }}";
	overrides.system_prompt_template = "{{ default }}";

	auto change = TaskTypeChange(overrides, source, destination, [root], "invalid.md", "destination.md");
	assert(change.carry.kept == overrides);
	assert(change.carry.dropped.length == 0);
}

enum TaskNotificationChange
{
	preserve,
	clearBody,
	clearAttention,
}

bool isLegalTaskStatusTransition(TaskStatus from, TaskStatus to)
{
	final switch (from)
	{
	case TaskStatus.pending:
		return to == TaskStatus.active || to == TaskStatus.waiting || to == TaskStatus.failed;
	case TaskStatus.active:
		return to == TaskStatus.alive || to == TaskStatus.waiting
			|| to == TaskStatus.sleeping
			|| to == TaskStatus.completed || to == TaskStatus.failed;
	case TaskStatus.alive:
		return to == TaskStatus.active || to == TaskStatus.waiting
			|| to == TaskStatus.sleeping
			|| to == TaskStatus.completed || to == TaskStatus.failed;
	case TaskStatus.waiting:
		return to == TaskStatus.active || to == TaskStatus.alive
			|| to == TaskStatus.completed || to == TaskStatus.failed;
	case TaskStatus.sleeping:
		return to == TaskStatus.active || to == TaskStatus.completed || to == TaskStatus.failed;
	case TaskStatus.completed:
		return to == TaskStatus.active || to == TaskStatus.alive || to == TaskStatus.failed;
	case TaskStatus.failed:
		return to == TaskStatus.active || to == TaskStatus.alive || to == TaskStatus.completed;
	case TaskStatus.importable:
		return to == TaskStatus.completed;
	}
}

struct TaskLifecycle
{
	TaskData* delegate(int tid) getTask;
	void delegate(int tid, string status, string resultText, string failureText) persistStatus;
	void delegate(int tid, bool needsAttention) persistNeedsAttention;
	void delegate(int tid) publishSnapshot;
	void delegate(int tid) onTaskTerminal;
	void delegate(int tid) onSleepEnded;

	void transitionTask(int tid, TaskStatus expectedFrom, TaskStatus to,
		TaskNotificationChange notification = TaskNotificationChange.preserve)
	{
		transitionTask(tid, [expectedFrom], to, notification);
	}

	void transitionTask(int tid, TaskStatus[] expectedFrom, TaskStatus to,
		TaskNotificationChange notification = TaskNotificationChange.preserve)
	{
		applyTransition(tid, expectedFrom, to, notification);
		publishSnapshot(tid);
	}

	/// Apply and persist the status when the caller owns the snapshot.
	void applyTransition(int tid, TaskStatus[] expectedFrom, TaskStatus to,
		TaskNotificationChange notification)
	{
		if (expectedFrom.length == 0)
			assert(false, "Task transition requires an expected origin");
		auto td = getTask(tid);
		if (td is null)
			assert(false, "Task transition requested for missing task");
		bool expected;
		foreach (from; expectedFrom)
			expected = expected || td.status == from;
		if (!expected)
			assert(false, "Task transition origin mismatch");
		if (!isLegalTaskStatusTransition(td.status, to))
			assert(false, "Illegal task status transition");

		if (to == TaskStatus.failed)
			assert(td.failureText.length, "A failed task requires a failure reason");
		else
			td.clearFailure();

		bool attentionChanged = !td.hasPendingQuestion
			&& notification == TaskNotificationChange.clearAttention && td.needsAttention;
		const leftSleep = td.status == TaskStatus.sleeping && to != TaskStatus.sleeping;
		if (to == TaskStatus.completed || to == TaskStatus.failed)
			td.dropPendingWait();
		td.status = to;
		if (!td.hasPendingQuestion)
		{
			if (notification != TaskNotificationChange.preserve)
				td.notificationBody = "";
			if (notification == TaskNotificationChange.clearAttention)
				td.needsAttention = false;
		}

		persistStatus(tid, cast(string) to, td.resultText, td.failureText);
		if (leftSleep && onSleepEnded !is null)
			onSleepEnded(tid);
		if (to == TaskStatus.completed || to == TaskStatus.failed)
		{
			td.endTurnUserOwnership();
			if (onTaskTerminal !is null)
				onTaskTerminal(tid);
		}
		if (attentionChanged)
			persistNeedsAttention(tid, false);
	}
}

unittest
{
	TaskStatus[][TaskStatus] allowed = [
		TaskStatus.pending: [TaskStatus.active, TaskStatus.waiting, TaskStatus.failed],
		TaskStatus.active: [TaskStatus.alive, TaskStatus.waiting, TaskStatus.sleeping, TaskStatus.completed, TaskStatus.failed],
		TaskStatus.alive: [TaskStatus.active, TaskStatus.waiting, TaskStatus.sleeping, TaskStatus.completed, TaskStatus.failed],
		TaskStatus.waiting: [TaskStatus.active, TaskStatus.alive, TaskStatus.completed, TaskStatus.failed],
		TaskStatus.sleeping: [TaskStatus.active, TaskStatus.completed, TaskStatus.failed],
		TaskStatus.completed: [TaskStatus.active, TaskStatus.alive, TaskStatus.failed],
		TaskStatus.failed: [TaskStatus.active, TaskStatus.alive, TaskStatus.completed],
		TaskStatus.importable: [TaskStatus.completed],
	];
	foreach (from; [TaskStatus.pending, TaskStatus.active, TaskStatus.alive,
		TaskStatus.waiting, TaskStatus.sleeping, TaskStatus.completed, TaskStatus.failed, TaskStatus.importable])
	{
		foreach (to; allowed[from])
			assert(isLegalTaskStatusTransition(from, to));
		assert(!isLegalTaskStatusTransition(from, from));
	}
	assert(!isLegalTaskStatusTransition(TaskStatus.importable, TaskStatus.active));
	assert(!isLegalTaskStatusTransition(TaskStatus.sleeping, TaskStatus.alive));
	assert(!isLegalTaskStatusTransition(TaskStatus.sleeping, TaskStatus.waiting));
	assert(!isLegalTaskStatusTransition(TaskStatus.pending, TaskStatus.sleeping));
}

@("sleeping transitions invoke onSleepEnded after persistStatus and reject illegal edges")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	TaskData task;
	task.status = TaskStatus.pending;
	string[] events;
	auto lifecycle = TaskLifecycle(
		getTask: (int tid) => &task,
		persistStatus: (int tid, string status, string result, string failureText) { events ~= "persist:" ~ status; },
		onSleepEnded: (int tid) { events ~= "sleep_ended"; },
	);

	assertThrown!AssertError(
		lifecycle.applyTransition(1, [TaskStatus.pending], TaskStatus.sleeping, TaskNotificationChange.preserve));

	lifecycle.applyTransition(1, [TaskStatus.pending], TaskStatus.active, TaskNotificationChange.preserve);
	lifecycle.applyTransition(1, [TaskStatus.active], TaskStatus.sleeping, TaskNotificationChange.preserve);
	assert(events == ["persist:active", "persist:sleeping"]);

	assertThrown!AssertError(
		lifecycle.applyTransition(1, [TaskStatus.sleeping], TaskStatus.alive, TaskNotificationChange.preserve));
	assertThrown!AssertError(
		lifecycle.applyTransition(1, [TaskStatus.sleeping], TaskStatus.waiting, TaskNotificationChange.preserve));

	events.length = 0;
	lifecycle.applyTransition(1, [TaskStatus.sleeping], TaskStatus.active, TaskNotificationChange.preserve);
	assert(events == ["persist:active", "sleep_ended"]);
}

unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/tmp/project");
	tasks[1].notificationBody = "notice";
	tasks[1].needsAttention = true;
	string[] events;
	auto lifecycle = TaskLifecycle(
		getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
		persistStatus: (int tid, string status, string resultText, string failureText) {
			assert(cast(string) tasks[tid].status == status);
			events ~= "status:" ~ status;
		},
		persistNeedsAttention: (int tid, bool needsAttention) {
			assert(!tasks[tid].needsAttention);
			events ~= "attention";
		},
		publishSnapshot: (int tid) {
			events ~= "snapshot";
		},
	);

	lifecycle.transitionTask(1, TaskStatus.pending, TaskStatus.active,
		TaskNotificationChange.clearBody);
	assert(tasks[1].notificationBody.length == 0);
	assert(tasks[1].needsAttention);
	assert(events == ["status:active", "snapshot"]);

	events.length = 0;
	tasks[1].notificationBody = "notice";
	tasks[1].hasPendingQuestion = true;
	lifecycle.transitionTask(1, TaskStatus.active, TaskStatus.waiting,
		TaskNotificationChange.clearAttention);
	assert(tasks[1].needsAttention);
	assert(tasks[1].notificationBody == "notice");
	assert(tasks[1].hasPendingQuestion);
	assert(events == ["status:waiting", "snapshot"]);

	events.length = 0;
	tasks[1].hasPendingQuestion = false;
	tasks[1].needsAttention = false;
	tasks[1].notificationBody = "notice";
	lifecycle.transitionTask(1, TaskStatus.waiting, TaskStatus.alive,
		TaskNotificationChange.clearAttention);
	assert(tasks[1].notificationBody.length == 0);
	assert(events == ["status:alive", "snapshot"]);

	events.length = 0;
	assertThrown!AssertError(lifecycle.transitionTask(1, TaskStatus.active, TaskStatus.alive));
	assert(events.length == 0);
	assertThrown!AssertError(lifecycle.transitionTask(1, TaskStatus.waiting, TaskStatus.waiting));
	assert(events.length == 0);
	assertThrown!AssertError(lifecycle.transitionTask(2, TaskStatus.pending, TaskStatus.active));
	assert(events.length == 0);
}

@("A terminal transition ends user ownership")
unittest
{
	TaskData task;
	task.status = TaskStatus.active;
	string persistedStatus, persistedFailure;
	auto lifecycle = TaskLifecycle(
		getTask: (int tid) => &task,
		persistStatus: (int tid, string status, string result, string failureText) {
			persistedStatus = status;
			persistedFailure = failureText;
		},
	);
	task.reopenTurnForUser();
	lifecycle.applyTransition(1, [TaskStatus.active], TaskStatus.alive, TaskNotificationChange.preserve);
	assert(task.turns.userOwned);
	lifecycle.applyTransition(1, [TaskStatus.alive], TaskStatus.completed, TaskNotificationChange.preserve);
	assert(!task.turns.userOwned);
	lifecycle.applyTransition(1, [TaskStatus.completed], TaskStatus.active, TaskNotificationChange.preserve);
	task.reopenTurnForUser();
	import core.exception : AssertError;
	import std.exception : assertThrown;
	assertThrown!AssertError(lifecycle.applyTransition(1, [TaskStatus.active], TaskStatus.failed, TaskNotificationChange.preserve));
	task.recordFailure("exit reason", "Task failed");
	lifecycle.applyTransition(1, [TaskStatus.active], TaskStatus.failed, TaskNotificationChange.preserve);
	assert(!task.turns.userOwned);
	assert(task.failureText == "exit reason");
	assert(persistedStatus == "failed" && persistedFailure == "exit reason");
	lifecycle.applyTransition(1, [TaskStatus.failed], TaskStatus.alive, TaskNotificationChange.preserve);
	assert(!task.failureText.length);
	assert(persistedStatus == "alive" && persistedFailure == "");
}
