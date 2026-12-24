module cydo.workflow.tools.tool_dispatch_test;

import cydo.domain.tasks.model : TaskTable;
version (unittest):

import cydo.foundation.json : JSONFragment;
import ae.utils.promise : Promise;

import cydo.agent.session : AgentSession;
import cydo.domain.tasks.model : CatalogObserver, PendingContinuation, TaskData, TaskTable;
import cydo.foundation.testing : drainNextTicks;
import cydo.mcp : McpResult, ToolCallCancellation;
import cydo.workflow.sessions.task_runner : TaskSessionRunner, TaskSessionRunnerHost,
	YieldGateTestSession, withTestAdmissionDefaults;
import cydo.workflow.tools.backend : WorkflowToolsBackend, WorkflowToolsHost, makeTestWorkflowToolsBackend;
import cydo.workflow.tools.live_calls : LiveToolCalls, LiveToolCallsHost;

private enum callerTid = 5;
private enum itemId = "ask-item";

private final class InterruptRecordingSession : YieldGateTestSession
{
	int interruptions;
	override void interrupt() { ++interruptions; }
}

private final class InterruptTestRunner : TaskSessionRunner
{
	InterruptRecordingSession session;

	this(TaskData* delegate(int tid) getTask)
	{
		super(withTestAdmissionDefaults(TaskSessionRunnerHost(getTask: getTask)));
		session = new InterruptRecordingSession;
	}

	override AgentSession writableSession(int tid)
	{
		assert(tid == callerTid);
		return session;
	}
}

private final class DispatchFixture : CatalogObserver
{
	TaskTable tasks;
	LiveToolCalls calls;
	WorkflowToolsBackend backend;
	InterruptTestRunner runner;
	int activations;
	int touches;
	long[] persistedLastActive;
	bool observedRunning;

	this()
	{
		tasks[callerTid] = TaskData(callerTid, "local", "/tmp");
		tasks.bindObserver(this);
		calls = new LiveToolCalls(LiveToolCallsHost.init);
		calls.openTask(callerTid);
		backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: (int tid) => tid in tasks,
			liveToolCalls: calls,
			taskSessionRunner: () => runner,
			activateRunningTurn: (int tid) {
				assert(tid == callerTid);
				assert(calls.admittedCall(tid, itemId) !is null);
				++activations;
				return false;
			},
			touchTask: (int tid) {
				assert(tid == callerTid);
				++touches;
				tasks[tid].lastActive = 123;
			},
			persistLastActive: (int tid, long lastActive) {
				assert(tid == callerTid);
				persistedLastActive ~= lastActive;
			},
			afterWorkspacesSettled: (Promise!McpResult delegate() lookup) => lookup(),
		));
	}

	override void taskChanged(int tid)
	{
		assert(tid == callerTid);
		observedRunning |= !tasks[tid].turns.quiescent;
	}

	McpResult dispatch(string tool = "Ask", string callItemId = itemId)
	{
		bool resolved;
		McpResult result;
		backend.dispatchTool(tool, "5", callItemId, JSONFragment(`{"message":"A question"}`),
			new ToolCallCancellation).then((McpResult value) {
				resolved = true;
				result = value;
			});
		drainNextTicks();
		assert(resolved);
		return result;
	}
}

// Without an uncorrelated agent, an empty item ID makes registration throw.
@("MCP dispatch rejects a tree-killed caller before admitting its tool call")
unittest
{
	auto f = new DispatchFixture;
	f.tasks[callerTid].treeKilled = true;

	auto result = f.dispatch("Ask", "");
	assert(result.isError && result.text == "Task was killed");
	assert(f.activations == 0 && f.touches == 0);
}

@("MCP dispatch rejects a caller with a pending continuation before admission")
unittest
{
	import std.algorithm.searching : startsWith;

	auto f = new DispatchFixture;
	f.tasks[callerTid].pendingContinuation = new PendingContinuation(PendingContinuation.Kind.switchMode, "next");

	auto result = f.dispatch("Ask", "");
	assert(result.isError && result.text.startsWith("Tool call rejected: you already called SwitchMode, Handoff or WaitUntil"));
	assert(f.activations == 0 && f.touches == 0);
}

@("MCP dispatch observes and publishes an admitted turn and settles its tool call")
unittest
{
	auto f = new DispatchFixture;
	assert(f.tasks[callerTid].turns.quiescent);

	auto result = f.dispatch();
	assert(result.isError && result.text == "No parent task — tid is required");
	assert(!f.tasks[callerTid].turns.quiescent);
	assert(f.touches == 1);
	assert(f.persistedLastActive == [123L]);
	assert(f.activations == 1);
	assert(f.observedRunning);
	assert(f.calls.admittedCall(callerTid, itemId) is null);
}

@("MCP dispatch settles an admitted call even when the tool name is unknown")
unittest
{
	auto f = new DispatchFixture;

	auto result = f.dispatch("UnknownTool");
	assert(result.isError && result.text == "Unknown tool: UnknownTool");
	assert(f.activations == 1);
	assert(f.calls.admittedCall(callerTid, itemId) is null);
}

@("Continuation interruption reaches the session only for a task with a pending continuation")
unittest
{
	auto f = new DispatchFixture;
	f.runner = new InterruptTestRunner((int tid) => tid in f.tasks);

	assert(!f.backend.withholdToolResult("x"));
	assert(!f.backend.withholdToolResult("6"));
	assert(!f.backend.withholdToolResult("5"));
	assert(f.runner.session.interruptions == 0);

	f.tasks[callerTid].pendingContinuation = new PendingContinuation(PendingContinuation.Kind.handoff, "next", "Continue");
	assert(f.backend.withholdToolResult("5"));
	assert(f.runner.session.interruptions == 1);

	f.tasks[callerTid].sessionKilled = true;
	assert(f.backend.withholdToolResult("5"));
	f.tasks[callerTid].sessionKilled = false;
	f.tasks[callerTid].fenceTree();
	assert(f.backend.withholdToolResult("5"));
	assert(f.runner.session.interruptions == 1);
}
