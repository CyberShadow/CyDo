module cydo.server.app_virtual_route_test;

import std.conv : to;

import cydo.protocol : TaskReloadReason;

version (unittest):

import ae.net.asockets : DisconnectType, socketManager;
import cydo.foundation.client : Client;
import ae.utils.promise : Promise, resolve;
import ae.sys.data : Data;
import configy.attributes : SetInfo;
import core.lifetime : move;
import cydo.agent.contract : ActionState, ActionSupport, Agent, DriverHistory, HistoryAccess, ResourceLiveState, SessionConfig, TaskResource;
import cydo.agent.drivers.agy : AgyLifecycleFixture, AgySession;
import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession;
import cydo.agent.drivers.codex : CodexAgent;
import cydo.agent.resolver : TaskAgentState;
import cydo.agent.session : AgentSubmissionReceipt, NativeHistoryMutationSession, InputState, NativeRunView, EndMode, EndingCause, MessageSource,
	LiveTurnSession, PermissionPromptSession, SessionSubmissionCancelled, SubmissionHistoryCancelled, ToolPermissionRequest;
import cydo.agent.drivers.copilot : CopilotAgent;
import cydo.agent.drivers.copilot_subagents : CopilotSubagentRunFixture;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt, ToolCallDecision, ToolCallRuling;
import cydo.domain.tasks.history_operations : NativeSessionState;
import cydo.domain.tasks.model : HistoryLeaseKind, HistoryReplayDelivery, PendingPermission, ProcessState, TaskData, TaskProcessQueue,
	permissionPromptMessage;
import cydo.protocol : KillScope;
import cydo.agent.session : NativeResourceEndHost, NativeRunHost, NativeRunView, NativeRunWatch;
import cydo.foundation.json : OwnedJSONFragment, JSONFragment, jsonParse, toJson;
import cydo.foundation.testing : TestDir, drainNextTicks;
import cydo.protocol : ContentBlock, DraftUpdatedMessage, ErrorMessage, TaskWriteResultMessage,
	HistoryOperations, ItemStartedEvent, PermissionAllow, PermissionDeny, PermissionPromptClearedMessage, PermissionPromptMessage, PoolStrategy, RequestHistory, SequencedUserReceipt,
	TaskActionRefusals, TaskDiagnosticEvent,
	TaskEventSeqEnvelope, TaskHistoryEndMessage, TaskHistoryStartMessage, TaskReloadMessage, TaskResourceKind,
	TaskStateMessage, TaskStatus, TranslatedEvent, UserMessageConsumedEvent, WsMessage, WsRequestType;
import cydo.runtime.config : AgentDriver, AgentPoolConfig, ModelSpec, PoolSpec;
import cydo.runtime.launch.types : NativeHistoryProfile;
import cydo.server.app_test_support : GatedSubmissionFixture, GatedSubmissionSession, TestCatalogPublication, TestPublicationProbe, assertTaskWriteResult;
import cydo.workflow.history.pipeline : HistoryEventPipeline;
import cydo.workflow.sessions.task_runner : TaskAction, TaskRefusal, TaskSessionRunnerHost, makeTestTaskSessionRunner;
import cydo.workflow.tools.backend : WorkflowToolsHost, makeTestWorkflowToolsBackend;
import std.algorithm : canFind, filter, find, map;
import std.array : array;
import std.string : representation;
import std.typecons : Nullable;

private final class RouteTestAgent : CopilotAgent
{
	bool writesWithoutRoute;

	override ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		auto caps = super.capabilities(kind, state);
		if (kind == TaskResourceKind.copilot_subagent)
			caps.send = caps.draft = caps.respond = state.routeInputOpen || writesWithoutRoute
				? ActionState.available : ActionState.routeInputClosed;
		return caps;
	}
}

private class RouteTestOwner : GatedSubmissionSession
{
	import cydo.agent.session : NativeRunHost;

	private void delegate(EndingCause, string) ending;
	NativeRunHost nativeRuns;

	override @property void onEnding(void delegate(EndingCause, string) callback) { ending = callback; }
	override @property NativeRunHost resourceRunHost() { return nativeRuns; }

	void closeInputAndPublish()
	{
		closed_ = true;
		publishedStateChanged();
	}

	void loseInput()
	{
		closed_ = true;
		ending(EndingCause.lost, "owner input lost");
	}
}

/// An owner that can End its Copilot subagents through a gated native control call.
private final class EndingRouteTestOwner : RouteTestOwner, NativeResourceEndHost
{
	Promise!void[] ends;

	override @property NativeRunHost resourceRunHost() { return this; }

	NativeRunWatch watch(string id, void delegate(NativeRunView) push)
	{
		static final class Watch : NativeRunWatch
		{
			void cancel() {}
		}
		return new Watch;
	}

	Promise!void interruptThread(string id) { assert(false, "No interrupt in this fixture"); }

	Promise!void endResource(string id)
	{
		ends ~= new Promise!void;
		return ends[$ - 1];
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

private class FakeRouteSession : RouteOutputSession, PermissionPromptSession, LiveTurnSession
{
	Promise!string delegate(PermissionPrompt, PermissionEscalation) requestPermission;
	ToolCallRuling delegate(ToolPermissionRequest) preToolUse;
	void delegate(string) withdraw;
	private void delegate(int) exited;
	private void delegate(string) liveTurn;
	private RouteTestOwner owner;
	bool acceptInsideSend;
	bool throwOnSend;

	override Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content,
		string correlationId, bool isContextBootstrap, string nativeSubmissionUuid, MessageSource source)
	{
		if (throwOnSend)
			throw new Exception("synchronous route refusal");
		auto index = sendCalls;
		auto submission = super.sendMessage(content, correlationId, isContextBootstrap, nativeSubmissionUuid, source);
		if (acceptInsideSend)
			acceptAndEcho(index);
		return submission;
	}

	void acceptAndEcho(size_t index, string uuid = "native-user", string turn = "native-turn")
	{
		accept(index, AgentSubmissionReceipt.appServerAccepted);
		emitEcho(contents[index][0].text, correlations[index], uuid, turn);
	}

	void emitEcho(string text, string nonce, string uuid = "native-user", string turn = "native-turn")
	{
		reportLiveTurn(turn);
		emitReportedEcho(text, nonce, uuid);
	}

	void emitReportedEcho(string text, string nonce, string uuid = "native-user")
	{
		output(nativeUserEcho(text, nonce, uuid));
	}

	void emitConsumption(string uuid, string disposition, string correlation = null, string nativeUuid = null)
	{
		output(TranslatedEvent(toJson(UserMessageConsumedEvent(uuid: uuid,
			consumed_as: disposition, correlation_id: correlation, native_uuid: nativeUuid)), null));
	}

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
		return requestPermission(PermissionPrompt(id, "Bash", OwnedJSONFragment(`{"command":"pwd"}`),
			allowForSession: false, denyReason: true),
			PermissionEscalation.policyAsk);
	}
}

private final class NativeHistoryTestRoute : FakeRouteSession, NativeHistoryMutationSession
{
	bool treeIdle = true;
	void delegate() idleChanged;

	this(RouteTestOwner owner) { super(owner); }
	@property bool nativeHistoryIdle() { return true; }
	@property bool nativeHistoryTreeIdle() { return treeIdle; }
	@property bool preservesPreUndoHistory() { return true; }
	@property void onNativeHistoryIdleChanged(void delegate() callback) { idleChanged = callback; }
	@property void onNativeUndoScopeChanged(void delegate()) {}
}

private enum OwnerKind { interactive, codex, claude, agy, unallocatedPool }

private final class VirtualRouteHistoryFixture
{
	enum nonce = "00000000-0000-4000-8000-000000000001";
	enum prompt = "virtual prompt";

	GatedSubmissionFixture base;
	RouteTestOwner ownerSession;
	ClaudeCodeSession claudeOwner;
	AgyLifecycleFixture agyOwner;
	FakeRouteSession route;
	int[] historyOperationUpdates;
	size_t firstCatalogFrame;
	HistoryEventPipeline pipeline;
	TaskData* task;
	Promise!DriverHistory[] reads;
	size_t before;

	this(string root, OwnerKind ownerKind = OwnerKind.interactive, string ownerPermissionPolicy = null,
		bool nativeHistory = false, CopilotSubagentRunFixture copilotRuns = null, RouteTestOwner owner_ = null)
	{
		if (ownerKind == OwnerKind.agy)
		{
			agyOwner = new AgyLifecycleFixture(root, exitOnRetire: false);
			agyOwner.start("owner");
			drainNextTicks();
			agyOwner.reply();
		}
		base = new GatedSubmissionFixture(":memory:", root,
			(int id, HistoryAccess access) {
				assert(id == task.tid);
				assert(access.sessionId == "owner" && access.target.id == "child");
				auto read = new Promise!DriverHistory;
				reads ~= read;
				return read;
			});
		auto app = base.app;
		firstCatalogFrame = base.socket.sent.length;
		const owner = base.tid;
		const codex = ownerKind == OwnerKind.codex;
		const claude = ownerKind == OwnerKind.claude;
		Agent agent = agyOwner !is null ? cast(Agent) agyOwner.agent
			: claude ? cast(Agent) new ClaudeCodeAgent
			: codex ? cast(Agent) new CodexAgent
			: copilotRuns !is null ? cast(Agent) new CopilotAgent : new RouteTestAgent;
		auto config = &app.runtimeState.testConfig.agents["test"];
		config.driver = typeof(config.driver)(agent.driver, true);
		app.tasks[owner].agentName = "test";
		app.runtimeState.testAgentsByName["test"] = agent;
		app.tasks[owner].agentSessionId = "owner";

		auto resource = TaskResource(claude ? TaskResourceKind.claude_subagent
			: agyOwner !is null ? TaskResourceKind.agy_subagent
			: codex ? TaskResourceKind.codex_thread : TaskResourceKind.copilot_subagent,
			"child");
		const toolUseId = (claude || agyOwner !is null) ? "launch-tool" : null;
		auto tid = app.persistence.allocateResourceTask(owner, owner, resource.kind, resource.id,
			"native-subagent", "Child", "completed", 0, 0, toolUseId);
		auto child = TaskData(tid, "", app.tasks[owner].projectPath);
		child.parentTid = owner;
		child.status = TaskStatus.completed;
		child.resource = resource;
		child.resourceToolUseId = toolUseId;
		import cydo.agent.session : NativeRunOutcome, NativeRunView;
		child.resourceNativeRun = NativeRunView(outcome: NativeRunOutcome.completed);
		child.installProcessQueue(new TaskProcessQueue((ProcessState state) => resolve(state)));
		app.tasks[tid] = move(child);
		app.taskResources.indexLoaded();
		task = app.lookupTask(tid);

		pipeline = app.historyPipeline;
		pipeline.host_.resourceFeedActivity = (int) {};
		// Keep the socket subscribed so it observes the installed generation.
		pipeline.host_.resourceHistoryInvalidated = (int id, scope Client[], TaskReloadReason, string) {
			if (id == tid)
				syncSubscriptionGeneration();
		};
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
				app.clientHub.sendToSubscribed(id, Data(toJson(PermissionPromptClearedMessage(tid: id)).representation));
			},
			persistNeedsAttention: (int, bool) {},
			touchTask: (int) {},
			persistLastActive: (int, long) {},
		));
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: &app.lookupTask,
			taskAgent: &app.taskAgent,
			currentConfig: () => &app.runtimeState.testConfig(),
			taskTypeCatalog: app.taskTypeCatalog,
			appendResourceEvent: &pipeline.appendLive,
			broadcastHistoryOperations: (int id) { historyOperationUpdates ~= id; },
			taskStopRequested: &app.outbox.stopRequested,
			shuttingDown: () => false,
			catalogChanged: &app.taskList.catalogChanged,
			resourceTids: &app.taskResources.tids,
			applyNativeRun: &app.taskResources.applyNativeRun,
			pauseAvailabilityChanged: &app.schedulePauseAvailability,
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
		SessionConfig sessionConfig;
		sessionConfig.permissions.policy = ownerPermissionPolicy;
		if (claude)
		{
			claudeOwner = new ClaudeCodeSession("claude", "owner",
				wrapperPrefix: ["sh", "-c", "cat >/dev/null"]);
			__traits(getMember, claudeOwner, "controlInitialized") = true;
			__traits(getMember, claudeOwner, "modelSwitch_") = new Promise!ModelSpec;
			app.taskSessionRunner.bindResourceTestOwner(owner, claudeOwner, agent,
				NativeHistoryProfile(agent.driver, root));
		}
		else if (agyOwner !is null)
		{
			app.taskSessionRunner.bindResourceTestOwner(owner, agyOwner.session, agent,
				agyOwner.launch.nativeHistoryProfile);
		}
		else
		{
			ownerSession = owner_ is null ? new RouteTestOwner : owner_;
			if (copilotRuns !is null)
				ownerSession.nativeRuns = copilotRuns.host;
			app.taskSessionRunner.installResourceTestOwner(owner, ownerSession, agent,
				NativeHistoryProfile(agent.driver, codex ? null : root), sessionConfig);
			route = nativeHistory ? new NativeHistoryTestRoute(ownerSession) : new FakeRouteSession(ownerSession);
			app.taskSessionRunner.registerResourceSession(owner, tid, route);
			if (!codex)
				assert(pipeline.resolveResource(tid).requireAccess().isDriverServed);
		}
		syncSubscriptionGeneration();
		before = base.socket.sent.length;
	}

	@property TaskActionRefusals[] childSnapshots()
	{
		base.app.taskList.publisher.flush();
		TaskActionRefusals[] refusals;
		foreach (frame; base.socket.sent[firstCatalogFrame .. $])
			if (jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
			{
				auto row = jsonParse!TestCatalogPublication(frame).task;
				if (row.tid == task.tid)
					refusals ~= row.action_refusals.get;
			}
		return refusals;
	}

	void syncSubscriptionGeneration()
	{
		const gen = task.history.deliveryGeneration;
		base.app.clientHub.recordHistoryDelivery(base.socket.client, task.tid,
			HistoryReplayDelivery(gen, 0));
		base.app.clientHub.subscribe(base.socket.client, task.tid, Nullable!HistoryOperations.init, gen);
	}

	void close()
	{
		base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	}

	void loadForSend()
	{
		pipeline.whenHistoryLoaded(task.tid, () {});
		reads[0].fulfill(DriverHistory.init);
		drainNextTicks();
		assertInstalled(0);
		assert(base.app.clientHub.isSubscribed(base.socket.client, task.tid));
		before = base.socket.sent.length;
	}

	void submit(string draftImageId = null, string correlation = nonce)
	{
		base.app.handleWsMessage(base.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: task.tid, base_rev: Nullable!long(task.draftRev),
			item_id: correlation, text: prompt, correlation_id: correlation,
			image_ids: draftImageId.length ? [draftImageId] : null)));
		drainNextTicks();
	}

	@property string[] historyFrames()
	{
		return frames.filter!((frame) {
			auto probe = jsonParse!TestPublicationProbe(frame);
			return probe.event.json.length || probe.unconfirmedUserEvent.json.length;
		}).array;
	}

	string[] publications(string type)
	{
		return frames.filter!(frame => jsonParse!TestPublicationProbe(frame).type == type).array;
	}

	void assertEcho(string frame, int seq, int receiptSeq, string correlation = nonce)
	{
		auto echo = itemAt(frame, seq);
		assert(echo.item_type == "user_message" && !echo.pending);
		assert(echo.correlation_id == correlation && echo.browser_nonce == correlation);
		assert(echo.content == [ContentBlock("text", prompt)]);
		assert(jsonParse!TaskEventSeqEnvelope(frame).base.json == toJson(receiptSeq));
	}

	void announceReload()
	{
		beginReload();
		drainNextTicks();
		requestReload();
	}

	void beginReload()
	{
		auto app = base.app;
		pipeline.host_.resourceHistoryInvalidated = &app.publishResourceHistoryReset;
		before = base.socket.sent.length;
		pipeline.resolveResource(task.tid, true);
	}

	void requestReload()
	{
		auto app = base.app;
		auto reloads = publications("task_reload");
		assert(reloads.length == 1 && jsonParse!TaskReloadMessage(reloads[0]).tid == task.tid);
		assert(!app.clientHub.isSubscribed(base.socket.client, task.tid));
		app.handleWsMessage(base.socket.client, toJson(RequestHistory(tid: task.tid)));
		assert(reads.length == 2 && !task.history.isLoaded);
	}

	void completeAnnouncedReload(string durableEchoTurn = null, size_t read = 1)
	{
		auto history = prefix("replayed prefix");
		// Driver-served reads omit native turns already delivered to this generation.
		if (durableEchoTurn.length && durableEchoTurn !in task.history.liveNativeTurnIds)
		{
			history.events ~= route.nativeUserEcho(prompt, nonce, "native-user");
			history.nativeTurnIds ~= durableEchoTurn;
		}
		reads[read].fulfill(history);
		drainNextTicks();
		assert(base.app.clientHub.isSubscribed(base.socket.client, task.tid));
		assert(itemAt(historyFrames[0], 0).text == "replayed prefix");
	}

	void appendReceipt()
	{
		pipeline.appendUnconfirmedUserMessage(task.tid, [ContentBlock("text", prompt)],
			null, null, nonce, null, nonce, true);
		assert(reads.length == 1 && !task.history.isLoaded && frames.length == 0);
	}

	DraftUpdatedMessage[] returns()
	{
		return publications("draft_updated").map!(frame => jsonParse!DraftUpdatedMessage(frame))
			.filter!(update => update.op.json == `"return"`).array;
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

	void assertConsumption(string frame, int seq, int base, string disposition)
	{
		auto envelope = jsonParse!TaskEventSeqEnvelope(frame);
		assert(envelope.tid == task.tid && envelope.seq == seq);
		auto consumed = jsonParse!UserMessageConsumedEvent(envelope.event.json);
		assert(consumed.type == "user_message/consumed" && consumed.consumed_as == disposition);
		assert(envelope.base.json == toJson(base), frame);
	}

	void assertReceipt(string frame, int seq, string correlation = nonce)
	{
		auto receipt = jsonParse!SequencedUserReceipt(frame);
		assert(receipt.tid == task.tid && receipt.seq == seq);
		assert(receipt.browser_nonce == correlation && receipt.correlation_id == correlation && receipt.agent_acked);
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

private void assertPlainNativeEcho(VirtualRouteHistoryFixture f, string frame, int seq)
{
	auto echo = f.itemAt(frame, seq);
	assert(echo.item_type == "user_message" && echo.uuid == "native-user" && !echo.pending);
	assert(echo.browser_nonce is null && jsonParse!TaskEventSeqEnvelope(frame).base.json == "null");
}

@("An inline route receipt and echo land before a later history reload")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();

	enum turn = "held-turn";
	f.route.acceptAndEcho(0, "native-user", turn);
	assert(f.historyFrames.length == 2);
	f.assertReceipt(f.historyFrames[0], 0);
	f.assertEcho(f.historyFrames[1], 1, 0);

	f.beginReload();
	f.requestReload();
	assert(f.historyFrames.length == 0);
	f.completeAnnouncedReload(turn);
	assert(f.historyFrames.length == 2);
	assertPlainNativeEcho(f, f.historyFrames[1], 1);

	const publications = f.frames.length;
	drainNextTicks();
	assert(f.frames.length == publications);
	assert(f.returns.length == 0);
}

@("A Copilot child keeps its draft while an owner Fork awaits history")
unittest
{
	import cydo.agent.contract : TaskHistoryResolution;
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : ErrorMessage;
	import cydo.workflow.tasks.mutations : TaskMutationServiceHost, makeTestTaskMutationService;

	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	auto app = f.base.app;
	auto owner = f.base.tid;
	auto runner = app.taskSessionRunner;
	auto agent = cast(RouteTestAgent) app.runtimeState.testAgentsByName["test"];
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, scratch.path), "owner");

	auto resolveChild = f.pipeline.host_.resolveTaskHistory;
	f.pipeline.host_.resolveTaskHistory = (int tid) =>
		tid == owner ? TaskHistoryResolution.access(access) : resolveChild(tid);
	Promise!DriverHistory read;
	auto loadChild = f.pipeline.host_.loadDriverHistory;
	f.pipeline.host_.loadDriverHistory = (int tid, HistoryAccess source) {
		if (tid != owner)
			return loadChild(tid, source);
		assert(source.sessionId == "owner" && source.target.isSession && read is null);
		return read = new Promise!DriverHistory;
	};
	auto mutations = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: &app.lookupTask,
		resolveTaskHistory: f.pipeline.host_.resolveTaskHistory,
		beginHistoryOperation: &runner.beginHistoryOperation,
		whenHistoryLoaded: &f.pipeline.whenHistoryLoaded,
	));
	app.handleWsMessage(f.base.socket.client, toJson(WsMessage(
		type: WsRequestType.set_draft, tid: f.task.tid, base_rev: Nullable!long(f.task.draftRev),
		content: JSONFragment(toJson(f.prompt)))));
	assert(f.task.draft == f.prompt);
	const revision = f.task.draftRev;

	// Use a stale anchor so the real Fork handler exits after reading history.
	app.tasks[owner].history.reset(Watermark.driverServed());
	mutations.handleForkTaskMsg((Data reply) => app.clientHub.sendTo(f.base.socket.client, reply),
		WsMessage(type: WsRequestType.fork_task, tid: owner, anchor: "stale-anchor"));
	drainNextTicks();
	assert(read !is null && f.publications("error").length == 0);

	f.submit();
	auto writes = f.publications("task_write_result");
	assert(writes.length == 1);
	auto refusal = jsonParse!TaskWriteResultMessage(writes[0]);
	assert(refusal.tid == f.task.tid && refusal.correlation_id == f.nonce);
	assert(refusal.error == "Wait for the owner history operation before sending a message");
	assert(f.task.draft == f.prompt && f.task.draftRev == revision);
	assert(f.route.sendCalls == 0);

	read.fulfill(DriverHistory.init);
	drainNextTicks();
	auto errors = f.publications("error");
	assert(errors.length == 1);
	assert(jsonParse!ErrorMessage(errors[0]).message ==
		"Fork failed: message UUID not found in task history");

	f.submit();
	assert(f.route.sendCalls == 1);
	f.route.acceptAndEcho(0);
	assert(f.historyFrames.length == 2);
	f.assertReceipt(f.historyFrames[0], 0);
	f.assertEcho(f.historyFrames[1], 1, 0);
}

@("A route echo excludes its durable turn after a reset between report and delivery")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();

	enum turn = "report-before-reset";
	f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
	f.route.reportLiveTurn(turn);
	f.beginReload();
	f.requestReload();
	assert(f.task.sending.get.id == f.nonce);
	f.route.emitReportedEcho(f.prompt, f.nonce);
	drainNextTicks();
	f.completeAnnouncedReload(turn);

	assert(f.historyFrames.length == 3);
	f.assertReceipt(f.historyFrames[1], 1);
	f.assertEcho(f.historyFrames[2], 2, 1);
	assert(f.itemAt(f.historyFrames[2], 2).uuid == "native-user");
}

@("A route echo excludes its durable turn when accepting its receipt resets history")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();

	auto resolve = f.pipeline.host_.resolveTaskHistory;
	const tid = f.task.tid;
	// Change the driver's history identity without announcing an invalidation.
	f.pipeline.host_.resolveTaskHistory = (int id) {
		auto resolution = resolve(id);
		if (id == tid)
			++resolution.resourceOwnerHistoryLineage;
		return resolution;
	};

	enum turn = "receipt-reset";
	f.route.acceptAndEcho(0, "native-user", turn);
	assert(f.reads.length == 2 && !f.task.history.isLoaded);
	f.completeAnnouncedReload(turn);

	assert(f.historyFrames.length == 3);
	f.assertReceipt(f.historyFrames[1], 1);
	f.assertEcho(f.historyFrames[2], 2, 1);
	assert(f.itemAt(f.historyFrames[2], 2).uuid == "native-user");
}

@("A superseding reload binds the retained route receipt to the durable echo")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();

	enum turn = "superseded-turn";
	f.announceReload();
	f.route.acceptAndEcho(0, "native-user", turn);
	assert(f.historyFrames.length == 0);
	assert(turn in f.task.history.liveNativeTurnIds);

	f.pipeline.resolveResource(f.task.tid, true);
	f.syncSubscriptionGeneration();
	drainNextTicks();
	assert(f.reads.length == 3 && turn !in f.task.history.liveNativeTurnIds);
	f.reads[1].fulfill(f.prefix("stale prefix"));
	drainNextTicks();
	assert(!f.task.history.isLoaded && f.historyFrames.length == 0);

	f.completeAnnouncedReload(turn, 2);
	assert(f.historyFrames.length == 3);
	assertPlainNativeEcho(f, f.historyFrames[1], 1);
	f.assertReceipt(f.historyFrames[2], 2);
	assert(jsonParse!SequencedUserReceipt(f.historyFrames[2]).base.json == "1");
}

@("Queued route submissions settle in seal order without delaying intervening output")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	enum second = "00000000-0000-4000-8000-000000000002";
	f.submit();
	f.submit(null, second);
	assert(f.route.sendCalls == 1 && f.task.outbox.length == 1);

	f.route.acceptAndEcho(0);
	f.route.emitAssistant();
	drainNextTicks();
	assert(f.route.sendCalls == 2);
	f.route.acceptAndEcho(1, "second-user", "second-turn");
	drainNextTicks();

	auto frames = f.historyFrames;
	assert(frames.length == 5 && f.task.sending.isNull);
	f.assertReceipt(frames[0], 0);
	f.assertEcho(frames[1], 1, 0);
	assert(f.itemAt(frames[2], 2).text == "native reply");
	f.assertReceipt(frames[3], 3, second);
	f.assertEcho(frames[4], 4, 3, second);
}

@("Deleting the task permits reusing its receipt key after native settlement")
unittest
{
	foreach (bool echo; [true, false])
	{
		auto scratch = TestDir("vr");
		auto f = new VirtualRouteHistoryFixture(scratch.path);
		scope (exit) f.close();
		f.loadForSend();
		f.submit();
		const tid = f.task.tid;
		if (echo)
			f.route.acceptAndEcho(0);
		const historyBeforeDeletion = f.historyFrames;
		assert(historyBeforeDeletion.length == (echo ? 2 : 0));
		f.route.detach();
		assert(f.base.app.taskResources.testIndex[f.base.tid].remove(f.task.resource));
		assert(f.base.app.tasks.remove(tid));
		f.pipeline.taskDeleted(tid);
		if (!echo)
			f.route.reject(0, "native route gone");
		drainNextTicks();

		assert(f.historyFrames == historyBeforeDeletion);
		assert(f.returns.length == 0);
		if (echo)
		{
			f.assertReceipt(f.historyFrames[0], 0);
			f.assertEcho(f.historyFrames[1], 1, 0);
		}
		assert(!f.pipeline.takeRouteReceipt(tid, f.nonce));
	}
}

@("A route rejection after a canonical echo fails fast")
unittest
{
	import ae.utils.promise : errorRejection;
	import std.exception : collectException;

	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();

	f.route.emitEcho(f.prompt, f.nonce);
	assert(f.historyFrames.length == 2);
	f.assertReceipt(f.historyFrames[0], 0);
	f.assertEcho(f.historyFrames[1], 1, 0);

	// Bridge the assertion into the promise's exception channel to exercise App.failFast.
	auto previous = errorRejection;
	scope (exit) errorRejection = previous;
	errorRejection = (Error error) nothrow => new Exception(error.msg);
	f.route.reject(0, "rejected after echo");
	auto failure = collectException(drainNextTicks());
	assert(failure !is null && failure.msg == "A rejected route submission already echoed");
	assert(f.returns.length == 0);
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
	auto events = f.historyFrames;
	assert(events.length == 2);
	assert(f.itemAt(events[0], 0).text == "loaded prefix");
	f.assertReceipt(events[1], 1);
}

@("A resource read diagnostic preserves the deferred receipt and native echo")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.appendReceipt();
	f.route.emitEcho(f.prompt, f.nonce);
	drainNextTicks();
	assert(f.historyFrames.length == 0);
	f.reads[0].reject(new Exception("driver read failed"));
	drainNextTicks();

	f.assertInstalled(3);
	assert(f.historyFrames.length == 3);
	auto envelope = jsonParse!TaskEventSeqEnvelope(f.historyFrames[0]);
	assert(envelope.tid == f.task.tid && envelope.seq == 0);
	auto diagnostic = jsonParse!TaskDiagnosticEvent(envelope.event.json);
	assert(diagnostic.body.canFind("driver read failed"));
	f.assertReceipt(f.historyFrames[1], 1);
	f.assertEcho(f.historyFrames[2], 2, 1);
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
	f.syncSubscriptionGeneration();
	drainNextTicks();

	f.assertInstalled(1);
	assert(f.task.resourceMissing && f.reads.length == 1);
	assert(f.historyFrames.length == 1);
	f.assertReceipt(f.historyFrames[0], 0);
	f.reads[0].fulfill(f.prefix("stale prefix"));
	drainNextTicks();
	assert(f.historyFrames.length == 1);
}

@("A second resource reset carries the receipt into the replacement read")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.appendReceipt();
	f.pipeline.resolveResource(f.task.tid, true);
	f.syncSubscriptionGeneration();
	drainNextTicks();
	assert(f.reads.length == 2);
	f.reads[0].fulfill(f.prefix("stale prefix"));
	drainNextTicks();
	assert(!f.task.history.isLoaded && f.historyFrames.length == 0);
	f.reads[1].fulfill(f.prefix("replacement prefix"));
	drainNextTicks();

	f.assertInstalled(2);
	assert(f.historyFrames.length == 2);
	assert(f.itemAt(f.historyFrames[0], 0).text == "replacement prefix");
	f.assertReceipt(f.historyFrames[1], 1);
}

@("A buffered route echo follows the deferred receipt")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.appendReceipt();
	f.route.emitEcho(f.prompt, f.nonce);
	drainNextTicks();
	assert(f.historyFrames.length == 0);
	f.reads[0].fulfill(f.prefix("loaded prefix"));
	drainNextTicks();

	f.assertInstalled(3);
	auto historyFrames = f.historyFrames;
	assert(historyFrames.length == 3);
	assert(f.itemAt(historyFrames[0], 0).text == "loaded prefix");
	f.assertReceipt(historyFrames[1], 1);
	auto echo = f.itemAt(historyFrames[2], 2);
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
	f.pipeline.handleRequestHistory(f.base.socket.client, f.task.tid, 1);
	f.route.emitEcho(f.prompt, f.nonce);
	drainNextTicks();
	assert(f.frames.length == f.publications("task_updated").length
		+ f.publications("task_catalog_updated").length);
	f.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();

	f.assertInstalled(2);
	auto frames = f.frames.filter!(frame => !jsonParse!TestPublicationProbe(frame).isCatalogUpdate).array;
	assert(frames.length == 6, toJson(f.frames));
	assert(jsonParse!TestPublicationProbe(frames[0]).type == "task_details");
	auto start = jsonParse!TaskHistoryStartMessage(frames[1]);
	assert(start.type == "task_history_start" && start.tid == f.task.tid);
	assert(start.total == 1 && start.window_start == 1 && start.history_length == 2);
	assert(f.itemAt(frames[2], 1).correlation_id == f.nonce);
	auto state = jsonParse!TaskStateMessage(frames[3]);
	assert(state.type == "task_state" && state.tid == f.task.tid);
	auto end = jsonParse!TaskHistoryEndMessage(frames[4]);
	assert(end.type == "task_history_end" && end.tid == f.task.tid);
	f.assertReceipt(frames[5], 0);
}

@("A virtual history undo reload sends its anchor to a subscribed client")
unittest
{

	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.pipeline.whenHistoryLoaded(f.task.tid, () {});
	f.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();

	f.pipeline.host_.resourceHistoryInvalidated = &f.base.app.publishResourceHistoryReset;
	f.before = f.base.socket.sent.length;
	f.pipeline.resourceHistoryUndone(f.task.tid, "before:prompt");
	drainNextTicks();
	auto reloads = f.publications("task_reload");
	assert(reloads.length == 1);
	auto message = jsonParse!TaskReloadMessage(reloads[0]);
	assert(message.tid == f.task.tid && message.reason == TaskReloadReason.undo);
	assert(message.undo_anchor == "before:prompt");
}

@("History operations distinguish ready, subtree-busy and detached virtual routes")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path, nativeHistory: true);
	scope (exit) f.close();
	auto publisher = f.base.app.historyOperationsPublisher;
	assert(publisher.nativeSessionState(f.task.tid) == NativeSessionState.liveReady);

	(cast(NativeHistoryTestRoute) f.route).treeIdle = false;
	assert(publisher.nativeSessionState(f.task.tid) == NativeSessionState.liveSubtreeBusy);

	f.route.detach();
	assert(publisher.nativeSessionState(f.task.tid) == NativeSessionState.liveBusy);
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

@("A Codex virtual history lease publishes the owner's Pause availability")
unittest
{
	import cydo.protocol : TaskUpdatedMessage;

	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path, OwnerKind.codex);
	scope (exit) f.close();
	auto app = f.base.app;
	const owner = f.base.tid;
	app.taskList.publisher.detailsFor(owner);

	void assertOwnerPublication(size_t from, bool leased)
	{
		foreach_reverse (frame; f.base.socket.sent[from .. $])
			if (jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
			{
				auto update = jsonParse!TestCatalogPublication(frame);
				if (update.task.tid == owner)
				{
					assert((update.task.action_refusals.get.pause == "Fork or undo is in progress") == leased);
					return;
				}
			}
		assert(false, "The virtual history lease must mark the owner's catalog row");
	}

	auto start = f.base.socket.sent.length;
	auto release = app.taskSessionRunner.beginHistoryOperation(f.task.tid, HistoryLeaseKind.mutation);
	drainNextTicks();
	assertOwnerPublication(start, true);
	start = f.base.socket.sent.length;
	release();
	drainNextTicks();
	assertOwnerPublication(start, false);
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
		assert(f.childSnapshots.length == 1 && f.childSnapshots[0].send.isNull
			&& f.childSnapshots[0].draft.isNull && f.childSnapshots[0].respond.isNull);

		final switch (transition)
		{
			case Transition.detach:
				f.route.detach();
				break;
			case Transition.firstOwnerEnd:
				app.tasks[f.base.tid].observeTurn();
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
				f.ownerSession.loseInput();
				assert(f.route.inputClosed);
				f.route.closeInput();
				break;
		}

		auto admission = runner.admitTask(*f.task);
		foreach (action; [TaskAction.send, TaskAction.draft, TaskAction.respond])
		{
			auto decision = admission.decide(action);
			assert(!decision.admitted && decision.refusal.get.kind == TaskRefusal.Kind.resourceState
				&& decision.refusal.get.state == ActionState.routeInputClosed);
		}
		assert(f.childSnapshots.length == 2);
		assert(f.childSnapshots[1] == app.currentTaskRefusals(*f.task));
		auto published = f.childSnapshots[1];
		assert(!published.send.isNull && !published.draft.isNull && !published.respond.isNull);

		const start = f.base.socket.sent.length;
		f.submit();
		auto rejected = f.base.socket.sent[start .. $]
			.find!(frame => jsonParse!TestPublicationProbe(frame).type == "task_write_result");
		assert(rejected.length > 0);
		auto result = jsonParse!TaskWriteResultMessage(rejected[0]);
		assert(result.error == "The owning session cannot accept input now");
		assert(f.route.sendCalls == 0);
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
	assert(f.childSnapshots.length == 1 && f.childSnapshots[0].send.isNull
		&& f.childSnapshots[0].draft.isNull && f.childSnapshots[0].respond.isNull);

	app.tasks[f.base.tid].observeTurn();
	runner.requestTaskEnd(f.base.tid);
	assert(f.childSnapshots.length >= 2 && !f.route.inputClosed);
	f.ownerSession.loseInput();
	assert(f.route.inputClosed);

	foreach (caps; f.childSnapshots[1 .. $])
		assert(!caps.send.isNull && !caps.draft.isNull && !caps.respond.isNull);
	assert(f.childSnapshots[$ - 1] == app.currentTaskRefusals(*f.task));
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

	auto admission = app.taskSessionRunner.admitTask(*f.task);
	foreach (action; [TaskAction.send, TaskAction.draft, TaskAction.configure])
		assert(!admission.decide(action).admitted);
}

@("An interactive virtual route cannot approve a retry")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	auto admission = f.base.app.taskSessionRunner.admitTask(*f.task);
	assert(admission.decide(TaskAction.respond).admitted);
	auto retry = admission.decide(TaskAction.approve_retry);
	assert(!retry.admitted && retry.refusal.get.kind == TaskRefusal.Kind.unsupported);
}

@("A paused owner blocks virtual Interrupt and Fork with their published refusals")
unittest
{
	import cydo.protocol : ErrorMessage;

	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path, OwnerKind.codex);
	scope (exit) f.close();
	auto app = f.base.app;
	auto owner = app.lookupTask(f.base.tid);
	auto tid = f.task.tid;
	assert(app.userAdmission(*f.task).decide(TaskAction.fork).admitted);

	f.ownerSession.frozenForTest = true;
	owner.paused = true;
	app.taskList.catalogChanged(tid);
	app.taskList.publisher.flush();
	auto snapshot = jsonParse!TestCatalogPublication(f.base.socket.sent[$ - 1]).task;
	assert(snapshot.tid == tid);
	foreach (command, refusal; ["interrupt": snapshot.action_refusals.get.interrupt,
		"fork_task": snapshot.action_refusals.get.fork])
	{
		auto reason = refusal.get;
		assert(reason == "The owning task is paused" && !f.task.paused);

		auto before = f.base.socket.sent.length;
		app.handleWsMessage(f.base.socket.client, toJson(WsMessage(type: to!WsRequestType(command), tid: tid)));
		assert(f.base.socket.sent.length == before + 1, command);
		auto error = jsonParse!ErrorMessage(f.base.socket.sent[before]);
		assert(error.type == "error" && error.tid == tid && error.message == reason, command);
	}
}

@("Closing a live Claude owner's input republishes its child's Interrupt refusal")
unittest
{
	import cydo.agent.contract : ResourceRunState;
	import cydo.domain.tasks.model : ResourceRunTail;
	import cydo.protocol : ErrorMessage;

	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path, OwnerKind.claude);
	scope (exit)
	{
		f.close();
		__traits(getMember, f.claudeOwner, "process").closeInput();
		socketManager.loop();
	}
	auto app = f.base.app;
	auto tid = f.task.tid;
	f.task.mutateResourceTail((ref ResourceRunTail tail) { tail.observe("run", ResourceRunState.running); });
	assert(app.currentTaskRefusals(*f.task).interrupt.isNull);
	assert(f.claudeOwner.publishedInputState == InputState.busy && !f.claudeOwner.inputClosed);
	__traits(getMember, f.claudeOwner, "process").closeInput();
	assert(f.claudeOwner.publishedInputState == InputState.busy && f.claudeOwner.inputClosed);
	app.taskList.publisher.flush();
	auto snapshot = jsonParse!TestCatalogPublication(f.base.socket.sent[$ - 1]).task;
	assert(snapshot.tid == tid && snapshot.action_refusals.get.interrupt == "The owning session cannot accept input now");
	app.handleWsMessage(f.base.socket.client, toJson(WsMessage(type: WsRequestType.interrupt, tid: tid)));
	auto error = jsonParse!ErrorMessage(f.base.socket.sent[$ - 1]);
	assert(error.tid == tid && error.message == snapshot.action_refusals.get.interrupt.get);
}

private void assertChildControlRefusal(VirtualRouteHistoryFixture fixture, WsRequestType command, string reason)
{
	auto ws = fixture.base.socket;
	const before = ws.sent.length;
	fixture.base.app.handleWsMessage(ws.client, toJson(WsMessage(type: command, tid: fixture.task.tid)));
	drainNextTicks();
	auto errors = ws.sent[before .. $]
		.filter!(frame => jsonParse!TestPublicationProbe(frame).type == "error").array;
	assert(errors.length == 1);
	auto error = jsonParse!ErrorMessage(errors[0]);
	assert(error.tid == fixture.task.tid && error.message == reason, error.message);
}

@("Closing a live Copilot owner's input republishes the child's control refusals")
unittest
{
	foreach (running; [false, true])
	{
		auto scratch = TestDir("vr-copilot-owner-input");
		auto nativeRuns = new CopilotSubagentRunFixture;
		auto f = new VirtualRouteHistoryFixture(scratch.path, copilotRuns: nativeRuns);
		scope (exit) f.close();
		nativeRuns.report(running ? "running" : "idle");
		drainNextTicks();
		auto before = f.childSnapshots;
		assert(before.length && before[$ - 1].send.isNull && before[$ - 1].draft.isNull);
		assert(running ? before[$ - 1].interrupt.isNull : before[$ - 1].stop.isNull);

		f.ownerSession.closeInputAndPublish();
		assert(f.ownerSession.alive);
		auto after = f.childSnapshots;
		assert(after.length == before.length + 1);
		auto refusal = after[$ - 1];
		enum reason = "The owning session is not running";
		assert(refusal.send == reason && refusal.draft == reason);
		assert(refusal.stop == reason && refusal.interrupt == reason);
		assertChildControlRefusal(f, running ? WsRequestType.interrupt : WsRequestType.close_stdin, reason);
		assert(nativeRuns.cancels == 0);
	}
}

@("A second Copilot child End uses the published refusal while cancellation is held")
unittest
{
	auto scratch = TestDir("vr-copilot-end-pending");
	auto nativeRuns = new CopilotSubagentRunFixture;
	auto f = new VirtualRouteHistoryFixture(scratch.path, copilotRuns: nativeRuns);
	scope (exit) f.close();
	nativeRuns.report("idle");
	drainNextTicks();
	auto before = f.childSnapshots;
	assert(before.length && before[$ - 1].stop.isNull);

	auto ws = f.base.socket;
	f.base.app.handleWsMessage(ws.client, toJson(WsMessage(type: WsRequestType.close_stdin, tid: f.task.tid)));
	drainNextTicks();
	assert(nativeRuns.cancels == 1);
	auto pending = f.childSnapshots;
	assert(pending.length == before.length + 1 && pending[$ - 1].stop == "This task is already ending");
	assertChildControlRefusal(f, WsRequestType.close_stdin, pending[$ - 1].stop.get);
	assert(nativeRuns.cancels == 1);

	nativeRuns.declineCancellation();
	drainNextTicks();
	assert(f.childSnapshots[$ - 1].stop.isNull);
}

@("A retiring Antigravity worker republishes Interrupt refusal before its child settles")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : ErrorMessage;

	auto scratch = TestDir("vr-agy");
	auto f = new VirtualRouteHistoryFixture(scratch.path, OwnerKind.agy);
	scope (exit)
	{
		f.close();
		f.agyOwner.confirmExit(0);
		drainNextTicksAndDueTimers();
		assert(!f.task.isRunning(false));
		f.agyOwner.assertLeaseFree();
	}

	auto app = f.base.app;
	auto tid = f.task.tid;
	auto owner = cast(AgySession) f.agyOwner.session;
	__traits(getMember, owner, "subagentRuns_").start(f.task.resource.id);
	assert(owner.alive && !owner.inputClosed && f.task.isRunning(false));
	assert(app.currentTaskRefusals(*f.task).interrupt.isNull);
	f.agyOwner.confirmExit(0);
	assert(!owner.alive && owner.inputClosed && f.task.isRunning(false));
	app.taskList.publisher.flush();
	auto snapshot = jsonParse!TestCatalogPublication(f.base.socket.sent[$ - 1]).task;
	assert(snapshot.tid == tid && snapshot.action_refusals.get.interrupt == "The owning session cannot accept input now");
	app.handleWsMessage(f.base.socket.client, toJson(WsMessage(type: WsRequestType.interrupt, tid: tid)));
	auto error = jsonParse!ErrorMessage(f.base.socket.sent[$ - 1]);
	assert(error.tid == tid && error.message == snapshot.action_refusals.get.interrupt.get);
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
	owner.observeTurn();
	runner.requestTaskEnd(owner.tid);

	assert(owner.turns.endRequested && !f.ownerSession.inputClosed && !f.route.inputClosed);
	assert(runner.admitTask(*f.task).decide(TaskAction.fork).admitted);
	assert(f.childSnapshots.length == 1);
}

@("A virtual route permission prompt is answered on the child task")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path, ownerPermissionPolicy: "ask");
	scope (exit) f.close();
	auto app = f.base.app;
	assert(f.route.rulePermission("t1").decision == ToolCallDecision.ask);

	string decision;
	f.route.raisePermission("t1").then((string value) { decision = value; }).ignoreResult();
	drainNextTicks();
	auto prompts = f.publications("permission_prompt");
	assert(decision is null && prompts.length == 1, toJson(f.frames));
	auto prompt = jsonParse!PermissionPromptMessage(prompts[0]);
	assert(prompt.type == "permission_prompt" && prompt.tid == f.task.tid && prompt.tool_use_id == "t1");
	assert(f.task.hasPendingQuestion && !app.tasks[f.base.tid].hasPendingQuestion);

	import std.exception : assertThrown;

	auto answer = WsMessage(type: WsRequestType.permission_prompt_response, tid: f.task.tid, tool_use_id: "t1",
		content: JSONFragment(toJson(`{"behavior":"allow"}`)));
	auto first = f.base.socket.sent.length;
	assertThrown(app.handleWsMessage(f.base.socket.client, toJson(answer)));
	assert(f.base.socket.sent.length == first);
	assert(decision is null && f.task.hasPendingQuestion);

	answer.correlation_id = "virtual-permission-answer";
	app.handleWsMessage(f.base.socket.client, toJson(answer));
	assertTaskWriteResult(f.base.socket.sent[$ - 1], answer);
	drainNextTicks();
	assert(jsonParse!PermissionAllow(decision).behavior == "allow");
	assert(!f.task.hasPendingQuestion);
}

@("A virtual route uses the owner's bound permission policy")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path, ownerPermissionPolicy: "deny");
	scope (exit) f.close();
	auto app = f.base.app;
	f.task.agentName = "test";
	app.runtimeState.testConfig.agents["test"].permissions.policy = SetInfo!string("allow");
	assert(app.permissionSettings(f.task).policy == "allow");

	assert(f.route.rulePermission("t1").decision == ToolCallDecision.deny);
}

@("Detaching a virtual route settles and clears its permission prompt")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path, ownerPermissionPolicy: "ask");
	scope (exit) f.close();
	auto app = f.base.app;
	string decision;
	f.route.raisePermission("t1").then((string value) { decision = value; }).ignoreResult();
	assert(f.task.hasPendingQuestion);

	f.route.detach();
	drainNextTicks();
	auto denied = jsonParse!PermissionDeny(decision);
	assert(denied.behavior == "deny" && denied.message == "Task exited");
	assert(!f.task.hasPendingQuestion && !f.task.needsAttention);
	auto prompts = f.publications("permission_prompt");
	assert(prompts.length == 2, toJson(f.frames));
	auto cleared = jsonParse!PermissionPromptClearedMessage(prompts[1]);
	assert(cleared.type == "permission_prompt" && cleared.tid == f.task.tid && cleared.tool_use_id.json == "null");

	auto replacement = new FakeRouteSession(f.ownerSession);
	app.taskSessionRunner.registerResourceSession(f.base.tid, f.task.tid, replacement);
	scope (exit) replacement.detach();
	string replacementDecision;
	replacement.raisePermission("t1").then((string value) {
		replacementDecision = value;
	}).ignoreResult();
	app.taskList.publisher.flush();
	const beforeWithdrawal = f.frames.length;
	f.route.withdraw("t1");
	drainNextTicks();
	assert(f.task.hasPendingQuestion && replacementDecision is null);
	assert(f.frames.length == beforeWithdrawal);
}

@("A virtual browser send publishes a receipt and its native echo without starting a task turn")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	auto owner = f.base.app.lookupTask(f.base.tid);
	const ownerStatus = owner.status;
	const childStatus = f.task.status;
	f.task.title = "Existing child title";
	f.task.needsAttention = true;
	size_t ownerQueueChanges;
	owner.processQueue.observePendingChanges(() { ++ownerQueueChanges; });

	f.submit();
	assert(f.route.sendCalls == 1 && f.route.sources == [MessageSource.user]);
	assert(f.route.correlations == [f.nonce]);
	assert(f.route.contents[0] == [ContentBlock("text", f.prompt)]);
	assert(f.historyFrames.length == 0 && !f.task.turns.submissionPending);
	f.route.acceptAndEcho(0);
	drainNextTicks();

	assert(f.historyFrames.length == 2);
	f.assertReceipt(f.historyFrames[0], 0);
	f.assertEcho(f.historyFrames[1], 1, 0);
	assert(f.task.sending.isNull);
	assert(f.task.status == childStatus && f.task.title == "Existing child title");
	assert(f.task.needsAttention && !f.task.firstSubmissionAccepted && f.task.turns.quiescent);
	assert(f.ownerSession.sendCalls == 0 && ownerQueueChanges == 0 && !owner.processQueue.alivePending);
	assert(owner.status == ownerStatus && owner.turns.quiescent);

}

@("A sealed browser message is delivered through the writable virtual route")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();

	f.base.app.handleWsMessage(f.base.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: f.task.tid, base_rev: Nullable!long(f.task.draftRev),
		item_id: f.nonce, text: f.prompt, correlation_id: "seal")));
	drainNextTicks();

	assert(f.route.sendCalls == 1, "The sealed prompt did not reach the writable child route: "
		~ toJson(f.frames));
	assert(f.route.contents[0] == [ContentBlock("text", f.prompt)]);
	assert(f.route.sources == [MessageSource.user]);
	assert(f.ownerSession.sendCalls == 0);
	assert(f.task.sending.get.id == f.nonce);
	f.route.acceptAndEcho(0);
	drainNextTicks();
	assert(f.task.sending.isNull && f.task.outbox.length == 0);
}

@("Sealing clears a virtual draft and accepting consumes its image")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.route.acceptsImages = true;
	auto app = f.base.app;
	enum imageId = "00000000-0000-4000-8000-000000000201";
	f.base.uploadTestDraftPng(f.task.tid, imageId);
	f.task.draft = f.prompt;

	f.submit(imageId);
	assert(f.route.sendCalls == 1 && f.task.draft.length == 0 && f.task.draftImages.length == 0);
	f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(f.task.draft.length == 0 && f.task.draftImages.length == 0);
	assert(app.persistence.loadDraftImage(f.task.tid, imageId).isNull);
}

@("A virtual browser send with an image the route refuses is rejected and keeps the draft")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.route.acceptsImages = false;
	auto app = f.base.app;
	const tid = f.task.tid;
	enum imageId = "00000000-0000-4000-8000-000000000201";
	app.handleWsMessage(f.base.socket.client, toJson(WsMessage(type: WsRequestType.set_draft, tid: tid,
		base_rev: Nullable!long(f.task.draftRev), content: JSONFragment(toJson(f.prompt)))));
	f.base.uploadTestDraftPng(tid, imageId);
	auto image = app.persistence.loadDraftImage(tid, imageId).get;
	assert(f.task.draft == f.prompt && f.task.draftImages == [image.meta]);

	f.submit(imageId);

	assert(f.route.sendCalls == 0);
	assert(f.returns.length == 1);
	assert(f.returns[0].reason is null);
	auto diagnostic = jsonParse!TaskDiagnosticEvent(jsonParse!TaskEventSeqEnvelope(f.historyFrames[0]).event.json);
	assert(diagnostic.subject == "Message returned to the composer");
	assert(!diagnostic.body.length);
	assert(f.task.sending.isNull);
	assert(f.task.draft == f.prompt && f.task.draftImages == [image.meta]);
	assert(app.persistence.loadTasks().find!(row => row.tid == tid)[0].draft == f.prompt);
	assert(app.persistence.loadDraftImage(tid, imageId).get == image);
	assert(app.persistence.loadComposerImages(tid) == [image.meta]);
}

@("A stale virtual route receipt returns the outbox item")
unittest
{
	enum Transition { replacement, ownerEnding, ownerEndRequested }
	foreach (transition; [Transition.replacement, Transition.ownerEnding, Transition.ownerEndRequested])
	{
		auto scratch = TestDir("vr");
		auto f = new VirtualRouteHistoryFixture(scratch.path);
		scope (exit) f.close();
		f.loadForSend();
		auto runner = f.base.app.taskSessionRunner;
		auto owner = f.base.app.lookupTask(f.base.tid);

		f.submit();
		assert(f.route.sendCalls == 1 && f.task.sending.get.id == f.nonce);
		auto original = f.route;
		final switch (transition)
		{
			case Transition.replacement:
				original.detach();
				f.route = new FakeRouteSession(f.ownerSession);
				runner.registerResourceSession(owner.tid, f.task.tid, f.route);
				assert(runner.admitTask(*f.task).decide(TaskAction.send).admitted);
				break;
			case Transition.ownerEnding:
				f.ownerSession.loseInput();
				assert(owner.ending);
				break;
			case Transition.ownerEndRequested:
				owner.observeTurn();
				runner.requestTaskEnd(owner.tid);
				assert(owner.turns.endRequested && !f.ownerSession.inputClosed);
				break;
		}
		original.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();

		assert(f.returns.length == 1);
		assert(f.returns[0].reason == "Session ended before the message was delivered");
		assert(f.task.sending.isNull && f.task.draft == f.prompt);
		assert(original.sendCalls == 1);
		if (transition == Transition.replacement)
			assert(f.route.sendCalls == 0);
	}
}

@("A native rejection on a current virtual route returns the item for another seal")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();

	f.submit();
	assert(f.route.sendCalls == 1 && f.task.sending.get.id == f.nonce);
	f.route.reject(0, "native send refused");
	drainNextTicks();
	assert(f.returns.length == 1 && f.returns[0].reason == "native send refused");
	assert(f.task.sending.isNull && f.task.draft == f.prompt);

	enum retry = "00000000-0000-4000-8000-000000000209";
	f.submit(null, retry);
	assert(f.route.sendCalls == 2);
	f.route.accept(1, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(f.historyFrames.length == 2);
	auto diagnostic = jsonParse!TaskDiagnosticEvent(jsonParse!TaskEventSeqEnvelope(f.historyFrames[0]).event.json);
	assert(diagnostic.subject == "Message returned to the composer" && diagnostic.body == "native send refused");
	f.assertReceipt(f.historyFrames[1], 1, retry);
}

@("A virtual send accepted during resource reload reaches the subscriber after the install")
unittest
{
	enum Install { success, superseded, diagnostic, missing }
	foreach (install; [Install.success, Install.superseded, Install.diagnostic, Install.missing])
	{
		auto scratch = TestDir("vr");
		auto f = new VirtualRouteHistoryFixture(scratch.path);
		scope (exit) f.close();
		f.loadForSend();
		f.submit();
		assert(f.route.sendCalls == 1 && f.task.sending.get.id == f.nonce);

		const lineage = f.task.history.lineage;
		f.pipeline.resolveResource(f.task.tid, true);
		f.pipeline.whenHistoryLoaded(f.task.tid, () {});
		assert(f.reads.length == 2 && !f.task.history.isLoaded && f.task.history.lineage != lineage);
		if (install == Install.superseded)
		{
			f.pipeline.resolveResource(f.task.tid, true);
			f.syncSubscriptionGeneration();
			drainNextTicks();
			assert(f.reads.length == 3);
			f.reads[1].fulfill(f.prefix("superseded prefix"));
			drainNextTicks();
			assert(!f.task.history.isLoaded && f.historyFrames.length == 0);
		}
		f.route.acceptAndEcho(0);
		drainNextTicks();
		assert(f.historyFrames.length == 0 && f.returns.length == 0);
		assert(!f.task.history.isLoaded && f.task.sendingReceiptAccepted);

		final switch (install)
		{
			case Install.success:
			case Install.superseded:
				f.reads[$ - 1].fulfill(f.prefix("reloaded prefix"));
				drainNextTicks();
				f.assertInstalled(3);
				assert(f.historyFrames.length == 3);
				assert(f.itemAt(f.historyFrames[0], 0).text == "reloaded prefix");
				f.assertReceipt(f.historyFrames[1], 1);
				f.assertEcho(f.historyFrames[2], 2, 1);
				break;
			case Install.diagnostic:
				f.reads[1].reject(new Exception("reload failed"));
				drainNextTicks();
				f.assertInstalled(3);
				assert(f.historyFrames.length == 3);
				auto envelope = jsonParse!TaskEventSeqEnvelope(f.historyFrames[0]);
				assert(envelope.tid == f.task.tid && envelope.seq == 0);
				assert(jsonParse!TaskDiagnosticEvent(envelope.event.json).body.canFind("reload failed"));
				f.assertReceipt(f.historyFrames[1], 1);
				f.assertEcho(f.historyFrames[2], 2, 1);
				break;
			case Install.missing:
				f.task.resourceMarkerAbsent = true;
				f.pipeline.resolveResource(f.task.tid, true);
				f.syncSubscriptionGeneration();
				drainNextTicks();
				f.assertInstalled(1);
				assert(f.task.resourceMissing && f.historyFrames.length == 1);
				f.assertReceipt(f.historyFrames[0], 0);
				f.reads[1].fulfill(f.prefix("superseded prefix"));
				drainNextTicks();
				assert(f.historyFrames.length == 1);
				break;
		}
	}
}

@("A native echo uses the retained browser receipt after an announced resource reload clears reservations")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();
	assert(f.route.sendCalls == 1 && f.task.sending.get.id == f.nonce);

	// Seed a generation-scoped reservation to verify that the reload clears it.
	assert(!f.task.hasAppServerAcceptedCorrelationForTest(f.nonce));
	f.task.reserveAppServerAcceptedCorrelation(f.nonce, f.task.history.generation, true);
	f.announceReload();
	assert(!f.task.hasAppServerAcceptedCorrelationForTest(f.nonce));

	f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(!f.task.history.isLoaded && f.historyFrames.length == 0);
	assert(f.returns.length == 0);
	f.completeAnnouncedReload();
	f.assertInstalled(2);
	assert(f.historyFrames.length == 2);
	f.assertReceipt(f.historyFrames[1], 1);

	f.route.emitEcho(f.prompt, f.nonce, "native-user");
	drainNextTicks();
	assert(f.historyFrames.length == 3);
	f.assertEcho(f.historyFrames[2], 2, 1);
}

@("A native echo after reload is delivered without a nonce when the published receipt is gone")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();
	f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(f.historyFrames.length == 1);
	f.assertReceipt(f.historyFrames[0], 0);

	f.announceReload();
	f.completeAnnouncedReload();
	f.assertInstalled(1);
	assert(f.historyFrames.length == 1);

	f.route.emitEcho(f.prompt, f.nonce, "native-user");
	drainNextTicks();
	assert(f.historyFrames.length == 2);
	auto echo = f.itemAt(f.historyFrames[1], 1);
	assert(echo.item_type == "user_message" && !echo.pending);
	assert(echo.correlation_id == f.nonce && echo.browser_nonce is null);
}

@("An inline virtual route echo and its assistant reply follow the browser receipt")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();

	f.route.acceptAndEcho(0);
	f.route.emitAssistant();
	drainNextTicks();

	auto frames = f.historyFrames;
	assert(frames.length == 3);
	f.assertReceipt(frames[0], 0);
	f.assertEcho(frames[1], 1, 0);
	assert(f.itemAt(frames[2], 2).text == "native reply");
}

@("A virtual route can accept and echo before sendMessage returns")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.route.acceptInsideSend = true;

	f.submit();

	auto frames = f.historyFrames;
	assert(frames.length == 2);
	f.assertReceipt(frames[0], 0);
	f.assertEcho(frames[1], 1, 0);
	assert(f.task.sending.isNull);
}

@("Two inline virtual route echoes follow their own receipts and preserve intervening output")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	enum secondNonce = "00000000-0000-4000-8000-000000000002";
	f.submit();
	f.submit(null, secondNonce);

	f.route.acceptAndEcho(0);
	f.route.emitAssistant();
	drainNextTicks();
	f.route.acceptAndEcho(1, "other-native-user", "other-native-turn");
	drainNextTicks();

	auto frames = f.historyFrames;
	assert(frames.length == 5);
	f.assertReceipt(frames[0], 0);
	f.assertEcho(frames[1], 1, 0);
	assert(f.itemAt(frames[2], 2).text == "native reply");
	f.assertReceipt(frames[3], 3, secondNonce);
	f.assertEcho(frames[4], 4, 3, secondNonce);
}

@("Detaching after inline acceptance preserves the browser receipt and native echo")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();

	f.route.acceptAndEcho(0);
	f.route.detach();
	drainNextTicks();

	assert(f.returns.length == 0);
	assert(f.task.sending.isNull && f.task.draft.length == 0);
	auto frames = f.historyFrames;
	assert(frames.length == 2);
	f.assertReceipt(frames[0], 0);
	f.assertEcho(frames[1], 1, 0);
	assert(f.itemAt(frames[1], 1).uuid == "native-user");
}

@("Detaching between route fulfilment and echo rejects the browser submission")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();

	f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
	f.route.detach();
	f.route.emitReportedEcho(f.prompt, f.nonce);
	drainNextTicks();

	assert(f.returns.length == 1);
	assert(f.returns[0].reason == "Session ended before the message was delivered");
	assert(f.task.sending.isNull && f.task.draft == f.prompt);
}

@("Owner End before a route echo returns the outbox item and preserves native output")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();

	f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
	auto app = f.base.app;
	app.tasks[f.base.tid].observeTurn();
	app.taskSessionRunner.requestTaskEnd(f.base.tid);
	f.route.emitEcho(f.prompt, f.nonce);
	f.route.emitAssistant();

	auto frames = f.historyFrames;
	assert(frames.length == 2);
	assertPlainNativeEcho(f, frames[0], 0);
	assert(f.itemAt(frames[1], 1).text == "native reply");

	drainNextTicks();
	assert(f.returns.length == 1);
	assert(f.returns[0].reason == "Session ended before the message was delivered");
	assert(f.task.sending.isNull && f.task.draft == f.prompt);
	assert(!f.childSnapshots[$ - 1].send.isNull && !f.childSnapshots[$ - 1].respond.isNull);
}

@("Inline virtual route acceptance and echo follow an announced history reload prefix")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();
	f.announceReload();

	f.route.acceptAndEcho(0);
	drainNextTicks();
	assert(f.historyFrames.length == 0);
	f.completeAnnouncedReload();

	f.assertInstalled(3);
	auto frames = f.historyFrames;
	assert(frames.length == 3);
	f.assertReceipt(frames[1], 1);
	f.assertEcho(frames[2], 2, 1);
}

@("A driver-served reload delivers one canonical echo for a live route turn")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();
	f.announceReload();
	f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();

	enum turn = "native-turn";
	f.route.emitEcho(f.prompt, f.nonce, "native-user", turn);
	assert(f.historyFrames.length == 0);
	f.completeAnnouncedReload(turn);

	f.assertInstalled(3);
	auto frames = f.historyFrames;
	assert(frames.length == 3);
	f.assertReceipt(frames[1], 1);
	f.assertEcho(frames[2], 2, 1);
	assert(f.itemAt(frames[2], 2).uuid == "native-user");
}

@("A synchronous virtual route refusal returns the item for another seal")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();

	f.route.throwOnSend = true;
	f.submit();
	assert(f.returns.length == 1 && f.returns[0].reason == "synchronous route refusal");
	assert(f.task.sending.isNull && f.task.draft == f.prompt);

	f.route.throwOnSend = false;
	enum retry = "00000000-0000-4000-8000-000000000209";
	f.submit(null, retry);
	assert(f.route.sendCalls == 1);
	f.route.acceptAndEcho(0);
	drainNextTicks();
	auto frames = f.historyFrames;
	assert(frames.length == 3);
	auto diagnostic = jsonParse!TaskDiagnosticEvent(jsonParse!TaskEventSeqEnvelope(frames[0]).event.json);
	assert(diagnostic.subject == "Message returned to the composer" && diagnostic.body == "synchronous route refusal");
	f.assertReceipt(frames[1], 1, retry);
	f.assertEcho(frames[2], 2, 1, retry);
}

@("Virtual route dispatch refuses closed input even if the driver advertises send")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	auto app = f.base.app;
	auto agent = cast(RouteTestAgent) app.runtimeState.testAgentsByName["test"];
	agent.writesWithoutRoute = true;
	f.route.closeInput();
	assert(app.currentTaskRefusals(*f.task).send.isNull);

	f.submit();

	assert(f.returns.length == 1);
	assert(f.returns[0].reason == "Session ended before the message was delivered");
	assert(f.route.sendCalls == 0 && f.task.sending.isNull && f.task.draft == f.prompt);
}

@("Typed virtual route cancellations and stale failures return the sealed item")
unittest
{
	enum Failure { session, history, stale }
	foreach (failure; [Failure.session, Failure.history, Failure.stale])
	{
		auto scratch = TestDir("vr");
		auto f = new VirtualRouteHistoryFixture(scratch.path);
		scope (exit) f.close();
		f.loadForSend();
		f.submit();
		assert(f.route.sendCalls == 1);
		string expected;
		final switch (failure)
		{
			case Failure.session:
				expected = "Session ended before the message was delivered";
				f.route.gates[0].reject(new SessionSubmissionCancelled(expected));
				break;
			case Failure.history:
				expected = "native history replaced";
				f.route.gates[0].reject(new SubmissionHistoryCancelled("native history replaced"));
				break;
			case Failure.stale:
				expected = "Session ended before the message was delivered";
				f.route.closeInput();
				f.route.reject(0, "native failure after closing route input");
				break;
		}
		drainNextTicks();
		assert(f.returns.length == 1 && f.returns[0].reason == expected);
		assert(f.task.sending.isNull && f.task.draft == f.prompt);
	}
}

@("Unsupported Kill and End on a virtual route leave the queued seal for delivery")
unittest
{
	foreach (type; [WsRequestType.kill, WsRequestType.close_stdin])
	{
		auto scratch = TestDir("vr");
		auto f = new VirtualRouteHistoryFixture(scratch.path);
		scope (exit) f.close();
		f.loadForSend();
		f.submit();
		enum queued = "00000000-0000-4000-8000-000000000210";
		f.submit(null, queued);
		assert(f.route.sendCalls == 1 && f.task.outbox.length == 1);

		f.base.app.handleWsMessage(f.base.socket.client, toJson(WsMessage(type: type, tid: f.task.tid,
			scope_: Nullable!KillScope(KillScope.task))));
		drainNextTicks();

		assert(f.publications("error").length == 1);
		assert(f.task.outbox.length == 1);
		f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(f.route.correlations == [f.nonce, queued]);
		assert(!f.returns.length);
	}
}

@("A native resource End returns the queued seal only when the owner accepts it")
unittest
{
	foreach (accepted; [false, true])
	{
		auto scratch = TestDir("vr");
		auto owner = new EndingRouteTestOwner;
		auto f = new VirtualRouteHistoryFixture(scratch.path, owner_: owner);
		scope (exit) f.close();
		f.loadForSend();
		f.submit();
		enum queued = "00000000-0000-4000-8000-000000000210";
		f.submit(null, queued);
		f.task.resourceNativeRun = NativeRunView(acceptsInput: true);

		f.base.app.handleWsMessage(f.base.socket.client, toJson(WsMessage(
			type: WsRequestType.close_stdin, tid: f.task.tid)));
		assert(owner.ends.length == 1);
		if (accepted)
			owner.ends[0].fulfill();
		else
			owner.ends[0].reject(new Exception("owner refused End"));
		drainNextTicks();
		f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();

		if (accepted)
		{
			assert(f.route.correlations == [f.nonce]);
			assert(f.returns.length == 1 && f.returns[0].reason == "The task was stopped before the message was sent");
		}
		else
		{
			assert(f.publications("error").length == 1);
			assert(f.route.correlations == [f.nonce, queued]);
			assert(!f.returns.length);
		}
	}
}

@("Correlation-only consumption before the route echo and acceptance continuation fails fast")
unittest
{
	import core.exception : AssertError;
	import std.exception : collectException;

	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();

	f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
	auto failure = collectException!AssertError(f.route.emitConsumption(f.nonce, "turn_start", f.nonce));
	assert(failure !is null && failure.msg == "Route reported user message consumption before its canonical echo");
	assert(f.historyFrames.length == 0);
	assert(f.returns.length == 0);
	drainNextTicks();
}

@("Turn-start consumption after the route echo references the canonical row by correlation or UUID")
unittest
{
	foreach (byCorrelation; [true, false])
	{
		auto scratch = TestDir("vr");
		auto f = new VirtualRouteHistoryFixture(scratch.path);
		scope (exit) f.close();
		f.loadForSend();
		f.submit();

		f.route.acceptAndEcho(0);
		if (byCorrelation)
			f.route.emitConsumption(f.nonce, "turn_start", f.nonce);
		else
			f.route.emitConsumption("native-user", "turn_start");

		auto frames = f.historyFrames;
		assert(frames.length == 3);
		f.assertReceipt(frames[0], 0);
		f.assertEcho(frames[1], 1, 0);
		f.assertConsumption(frames[2], 2, 1, "turn_start");
		drainNextTicks();
		assert(f.historyFrames.length == 3);
	}
}

@("Mid-turn steering consumption after the route echo references the canonical row")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.route.reportLiveTurn("native-turn");
	f.route.emitAssistant();
	f.submit();

	f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
	f.route.emitReportedEcho(f.prompt, f.nonce);
	f.route.emitConsumption("native-user", "steering");

	auto frames = f.historyFrames;
	assert(frames.length == 4);
	f.assertReceipt(frames[1], 1);
	f.assertEcho(frames[2], 2, 1);
	f.assertConsumption(frames[3], 3, 2, "steering");
	drainNextTicks();
	assert(f.historyFrames.length == 4);
}

@("Deleting a virtual task after fulfilment and before continuation publishes no receipt")
unittest
{
	auto scratch = TestDir("vr");
	auto f = new VirtualRouteHistoryFixture(scratch.path);
	scope (exit) f.close();
	f.loadForSend();
	f.submit();
	const tid = f.task.tid;

	f.route.accept(0, AgentSubmissionReceipt.appServerAccepted);
	assert(f.historyFrames.length == 0);
	assert(f.base.app.taskResources.testIndex[f.base.tid].remove(f.task.resource));
	f.base.app.deleteWorkflowTask(tid);
	assert(f.base.app.lookupTask(tid) is null);
	drainNextTicks();

	assert(f.historyFrames.length == 0);
	assert(f.returns.length == 0);
}

@("Antigravity attaches child routes through the App across root opening, End and Interrupt")
unittest
{
	import std.format : format;
	import cydo.agent.drivers.agy : AgyLifecycleFixture, AgySession, agyPermissionReply,
		assertAgyAttach, feedAgyRouteUpdate, replyAgyRoutePrompt, startAgyRoutePrompt;
	import cydo.agent.drivers.agy_subagents : edgeDiscovery, readAgySubagentEdges;
	import cydo.agent.drivers.agy_subagents_test : depthRoot, depthChild, depthGrandchild, restoreAgyDepthFixture;
	import cydo.domain.policy.permissions : PermissionSettings;
	import cydo.domain.tasks.lifecycle : TaskNotificationChange;
	import cydo.protocol : ItemResultEvent, translatedEventAs, translatedEventHead;
	import cydo.runtime.config : AgentConfig;
	import cydo.server.app_test_support : makeResourceTestApp;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.agent.session : InputState;

	enum OwnerState { finishing, interrupted, resuming }
	foreach (state; [OwnerState.finishing, OwnerState.interrupted, OwnerState.resuming])
	{
		auto finishTurn = state == OwnerState.finishing;
		auto scratch = TestDir("agy-app-route");
		auto f = new AgyLifecycleFixture(scratch.path, exitOnRetire: false);
		scope (exit) f.assertWritesComplete();
		auto profile = f.launch.nativeHistoryProfile;
		restoreAgyDepthFixture(profile.root);
		auto app = makeResourceTestApp(scratch.path);
		app.runtimeState.testConfig.agents["agy"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.agy, true));
		app.runtimeState.testAgentsByName["agy"] = f.agent;
		auto owner = app.createTask("local", null, "agy");
		TranslatedEvent[] ownerEvents;
		TranslatedEvent[][int] childEvents;
		int[] permissionTids;
		bool shuttingDown;
		auto tools = app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: &app.lookupTask,
			permissionSettings: (const TaskData*) => PermissionSettings("ask"),
			taskTypesForProject: &app.taskTypeCatalog.getTaskTypesForProject,
			entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
			sendPermissionPrompt: (int tid, const PendingPermission pending) { permissionTids ~= tid; },
			clearPermissionPrompt: (int) {},
			persistNeedsAttention: (int, bool) {},
			touchTask: (int) {},
			persistLastActive: (int, long) {},
		));
		auto runner = app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: &app.lookupTask,
			currentConfig: () => &app.runtimeState.testConfig(),
			taskTypeCatalog: app.taskTypeCatalog,
			taskAgent: &app.taskAgent,
			resourceTids: &app.taskResources.tids,
			discoverResource: &app.taskResources.discoverLive,
			applyNativeRun: &app.taskResources.applyNativeRun,
			releaseResourceRuns: &app.taskResources.releaseRuns,
			appendResourceEvent: (int tid, TranslatedEvent event) { childEvents[tid] ~= event; },
			broadcastTask: (int tid, TranslatedEvent event) { assert(tid == owner); ownerEvents ~= event; },
			catalogChanged: (int) {},
			broadcastHistoryOperations: (int) {},
			startJsonlWatch: (int) {},
			stopJsonlWatch: (int) {},
			setAgentSessionId: &app.persistence.setAgentSessionId,
			openToolCalls: (int) {},
			closeToolCalls: (int) {},
			abandonToolCalls: (int) {},
			shuttingDown: () => shuttingDown,
			decideToolPermission: &tools.decideToolPermission,
			decidePreToolUse: &tools.decidePreToolUse,
			withdrawToolPermissionPrompt: &tools.withdrawToolPermissionPrompt,
			failPendingPermissionPromptOnExit: &tools.failPendingPermissionPromptOnExit,
			touchAndPersistLastActive: (int) {},
			transitionTask: (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange) {
				assert(app.tasks[tid].status == from);
				app.persistence.setStatus(tid, to);
				app.tasks[tid].status = to;
			},
		));
		app.tasks[owner].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(owner), ProcessState.Alive));
		if (state == OwnerState.resuming)
		{
			app.tasks[owner].agentSessionId = depthRoot;
			app.persistence.setAgentSessionId(owner, depthRoot);
		}
		f.start(state == OwnerState.resuming ? depthRoot : null, policy: "ask");
		runner.installResourceTestOwner(owner, f.session, f.agent, profile);
		drainNextTicks();
		if (state == OwnerState.resuming)
		{
			assert(f.methods == ["session/load"]);
			auto edge = readAgySubagentEdges(profile.root, depthRoot)[0];
			auto discovery = edgeDiscovery(edge, depthRoot);
			discovery.createdAt = discovery.lastActive = 0;
			assert(app.taskResources.discoverLive(owner, discovery));
			auto rows = app.taskResources.tids(owner);
			assert(rows.length == 1);
			auto child = app.lookupTask(rows[0]);
			assert(child.resource == TaskResource(TaskResourceKind.agy_subagent, depthChild));
			assert(runner.resourceSessionForTask(*child) is null && f.methods == ["session/load"]);
			f.reply();
			assert(runner.resourceSessionForTask(*child) !is null);
			assertAgyAttach(f, depthChild);
			f.reply();
			assertAgyAttach(f, depthGrandchild);
			f.reply();
			shuttingDown = true;
			runner.requestDead(owner).ignoreResult();
			drainNextTicks();
			f.reply();
			f.confirmExit(0);
			drainNextTicksAndDueTimers();
			f.assertLeaseFree();
			continue;
		}
		f.reply(format(`{"sessionId":"%s"}`, depthRoot));
		startAgyRoutePrompt(f);
		if (finishTurn)
		{
			runner.requestDead(owner, mode: EndMode.finishTurn, userEnd: true).ignoreResult();
			drainNextTicks();
			assert(f.session.inputClosed && f.session.inputState == InputState.busy
				&& runner.writableSession(owner) is null);
			assert(f.methods[$ - 1] == "session/prompt");
		}
		else
		{
			runner.interruptTask(owner);
			assert(f.methods[$ - 1] == "session/cancel");
		}
		auto edge = readAgySubagentEdges(profile.root, depthRoot)[0];
		feedAgyRouteUpdate(f, depthRoot, format(
			`{"sessionUpdate":"tool_call","toolCallId":"%s","name":"invoke_subagent","status":"completed"}`,
			edge.toolUseId));
		auto children = app.taskResources.tids(owner);
		assert(children.length == 1);
		auto tid = children[0];
		auto child = app.lookupTask(tid);
		assert(child.resource == TaskResource(TaskResourceKind.agy_subagent, depthChild));
		assert(runner.resourceSessionForTask(*child) !is null);
		assertAgyAttach(f, depthChild);
		feedAgyRouteUpdate(f, depthChild,
			`{"sessionUpdate":"tool_call","toolCallId":"pending","name":"run_command","status":"pending"}`);
		f.reply();
		f.conn.feed(format(
			`{"jsonrpc":"2.0","id":90,"method":"session/request_permission","params":{"sessionId":"%s","toolCall":{"toolCallId":"%s:pending","name":"run_command","rawInput":{"CommandLine":"sleep 60"}},"options":[{"optionId":"allow","kind":"allow_once"}]}}`,
			depthRoot, depthChild));
		drainNextTicks();
		if (finishTurn)
		{
			assert(permissionTids == [tid]);
			tools.handlePermissionPromptResponse(WsMessage(type: WsRequestType.permission_prompt_response,
				tid: tid, tool_use_id: "pending", content: JSONFragment(toJson(`{"behavior":"allow"}`))));
			drainNextTicks();
			assert(agyPermissionReply(f.conn, 90).outcome.optionId == "allow");
			assert(runner.writableSession(owner) is null && f.session.inputClosed);
			f.session.end(EndMode.cancelTurn);
			assert(f.methods[$ - 1] == "session/cancel");
		}
		else
		{
			assert(permissionTids.length == 0);
			assert(agyPermissionReply(f.conn, 90).outcome.outcome == "cancelled");
		}

		auto before = childEvents.get(tid, null).length;
		feedAgyRouteUpdate(f, depthChild,
			`{"sessionUpdate":"tool_call_update","toolCallId":"pending","status":"failed"}`);
		assert(childEvents[tid][before .. $].map!(ev => translatedEventHead(ev.translated).type).array ==
			["item/completed", "item/result"]);
		feedAgyRouteUpdate(f, depthChild,
			`{"sessionUpdate":"tool_call_update","toolCallId":"pending","status":"failed","rawOutput":{"exit_code":-1}}`);
		assert(childEvents[tid].length == before + 3);
		auto result = translatedEventAs!ItemResultEvent(childEvents[tid][$ - 1].translated);
		assert(result.item_id == "pending" && result.is_error && result.tool_result.json == `{"exitCode":-1}`);
		// Avoid unrelated task settlement work while finishing the fake process.
		shuttingDown = true;
		replyAgyRoutePrompt(f, "cancelled");
		shuttingDown = false;
		assert(!ownerEvents.canFind!(ev => translatedEventHead(ev.translated).type == "cydo/task_diagnostic"));

		if (finishTurn)
		{
			f.reply();
			assert(f.server.dead);
		}
		else
		{
			startAgyRoutePrompt(f);
			shuttingDown = true;
			replyAgyRoutePrompt(f);
			shuttingDown = false;
			assert(f.session.alive && !f.server.protocolBroken);
			(cast(AgySession) f.session).protocolFailure("test failed owner", null);
			runner.requestDead(owner).ignoreResult();
		}
		auto next = readAgySubagentEdges(profile.root, depthChild)[0];
		auto discovery = edgeDiscovery(next, depthRoot);
		discovery.createdAt = discovery.lastActive = 0;
		auto beforeDiscovery = f.conn.sent.length;
		assert(app.taskResources.discoverLive(owner, discovery));
		children = app.taskResources.tids(owner);
		assert(children.length == 2);
		foreach (childTid; children)
			if (app.tasks[childTid].resource.id == depthGrandchild)
				assert(runner.resourceSessionForTask(app.tasks[childTid]) is null);
		assert(f.conn.sent.length == beforeDiscovery);

		shuttingDown = true;
		if (!finishTurn)
			f.reply();
		assert(f.server.dead);
		f.confirmExit(0);
		drainNextTicksAndDueTimers();
		f.assertLeaseFree();
	}
}

@("Antigravity native run watches drive taskCapabilities and persist failure on owner exit")
unittest
{
	import std.algorithm : find;
	import std.array : replace;
	import std.file : readText, write;
	import std.path : buildPath;
	import std.format : format;
	import cydo.agent.drivers.agy : AgyLifecycleFixture, assertAgyAttach, feedAgyRouteUpdate, replyAgyRoutePrompt,
		startAgyRoutePrompt;
	import cydo.agent.drivers.agy_subagents : edgeDiscovery, readAgySubagentEdges;
	import cydo.agent.drivers.agy_subagents_test : depthRoot, depthChild, restoreAgyDepthFixture;
	import cydo.agent.session : NativeRunOutcome, NativeRunView;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.config : AgentConfig;
	import cydo.server.app_test_support : makeResourceTestApp;
	import cydo.workflow.sessions.capabilities : taskCapabilities;

	foreach (settlement; ["root reply", "managed kill", "owner exit"])
	{
		auto scratch = TestDir("agy-app-native-run");
		auto f = new AgyLifecycleFixture(scratch.path);
		scope (exit) f.assertWritesComplete();
		auto profile = f.launch.nativeHistoryProfile;
		restoreAgyDepthFixture(profile.root);
		auto app = makeResourceTestApp(scratch.path);
		app.runtimeState.testConfig.agents["agy"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.agy, true));
		app.runtimeState.testAgentsByName["agy"] = f.agent;
		auto owner = app.createTask("local", null, "agy");
		app.tasks[owner].agentSessionId = depthRoot;
		app.persistence.setAgentSessionId(owner, depthRoot);

		auto edge = readAgySubagentEdges(profile.root, depthRoot)[0];
		auto tid = app.taskResources.allocate(owner, [edgeDiscovery(edge, depthRoot)])[0];
		auto child = app.lookupTask(tid);
		assert(child.resource == TaskResource(TaskResourceKind.agy_subagent, depthChild));
		f.start();
		app.taskSessionRunner.bindResourceTestOwner(owner, f.session, f.agent, profile);
		drainNextTicks();
		f.reply(format(`{"sessionId":"%s"}`, depthRoot));
		assert(taskCapabilities(*child, f.agent, f.session.alive).interrupt != ActionState.available);
		startAgyRoutePrompt(f);
		feedAgyRouteUpdate(f, depthRoot, format(
			`{"sessionUpdate":"tool_call","toolCallId":"%s","name":"invoke_subagent","status":"completed"}`,
			edge.toolUseId));
		assert(child.isRunning(false) && taskCapabilities(*child, f.agent, f.session.alive).interrupt == ActionState.available);
		assert(app.persistence.loadTasks().find!(row => row.tid == tid)[0].status == "completed");
		if (settlement == "owner exit")
		{
			f.confirmExit(3);
			drainNextTicksAndDueTimers();
			assert(child.resourceNativeRun == NativeRunView(false, NativeRunOutcome.failed, true));
			assert(child.status == TaskStatus.failed);
			assert(app.persistence.loadTasks().find!(row => row.tid == tid)[0].status == "failed");
			f.assertLeaseFree();
		}
		else
		{
			if (settlement == "managed kill")
			{
				auto route = f.session.attachResource(edgeDiscovery(edge, depthRoot));
				assert(route !is null);
				assertAgyAttach(f, depthChild);
				f.reply();
				feedAgyRouteUpdate(f, depthChild,
					`{"sessionUpdate":"tool_call","toolCallId":"command","name":"run_command","status":"in_progress"}`);
				auto descriptor = buildPath(profile.root, "brain", depthRoot, ".system_generated",
					"subagents", depthChild ~ ".json");
				auto original = readText(descriptor);
				auto killed = original.replace("SUBAGENT_STATE_ALIVE", "SUBAGENT_STATE_KILLED");
				assert(killed != original);
				write(descriptor, killed);
				feedAgyRouteUpdate(f, depthRoot,
					`{"sessionUpdate":"tool_call","toolCallId":"manage","name":"manage_subagents","status":"in_progress"}`);
				feedAgyRouteUpdate(f, depthRoot,
					`{"sessionUpdate":"tool_call_update","toolCallId":"manage","status":"completed"}`);
				assert(taskCapabilities(*child, f.agent, f.session.alive).interrupt != ActionState.available);
				feedAgyRouteUpdate(f, depthChild,
					`{"sessionUpdate":"tool_call_update","toolCallId":"command","status":"failed","rawOutput":{"exit_code":-1}}`);
				assert(!child.isRunning(false) && taskCapabilities(*child, f.agent, f.session.alive).interrupt != ActionState.available);
				assert(f.session.alive && !f.server.protocolBroken);
				assert(f.published("cydo/task_diagnostic").length == 0);
			}
			replyAgyRoutePrompt(f);
			assert(f.session.alive && taskCapabilities(*child, f.agent, f.session.alive).interrupt != ActionState.available);
			f.session.end(EndMode.finishTurn);
			// The runner owns the exit callback once the session is bound.
			assert(f.methods[$ - 1] == "session/close");
			f.reply();
			assert(f.server.dead);
			f.assertLeaseFree();
		}
	}
}

@("Native history idle notifications only publish for the current child route")
unittest
{
	auto scratch = TestDir("vr-history-idle");
	auto fixture = new VirtualRouteHistoryFixture(scratch.path, nativeHistory: true);
	scope (exit) fixture.close();
	auto route = cast(NativeHistoryTestRoute) fixture.route;
	auto runner = fixture.base.app.taskSessionRunner;
	const tid = fixture.task.tid;
	fixture.historyOperationUpdates = null;
	route.idleChanged();
	assert(fixture.historyOperationUpdates == [tid]);

	route.detach();
	auto replacement = new NativeHistoryTestRoute(fixture.ownerSession);
	runner.registerResourceSession(fixture.base.tid, tid, replacement);
	fixture.historyOperationUpdates = null;
	route.idleChanged();
	assert(!fixture.historyOperationUpdates.length);
	replacement.idleChanged();
	assert(fixture.historyOperationUpdates == [tid]);

	auto temporaryOwner = new RouteTestOwner;
	runner.bindResourceTestOwner(fixture.base.tid, temporaryOwner, new RouteTestAgent,
		NativeHistoryProfile(AgentDriver.copilot, scratch.path));
	temporaryOwner.deliverServerExit(0);
	assert(runner.sessionForTask(fixture.base.tid) is null);
	fixture.historyOperationUpdates = null;
	replacement.idleChanged();
	assert(!fixture.historyOperationUpdates.length);
}

@("Antigravity route attachment and detachment publish the child's Respond capability")
unittest
{
	import std.format : format;

	import cydo.agent.drivers.agy : AgyLifecycleFixture, assertAgyAttach;
	import cydo.agent.drivers.agy_subagents : edgeDiscovery, readAgySubagentEdges;
	import cydo.agent.drivers.agy_subagents_test : depthRoot, restoreAgyDepthFixture;
	import cydo.foundation.client : TestClient;
	import cydo.runtime.config : AgentConfig;
	import cydo.server.app_test_support : CatalogPublicationModel, makeResourceTestApp;

	auto scratch = TestDir("agy-route-catalog");
	auto f = new AgyLifecycleFixture(scratch.path);
	scope (exit) f.assertWritesComplete();
	auto profile = f.launch.nativeHistoryProfile;
	restoreAgyDepthFixture(profile.root);
	auto app = makeResourceTestApp(scratch.path);
	app.runtimeState.testConfig.agents["agy"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.agy, true));
	app.runtimeState.testAgentsByName["agy"] = f.agent;
	auto owner = app.createTask("local", null, "agy");
	app.tasks[owner].agentSessionId = depthRoot;
	app.persistence.setAgentSessionId(owner, depthRoot);
	auto edge = readAgySubagentEdges(profile.root, depthRoot)[0];
	auto tid = app.taskResources.allocate(owner, [edgeDiscovery(edge, depthRoot)])[0];
	auto child = app.lookupTask(tid);
	auto runner = app.taskSessionRunner;
	f.start();
	runner.bindResourceTestOwner(owner, f.session, f.agent, profile);
	drainNextTicks();
	f.reply(format(`{"sessionId":"%s"}`, depthRoot));

	app.seedCatalog();
	auto socket = new TestClient;
	app.clientHub.add(socket);
	scope (exit) app.clientHub.remove(socket);
	CatalogPublicationModel model;
	foreach (row; app.taskList.buildCurrentTaskListRows(app.tasks.keys, socket))
		model.rows[row.tid] = row;
	assert(!model.rows[tid].action_refusals.get.respond.isNull);

	void reconcile(string mutation, bool canRespond)
	{
		drainNextTicks();
		foreach (frame; socket.sent)
			model.replay(frame);
		socket.sent = null;
		model.assertMatches(app.taskList.buildCurrentTaskListRows(app.tasks.keys, socket), mutation);
		assert(model.rows[tid].action_refusals.get.respond.isNull == canRespond, mutation);
	}

	assert(runner.attachResourceRoute(owner, tid));
	assertAgyAttach(f, child.resource.id);
	reconcile("Agy route attached", true);
	f.reply();

	runner.resourceSessionForTask(*child).end(EndMode.finishTurn);
	reconcile("Agy route detached", false);
	assert(runner.resourceSessionForTask(*child) is null && f.session.alive);

	f.session.end(EndMode.finishTurn);
	f.reply();
	assert(f.server.dead);
	f.assertLeaseFree();
}
