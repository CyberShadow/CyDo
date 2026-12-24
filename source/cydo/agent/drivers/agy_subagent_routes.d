module cydo.agent.drivers.agy_subagent_routes;

import std.algorithm : canFind;
import std.exception : enforce;
import std.typecons : Nullable;

import ae.utils.promise : Promise;
import ae.utils.promise.await : async, await;

import cydo.agent.acp;
import cydo.agent.contract : DriverHistory, ResourceDiscovery;
import cydo.agent.drivers.agy : AgySession, AgyUpdateTranslator, agyPermissionPrompt,
	selectAgyPermissionOption, agyPermissionAllowed;
import cydo.agent.drivers.agy_lifecycle : AgyAdmission, startsAgyActivity;
import cydo.agent.drivers.agy_subagents : AgySubagentRuns;
import cydo.agent.process : ExecFailure, ReadinessQueue;
import cydo.agent.session;
import cydo.agent.session_output : SessionOutput;
import cydo.domain.policy.permissions;
import cydo.foundation.json : JSONFragment, OwnedJSONFragment, isOwnedJson, jsonParse, toJson;
import cydo.protocol;
import cydo.runtime.config : ModelSpec;
import cydo.runtime.launch.types : MemoryKill;

private final class AgySubagentPermission
{
	Promise!string pending;
	Nullable!bool allowed;
	bool settled;
	void delegate(string) onAccepted;

	void settle(Nullable!bool decision, Exception error = null)
	{
		assert(pending !is null && !settled);
		allowed = decision;
		settled = true;
		if (error is null)
			pending.fulfill(null);
		else
			pending.reject(error);
	}

	AcpPermissionResponse response(AcpPermissionRequest params, string raw)
	{
		if (!allowed.isNull)
			return AcpPermissionResponse(selectAgyPermissionOption(params.options, allowed.get));
		if (pending is null)
			return AcpPermissionResponse(AcpPermissionResult.cancelled);
		auto options = params.options;
		return AcpPermissionResponse(
			pending: pending,
			finalize: (string) => allowed.isNull
				? AcpPermissionResult.cancelled : selectAgyPermissionOption(options, allowed.get),
			onSent: {
				auto accept = onAccepted;
				onAccepted = null;
				if (accept)
					accept(raw);
			});
	}
}

package final class AgySubagentHub
{
	private AgySession owner;
	private AgySubagentRuns runs;
	private AcpProcess server;
	private string cwd;
	private AgySubagentRoute[string] routes;
	private struct Edge
	{
		ResourceDiscovery identity;
		bool discovered;
		// Once a run starts, it owes one result. Retain the settled outcome here
		// so it can reach the stream even if a route has yet to open.
		OwnedJSONFragment owed;
	}
	static assert(isOwnedJson!Edge);
	private Edge[string] edges;
	private AgySubagentPermission[string][string] permissions;
	private AgySubagentRoute[] queued;

	this(AgySession owner, AcpProcess server, string cwd, AgySubagentRuns runs)
	{
		this.owner = owner;
		this.server = server;
		this.cwd = cwd;
		this.runs = runs;
	}

	AgySubagentRoute route(string id) { return routes.get(id, null); }
	bool knows(string id) { return (id in edges) !is null; }

	void discover(ResourceDiscovery edge, bool delegate(ref ResourceDiscovery) publish, bool running = false)
	{
		auto id = edge.resource.id;
		auto known = rememberEdge(edge);
		bool firstDiscovery = !known.discovered;
		if (firstDiscovery)
		{
			known.identity = edge;
			known.discovered = true;
		}
		if (running)
			runs.start(id);
		// Commit ancestry and running together, but attach only after the
		// watches have seen the new run and any resulting settlement.
		if (firstDiscovery)
			runs.afterBatch({ publishDiscovery(id, publish); });
	}

	private Edge* rememberEdge(ResourceDiscovery edge)
	{
		auto id = edge.resource.id;
		if (auto existing = id in edges)
		{
			assert(existing.identity.parentId == edge.parentId, "Antigravity subagent parent changed");
			return existing;
		}
		assert(!edge.parentId.length || edge.parentId in edges, "Antigravity subagent parent is unknown");
		edges[id] = Edge(edge);
		return id in edges;
	}

	AgySubagentRoute publishDiscovery(string id, bool delegate(ref ResourceDiscovery) publish)
	{
		if (publish is null)
			return null;
		auto edge = edges[id].identity;
		edge.createdAt = 0;
		edge.lastActive = 0;
		return publish(edge) ? route(id) : null;
	}

	AgySubagentRoute attach(ResourceDiscovery identity, TranslatedEvent[] opening)
	{
		auto child = new AgySubagentRoute(this, identity.resource.id, opening);
		assert(route(child.id) is null);
		rememberEdge(identity);
		routes[child.id] = child;
		queued ~= child;
		dispatch();
		return child;
	}

	void dispatch()
	{
		if (!owner.canLoadSubagent)
			return;
		while (queued.length)
		{
			auto child = queued[0];
			queued = queued[1 .. $];
			if (route(child.id) !is child)
				continue;
			server.attachSession(child.id, child);
			server.request("session/load", toJson(AcpSessionLoadParams(child.id, cwd, [])), (AcpReply reply) {
				if (route(child.id) is child)
					child.loaded(reply);
				dispatch();
			});
			return;
		}
	}

	void settleAll(const ref TurnResultEvent ownerResult)
	{
		TurnResultEvent result;
		result.subtype = ownerResult.subtype;
		result.end_reason = ownerResult.end_reason;
		result.stop_reason = ownerResult.stop_reason;
		result.is_error = ownerResult.is_error;
		result.errors = ownerResult.errors.dup;
		auto outcome = result.is_error ? NativeRunOutcome.failed : NativeRunOutcome.completed;
		runs.settleAll(outcome, id => finishTurn(id, result));
	}

	void settleKilled(string[] killed)
	{
		string[] roots;
		foreach (id; killed)
			if (runs.running(id))
				roots ~= id;
		if (roots.length)
			settleInterrupted(subtrees(roots));
	}

	void interrupt(string id)
	{
		settleInterrupted(subtrees([id]));
	}

	private string[] subtrees(string[] roots)
	{
		string[] children;
		foreach (id; edges.byKey)
			for (auto ancestor = id; ancestor.length; ancestor = edges[ancestor].identity.parentId)
				if (roots.canFind(ancestor))
				{
					children ~= id;
					break;
				}
		return children;
	}

	private void settleInterrupted(string[] children)
	{
		auto result = interruptedResult();
		runs.settle(children, NativeRunOutcome.completed, id => finishTurn(id, result));
	}

	private static TurnResultEvent interruptedResult()
	{
		TurnResultEvent result;
		result.subtype = "interrupted";
		result.end_reason = TurnEndReason.interrupted;
		return result;
	}

	private bool owes(string id)
	{
		return runs.running(id) || cast(bool) edges[id].owed;
	}

	private OwnedJSONFragment takeOwed(string id)
	{
		auto edge = id in edges;
		auto owed = edge.owed;
		edge.owed = OwnedJSONFragment.init;
		return owed;
	}

	private void finishTurn(string id, TurnResultEvent result)
	{
		auto child = route(id);
		if (child !is null)
			child.withdrawPermissions();
		if (child !is null && child.loaded_.isOpen)
			child.publishTurn(result);
		else
		{
			auto edge = id in edges;
			assert(edge !is null && !edge.owed);
			edge.owed = OwnedJSONFragment(toJson(result));
		}
	}

	AcpPermissionResponse permission(string id, string call, AcpPermissionRequest params, string raw,
		bool mirrored = false)
	{
		auto entry = permissions.get(id, null).get(call, null);
		if (entry is null)
		{
			if (!owner.admitAgyPermission(raw))
				return AcpPermissionResponse(AcpPermissionResult.cancelled);
			entry = new AgySubagentPermission;
			permissions[id][call] = entry;
			auto child = mirrored ? owner.routeForCompoundSubagent(id, raw) : route(id);
			if (child !is null && server.hasAttachedSession(id))
				child.requestDecision(call, params, raw, entry);
		}
		return entry.response(params, raw);
	}

	void withdrawPermissions()
	{
		foreach (child; routes.values)
			child.withdrawPermissions();
	}

	void clearPermissionDecisions()
	{
		// Plan §5 clears decisions at the root reply. Permission blocks its tool,
		// and that reply waits for descendants (plan §6, native 67103 Q6/Q8).
		permissions = null;
	}

	void beginEnding(EndingCause cause, string reason)
	{
		foreach (child; routes.values)
			child.beginEnding(cause, reason);
		queued = null;
	}

	void finish(EndingCause cause, string reason, int status)
	{
		foreach (child; routes.values)
			child.finish(cause, reason, status);
		queued = null;
	}

	private void detach(AgySubagentRoute child)
	{
		if (server.canChangeAttachedSessions)
		{
			if (server.hasAttachedSession(child.id))
				server.detachSession(child.id);
		}
		else
			assert(server.dead);
		routes.remove(child.id);
	}
}

package final class AgySubagentRoute : AgentSession, PermissionPromptSession, AcpSessionSink
{
	mixin ResourceSessionCallbacks;

	private AgySubagentHub hub;
	private AgyUpdateTranslator translator;
	private TranslatedEvent[] prefix;
	private ReadinessQueue loaded_;
	private SessionOutput output;
	private SessionEnding ending;
	private void delegate(int) exited;
	private Promise!string delegate(PermissionPrompt, PermissionEscalation) requestPermission;
	private void delegate(string) withdrawPermission;
	private ToolCallRuling delegate(ToolPermissionRequest) preToolUse;
	immutable string id;

	private this(AgySubagentHub hub, string id, TranslatedEvent[] opening)
	{
		this.hub = hub;
		this.id = id;
		prefix = opening;
		translator = new AgyUpdateTranslator(replayMode: true);
		output = new SessionOutput;
	}

	private void loaded(AcpReply reply)
	{
		final switch (reply.kind)
		{
		case AcpReply.Kind.lost, AcpReply.Kind.protocolError:
			return; // The owner will deliver the confirmed exit.
		case AcpReply.Kind.error:
			auto failure = reply.failure();
			TaskDiagnosticEvent diagnostic;
			diagnostic.severity = TaskDiagnosticSeverity.error;
			diagnostic.subject = "Antigravity subagent attachment failed";
			diagnostic.body = failure.msg;
			output.publish(TranslatedEvent(toJson(diagnostic), reply.raw));
			if (!hub.server.dead && hub.route(id) is this)
				finish(EndingCause.lost, failure.msg, 1);
			return;
		case AcpReply.Kind.result:
			break;
		}
		auto owed = hub.takeOwed(id);
		if (owed)
			prefix ~= translator.closeTurn(jsonParse!TurnResultEvent(owed.json));
		else if (hub.runs.running(id))
			prefix ~= translator.closeOpenRow();
		else
			prefix ~= translator.flushOpenItems();
		translator.endReplay();
		loaded_.open();
	}

	DriverHistory liveHistory() @async
	{
		auto ready = new Promise!void;
		loaded_.wait(() => ready.fulfill(), (Exception e) => ready.reject(e));
		ready.await;
		return DriverHistory(prefix, 0);
	}


	void handleSessionUpdate(const ref AcpSessionUpdate update, string raw)
	{
		auto admission = hub.owner.admitAgyUpdate(update);
		if (admission == AgyAdmission.ignore)
			return;
		auto toolName = translator.toolName(update);
		if (!loaded_.isOpen)
		{
			if (update.sessionUpdate == "user_message_chunk" && hub.owes(id))
				prefix ~= translator.closeOpenRow() ~ translator.userMessage(update, raw);
			else
				prefix ~= translator.translate(update, raw);
			hub.owner.handleSubagentTool(id, update, toolName, raw, false, resourceDiscovered);
			return;
		}
		final switch (admission)
		{
		case AgyAdmission.unsolicited:
			hub.owner.protocolFailure("Antigravity produced subagent output without a CyDo prompt (" ~ update.sessionUpdate ~ ")", raw);
			return;
		case AgyAdmission.metadata, AgyAdmission.turnOutput, AgyAdmission.idleOutput:
			break;
		case AgyAdmission.replay, AgyAdmission.ignore, AgyAdmission.consult, AgyAdmission.cancel:
			assert(false, "Unexpected admission for a loaded Antigravity subagent");
		}
		bool live = admission == AgyAdmission.turnOutput;
		bool wake = live && startsAgyActivity(update.sessionUpdate);
		auto events = translator.translate(update, raw);
		hub.runs.batch({
			if (wake)
				hub.runs.start(id);
			foreach (event; events)
			{
				if (!wake)
					event.turnActivity = TranslatedEvent.TurnActivity.notification;
				output.publish(event);
			}
			hub.owner.handleSubagentTool(id, update, toolName, raw, live, resourceDiscovered);
		});
	}

	private void publishTurn(TurnResultEvent result)
	{
		foreach (event; translator.closeTurn(result))
			output.publish(event);
	}

	AcpPermissionResponse handlePermissionRequest(AcpPermissionRequest params, string raw)
	{
		return hub.permission(id, params.toolCall.toolCallId, params, raw);
	}

	private void requestDecision(string call, AcpPermissionRequest params, string raw,
		AgySubagentPermission entry)
	{
		auto tool = agyPermissionPrompt(call, params);
		if (preToolUse !is null)
		{
			auto ruling = preToolUse(ToolPermissionRequest(call, tool.policyName, JSONFragment(tool.prompt.input.json)));
			final switch (ruling.decision)
			{
			case ToolCallDecision.allow, ToolCallDecision.deny:
				entry.allowed = ruling.decision == ToolCallDecision.allow;
				break;
			case ToolCallDecision.ask, ToolCallDecision.classifier:
				break;
			}
		}
		if (entry.allowed.isNull)
		{
			enforce(requestPermission !is null, "Antigravity subagent permission request has no prompt handler");
			entry.pending = new Promise!string;
			entry.onAccepted = (string source) { publishPermission(call, ItemPermissionStage.accepted, source); };
			publishPermission(call, ItemPermissionStage.asked, raw);
			requestPermission(tool.prompt, PermissionEscalation.policyAsk)
				.then((string decision) {
					if (entry.settled)
						return;
					bool allowed;
					try
						allowed = agyPermissionAllowed(decision);
					catch (Exception error)
					{
						entry.settle(Nullable!bool.init, error);
						return;
					}
					entry.settle(Nullable!bool(allowed));
					publishPermission(call, ItemPermissionStage.answered, raw);
				}, (Exception error) {
					if (!entry.settled)
						entry.settle(Nullable!bool.init, error);
				}).ignoreResult();
		}
	}

	private void publishPermission(string call, ItemPermissionStage stage, string raw)
	{
		output.publish(TranslatedEvent(toJson(ItemPermissionEvent("item/permission", call, stage)), raw));
	}

	private void withdrawPermissions()
	{
		auto pending = hub.permissions.get(id, null);
		foreach (call, entry; pending)
			if (entry.pending !is null && !entry.settled)
			{
				entry.onAccepted = null;
				entry.settle(Nullable!bool.init);
				if (withdrawPermission)
					withdrawPermission(call);
			}
	}

	private void beginEnding(EndingCause cause, string reason)
	{
		if (!ending.begin(cause))
			return;
		withdrawPermissions();
		output.afterHeld({ ending.notify(reason); });
	}

	private void finish(EndingCause cause, string reason, int status)
	{
		hub.detach(this);
		beginEnding(cause, reason);
		if (!loaded_.isOpen)
			loaded_.close(new Exception(reason));
		output.afterHeld({
			if (exited)
				exited(status);
		});
	}

	void end(EndMode)
	{
		if (!hub.server.dead && hub.route(id) is this)
			finish(EndingCause.requested, "Antigravity subagent detached", 0);
	}

	@property void onEnding(void delegate(EndingCause, string) callback) { ending.handler = callback; }
	@property void onExit(void delegate(int) callback) { exited = callback; }
	@property void onOutput(void delegate(TranslatedEvent) callback) { output.sink = callback; }
	@property void onToolPermissionRequest(Promise!string delegate(PermissionPrompt, PermissionEscalation) callback) { requestPermission = callback; }
	@property void onToolPermissionRequestWithdrawn(void delegate(string) callback) { withdrawPermission = callback; }
	@property void onPreToolUse(ToolCallRuling delegate(ToolPermissionRequest) callback) { preToolUse = callback; }

	@property bool alive() { return hub.route(id) is this && hub.owner.alive; }
	@property bool inputClosed() { return !alive || hub.owner.inputClosed; }
	@property InputState inputState() { return InputState.busy; }
	@property InputState publishedInputState() { return inputState; }
	@property bool modelChangeReady() { assert(false, "Antigravity subagent routes do not support live model changes"); }
	@property void onModelChangeReady(void delegate() callback) {}

	@property void onPublishedStateChanged(void delegate()) {}
	Promise!ModelSpec setModel(ModelChange) { assert(false); }
	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[], string = null, bool = false,
		string = null, MessageSource = MessageSource.harness) { assert(false); }
	void invalidatePendingSubmittedMessages() { assert(false); }
	@property ImageInputCapability imageInputCapability() { return ImageInputCapability.refused(unsupportedImageInput); }
	void interrupt() { assert(false); }
	void signalScopeKill() { assert(false); }
	bool kill() { assert(false); }
	@property bool canKill() const { return false; }
	@property string pauseUnavailable() const { return "Antigravity subagents share their owner's process"; }
	void setFrozen(bool) { assert(false); }
	@property bool frozen() const { return false; }
	@property void onHeldReaped(void delegate()) {}
	@property void onReaped(void delegate()) {}
	@property string killScope() const { return null; }
	@property void onNativeSessionStarted(void delegate(string)) {}
	@property void onNativeSessionPersisted(void delegate(string)) {}
	@property void onStderr(void delegate(string)) {}
	@property bool startupSettled() { return true; }
	@property string startupFailure() { return null; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	@property Nullable!ExecFailure execFailure() { return Nullable!ExecFailure.init; }
	@property Nullable!MemoryKill memoryKill() { return Nullable!MemoryKill.init; }
	@property void onToolCallsAbandoned(void delegate()) {}
	@property bool toolCallsSurviveStdinClose() { return false; }
	@property bool backgroundWorkObservable() { return false; }
	@property bool toolCallWaitUnbounded() { return false; }
	@property const(BackgroundWork)[] backgroundWork() { return null; }
}
