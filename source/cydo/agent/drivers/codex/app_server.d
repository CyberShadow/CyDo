module cydo.agent.drivers.codex.app_server;

import std.conv : to;
import std.exception : enforce;
import std.typecons : Nullable;
import std.logger : warningf;

import ae.net.jsonrpc.binding : JsonRpcDispatcher, jsonRpcDispatcher, RPCName, RPCNamedParams;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, OwnedJSONFragment, isOwnedJson, jsonParse, toJson;
import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode, JsonRpcRequest, JsonRpcResponse;
import ae.utils.promise : Promise, reject, resolve;

import cydo.agent.session : EndingCause;
import cydo.agent.drivers.codex.thread_items : childSpawn;
import cydo.agent.drivers.codex.rpc;
import cydo.agent.drivers.codex.turn_sequencer : TurnFrameKind, TurnSequencer;
import cydo.domain.usage.codex_usage : codexPushReport;
import cydo.domain.usage.plan_usage : PlanUsageReport;
import cydo.protocol : SessionCompactedEvent, TaskDiagnosticEvent,
	TaskDiagnosticSeverity, TranslatedEvent, markdownLiteral;

package enum agentMessageHandlingFailedSubject = "Agent message handling failed";

package struct CodexSessionRouteTarget
{
	void delegate(ItemStartedParams, string) handleItemStarted;
	void delegate(DeltaParams, string, string) handleDelta;
	void delegate(TerminalInteractionParams, string) handleTerminalInteraction;
	void delegate(ItemCompletedParams, string) handleItemCompleted;
	void delegate(TurnCompletedParams, string) handleTurnCompleted;
	void delegate(TurnRef, string) handleTurnStarted;
	void delegate(TokenUsageUpdatedParams, string) handleTokenUsageUpdated;
	void delegate(ModelReroutedParams, string) handleModelRerouted;
	void delegate(int) onServerExit;
	void delegate(string) emitStderr;
	void delegate(TranslatedEvent) emitTranslatedEvent;
	void delegate(EndingCause, string) beginEnding;
	bool delegate() ending;
	void delegate(string) startupWait;
	void delegate() sharedKill;
	void delegate() onReaped;
	void delegate() onInputClosed;
	void delegate(PlanUsageReport) planUsage;
	void delegate(string) planUsageRejected;
	bool delegate(string) admitsDiagnostic;
	bool delegate() turnInFlight;
	void delegate() onServerRetiring;
	void delegate() onPublishedStateChanged;
	void delegate() mcpStatusChanged;

	Promise!ApprovalDecision delegate(CodexApprovalRequest) requestApproval;
	ApprovalDecision delegate(CodexApprovalRequest, OwnedJSONFragment) ruleUnattachedApproval;
	void delegate(string, string) approvalResolved;
	OwnedJSONFragment delegate(string) startedPatchInput;
	bool delegate(string, string) rejectDuplicateApproval;

	TurnSequencer sequencer;
	bool child;
	void delegate(ThreadItem, string) validateUserEcho;

	@property bool valid() const
	{
		return emitTranslatedEvent !is null;
	}
}

package struct CodexServerOwner
{
	CodexSessionRouteTarget delegate(string) sessionForThread;
	CodexSessionRouteTarget[] delegate() allSessions;
	void delegate() onLoginCompleted;
	void delegate(ThreadStatusChangedParams) noteThreadStatus;
	void delegate(TurnStartedParams) noteTurnStarted;
	bool delegate(TurnCompletedParams) noteTurnCompleted;
	void delegate() settleStoppedTrees;
	void delegate(ThreadIdParams) noteThreadClosed;
	Promise!ApprovalDecision delegate(CodexApprovalRequest) approve;
	void delegate(string, string, TurnFrameKind, Nullable!string, void delegate(), string) routeFrame;
	bool delegate() canReply;
	void delegate(TokenUsageUpdatedParams) noteTokenUsage;
	void delegate(string, string) setThreadModel;
	void delegate(ModelReroutedParams) noteModelRerouted;
}

// ---------------------------------------------------------------------------
// ICodexServer — methods Codex app-server calls on CyDo.
// ---------------------------------------------------------------------------

@RPCNamedParams
package interface ICodexServer
{
	@RPCName("item/started")
	Promise!void itemStarted(ItemStartedParams params);

	@RPCName("item/agentMessage/delta")
	Promise!void itemAgentMessageDelta(DeltaParams params);

	@RPCName("item/reasoning/textDelta")
	Promise!void itemReasoningTextDelta(DeltaParams params);

	@RPCName("item/reasoning/summaryTextDelta")
	Promise!void itemReasoningSummaryTextDelta(DeltaParams params);

	@RPCName("item/reasoning/summaryPartAdded")
	Promise!void itemReasoningSummaryPartAdded(ReasoningSummaryPartAddedParams params);

	@RPCName("item/commandExecution/outputDelta")
	Promise!void itemCommandExecutionOutputDelta(DeltaParams params);

	@RPCName("item/commandExecution/terminalInteraction")
	Promise!void itemCommandExecutionTerminalInteraction(TerminalInteractionParams params);

	@RPCName("item/completed")
	Promise!void itemCompleted(ItemCompletedParams params);

	@RPCName("turn/completed")
	Promise!void turnCompleted(TurnCompletedParams params);

	@RPCName("thread/compacted")
	Promise!void threadCompacted(ThreadCompactedParams params);

	@RPCName("thread/closed")
	Promise!void threadClosed(ThreadIdParams params);

	@RPCName("thread/started")
	Promise!void threadStarted(ThreadStartedParams params);

	@RPCName("thread/status/changed")
	Promise!void threadStatusChanged(ThreadStatusChangedParams params);

	@RPCName("turn/started")
	Promise!void turnStarted(TurnStartedParams params);

	@RPCName("turn/diff/updated")
	Promise!void turnDiffUpdated(TurnDiffUpdatedParams params);

	@RPCName("thread/tokenUsage/updated")
	Promise!void threadTokenUsageUpdated(TokenUsageUpdatedParams params);

	@RPCName("model/rerouted")
	Promise!void modelRerouted(ModelReroutedParams params);

	@RPCName("mcpServer/startupStatus/updated")
	Promise!void mcpStartupStatusUpdated(ThreadIdParams params);

	@RPCName("account/rateLimits/updated")
	Promise!void accountRateLimitsUpdated(AccountRateLimitsUpdatedParams params);

	@RPCName("account/updated")
	Promise!void accountUpdated(IgnoredParams params);

	@RPCName("account/login/completed")
	Promise!void accountLoginCompleted();

	@RPCName("item/commandExecution/requestApproval")
	Promise!ApprovalDecision commandExecutionApproval(CommandApprovalParams params);

	@RPCName("item/fileChange/requestApproval")
	Promise!ApprovalDecision fileChangeApproval(FileChangeApprovalParams params);

	@RPCName("serverRequest/resolved")
	Promise!void approvalResolved(ServerRequestResolvedParams params);

	@RPCName("item/fileChange/outputDelta")
	Promise!void itemFileChangeOutputDelta(DeltaParams params);

	@RPCName("error")
	Promise!void error(ErrorParams params);

	@RPCName("warning")
	Promise!void warning(WarningParams params);

	@RPCName("deprecationNotice")
	Promise!void deprecationNotice(NoticeParams params);

	@RPCName("configWarning")
	Promise!void configWarning(NoticeParams params);
}

// ---------------------------------------------------------------------------
// CodexServerRouter — routes incoming Codex notifications to sessions.
// ---------------------------------------------------------------------------

package string extractCodexErrorMessage(SO error)
{
	string message;
	if (error)
	{
		@JSONPartial static struct ErrorInfo { @JSONOptional string message; }
		try { message = jsonParse!ErrorInfo(toJson(error)).message; }
		catch (Exception) {}
	}
	return message;
}

private TranslatedEvent makeAgentErrorTranslatedEvent(ErrorParams params, string source)
{
	TaskDiagnosticEvent ev;
	ev.severity = params.willRetry ? TaskDiagnosticSeverity.warning : TaskDiagnosticSeverity.error;
	ev.subject = params.willRetry ? "Agent error (retrying)" : "Agent error";
	ev.body = extractCodexErrorMessage(params.error);
	if (ev.body.length == 0)
		ev.body = "Unknown error";
	return TranslatedEvent(toJson(ev), source);
}

private TranslatedEvent makeAgentWarningTranslatedEvent(WarningParams params, string source)
{
	TaskDiagnosticEvent ev;
	ev.severity = TaskDiagnosticSeverity.warning;
	ev.subject = "Agent warning";
	ev.body = params.message;
	return TranslatedEvent(toJson(ev), source);
}

private TranslatedEvent makeAgentNoticeTranslatedEvent(string subject, NoticeParams params, string source)
{
	TaskDiagnosticEvent ev;
	ev.severity = TaskDiagnosticSeverity.warning;
	ev.subject = subject;
	ev.body = params.summary;
	if (params.details.length > 0)
		ev.body ~= "\n\n" ~ params.details;
	if (params.path.length > 0)
		ev.body ~= "\n\nIn `" ~ params.path ~ "`.";
	return TranslatedEvent(toJson(ev), source);
}

unittest
{
	import core.memory : GC;
	import std.conv : to;

	TranslatedEvent[] threadEvents, allEvents;
	CodexSessionRouteTarget threadTarget, allTarget;
	threadTarget.admitsDiagnostic = (string) => true;
	threadTarget.emitTranslatedEvent = (TranslatedEvent event) { threadEvents ~= event; };
	allTarget.emitTranslatedEvent = (TranslatedEvent event) { allEvents ~= event; };
	CodexServerOwner owner;
	owner.sessionForThread = (string id) {
		assert(id == "thread");
		return threadTarget;
	};
	owner.allSessions = () => [threadTarget, allTarget];
	auto router = new CodexServerRouter(owner);

	foreach (i, test; [
		[ `{"method":"error", "params":{"threadId":"thread","willRetry":true,"error":{"message":"try again"}},"emittedAtMs":1}`,
			"warning", "Agent error (retrying)", "try again" ],
		[ `{"method":"error", "params":{"threadId":"thread","willRetry":false,"error":{"message":"do not retry"}},"emittedAtMs":2}`,
			"error", "Agent error", "do not retry" ],
		[ `{"method":"error","params":{"threadId":"thread","error":{"message":"still terminal"}}}`,
			"error", "Agent error", "still terminal" ],
		[ `{"method":"error","params":{"threadId":"thread","error":{}}}`,
			"error", "Agent error", "Unknown error" ],
		[ `{"method":"warning","params":{"threadId":"thread","turnId":"turn","message":"Heads up"},"emittedAtMs":3}`,
			"warning", "Agent warning", "Heads up" ],
		[ `{"method":"deprecationNotice","params":{"summary":"Deprecated","details":null},"emittedAtMs":4}`,
			"warning", "Agent deprecation notice", "Deprecated" ],
		[ `{"method":"configWarning","params":{"summary":"Invalid configuration","details":null},"emittedAtMs":5}`,
			"warning", "Agent configuration warning", "Invalid configuration" ],
		[ `{"method":"error","params":{"error":{"message":"broadcast error"}}}`,
			"error", "Agent error", "broadcast error" ],
	])
	{
		auto frame = test[0].idup;
		auto frameBlock = GC.addrOf(frame.ptr);
		assert(frameBlock !is null);
		router.dispatch(codexWireRequest(frame)).ignoreResult();
		assert(threadEvents.length == 1 && threadEvents[0].raw == frame);
		assert(GC.addrOf(threadEvents[0].raw.ptr) is frameBlock);
		auto diagnostic = jsonParse!TaskDiagnosticEvent(threadEvents[0].translated);
		assert(diagnostic.type == "cydo/task_diagnostic");
		assert(diagnostic.severity.to!string == test[1]);
		assert(diagnostic.subject == test[2] && diagnostic.body == test[3]);
		assert(!threadEvents[0].retainAcrossReload);
		// The final three diagnostics are broadcast to both routes.
		if (i >= 5)
		{
			assert(allEvents.length == 1 && allEvents[0].raw == frame);
			assert(GC.addrOf(allEvents[0].raw.ptr) is frameBlock);
			assert(jsonParse!TaskDiagnosticEvent(allEvents[0].translated).type == "cydo/task_diagnostic");
		}
		else
			assert(allEvents.length == 0);
		threadEvents = null;
		allEvents = null;
	}
}

@("Codex turn callbacks require a received source before updating bookkeeping")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	size_t starts, completions;
	CodexServerOwner owner;
	owner.noteTurnStarted = (params) { ++starts; };
	owner.noteTurnCompleted = (params) { ++completions; return false; };
	auto router = new CodexServerRouter(owner);
	assertThrown!AssertError(router.itemStarted(ItemStartedParams.init));
	assertThrown!AssertError(router.turnStarted(TurnStartedParams("thread", TurnRef("turn"))));
	assertThrown!AssertError(router.turnCompleted(TurnCompletedParams("thread", Turn("turn", "completed"))));
	assert(starts == 0 && completions == 0);
}

package class CodexServerRouter : ICodexServer
{
	private CodexServerOwner owner;
	private JsonRpcDispatcher!ICodexServer dispatcher;
	private JsonRpcRequest dispatchRequest;
	static assert(isOwnedJson!JsonRpcRequest);
	private string dispatchRequestKey;

	this(CodexServerOwner owner)
	{
		this.owner = owner;
		dispatcher = jsonRpcDispatcher!ICodexServer(this);
	}

	Promise!JsonRpcResponse dispatch(JsonRpcRequest request)
	{
		assert(dispatchRequest.source is null && request.source !is null);
		dispatchRequest = request;
		dispatchRequestKey = codexApprovalRequestKey(request.id);
		scope (exit)
		{
			dispatchRequest = JsonRpcRequest.init;
			dispatchRequestKey = null;
		}
		return dispatcher.dispatch(request);
	}

	private string source()
	{
		assert(dispatchRequest.source !is null);
		return dispatchRequest.source;
	}

	private void routeToSession(string threadId, string turnId,
		void delegate(CodexSessionRouteTarget) handler, TurnFrameKind kind = TurnFrameKind.other,
		Nullable!string echo = Nullable!string.init, bool childNeedsTurn = false, string admissionSource = null)
	{
		enforce(threadId.length, "Codex frame has no threadId");
		if (childNeedsTurn && !turnId.length)
			enforce(!owner.sessionForThread(threadId).child, "Codex child notification has no turnId");
		auto request = dispatchRequest;
		void publish()
		{
			auto session = owner.sessionForThread(threadId);
			if (!session.valid)
				return;
			try
				handler(session);
			catch (Exception error)
				session.emitTranslatedEvent(makeDispatchFailureEvent(request,
					JsonRpcError.fromCode(JsonRpcErrorCode.internalError, error.msg)));
		}
		if (owner.routeFrame)
			owner.routeFrame(threadId, turnId, kind, echo, &publish, admissionSource);
		else
			publish();
	}

	private void emitToThreadOrAll(string threadId, TranslatedEvent tev, string turnId = null)
	{
		if (threadId.length > 0)
			routeToSession(threadId, turnId, (session) {
				if (session.admitsDiagnostic(turnId))
					session.emitTranslatedEvent(tev);
			});
		else
			foreach (session; owner.allSessions())
				session.emitTranslatedEvent(tev);
	}

	Promise!void itemStarted(ItemStartedParams params)
	{
		if (owner.setThreadModel && params.item.model.length)
			foreach (child; childSpawn(params))
				owner.setThreadModel(child.threadId, params.item.model);
		auto raw = source();
		enforce(params.threadId.length && params.turnId.length, "Codex item/started requires thread and turn IDs");
		enforce(params.item.id.length && params.item.type.length, "Codex item/started requires item ID and type");
		if (params.item.type == "subAgentActivity" && params.item.kind == "started")
			enforce(params.item.agentThreadId.length, "Codex child start has no agent thread ID");
		Nullable!string echo;
		if (params.item.type == "userMessage")
		{
			enforce(params.item.content.type == SO.Type.array, "Codex user message has no content array");
			auto route = owner.sessionForThread(params.threadId);
			enforce(route.sequencer is null || !route.sequencer.hasQueuedCompletion(params.turnId),
				"Codex user echo arrived after its turn/completed");
			if (route.validateUserEcho)
				route.validateUserEcho(params.item, params.turnId);
			echo = Nullable!string(params.item.clientId);
		}
		routeToSession(params.threadId, params.turnId,
			(session) => session.handleItemStarted(params, raw), TurnFrameKind.other, echo, admissionSource: raw);
		return resolve();
	}

	Promise!void itemAgentMessageDelta(DeltaParams params)
	{
		auto raw = source();
		routeToSession(params.threadId, params.turnId,
			(session) => session.handleDelta(params, "text_delta", raw), childNeedsTurn: true);
		return resolve();
	}

	Promise!void itemReasoningTextDelta(DeltaParams params)
	{
		auto raw = source();
		routeToSession(params.threadId, params.turnId,
			(session) => session.handleDelta(params, "thinking_delta", raw), childNeedsTurn: true);
		return resolve();
	}

	Promise!void itemReasoningSummaryTextDelta(DeltaParams params)
	{
		auto raw = source();
		routeToSession(params.threadId, params.turnId,
			(session) => session.handleDelta(params, "thinking_delta", raw), childNeedsTurn: true);
		return resolve();
	}

	Promise!void itemCommandExecutionOutputDelta(DeltaParams params)
	{
		auto raw = source();
		routeToSession(params.threadId, params.turnId,
			(session) => session.handleDelta(params, "output_delta", raw), childNeedsTurn: true);
		return resolve();
	}

	Promise!void itemFileChangeOutputDelta(DeltaParams params)
	{
		auto raw = source();
		routeToSession(params.threadId, params.turnId,
			(session) => session.handleDelta(params, "output_delta", raw), childNeedsTurn: true);
		return resolve();
	}

	Promise!void itemCommandExecutionTerminalInteraction(TerminalInteractionParams params)
	{
		enforce(params.turnId.length, "Codex terminal interaction has no turnId");
		auto raw = source();
		routeToSession(params.threadId, params.turnId,
			(session) => session.handleTerminalInteraction(params, raw));
		return resolve();
	}

	Promise!void itemCompleted(ItemCompletedParams params)
	{
		enforce(params.item.id.length && params.item.type.length, "Codex item/completed requires item ID and type");
		if (params.item.type == "collabAgentToolCall" && params.item.tool == "spawnAgent")
			foreach (threadId; params.item.receiverThreadIds)
				enforce(threadId.length, "Codex child spawn has an empty receiver thread ID");
		if (owner.setThreadModel && params.item.model.length)
			foreach (child; childSpawn(params))
				owner.setThreadModel(child.threadId, params.item.model);
		auto raw = source();
		routeToSession(params.threadId, params.turnId,
			(session) => session.handleItemCompleted(params, raw), childNeedsTurn: true);
		return resolve();
	}

	Promise!void turnCompleted(TurnCompletedParams params)
	{
		auto raw = source();
		enforce(params.threadId.length && params.turn.id.length, "Codex turn/completed requires thread and turn IDs");
		enforce(params.turn.status == "completed" || params.turn.status == "interrupted" || params.turn.status == "failed",
			"Invalid Codex turn/completed status: " ~ params.turn.status);
		if (!owner.noteTurnCompleted(params))
			return resolve();
		routeToSession(params.threadId, params.turn.id,
			(session) => session.handleTurnCompleted(params, raw), TurnFrameKind.completed);
		owner.settleStoppedTrees();
		return resolve();
	}

	Promise!void threadClosed(ThreadIdParams params)
	{
		enforce(params.threadId.length, "Codex thread/closed has no threadId");
		owner.noteThreadClosed(params);
		return resolve();
	}

	Promise!void threadStarted(ThreadStartedParams params)
	{
		if (owner.setThreadModel && params.thread.model.length)
			owner.setThreadModel(params.thread.id, params.thread.model);
		return resolve();
	}
	Promise!void threadStatusChanged(ThreadStatusChangedParams params)
	{
		enforce(params.threadId.length, "Codex thread/status/changed has no threadId");
		owner.noteThreadStatus(params);
		return resolve();
	}

	Promise!void turnStarted(TurnStartedParams params)
	{
		auto raw = source();
		enforce(params.threadId.length && params.turn.id.length, "Codex turn/started requires thread and turn IDs");
		enforce(params.turn.rootTurnId.length, "Codex turn/started has no rootTurnId");
		auto route = owner.sessionForThread(params.threadId);
		enforce(route.sequencer is null || !route.sequencer.hasQueuedCompletion(params.turn.id),
			"Codex turn/started arrived after its turn/completed");
		owner.noteTurnStarted(params);
		routeToSession(params.threadId, params.turn.id,
			(session) => session.handleTurnStarted(TurnRef(params.turn.id), raw), TurnFrameKind.started, admissionSource: raw);
		owner.settleStoppedTrees();
		return resolve();
	}

	Promise!void itemReasoningSummaryPartAdded(ReasoningSummaryPartAddedParams params)
	{
		enforce(params.threadId.length && params.turnId.length, "Codex reasoning summary requires thread and turn IDs");
		if (params.summaryIndex > 0)
		{
			auto raw = source();
			auto delta = DeltaParams(params.threadId, params.itemId, params.turnId, "\n\n");
			routeToSession(params.threadId, params.turnId,
				(session) => session.handleDelta(delta, "thinking_delta", raw));
		}
		return resolve();
	}
	Promise!void turnDiffUpdated(TurnDiffUpdatedParams params) { return resolve(); }

	Promise!void threadTokenUsageUpdated(TokenUsageUpdatedParams params)
	{
		if (owner.noteTokenUsage)
			owner.noteTokenUsage(params);
		auto raw = source();
		routeToSession(params.threadId, params.turnId,
			(session) => session.handleTokenUsageUpdated(params, raw), childNeedsTurn: true);
		return resolve();
	}

	Promise!void modelRerouted(ModelReroutedParams params)
	{
		enforce(params.turnId.length, "Codex model/rerouted has no turnId");
		if (owner.noteModelRerouted)
			owner.noteModelRerouted(params);
		auto raw = source();
		routeToSession(params.threadId, params.turnId, (session) {
			if (session.handleModelRerouted)
				session.handleModelRerouted(params, raw);
		});
		return resolve();
	}

	Promise!void mcpStartupStatusUpdated(ThreadIdParams params)
	{
		void invalidate(CodexSessionRouteTarget session)
		{
			if (session.mcpStatusChanged)
				session.mcpStatusChanged();
		}
		if (params.threadId !is null)
			routeToSession(params.threadId, null, &invalidate);
		else
			foreach (session; owner.allSessions())
				invalidate(session);
		return resolve();
	}

	Promise!void accountRateLimitsUpdated(AccountRateLimitsUpdatedParams params)
	{
		PlanUsageReport report;
		try
			report = codexPushReport(params.rateLimits);
		catch (Exception e)
		{
			warningf("Codex usage update failed: %s", e.msg);
			foreach (session; owner.allSessions())
				if (session.planUsageRejected)
					session.planUsageRejected(e.msg);
			return resolve();
		}
		foreach (session; owner.allSessions())
			if (session.planUsage)
				session.planUsage(report);
		return resolve();
	}
	Promise!void accountUpdated(IgnoredParams params) { return resolve(); }

	Promise!void error(ErrorParams params)
	{
		emitToThreadOrAll(params.threadId, makeAgentErrorTranslatedEvent(params, source()), params.turnId);
		return resolve();
	}

	Promise!void warning(WarningParams params)
	{
		emitToThreadOrAll(params.threadId, makeAgentWarningTranslatedEvent(params, source()), params.turnId);
		return resolve();
	}

	Promise!void deprecationNotice(NoticeParams params)
	{
		emitToThreadOrAll(null, makeAgentNoticeTranslatedEvent("Agent deprecation notice", params, source()));
		return resolve();
	}

	Promise!void configWarning(NoticeParams params)
	{
		emitToThreadOrAll(null, makeAgentNoticeTranslatedEvent("Agent configuration warning", params, source()));
		return resolve();
	}

	Promise!void threadCompacted(ThreadCompactedParams params)
	{
		auto raw = source();
		routeToSession(params.threadId, params.turnId, (session) {
			session.emitTranslatedEvent(TranslatedEvent(toJson(SessionCompactedEvent()), raw));
		});
		return resolve();
	}

	Promise!void accountLoginCompleted()
	{
		owner.onLoginCompleted();
		return resolve();
	}

	Promise!ApprovalDecision commandExecutionApproval(CommandApprovalParams params)
	{
		return routeApproval(CodexApprovalRequest(dispatchRequestKey, params.threadId,
			params.turnId, params.itemId, CodexApprovalRequest.Kind.commandExecution, source(),
			params.approvalId, params.reason, params.kind, params.command, params.cwd, params.commandActions));
	}

	Promise!ApprovalDecision fileChangeApproval(FileChangeApprovalParams params)
	{
		return routeApproval(CodexApprovalRequest(dispatchRequestKey, params.threadId,
			params.turnId, params.itemId, CodexApprovalRequest.Kind.fileChange, source(),
			reason: params.reason));
	}

	private Promise!ApprovalDecision routeApproval(CodexApprovalRequest approval)
	{
		enforce(approval.threadId.length && approval.turnId.length && approval.itemId.length,
			"Codex approval requires thread, turn and item IDs");
		auto response = new Promise!ApprovalDecision;
		auto request = dispatchRequest;
		void publish()
		{
			try
				owner.approve(approval).then(
					(ApprovalDecision decision) {
						if (!owner.canReply || owner.canReply())
							response.fulfill(decision);
					},
					(Exception error) {
						if (!owner.canReply || owner.canReply())
							response.reject(error);
					}).ignoreResult();
			catch (Exception error)
			{
				auto canReply = !owner.canReply || owner.canReply();
				auto route = owner.sessionForThread(approval.threadId);
				if (route.valid)
					route.emitTranslatedEvent(makeDispatchFailureEvent(request,
						JsonRpcError.fromCode(JsonRpcErrorCode.internalError, error.msg),
						canReply ? "CyDo declined the approval request."
							: "CyDo did not reply because the transport was closed."));
				if (canReply)
					response.fulfill(ApprovalDecision("decline"));
			}
		}
		if (owner.routeFrame)
			owner.routeFrame(approval.threadId, approval.turnId, TurnFrameKind.other, Nullable!string.init, &publish, null);
		else
			publish();
		return response;
	}

	Promise!void approvalResolved(ServerRequestResolvedParams params)
	{
		auto raw = source();
		auto key = codexApprovalRequestKey(params.requestId);
		routeToSession(params.threadId, null, (route) {
			if (!key.length)
				route.emitTranslatedEvent(codexApprovalDiagnostic("Invalid resolved approval request ID", raw));
			else if (route.approvalResolved)
				route.approvalResolved(key, raw);
		});
		return resolve();
	}

}

package TranslatedEvent codexApprovalDiagnostic(string message, string raw)
{
	TaskDiagnosticEvent event;
	event.severity = TaskDiagnosticSeverity.warning;
	event.subject = "Codex approval declined";
	event.body = message;
	return TranslatedEvent(toJson(event), raw);
}

package bool isSilentlyIgnoredCodexNotificationMethod(string method)
{
	// v1 legacy notifications duplicate v2 item/* / turn/* methods.
	// (Notifications CyDo has no use for at all are opted out of at
	// initialize instead.)
	return method.length >= 12 && method[0 .. 12] == "codex/event/";
}

unittest
{
	assert(isSilentlyIgnoredCodexNotificationMethod("codex/event/item.started"));
	assert(!isSilentlyIgnoredCodexNotificationMethod("mcpServer/other"));
}

unittest // A typed usage push reaches every route, including rejection on invalid data.
{
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicks;

	PlanUsageReport[][2] reports;
	string[][2] errors;
	CodexSessionRouteTarget makeRoute(size_t index)
	{
		CodexSessionRouteTarget route;
		route.planUsage = (PlanUsageReport report) { reports[index] ~= report; };
		route.planUsageRejected = (string error) { errors[index] ~= error; };
		return route;
	}
	auto routes = [makeRoute(0), makeRoute(1)];
	CodexServerOwner owner;
	owner.allSessions = () => routes;
	auto router = new CodexServerRouter(owner);
	uint resolved;
	void deliver(string payload)
	{
		router.accountRateLimitsUpdated(jsonParse!AccountRateLimitsUpdatedParams(payload))
			.then({ ++resolved; }, (Exception e) { assert(false, e.msg); }).ignoreResult();
		drainNextTicks();
	}

	deliver(`{"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":70,"windowDurationMins":10080,"resetsAt":1797170656},"secondary":null}}`);
	assert(resolved == 1);
	foreach (index; 0 .. 2)
	{
		assert(reports[index].length == 1 && errors[index].length == 0);
		auto report = reports[index][0];
		assert(!report.complete && report.rows.length == 1);
		assert(report.rows[0].id == "codex:primary" && report.rows[0].measure.utilization.get == 70);
	}

	deliver(`{"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":101,"windowDurationMins":10080,"resetsAt":1797170656},"secondary":null}}`);
	assert(resolved == 2);
	foreach (index; 0 .. 2)
	{
		assert(reports[index].length == 1);
		assert(errors[index].length == 1 && errors[index][0].canFind("utilization"));
	}
}

@("CodexServerRouter dispatches thread/closed to noteThreadClosed without unrecognized events")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	string[] closedThreads;
	TranslatedEvent[] emitted;
	CodexSessionRouteTarget route;
	route.emitTranslatedEvent = (TranslatedEvent event) { emitted ~= event; };
	CodexServerOwner owner;
	owner.sessionForThread = (string) => route;
	owner.allSessions = () => [route];
	owner.noteThreadClosed = (ThreadIdParams params) { closedThreads ~= params.threadId; };
	auto router = new CodexServerRouter(owner);
	bool dispatched;
	router.dispatch(codexWireRequest(`{"method":"thread/closed","params":{"threadId":"t-1"}}`))
		.then((JsonRpcResponse response) {
			assert(!response.isError);
			dispatched = true;
		}, (Exception e) { assert(false, e.msg); }).ignoreResult();
	drainNextTicks();
	assert(dispatched && closedThreads == ["t-1"] && emitted.length == 0);
}

@("Codex MCP startup notifications invalidate one thread or all sessions")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	uint first, second;
	CodexSessionRouteTarget a, b, oneShot;
	a.emitTranslatedEvent = b.emitTranslatedEvent = oneShot.emitTranslatedEvent = (TranslatedEvent) {};
	a.mcpStatusChanged = () { ++first; };
	b.mcpStatusChanged = () { ++second; };
	CodexServerOwner owner;
	owner.sessionForThread = (string id) => id == "first" ? a : oneShot;
	owner.allSessions = () => [a, b, oneShot];
	auto router = new CodexServerRouter(owner);

	void deliver(string frame)
	{
		bool handled;
		router.dispatch(codexWireRequest(frame))
			.then((JsonRpcResponse response) {
				assert(!response.isError, response.isError ? response.error.get.message : null);
				handled = true;
			}, (Exception e) { assert(false, e.msg); }).ignoreResult();
		drainNextTicks();
		assert(handled);
	}

	deliver(`{"method":"mcpServer/startupStatus/updated","params":{"threadId":"first","name":"cydo","status":"connected"}}`);
	assert(first == 1 && second == 0);
	deliver(`{"method":"mcpServer/startupStatus/updated","params":{"threadId":"one-shot","name":"cydo","status":"connected"}}`);
	assert(first == 1 && second == 0);
	deliver(`{"method":"mcpServer/startupStatus/updated","params":{"threadId":null,"name":"cydo","status":"connected"}}`);
	assert(first == 2 && second == 1);
}

package TranslatedEvent makeDispatchFailureEvent(JsonRpcRequest request, JsonRpcError error,
	string requestOutcome = "CyDo returned this error to Codex.")
{
	TaskDiagnosticEvent event;
	event.severity = TaskDiagnosticSeverity.error;
	event.subject = agentMessageHandlingFailedSubject;
	event.body = (request.isNotification ? "Codex notification " : "Codex request ")
		~ markdownLiteral(request.method) ~ " could not be handled: "
		~ markdownLiteral((cast(JsonRpcErrorCode) error.code).to!string) ~ " (" ~ error.code.to!string
		~ "): " ~ markdownLiteral(error.message);
	if (!request.isNotification)
		event.body ~= "\n\n" ~ requestOutcome;
	auto row = TranslatedEvent(toJson(event), request.source);
	row.retainAcrossReload = true;
	return row;
}
