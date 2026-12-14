module cydo.server.app_virtual_route_test;

version (unittest):

import ae.net.asockets : DisconnectType;
import ae.utils.promise : Promise, resolve;
import core.lifetime : move;
import cydo.agent.contract : DriverHistory, HistoryAccess, TaskResource;
import cydo.agent.drivers.copilot : CopilotAgent;
import cydo.domain.tasks.model : ProcessState, TaskData, TaskProcessQueue;
import cydo.foundation.json : JSONFragment, jsonParse, toJson;
import cydo.foundation.testing : TestDir, drainNextTicks;
import cydo.protocol : ContentBlock, HistoryOperationsMessage, ItemStartedEvent, SequencedUserReceipt, TaskDiagnosticEvent,
	TaskEventSeqEnvelope, TaskHistoryEndMessage, TaskHistoryStartMessage, TaskResourceKind,
	TaskStatus, TranslatedEvent;
import cydo.runtime.config : AgentDriver;
import cydo.runtime.launch.types : NativeHistoryProfile;
import cydo.server.app_test_support : GatedSubmissionFixture, GatedSubmissionSession;
import cydo.workflow.history.pipeline : HistoryEventPipeline;
import cydo.workflow.sessions.task_runner : TaskSessionRunnerHost, makeTestTaskSessionRunner;
import std.algorithm : canFind;

private final class VirtualRouteHistoryFixture
{
	enum nonce = "00000000-0000-4000-8000-000000000001";
	enum prompt = "virtual prompt";

	GatedSubmissionFixture base;
	GatedSubmissionSession route;
	HistoryEventPipeline pipeline;
	TaskData* task;
	Promise!DriverHistory[] reads;
	size_t before;

	this(string root)
	{
		base = new GatedSubmissionFixture(":memory:", root,
			(int id, HistoryAccess access) {
				assert(id == task.tid);
				assert(access.sessionId == "owner" && access.target.id == "child");
				auto read = new Promise!DriverHistory;
				reads ~= read;
				return read;
			});
		auto app = base.app;
		const owner = base.tid;
		auto agent = new CopilotAgent;
		auto config = &app.runtimeState.testConfig.agents["test"];
		config.driver = typeof(config.driver)(AgentDriver.copilot, true);
		app.tasks[owner].agentName = "test";
		app.runtimeState.testAgentsByName["test"] = agent;
		app.tasks[owner].agentSessionId = "owner";

		auto resource = TaskResource(TaskResourceKind.copilot_subagent, "child");
		const tid = app.persistence.allocateResourceTask(owner, owner, resource.kind, resource.id,
			"native-subagent", "Child", "completed");
		auto child = TaskData(tid, "", app.tasks[owner].projectPath);
		child.parentTid = owner;
		child.status = TaskStatus.completed;
		child.resource = resource;
		child.processQueue = new TaskProcessQueue((ProcessState state) => resolve(state));
		app.tasks[tid] = move(child);
		task = app.lookupTask(tid);

		pipeline = app.historyPipeline;
		pipeline.host_.publishTaskSnapshot = (int) {};
		pipeline.host_.resourceFeedActivity = (int) {};
		// Keep the socket subscribed so it observes the installed generation.
		pipeline.host_.resourceHistoryInvalidated = (int) {};
		pipeline.host_.sendToSubscribed = &app.clientHub.sendToSubscribed;
		pipeline.host_.sendBufferedHistory = &app.clientHub.sendToSubscribedExcept;
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: &app.lookupTask,
			taskAgent: &app.taskAgent,
			currentConfig: () => &app.runtimeState.testConfig(),
			taskTypeCatalog: app.taskTypeCatalog,
			appendResourceEvent: &pipeline.appendLive,
			shuttingDown: () => false,
			publishTaskSnapshot: (int) {},
		));
		app.taskSessionRunner.bindResourceTestOwner(owner, base.session, agent,
			NativeHistoryProfile(AgentDriver.copilot, root));
		route = new GatedSubmissionSession;
		app.taskSessionRunner.registerResourceSession(owner, tid, route);
		assert(pipeline.resolveResource(tid).requireAccess().isDriverServed);
		app.clientHub.subscribe(base.socket, tid);
		before = base.socket.sent.length;
	}

	void close()
	{
		base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	}

	void appendReceipt()
	{
		pipeline.appendUnconfirmedUserMessage(task.tid, [ContentBlock("text", prompt)],
			null, null, nonce, null, nonce, true, base.socket);
		assert(reads.length == 1 && !task.history.isLoaded && frames.length == 0);
	}

	@property string[] frames()
	{
		return base.socket.sent[before .. $];
	}

	static DriverHistory prefix(string text)
	{
		return DriverHistory([TranslatedEvent(toJson(ItemStartedEvent(
			item_id: "prefix", item_type: "assistant_message", text: text)), null)]);
	}

	ItemStartedEvent itemAt(string frame, int seq)
	{
		auto envelope = jsonParse!TaskEventSeqEnvelope(frame);
		assert(envelope.tid == task.tid && envelope.seq == seq);
		return jsonParse!ItemStartedEvent(envelope.event.json);
	}

	void assertReceipt(string frame, int seq)
	{
		auto receipt = jsonParse!SequencedUserReceipt(frame);
		assert(receipt.tid == task.tid && receipt.seq == seq);
		assert(receipt.browser_nonce == nonce && receipt.correlation_id == nonce && receipt.agent_acked);
		auto item = jsonParse!ItemStartedEvent(receipt.unconfirmedUserEvent.json);
		assert(item.item_type == "user_message" && item.pending);
		assert(item.content == [ContentBlock("text", prompt)]);
	}

	void assertInstalled(size_t rows)
	{
		assert(task.history.isLoaded && !pipeline.hasPendingHistory(task.tid));
		assert(task.history.length == rows);
	}
}

@("A deferred resource receipt follows the loaded history prefix")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.appendReceipt();
	f.reads[0].fulfill(f.prefix("loaded prefix"));
	drainNextTicks();

	f.assertInstalled(2);
	assert(f.frames.length == 2);
	assert(f.itemAt(f.frames[0], 0).text == "loaded prefix");
	f.assertReceipt(f.frames[1], 1);
}

@("A resource read diagnostic preserves the deferred receipt")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.appendReceipt();
	f.route.emitNativeUserEcho(f.prompt, f.nonce);
	drainNextTicks();
	assert(f.frames.length == 0);
	f.reads[0].reject(new Exception("driver read failed"));
	drainNextTicks();

	f.assertInstalled(2);
	assert(f.frames.length == 2);
	auto envelope = jsonParse!TaskEventSeqEnvelope(f.frames[0]);
	assert(envelope.tid == f.task.tid && envelope.seq == 0);
	auto diagnostic = jsonParse!TaskDiagnosticEvent(envelope.event.json);
	assert(diagnostic.body.canFind("driver read failed"));
	f.assertReceipt(f.frames[1], 1);
}

@("A missing resource still publishes the deferred receipt")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.appendReceipt();
	f.task.resourceMarkerAbsent = true;
	f.pipeline.resolveResource(f.task.tid, true);
	drainNextTicks();

	f.assertInstalled(1);
	assert(f.task.resourceMissing && f.reads.length == 1);
	assert(f.frames.length == 1);
	f.assertReceipt(f.frames[0], 0);
	f.reads[0].fulfill(f.prefix("stale prefix"));
	drainNextTicks();
	assert(f.frames.length == 1);
}

@("A second resource reset carries the receipt into the replacement read")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.appendReceipt();
	f.pipeline.resolveResource(f.task.tid, true);
	drainNextTicks();
	assert(f.reads.length == 2);
	f.reads[0].fulfill(f.prefix("stale prefix"));
	drainNextTicks();
	assert(!f.task.history.isLoaded && f.frames.length == 0);
	f.reads[1].fulfill(f.prefix("replacement prefix"));
	drainNextTicks();

	f.assertInstalled(2);
	assert(f.frames.length == 2);
	assert(f.itemAt(f.frames[0], 0).text == "replacement prefix");
	f.assertReceipt(f.frames[1], 1);
}

@("A buffered route echo follows the deferred receipt")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.appendReceipt();
	f.route.emitNativeUserEcho(f.prompt, f.nonce);
	drainNextTicks();
	assert(f.frames.length == 0);
	f.reads[0].fulfill(f.prefix("loaded prefix"));
	drainNextTicks();

	f.assertInstalled(3);
	assert(f.frames.length == 3);
	assert(f.itemAt(f.frames[0], 0).text == "loaded prefix");
	f.assertReceipt(f.frames[1], 1);
	auto echo = f.itemAt(f.frames[2], 2);
	assert(echo.item_type == "user_message" && !echo.pending);
	assert(echo.correlation_id == f.nonce && echo.content == [ContentBlock("text", f.prompt)]);
}

@("A queued resource history reply delivers a deferred receipt outside its replay window")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.appendReceipt();
	f.pipeline.handleRequestHistory(f.base.socket, f.task.tid, 1);
	f.route.emitNativeUserEcho(f.prompt, f.nonce);
	drainNextTicks();
	assert(f.frames.length == 0);
	f.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();

	f.assertInstalled(2);
	assert(f.frames.length == 5);
	auto start = jsonParse!TaskHistoryStartMessage(f.frames[0]);
	assert(start.type == "task_history_start" && start.tid == f.task.tid);
	assert(start.total == 1 && start.window_start == 1 && start.history_length == 2);
	assert(f.itemAt(f.frames[1], 1).correlation_id == f.nonce);
	assert(jsonParse!HistoryOperationsMessage(f.frames[2]).tid == f.task.tid);
	auto end = jsonParse!TaskHistoryEndMessage(f.frames[3]);
	assert(end.type == "task_history_end" && end.tid == f.task.tid);
	f.assertReceipt(f.frames[4], 0);
}
