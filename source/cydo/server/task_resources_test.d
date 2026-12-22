module cydo.server.task_resources_test;

version (unittest):

import std.algorithm : sort;
import std.algorithm.mutation : move;
import std.exception : collectException;

import cydo.agent.contract : TaskResource;
import cydo.domain.tasks.model : TaskData, TaskTable;
import cydo.protocol : TaskResourceKind, TaskStatus;
import cydo.server.task_resources : TaskResources, TaskResourcesHost;

private TaskResources makeResources(TaskTable* tasks,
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
	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/repo");
	tasks[2] = loadedSubagent(2, 1, "child");
	tasks[3] = loadedSubagent(3, 2, "grandchild");
	tasks[4] = TaskData(4, "local", "/repo");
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
	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/repo");
	tasks[2] = loadedSubagent(2, 1, "parent");
	tasks[3] = loadedSubagent(3, 1, "repeated");
	tasks[4] = loadedSubagent(4, 2, "repeated");
	auto resources = makeResources(&tasks, (ref TaskData) {});

	auto error = collectException(resources.indexLoaded());
	assert(error !is null && error.msg == "Duplicate virtual task resource");
}

@("indexLoaded rejects a virtual task that owns a session")
unittest
{
	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/repo");
	tasks[2] = loadedSubagent(2, 1, "child");
	tasks[2].agentSessionId = "native-session";
	auto resources = makeResources(&tasks, (ref TaskData) {});

	auto error = collectException(resources.indexLoaded());
	assert(error !is null && error.msg == "Virtual task must not own a session or use a worktree");
}

@("Antigravity subagent allocation requires a launch tool-use ID")
unittest
{
	import cydo.agent.contract : ResourceDiscovery;
	import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner, TaskSessionRunnerHost;

	TaskData owner = TaskData(1, "local", "/repo");
	owner.agentSessionId = "owner-session";
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost.init);
	auto resources = new TaskResources(TaskResourcesHost(
		getTask: tid => tid == owner.tid ? &owner : null,
		taskSessionRunner: () => runner,
		withMutationTransaction: (scope void delegate()) {
			assert(0, "Invalid discovery reached the allocation transaction");
		},
	));
	auto child = ResourceDiscovery(
		resource: TaskResource(TaskResourceKind.agy_subagent, "child"), title: "Child");

	auto error = collectException(resources.allocate(owner.tid, [child]));
	assert(error !is null && error.msg == "Antigravity subagent requires its launch tool-use ID");
}

@("Antigravity subagent rediscovery rejects a changed launch tool-use ID")
unittest
{
	import cydo.agent.contract : ResourceDiscovery, TaskHistoryResolution;
	import cydo.domain.storage.persistence : LoadedHistory;
	import cydo.domain.tasks.model : parseRawTaskEnvelope;
	import cydo.foundation.json : jsonParse;
	import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity;
	import cydo.server.task_resources : ResourceDiscoveryOrigin;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner, TaskSessionRunnerHost;

	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/repo");
	tasks[2] = loadedSubagent(2, 1, "child");
	tasks[1].agentSessionId = "owner-session";
	tasks[2].resource = TaskResource(TaskResourceKind.agy_subagent, tasks[2].resource.id);
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost.init);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(getTask: tid => tid in tasks));
	auto resources = new TaskResources(TaskResourcesHost(
		getTask: tid => tid in tasks,
		forEachTask: (scope void delegate(ref TaskData) visit) {
			foreach (ref task; tasks)
				visit(task);
		},
		configureHistoryDriver: (ref TaskData task) {
			task.history.resetResource(TaskHistoryResolution.missingResource());
		},
		taskSessionRunner: () => runner,
		historyPipeline: () => pipeline,
	));
	resources.indexLoaded();

	auto child = ResourceDiscovery(resource: tasks[2].resource,
		title: "Child", toolUseId: "different-tool");
	assert(resources.discover(1, [child], ResourceDiscoveryOrigin.historyReplay).length == 0);
	LoadedHistory loaded, feeds;
	auto installed = tasks[2].history.installResource(tasks[2].history.generation, loaded, null, 0, feeds);
	assert(installed);
	assert(jsonParse!TaskDiagnosticEvent(parseRawTaskEnvelope(tasks[2].history.lastEventContents()).event)
		== TaskDiagnosticEvent(severity: TaskDiagnosticSeverity.error,
			subject: "Antigravity subagent discovery failed", body: "child: Launch identity changed."));
	assert(tasks[2].resourceToolUseId == "tool-child");
}

@("Antigravity subagent views are invalidated only when the owner history is truncated")
unittest
{
	import cydo.agent.contract : TaskHistoryResolution;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/repo");
	tasks[2] = loadedSubagent(2, 1, "child");
	tasks[2].resource = TaskResource(TaskResourceKind.agy_subagent, "child");
	int[] resolved;
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: tid => tid in tasks,
		resolveTaskHistory: (int tid) {
			resolved ~= tid;
			return TaskHistoryResolution.missingResource();
		},
	));
	auto resources = new TaskResources(TaskResourcesHost(
		getTask: tid => tid in tasks,
		historyPipeline: () => pipeline,
	));
	resources.testIndex()[1][tasks[2].resource] = 2;

	resources.invalidateOwnerHistoryViews(1, false);
	assert(!tasks[2].resourceMissing && resolved.length == 0);
	resources.invalidateOwnerHistoryViews(1, true);
	assert(tasks[2].resourceMissing && resolved == [2]);
}
