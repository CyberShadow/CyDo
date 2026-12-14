module cydo.server.task_resources_test;

version (unittest):

import std.algorithm : sort;
import std.algorithm.mutation : move;
import std.exception : collectException;

import cydo.agent.contract : TaskResource;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : TaskResourceKind, TaskStatus;
import cydo.server.task_resources : TaskResources, TaskResourcesHost;

private TaskResources makeResources(TaskData[int]* tasks,
	void delegate(ref TaskData) configureHistoryDriver)
{
	return new TaskResources(TaskResourcesHost(
		getTask: tid => tid in *tasks,
		forEachTask: (scope void delegate(ref TaskData) visit) {
			foreach (ref task; *tasks)
				visit(task);
		},
		putTask: (int tid, TaskData task) { (*tasks)[tid] = move(task); },
		configureHistoryDriver: configureHistoryDriver,
	));
}

private TaskData loadedSubagent(int tid, int parent, string id)
{
	auto task = TaskData(tid, "local", "/repo");
	task.parentTid = parent;
	task.resource = TaskResource(TaskResourceKind.claude_subagent, id);
	task.resourceToolUseId = "tool-" ~ id;
	task.status = TaskStatus.completed;
	return task;
}

@("indexLoaded indexes nested virtual tasks under their whole-session owner")
unittest
{
	TaskData[int] tasks = [
		1: TaskData(1, "local", "/repo"),
		2: loadedSubagent(2, 1, "child"),
		3: loadedSubagent(3, 2, "grandchild"),
		4: TaskData(4, "local", "/repo"),
	];
	tasks[1].agentName = "a";
	int[] configured;
	auto resources = makeResources(&tasks, (ref TaskData task) { configured ~= task.tid; });

	resources.indexLoaded();

	assert(resources.tids(1).sort().release == [2, 3]);
	assert(resources.tids(2).length == 0);
	assert(resources.tids(4).length == 0);
	assert(resources.tids(99).length == 0);
	assert(tasks[2].agentName == "a");
	assert(tasks[3].agentName == "a");
	assert(configured.sort().release == [2, 3]);
}

@("indexLoaded rejects a duplicate resource across branches")
unittest
{
	TaskData[int] tasks = [
		1: TaskData(1, "local", "/repo"),
		2: loadedSubagent(2, 1, "parent"),
		3: loadedSubagent(3, 1, "repeated"),
		4: loadedSubagent(4, 2, "repeated"),
	];
	auto resources = makeResources(&tasks, (ref TaskData) {});

	auto error = collectException(resources.indexLoaded());
	assert(error !is null && error.msg == "Duplicate virtual task resource");
}

@("indexLoaded rejects a virtual task that owns a session")
unittest
{
	TaskData[int] tasks = [
		1: TaskData(1, "local", "/repo"),
		2: loadedSubagent(2, 1, "child"),
	];
	tasks[2].agentSessionId = "native-session";
	auto resources = makeResources(&tasks, (ref TaskData) {});

	auto error = collectException(resources.indexLoaded());
	assert(error !is null && error.msg == "Virtual task must not own a session or use a worktree");
}
