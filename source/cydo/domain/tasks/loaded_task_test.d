module cydo.domain.tasks.loaded_task_test;

version (unittest):

import cydo.domain.storage.persistence : Persistence;
import cydo.domain.tasks.model : loadedTask;
import cydo.protocol : DraftImage;

@("loading a virtual task restores persisted metadata")
unittest
{
	import cydo.domain.tasks.yield_gate : NaggedGates, diskCleanupGate, outputsGate, worktreeBranchGate;
	import cydo.protocol : TaskOverrides, TaskResourceKind, TaskStatus;

	auto row = Persistence.TaskRow(
		tid: 11,
		agentSessionId: "owner-session",
		description: "Inspect startup",
		taskType: "review",
		parentTid: 22,
		relationType: "child",
		workspace: "test-workspace",
		projectPath: "/work/test-project",
		worktreeTid: 33,
		taskStartHead: "start-revision",
		title: "",
		status: "alive",
		agentName: "custom-claude",
		archived: true,
		draft: "Unsent prompt",
		resultText: "Review result",
		createdAt: 123_000_000,
		lastActive: 456_000_000,
		entryPoint: "review-entry",
		needsAttention: true,
		naggedYieldGates: NaggedGates([diskCleanupGate]),
		creatorTid: 44,
		yielded: true,
		overrides: `{"effort":"high"}`,
		firstSubmissionAccepted: true,
		resourceKind: "claude_subagent",
		resourceId: "subagent-id",
		resourceToolUseId: "tool-use-id",
		paused: true,
	);
	auto images = [DraftImage("draft-image", "diagram.png", "image/png")];

	auto task = loadedTask(row, images);

	assert(task.tid == row.tid);
	assert(task.agentSessionId == row.agentSessionId);
	assert(task.description == row.description);
	assert(task.taskType == row.taskType);
	assert(task.parentTid == row.parentTid);
	assert(task.relationType == row.relationType);
	assert(task.workspace == row.workspace);
	assert(task.projectPath == row.projectPath);
	assert(task.worktreeTid == row.worktreeTid);
	assert(task.taskStartHead == row.taskStartHead);
	assert(task.title == row.title);
	assert(task.status == TaskStatus.alive);
	assert(task.agentName == row.agentName);
	assert(task.archived);
	assert(task.draft == row.draft);
	assert(task.draftImages == images);
	assert(task.resultText == row.resultText);
	assert(task.createdAt == row.createdAt);
	assert(task.lastActive == row.lastActive);
	assert(task.entryPoint == row.entryPoint);
	assert(task.needsAttention);
	assert(task.naggedYieldGates == row.naggedYieldGates);
	assert(task.creatorTid == row.creatorTid);
	assert(task.turns.yielded);
	TaskOverrides expectedOverrides;
	expectedOverrides.effort = "high";
	assert(task.overrides == expectedOverrides);
	assert(task.firstSubmissionAccepted);
	assert(task.resource.kind == TaskResourceKind.claude_subagent);
	assert(task.resource.id == row.resourceId);
	assert(task.resourceToolUseId == row.resourceToolUseId);
	assert(task.paused);
	assert(task.titleGenDone);
}

@("loading a whole session uses the saved title to determine whether title generation finished")
unittest
{
	auto row = Persistence.TaskRow(tid: 1, status: "alive", overrides: "{}");
	auto untitled = loadedTask(row, null);
	assert(!untitled.titleGenDone);

	row.title = "Saved title";
	auto titled = loadedTask(row, null);
	assert(titled.title == row.title);
	assert(titled.titleGenDone);
}

@("loading a task rejects an unknown persisted status")
unittest
{
	import std.exception : collectException;

	auto row = Persistence.TaskRow(tid: 1, status: "bogus", overrides: "{}");
	auto error = collectException(loadedTask(row, null));
	assert(error !is null);
	assert(error.msg == "Unknown persisted task status: bogus");
}
