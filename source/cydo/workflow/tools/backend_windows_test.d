module cydo.workflow.tools.backend_windows_test;

version (unittest):

import cydo.domain.task_types.definition : SingletonDef, TaskTypeDef, UserEntryPointDef;
import cydo.domain.tasks.model : TaskData;
import cydo.foundation.platform.features : Platform;
import cydo.foundation.testing : drainNextTicks;
import cydo.mcp : McpResult, ToolCallCancellation;
import cydo.workflow.sessions.condition_waits : ConditionWaits;
import cydo.workflow.tools.backend : WorkflowToolsHost, makeTestWorkflowToolsBackend;
import std.typecons : Nullable;

@("Windows WaitUntil returns a terminal capability error before starting a probe")
unittest
{
	auto task = TaskData(1, "local", "/project");
	task.taskType = "review";
	auto type = TaskTypeDef(name: task.taskType);
	type.allow_wait_until = typeof(type.allow_wait_until)(true, true);
	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: id => &task,
		taskTypesForProject: path => [type],
		entryPointsForProject: path => cast(UserEntryPointDef[]) null,
		singletonsForProject: path => cast(SingletonDef[]) null,
		conditionWaits: () {
			assert(false, "Windows WaitUntil reached the condition probe");
			return cast(ConditionWaits) null;
		},
	));
	Nullable!McpResult result;
	backend.handleWaitUntil("1", "check readiness", "exit 0", 0, 0, false,
		new ToolCallCancellation, Platform.windows)
		.then((McpResult response) { result = response; }).ignoreResult();
	drainNextTicks();
	assert(!result.isNull);
	assert(result.get.isError);
	assert(result.get.text == "WaitUntil: PTY terminal is unsupported on Windows", result.get.text);
}
