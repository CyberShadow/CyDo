module cydo.agent.drivers.copilot_subagents;

import ae.utils.jsonrpc : JsonRpcException, JsonRpcResponse;
import ae.utils.promise : Promise, reject;
import cydo.agent.drivers.copilot_translate : CopilotAgentScopes, CopilotHistoryCore;
import cydo.agent.process : ExecFailure;
import cydo.agent.sdk : SdkEvent;
import cydo.agent.session;
import cydo.foundation.json : JSONPartial, toJson;
import cydo.protocol : ContentBlock, TranslatedEvent;
import cydo.runtime.launch.types : MemoryKill;
import std.exception : enforce;
import std.logger : warningf;
import std.typecons : Nullable;

package final class CopilotSubagentRuns : NativeResourceEndHost
{
	private static struct ListParams { string sessionId; }

	@JSONPartial private static struct ListedTask
	{
		string type;
		string id;
		string status;
	}

	private static struct ListResult { ListedTask[] tasks; }

	private final class Watch : NativeRunWatch
	{
		string id;
		void delegate(NativeRunView) push;

		this(string id, void delegate(NativeRunView) push)
		{
			this.id = id;
			this.push = push;
		}

		void cancel()
		{
			watches.remove(id);
			push = null;
		}
	}

	private Promise!JsonRpcResponse delegate(string, string) request;
	private string ownerId;
	private NativeRunView[string] views;
	private Watch[string] watches;
	private bool refreshing;
	private bool invalidated;
	private bool gone;

	this(string ownerId, Promise!JsonRpcResponse delegate(string, string) request)
	{
		this.ownerId = ownerId;
		this.request = request;
	}

	NativeRunWatch watch(string id, void delegate(NativeRunView) push)
	{
		if (gone)
		{
			push(view(id));
			return null;
		}
		assert(id !in watches);
		auto handle = watches[id] = new Watch(id, push);
		push(view(id));
		return handle;
	}

	private NativeRunView view(string id) const
	{
		auto current = views.get(id, NativeRunView.init);
		return gone ? NativeRunView(outcome: current.running ? NativeRunOutcome.failed : current.outcome,
			hostGone: true) : current;
	}

	void refresh()
	{
		if (gone)
			return;
		invalidated = true;
		if (refreshing)
			return;
		refreshing = true;
		invalidated = false;
		request("session.tasks.list", toJson(ListParams(ownerId)))
			.then((JsonRpcResponse response) {
				if (gone)
					return;
				if (response.isError)
					throw new JsonRpcException(response.error.get);
				update(response.result.deserializeTo!ListResult());
			})
			.then(&refreshSettled, (Exception error) {
				if (!gone)
					warningf("Copilot session.tasks.list failed: %s", error.msg);
				refreshSettled();
			}).ignoreResult();
	}

	private void refreshSettled()
	{
		refreshing = false;
		if (invalidated)
			refresh();
	}

	private void update(ListResult snapshot)
	{
		NativeRunView[string] next;
		foreach (task; snapshot.tasks)
		{
			if (task.type != "agent")
				continue;
			switch (task.status)
			{
				case "running":
					next[task.id] = NativeRunView(running: true, acceptsInput: true);
					break;
				case "idle":
					next[task.id] = NativeRunView(outcome: NativeRunOutcome.completed, acceptsInput: true);
					break;
				case "completed", "cancelled":
					next[task.id] = NativeRunView(outcome: NativeRunOutcome.completed);
					break;
				case "failed":
					next[task.id] = NativeRunView(outcome: NativeRunOutcome.failed);
					break;
				default:
					throw new Exception("Unknown Copilot native task status: " ~ task.status);
			}
		}
		auto previous = views;
		views = next;
		foreach (handle; watches.values)
		{
			const current = view(handle.id);
			if (handle.push && current != previous.get(handle.id, NativeRunView.init))
				handle.push(current);
		}
	}

	void hostGone()
	{
		if (gone)
			return;
		gone = true;
		foreach (handle; watches.values)
		{
			auto push = handle.push;
			if (push)
			{
				handle.cancel();
				push(view(handle.id));
			}
		}
	}

	Promise!void interruptThread(string id)
	{
		assert(view(id).running);
		return cancel(id);
	}

	Promise!void endResource(string id)
	{
		const current = view(id);
		assert(current.acceptsInput && !current.running);
		return cancel(id);
	}

	private Promise!void cancel(string id)
	{
		static struct Params { string sessionId; string id; }
		@JSONPartial static struct Result { bool cancelled; string error; }
		return request("session.tasks.cancel", toJson(Params(ownerId, id)))
			.then((JsonRpcResponse response) {
				refresh();
				if (response.isError)
					throw new JsonRpcException(response.error.get);
				const result = response.result.deserializeTo!Result();
				enforce(result.cancelled, result.error.length ? result.error : "Copilot declined to cancel the subagent");
			}, (Exception error) {
				refresh();
				throw error;
			});
	}
}

package final class CopilotSubagentProjection
{
	private CopilotHistoryCore core;
	private CopilotSubagentRoute route;

	this(CopilotAgentScopes scopes, string id)
	{
		core = CopilotHistoryCore(scopes, id);
	}

	AgentSession attach(bool delegate() ownerInputClosed)
	{
		assert(route is null);
		route = new CopilotSubagentRoute(ownerInputClosed, core.runOpeningId, () { route = null; });
		return route;
	}

	void feed(SdkEvent event)
	{
		const previous = core.runOpeningId;
		auto rows = core.project(event);
		if (route)
			route.publish(previous, core.runOpeningId, rows);
	}
}

private final class CopilotSubagentRoute : AgentSession, LiveTurnSession
{
	mixin ResourceSessionCallbacks;

	private bool delegate() ownerInputClosed;
	private void delegate() detach;
	private string withheldOpening;
	private string reportedOpening;
	private SessionEnding ending;
	private InputStateObserver state;
	private void delegate(TranslatedEvent) output;
	private void delegate(string) liveTurn;
	private void delegate() historyStale;
	private void delegate(int) exited;

	this(bool delegate() ownerInputClosed, string withheldOpening, void delegate() detach)
	{
		this.ownerInputClosed = ownerInputClosed;
		this.withheldOpening = withheldOpening;
		this.detach = detach;
	}

	void publish(string previous, string opening, TranslatedEvent[] rows)
	{
		if (withheldOpening.length)
		{
			if (withheldOpening == opening)
				return;
			withheldOpening = null;
			if (historyStale)
				historyStale();
			if (!opening.length || !alive)
				return;
			// A new user prompt can end the previous run in the same event.
			rows = rows[$ - 1 .. $];
			previous = null;
		}
		if (opening.length && opening != previous && previous.length)
		{
			emit(previous, rows[0 .. $ - 1]);
			rows = rows[$ - 1 .. $];
		}
		emit(opening.length ? opening : previous, rows);
	}

	private void emit(string opening, TranslatedEvent[] rows)
	{
		foreach (row; rows)
		{
			if (!alive)
				return;
			if (opening.length && opening != reportedOpening)
			{
				reportedOpening = opening;
				if (liveTurn)
					liveTurn(opening);
			}
			if (output)
				output(row);
		}
	}

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content, string correlationId = null,
		bool isContextBootstrap = false, string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		return reject!AgentSubmissionReceipt(new Exception("Copilot subagent input is unavailable"));
	}

	@property InputState inputState() { return inputClosed ? InputState.busy : InputState.ready; }
	@property InputState publishedInputState() { return state.published; }
	@property void onPublishedStateChanged(void delegate() callback) { state.bind(inputState, callback); }
	@property bool inputClosed() { return ending.begun || ownerInputClosed(); }
	@property bool alive() { return !ending.begun; }
	@property void onEnding(void delegate(EndingCause, string) callback) { ending.handler = callback; }
	@property void onExit(void delegate(int) callback) { exited = callback; }
	@property void onOutput(void delegate(TranslatedEvent) callback) { output = callback; }
	@property void onLiveTurn(void delegate(string) callback) { liveTurn = callback; }
	override @property void onResourceHistoryStale(void delegate() callback) { historyStale = callback; }

	void end(EndMode mode)
	{
		if (!ending.begin(EndingCause.requested))
			return;
		detach();
		ending.notify(null);
		if (exited)
			exited(0);
	}

	Promise!void setModel(ModelChange change) { assert(false, "Copilot subagents have no model control"); }
	void invalidatePendingSubmittedMessages() {}
	@property string imageInputRefusal() { return null; }
	void interrupt() { assert(false, "Copilot subagents interrupt through their owner"); }
	void signalScopeKill() { assert(false, "Copilot subagents share the owner's process"); }
	bool kill() { assert(false, "Copilot subagents share the owner's process"); }
	@property bool canKill() const { return false; }
	@property string pauseUnavailable() const { return "Copilot subagents share the owner's process"; }
	void setFrozen(bool frozen) { assert(false, "Copilot subagents share the owner's process"); }
	@property bool frozen() const { return false; }
	@property void onHeldReaped(void delegate() callback) {}
	@property void onReaped(void delegate() callback) {}
	@property string killScope() const { return null; }
	@property void onNativeSessionStarted(void delegate(string) callback) {}
	@property void onNativeSessionPersisted(void delegate(string) callback) {}
	@property void onStderr(void delegate(string) callback) {}
	@property string startupFailure() { return null; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	@property Nullable!ExecFailure execFailure() { return Nullable!ExecFailure.init; }
	@property Nullable!MemoryKill memoryKill() { return Nullable!MemoryKill.init; }
	@property void onToolCallsAbandoned(void delegate() callback) {}
	@property bool toolCallsSurviveStdinClose() { return true; }
	@property const(BackgroundWork)[] backgroundWork() { return null; }
}

unittest // A change during a list request coalesces into one follow-up.
{
	import cydo.foundation.json : jsonParse;
	import cydo.foundation.testing : drainNextTicks;

	Promise!JsonRpcResponse[] requests;
	auto host = new CopilotSubagentRuns("owner", (string method, string params) {
		assert(method == "session.tasks.list" && params == `{"sessionId":"owner"}`);
		auto next = new Promise!JsonRpcResponse;
		requests ~= next;
		return next;
	});
	NativeRunView[] seen;
	auto watch = host.watch("child", (NativeRunView view) { seen ~= view; });
	host.refresh();
	host.refresh();
	host.refresh();
	assert(requests.length == 1);

	void respond(string status)
	{
		auto response = JsonRpcResponse.init;
		response.result = jsonParse!(typeof(response.result))(
			`{"tasks":[{"type":"agent","id":"child","status":"` ~ status ~ `"}]}`);
		requests[$ - 1].fulfill(response);
		drainNextTicks();
	}

	respond("running");
	assert(requests.length == 2);
	assert(seen[$ - 1] == NativeRunView(running: true, acceptsInput: true));
	respond("idle");
	assert(requests.length == 2);
	assert(seen[$ - 1] == NativeRunView(outcome: NativeRunOutcome.completed, acceptsInput: true));
	host.refresh();
	respond("unrecognized");
	assert(seen[$ - 1] == NativeRunView(outcome: NativeRunOutcome.completed, acceptsInput: true));
	host.refresh();
	respond("cancelled");
	assert(seen[$ - 1] == NativeRunView(outcome: NativeRunOutcome.completed));
	host.refresh();
	respond("failed");
	assert(seen[$ - 1] == NativeRunView(outcome: NativeRunOutcome.failed));
	host.hostGone();
	assert(seen[$ - 1] == NativeRunView(outcome: NativeRunOutcome.failed, hostGone: true));
	watch.cancel();
}

unittest // A declined native cancellation rejects with the runtime's reason.
{
	import cydo.foundation.json : jsonParse;
	import cydo.foundation.testing : drainNextTicks;

	string[] methods;
	Promise!JsonRpcResponse[] requests;
	auto host = new CopilotSubagentRuns("owner", (string method, string params) {
		methods ~= method;
		if (method == "session.tasks.cancel")
			assert(params == `{"sessionId":"owner","id":"child"}`);
		auto next = new Promise!JsonRpcResponse;
		requests ~= next;
		return next;
	});
	void respond(string payload)
	{
		auto response = JsonRpcResponse.init;
		response.result = jsonParse!(typeof(response.result))(payload);
		requests[$ - 1].fulfill(response);
		drainNextTicks();
	}

	host.refresh();
	respond(`{"tasks":[{"type":"agent","id":"child","status":"running"}]}`);
	string error;
	host.interruptThread("child").except((Exception failure) { error = failure.msg; }).ignoreResult();
	respond(`{"cancelled":false,"error":"child is no longer cancellable"}`);
	assert(error == "child is no longer cancellable");
	assert(methods == ["session.tasks.list", "session.tasks.cancel", "session.tasks.list"]);
	host.hostGone();
	respond(`{"tasks":[]}`);
}
