module cydo.server.app_virtual_route_test;

version (unittest):

import ae.net.asockets : DisconnectType;
import ae.utils.promise : Promise, resolve;
import ae.sys.data : Data;
import configy.attributes : SetInfo;
import core.lifetime : move;
import cydo.agent.contract : Agent, DriverHistory, HistoryAccess, ResourceLiveState, TaskResource;
import cydo.agent.drivers.codex : CodexAgent;
import cydo.agent.resolver : TaskAgentState;
import cydo.agent.session : EndMode, EndingCause, LiveTurnSession, PermissionPromptSession, ToolPermissionRequest;
import cydo.agent.drivers.copilot : CopilotAgent;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt, ToolCallDecision, ToolCallRuling;
import cydo.domain.tasks.model : PendingPermission, ProcessState, TaskData, TaskProcessQueue,
	permissionPromptMessage;
import cydo.foundation.json : JSONFragment, jsonParse, toJson;
import cydo.foundation.testing : TestDir, drainNextTicks;
import cydo.protocol : BrowserSubmissionRejectedEvent, BrowserSubmissionRejectionKind, ContentBlock,
	HistoryOperationsMessage, ItemStartedEvent, PermissionAllow, PermissionDeny, PermissionPromptMessage, PoolStrategy, SequencedUserReceipt,
	TaskCapabilities, TaskDiagnosticEvent,
	TaskEventSeqEnvelope, TaskHistoryEndMessage, TaskHistoryStartMessage, TaskResourceKind,
	TaskStatus, TranslatedEvent, WsMessage;
import cydo.runtime.config : AgentDriver, AgentPoolConfig, PoolSpec;
import cydo.runtime.launch.types : NativeHistoryProfile;
import cydo.server.app_test_support : GatedSubmissionFixture, GatedSubmissionSession, TestPublicationProbe,
	testBrowserSubmission;
import cydo.workflow.history.pipeline : HistoryEventPipeline;
import cydo.workflow.sessions.task_runner : TaskAction, TaskRefusal, TaskSessionRunnerHost, makeTestTaskSessionRunner;
import cydo.workflow.tools.backend : WorkflowToolsHost, makeTestWorkflowToolsBackend;
import std.algorithm : canFind, filter, map;
import std.array : array;
import std.string : representation;

private final class RouteTestAgent : CopilotAgent
{
	override TaskCapabilities capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		auto caps = super.capabilities(kind, state);
		if (kind == TaskResourceKind.copilot_subagent)
			caps.send = caps.draft = caps.respond = state.routeInputOpen;
		return caps;
	}
}

private final class RouteTestOwner : GatedSubmissionSession
{
	private void delegate(EndingCause, string) ending;

	override @property void onEnding(void delegate(EndingCause, string) callback) { ending = callback; }

	void loseInput()
	{
		closed_ = true;
		ending(EndingCause.lost, "owner input lost");
	}
}

private class RouteOutputSession : GatedSubmissionSession
{
	protected void delegate(TranslatedEvent) output;
	override @property void onOutput(void delegate(TranslatedEvent) callback)
	{
		super.onOutput(callback);
		output = callback;
	}

	void emitAssistant(string text = "native reply")
	{
		output(TranslatedEvent(toJson(ItemStartedEvent(
			item_id: "native-assistant", item_type: "assistant_message", text: text)), null));
	}
}

private final class FakeRouteSession : RouteOutputSession, PermissionPromptSession, LiveTurnSession
{
	Promise!string delegate(PermissionPrompt, PermissionEscalation) requestPermission;
	ToolCallRuling delegate(ToolPermissionRequest) preToolUse;
	void delegate(string) withdraw;
	private void delegate(int) exited;
	private void delegate(string) liveTurn;
	private RouteTestOwner owner;

	this(RouteTestOwner owner) { this.owner = owner; }

	override @property bool inputClosed() { return super.inputClosed || owner.inputClosed; }
	@property void onLiveTurn(void delegate(string) callback) { liveTurn = callback; }

	void reportLiveTurn(string id)
	{
		assert(liveTurn !is null, "Route live turn callback is not bound");
		liveTurn(id);
	}

	@property void onToolPermissionRequest(typeof(requestPermission) callback) { requestPermission = callback; }
	@property void onPreToolUse(typeof(preToolUse) callback) { preToolUse = callback; }
	@property void onToolPermissionRequestWithdrawn(typeof(withdraw) callback) { withdraw = callback; }
	override @property void onExit(void delegate(int) callback) { exited = callback; }

	void closeInput() { end(EndMode.finishTurn); }

	void detach()
	{
		closed_ = true;
		exited(0);
	}

	ToolCallRuling rulePermission(string id)
	{
		return preToolUse(ToolPermissionRequest(id, "Bash", JSONFragment(`{"command":"pwd"}`)));
	}

	Promise!string raisePermission(string id)
	{
		return requestPermission(PermissionPrompt(id, "Bash", JSONFragment(`{"command":"pwd"}`)),
			PermissionEscalation.policyAsk);
	}
}

private enum OwnerKind { interactive, codex, unallocatedPool }

private final class VirtualRouteHistoryFixture
{
	enum nonce = "00000000-0000-4000-8000-000000000001";
	enum prompt = "virtual prompt";

	GatedSubmissionFixture base;
	RouteTestOwner ownerSession;
	FakeRouteSession route;
	TaskCapabilities[] childSnapshots;
	HistoryEventPipeline pipeline;
	TaskData* task;
	Promise!DriverHistory[] reads;
	size_t before;

	this(string root, OwnerKind ownerKind = OwnerKind.interactive)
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
		const codex = ownerKind == OwnerKind.codex;
		Agent agent = codex ? cast(Agent) new CodexAgent : new RouteTestAgent;
		auto config = &app.runtimeState.testConfig.agents["test"];
		config.driver = typeof(config.driver)(agent.driver, true);
		app.tasks[owner].agentName = "test";
		app.runtimeState.testAgentsByName["test"] = agent;
		app.tasks[owner].agentSessionId = "owner";

		auto resource = TaskResource(codex ? TaskResourceKind.codex_thread : TaskResourceKind.copilot_subagent,
			"child");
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
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: &app.lookupTask,
			permissionSettings: &app.permissionSettings,
			taskTypesForProject: &app.taskTypeCatalog.getTaskTypesForProject,
			entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
			sendPermissionPrompt: (int id, const PendingPermission pending) {
				app.clientHub.sendToSubscribed(id, Data(toJson(permissionPromptMessage(id, pending)).representation));
			},
			clearPermissionPrompt: (int id) {
				app.clientHub.sendToSubscribed(id, Data(toJson(PermissionPromptMessage(tid: id, input: JSONFragment("{}"))).representation));
			},
			persistNeedsAttention: (int, bool) {},
			touchTask: (int) {},
			persistLastActive: (int, long) {},
			broadcastTaskUpdate: (int) {},
		));
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: &app.lookupTask,
			taskAgent: &app.taskAgent,
			currentConfig: () => &app.runtimeState.testConfig(),
			taskTypeCatalog: app.taskTypeCatalog,
			appendResourceEvent: &pipeline.appendLive,
			shuttingDown: () => false,
			publishTaskSnapshot: (int id) {
				if (id == tid)
					childSnapshots ~= app.currentTaskCapabilities(*task);
			},
			openToolCalls: (int) {},
			closeToolCalls: (int) {},
			decideToolPermission: &app.workflowTools.decideToolPermission,
			decidePreToolUse: &app.workflowTools.decidePreToolUse,
			withdrawToolPermissionPrompt: &app.workflowTools.withdrawToolPermissionPrompt,
			failPendingPermissionPromptOnExit: &app.workflowTools.failPendingPermissionPromptOnExit,
		));
		if (ownerKind == OwnerKind.unallocatedPool)
		{
			app.tasks[owner].agentName = "pool";
			app.tasks[owner].agentSessionId = null;
			app.runtimeState.testConfig.agents.pools["pool"] =
				AgentPoolConfig(null, PoolSpec(["test"], PoolStrategy.round_robin));
			return;
		}
		ownerSession = new RouteTestOwner;
		app.taskSessionRunner.installResourceTestOwner(owner, ownerSession, agent,
			NativeHistoryProfile(agent.driver, codex ? null : root));
		route = new FakeRouteSession(ownerSession);
		app.taskSessionRunner.registerResourceSession(owner, tid, route);
		if (!codex)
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

@("An attached interactive route admits send, draft and respond")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	auto admission = f.base.app.taskSessionRunner.admitTask(*f.task);
	foreach (action; [TaskAction.send, TaskAction.draft, TaskAction.respond])
		assert(admission.decide(action).admitted);
}

@("Losing route input refuses virtual writes and publishes the child capabilities")
unittest
{
	enum Transition { detach, firstOwnerEnd, ownerInputLost, routeInputClosed, routeEndingAfterOwnerInputClosed }
	foreach (transition; [Transition.detach, Transition.firstOwnerEnd,
		Transition.ownerInputLost, Transition.routeInputClosed, Transition.routeEndingAfterOwnerInputClosed])
	{
		auto scratch = TestDir("vr");
		auto f = new VirtualRouteHistoryFixture(scratch.path);
		scope (exit) f.close();
		auto app = f.base.app;
		auto runner = app.taskSessionRunner;
		f.pipeline.whenHistoryLoaded(f.task.tid, () {});
		f.reads[0].fulfill(DriverHistory.init);
		drainNextTicks();
		assert(f.childSnapshots.length == 1 && f.childSnapshots[0].send
			&& f.childSnapshots[0].draft && f.childSnapshots[0].respond);

		final switch (transition)
		{
			case Transition.detach:
				f.route.detach();
				break;
			case Transition.firstOwnerEnd:
				app.tasks[f.base.tid].turns.observeTurn();
				runner.requestTaskEnd(f.base.tid);
				assert(app.tasks[f.base.tid].turns.endRequested && !f.ownerSession.inputClosed);
				break;
			case Transition.ownerInputLost:
				f.ownerSession.loseInput();
				assert(app.tasks[f.base.tid].ending && f.ownerSession.inputClosed);
				assert(f.route.inputClosed);
				break;
			case Transition.routeInputClosed:
				f.route.closeInput();
				assert(f.route.inputClosed);
				break;
			case Transition.routeEndingAfterOwnerInputClosed:
				f.ownerSession.closed_ = true;
				assert(f.route.inputClosed && f.childSnapshots.length == 1);
				f.route.closeInput();
				break;
		}

		auto admission = runner.admitTask(*f.task);
		foreach (action; [TaskAction.send, TaskAction.draft, TaskAction.respond])
		{
			auto decision = admission.decide(action);
			assert(!decision.admitted && decision.refusal.get.kind == TaskRefusal.Kind.unsupported);
		}
		assert(f.childSnapshots.length == 2);
		assert(f.childSnapshots[1] == admission.capabilities);
		auto published = f.childSnapshots[1];
		assert(!published.send && !published.draft && !published.respond);

		const start = f.base.socket.sent.length;
		app.handleWsMessage(f.base.socket, toJson(testBrowserSubmission(f.task.tid, f.prompt, f.nonce)));
		drainNextTicks();
		auto rejected = f.base.socket.sent[start .. $]
			.filter!(frame => jsonParse!TestPublicationProbe(frame).type == "cydo/submission_rejected")
			.map!(frame => jsonParse!BrowserSubmissionRejectedEvent(frame)).array;
		assert(rejected.length == 1);
		assert(rejected[0].tid == f.task.tid && rejected[0].correlation_id == f.nonce
			&& rejected[0].kind == BrowserSubmissionRejectionKind.delivery_failed);
		assert(f.route.sendCalls == 0 && f.ownerSession.sendCalls == 0);
	}
}

@("Route capabilities stay closed when owner input is lost after the first End")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	auto app = f.base.app;
	auto runner = app.taskSessionRunner;
	assert(f.childSnapshots.length == 1 && f.childSnapshots[0].send
		&& f.childSnapshots[0].draft && f.childSnapshots[0].respond);

	app.tasks[f.base.tid].turns.observeTurn();
	runner.requestTaskEnd(f.base.tid);
	assert(f.childSnapshots.length >= 2 && !f.route.inputClosed);
	f.ownerSession.loseInput();
	assert(f.route.inputClosed);

	foreach (caps; f.childSnapshots[1 .. $])
		assert(!caps.send && !caps.draft && !caps.respond);
	assert(f.childSnapshots[$ - 1] == runner.admitTask(*f.task).capabilities);
}

@("A route reports native turns into the child's current history generation")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.pipeline.whenHistoryLoaded(f.task.tid, () {});
	f.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();
	f.assertInstalled(0);

	const generation = f.task.history.generation;
	f.route.reportLiveTurn("turn-1");
	assert("turn-1" in f.task.history.liveNativeTurnIds);

	f.pipeline.resolveResource(f.task.tid, true);
	f.pipeline.whenHistoryLoaded(f.task.tid, () {});
	drainNextTicks();
	assert(f.reads.length == 2 && f.task.history.generation != generation && !f.task.history.isLoaded);
	assert("turn-1" !in f.task.history.liveNativeTurnIds);
	f.route.reportLiveTurn("turn-1");
	assert("turn-1" in f.task.history.liveNativeTurnIds);

	f.reads[1].fulfill(DriverHistory.init);
	drainNextTicks();
	f.assertInstalled(0);
	assert("turn-1" in f.task.history.liveNativeTurnIds);
}

@("Only the first route event carries a reported turn across a history reset")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	const tid = f.task.tid;

	f.route.reportLiveTurn("t");
	f.pipeline.resolveResource(tid, true);
	drainNextTicks();
	assert("t" !in f.task.history.liveNativeTurnIds);

	f.route.emitAssistant();
	assert("t" in f.task.history.liveNativeTurnIds);

	f.route.reportLiveTurn("u");
	f.route.emitAssistant();
	f.pipeline.resolveResource(tid, true);
	drainNextTicks();
	f.route.emitAssistant();
	assert("u" !in f.task.history.liveNativeTurnIds);
}

@("An unallocated owner pool does not grant virtual draft capabilities")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path, OwnerKind.unallocatedPool);
	scope (exit) f.close();
	auto app = f.base.app;
	assert(app.taskAgent(f.base.tid).name.state == TaskAgentState.unallocatedPool);

	auto caps = app.taskSessionRunner.admitTask(*f.task).capabilities;
	assert(!caps.send && !caps.draft && !caps.configure);
}

@("An interactive virtual route cannot approve a retry")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	auto admission = f.base.app.taskSessionRunner.admitTask(*f.task);
	assert(admission.decide(TaskAction.respond).admitted);
	assert(!admission.capabilities.approve_retry);
	auto retry = admission.decide(TaskAction.approve_retry);
	assert(!retry.admitted && retry.refusal.get.kind == TaskRefusal.Kind.unsupported);
}

@("A Codex child retains fork admission during its owner's first End")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path, OwnerKind.codex);
	scope (exit) f.close();
	auto app = f.base.app;
	auto runner = app.taskSessionRunner;
	assert(runner.admitTask(*f.task).decide(TaskAction.fork).admitted);

	auto owner = app.lookupTask(f.base.tid);
	owner.turns.observeTurn();
	runner.requestTaskEnd(owner.tid);

	assert(owner.turns.endRequested && !f.ownerSession.inputClosed && !f.route.inputClosed);
	assert(runner.admitTask(*f.task).decide(TaskAction.fork).admitted);
	assert(f.childSnapshots.length == 1);
}

@("A virtual route permission prompt is answered on the child task")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	auto app = f.base.app;
	app.taskSessionRunner.sessions_[f.base.tid].sessionConfig.permissions.policy = "ask";
	assert(f.route.rulePermission("t1").decision == ToolCallDecision.ask);

	string decision;
	f.route.raisePermission("t1").then((string value) { decision = value; }).ignoreResult();
	drainNextTicks();
	assert(decision is null && f.frames.length == 1);
	auto prompt = jsonParse!PermissionPromptMessage(f.frames[0]);
	assert(prompt.type == "permission_prompt" && prompt.tid == f.task.tid && prompt.tool_use_id == "t1");
	assert(f.task.hasPendingQuestion && !app.tasks[f.base.tid].hasPendingQuestion);

	app.handleWsMessage(f.base.socket, toJson(WsMessage(type: "permission_prompt_response",
		tid: f.task.tid, tool_use_id: "t1", content: JSONFragment(toJson(`{"behavior":"allow"}`)))));
	drainNextTicks();
	assert(jsonParse!PermissionAllow(decision).behavior == "allow");
	assert(!f.task.hasPendingQuestion);
}

@("A virtual route uses the owner's bound permission policy")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	auto app = f.base.app;
	f.task.agentName = "test";
	app.runtimeState.testConfig.agents["test"].permissions.policy = SetInfo!string("allow");
	assert(app.permissionSettings(f.task).policy == "allow");
	app.taskSessionRunner.sessions_[f.base.tid].sessionConfig.permissions.policy = "deny";

	assert(f.route.rulePermission("t1").decision == ToolCallDecision.deny);
}

@("Detaching a virtual route settles and clears its permission prompt")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	auto app = f.base.app;
	app.taskSessionRunner.sessions_[f.base.tid].sessionConfig.permissions.policy = "ask";
	string decision;
	f.route.raisePermission("t1").then((string value) { decision = value; }).ignoreResult();
	assert(f.task.hasPendingQuestion);

	f.route.detach();
	drainNextTicks();
	auto denied = jsonParse!PermissionDeny(decision);
	assert(denied.behavior == "deny" && denied.message == "Task exited");
	assert(!f.task.hasPendingQuestion && !f.task.needsAttention);
	assert(f.frames.length == 2);
	auto cleared = jsonParse!PermissionPromptMessage(f.frames[1]);
	assert(cleared.type == "permission_prompt" && cleared.tid == f.task.tid && cleared.tool_use_id.length == 0);

	auto replacement = new FakeRouteSession(f.ownerSession);
	app.taskSessionRunner.registerResourceSession(f.base.tid, f.task.tid, replacement);
	scope (exit) replacement.detach();
	string replacementDecision;
	replacement.raisePermission("t1").then((string value) {
		replacementDecision = value;
	}).ignoreResult();
	const beforeWithdrawal = f.frames.length;
	f.route.withdraw("t1");
	drainNextTicks();
	assert(f.task.hasPendingQuestion && replacementDecision is null);
	assert(f.frames.length == beforeWithdrawal);
}
