module cydo.agent.drivers.copilot_subagents;

import ae.utils.jsonrpc : JsonRpcException, JsonRpcResponse;
import ae.utils.promise : Promise, reject;
import cydo.agent.drivers.copilot_translate : CopilotAgentScopes, CopilotHistoryCore,
	translatedSource, withEvent;
import cydo.agent.process : ExecFailure;
import cydo.agent.sdk : SdkEvent;
import cydo.agent.session;
import cydo.agent.session_output : SessionOutput;
import cydo.foundation.json : JSONPartial, isOwnedJson, jsonParse, toJson;
import cydo.protocol : ContentBlock, extractContentText, ItemStartedEvent, TranslatedEvent, UserMessageConsumedEvent;
import cydo.runtime.config : ModelSpec;
import cydo.runtime.launch.types : MemoryKill;
import std.traits : FieldNameTuple;
import std.algorithm : any, filter, find;
import std.array : array;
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
	private size_t pendingSends;
	private bool snapshotUnavailable;
	void delegate() onHistoryBusyChanged;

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

	bool mayBeRunning() const
	{
		return !gone && (pendingSends != 0 || refreshing || snapshotUnavailable
			|| views.byValue.any!(current => current.running));
	}

	void refresh()
	{
		if (gone)
			return;
		invalidated = true;
		if (refreshing)
			return;
		const wasBusy = mayBeRunning;
		refreshing = true;
		invalidated = false;
		notifyHistoryBusy(wasBusy);
		request("session.tasks.list", toJson(ListParams(ownerId)))
			.then((JsonRpcResponse response) {
				if (gone)
					return;
				if (response.isError)
					throw new JsonRpcException(response.error.get);
				update(response.result.deserializeTo!ListResult());
				snapshotUnavailable = false;
			})
			.then(&refreshSettled, (Exception error) {
				snapshotUnavailable = true;
				if (!gone)
					warningf("Copilot session.tasks.list failed: %s", error.msg);
				refreshSettled();
			}).ignoreResult();
	}

	private void refreshSettled()
	{
		const wasBusy = mayBeRunning;
		refreshing = false;
		if (invalidated)
		{
			// Keep admission closed across the handoff to the queued refresh.
			snapshotUnavailable = true;
			refresh();
		}
		notifyHistoryBusy(wasBusy);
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
					next[task.id] = NativeRunView(running: true, acceptsInput: true, endPending: view(task.id).endPending);
					break;
				case "idle":
					next[task.id] = NativeRunView(outcome: NativeRunOutcome.completed, acceptsInput: true, endPending: view(task.id).endPending);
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

	private void notifyHistoryBusy(bool wasBusy)
	{
		if (wasBusy != mayBeRunning && onHistoryBusyChanged)
			onHistoryBusyChanged();
	}

	private void settleSend()
	{
		const wasBusy = mayBeRunning;
		--pendingSends;
		notifyHistoryBusy(wasBusy);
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

	private static struct AgentParams { string sessionId; string id; }

	private Promise!JsonRpcResponse control(string method, string params)
	{
		return request(method, params).then((JsonRpcResponse response) {
			refresh();
			if (response.isError)
				throw new JsonRpcException(response.error.get);
			return response;
		}, delegate JsonRpcResponse(Exception error) {
			refresh();
			throw error;
		});
	}

	Promise!void sendMessage(string id, string message)
	{
		static struct Params { string sessionId; string id; string message; }
		@JSONPartial static struct Result { bool sent; string error; }
		const wasBusy = mayBeRunning;
		++pendingSends;
		notifyHistoryBusy(wasBusy);
		return control("session.tasks.sendMessage", toJson(Params(ownerId, id, message)))
			.then((JsonRpcResponse response) {
				const result = response.result.deserializeTo!Result();
				enforce(result.sent, result.error);
			}).then(&settleSend, (Exception error) {
				settleSend();
				throw error;
			});
	}

	Promise!void interruptThread(string id)
	{
		assert(view(id).running);
		return cancel(id);
	}

	Promise!void endResource(string id)
	{
		auto current = view(id);
		assert(current.acceptsInput && !current.running && !current.endPending);
		setEndPending(id, true);
		return cancel(id).except((Exception error) {
			if (view(id).endPending)
				setEndPending(id, false);
			throw error;
		});
	}

	private void setEndPending(string id, bool pending)
	{
		auto current = id in views;
		assert(current !is null);
		current.endPending = pending;
		if (auto handle = id in watches)
			(*handle).push(*current);
	}

	private Promise!void cancel(string id)
	{
		@JSONPartial static struct Result { bool cancelled; string error; }
		return control("session.tasks.cancel", toJson(AgentParams(ownerId, id)))
			.then((JsonRpcResponse response) {
				const result = response.result.deserializeTo!Result();
				enforce(result.cancelled, result.error.length ? result.error : "Copilot declined to cancel the subagent");
			});
	}

	Promise!bool promoteToBackground(string id)
	{
		@JSONPartial static struct Result { bool promoted; }
		return control("session.tasks.promoteToBackground", toJson(AgentParams(ownerId, id)))
			.then((JsonRpcResponse response) => response.result.deserializeTo!Result().promoted);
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

	AgentSession attach(bool delegate() ownerInputClosed, Promise!void delegate(string) send)
	{
		assert(route is null);
		route = new CopilotSubagentRoute(ownerInputClosed, send, core.runOpeningId, () { route = null; });
		return route;
	}

	void close()
	{
		if (route)
			route.end(EndMode.finishTurn);
	}

	void feed(SdkEvent event, bool discardsSubmissions)
	{
		const previous = core.runOpeningId;
		auto rows = core.project(event);
		if (auto attached = route)
		{
			attached.publish(event, previous, core.runOpeningId, rows);
			if (discardsSubmissions && attached.alive)
				attached.cancelSubmissions(event);
		}
	}
}

private final class CopilotSubagentRoute : AgentSession, LiveTurnSession
{
	mixin ResourceSessionCallbacks;

	private static final class Submission
	{
		string text;
		string correlation;
		Promise!AgentSubmissionReceipt receipt;
		SessionOutput.Barrier barrier;
		bool accepted;
		bool resolved;
	}

	static foreach (field; FieldNameTuple!Submission)
		static if (field != "receipt" && field != "barrier")
			static assert(isOwnedJson!(typeof(__traits(getMember, Submission, field))));

	private bool delegate() ownerInputClosed;
	private Promise!void delegate(string) send;
	private Submission[] submissions;
	private void delegate() detach;
	private string withheldOpening;
	private string reportedOpening;
	private SessionEnding ending;
	private InputStateObserver state;
	private SessionOutput output;
	private void delegate(string) liveTurn;
	private void delegate() historyStale;
	private void delegate(int) exited;

	this(bool delegate() ownerInputClosed, Promise!void delegate(string) send,
		string withheldOpening, void delegate() detach)
	{
		this.ownerInputClosed = ownerInputClosed;
		this.send = send;
		this.withheldOpening = withheldOpening;
		this.detach = detach;
		output = new SessionOutput;
	}

	void publish(SdkEvent event, string previous, string opening, TranslatedEvent[] rows)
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
		Submission echo;
		if (event.type == "user.message" && opening.length && opening == event.id)
		{
			auto awaiting = submissions.find!(submission => !submission.resolved);
			if (awaiting.length && event.data["content"].deserializeTo!string == awaiting[0].text)
			{
				echo = awaiting[0];
				echo.resolved = true;
				if (echo.accepted)
					removeSubmission(echo);
			}
		}
		emit(opening.length ? opening : previous, rows, echo);
	}

	private void emit(string opening, TranslatedEvent[] rows, Submission echo = null)
	{
		foreach (i, row; rows)
			queueRow(opening, row, i == rows.length - 1 ? echo : null);
	}

	private void queueRow(string opening, TranslatedEvent row, Submission echo)
	{
		if (echo)
			output.hold(echo.barrier);
		output.afterHeld({
			if (!alive)
				return;
			if (opening.length && opening != reportedOpening)
			{
				reportedOpening = opening;
				if (liveTurn)
					liveTurn(opening);
			}
			if (echo && echo.accepted)
			{
				auto user = jsonParse!ItemStartedEvent(row.translated);
				user.correlation_id = echo.correlation;
				row.translated = toJson(user);
				output.publishInAction(row);
				if (alive)
					output.publishInAction(TranslatedEvent(toJson(UserMessageConsumedEvent(uuid: user.uuid,
						consumed_as: user.is_steering ? "steering" : "turn_start",
						correlation_id: echo.correlation, native_uuid: user.uuid)), null));
			}
			else
				output.publishInAction(row);
		});
	}

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content, string correlationId = null,
		bool isContextBootstrap = false, string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		if (inputClosed)
			return reject!AgentSubmissionReceipt(new Exception("Copilot subagent input is closed"));
		if (content.any!(block => block.type == "image"))
			return reject!AgentSubmissionReceipt(cast(Exception) new ImageInputRefused(imageInputCapability));
		auto submission = new Submission;
		submission.text = extractContentText(content);
		submission.correlation = correlationId;
		submission.receipt = new Promise!AgentSubmissionReceipt;
		submission.barrier = new SessionOutput.Barrier;
		submissions ~= submission;
		auto receipt = submission.receipt;
		send(submission.text).then(() {
			if (submission.receipt)
			{
				submission.accepted = true;
				submission.receipt.fulfill(AgentSubmissionReceipt.appServerAccepted);
				submission.receipt = null;
				output.commit(submission.barrier);
				if (submission.resolved)
					removeSubmission(submission);
			}
		}, (Exception error) {
			if (submission.receipt)
				rejectSubmission(submission, error);
		}).ignoreResult();
		return receipt;
	}

	void cancelSubmissions(SdkEvent terminal)
	{
		Submission[] cancelled;
		foreach (submission; submissions)
			if (!submission.resolved)
			{
				// The receipt's commit must install the pending row before its cancellation.
				output.hold(submission.barrier);
				submission.resolved = true;
				cancelled ~= submission;
			}
		if (!cancelled.length)
			return;
		submissions = submissions.filter!(entry => !entry.resolved || !entry.accepted).array;
		auto source = translatedSource(terminal);
		output.afterHeld({
			foreach (submission; cancelled)
				if (alive && submission.accepted)
					output.publishInAction(withEvent(source, UserMessageConsumedEvent(
						uuid: submission.correlation, consumed_as: "cancelled",
						correlation_id: submission.correlation)));
		});
	}

	private void removeSubmission(Submission submission)
	{
		submissions = submissions.filter!(entry => entry !is submission).array;
	}

	private void rejectSubmission(Submission submission, Exception error)
	{
		submission.receipt.reject(error);
		submission.receipt = null;
		output.commit(submission.barrier);
		removeSubmission(submission);
	}

	@property InputState inputState() { return inputClosed ? InputState.busy : InputState.ready; }
	@property InputState publishedInputState() { return state.published; }
	@property void onPublishedStateChanged(void delegate() callback) { state.bind(inputState, callback); }
	@property bool inputClosed() { return ending.begun || ownerInputClosed(); }
	@property bool alive() { return !ending.begun; }
	@property void onEnding(void delegate(EndingCause, string) callback) { ending.handler = callback; }
	@property void onExit(void delegate(int) callback) { exited = callback; }
	@property void onOutput(void delegate(TranslatedEvent) callback) { output.sink = callback; }
	@property void onLiveTurn(void delegate(string) callback) { liveTurn = callback; }
	override @property void onResourceHistoryStale(void delegate() callback) { historyStale = callback; }

	void end(EndMode mode)
	{
		if (!ending.begin(EndingCause.requested))
			return;
		detach();
		auto error = new Exception("Copilot subagent route ended before accepting message submission");
		foreach (submission; submissions)
			if (submission.receipt)
				rejectSubmission(submission, error);
		submissions = null;
		ending.notify(null);
		if (exited)
			exited(0);
	}

	@property bool modelChangeReady() { assert(false, "Copilot subagents have no model control"); }
	@property void onModelChangeReady(void delegate() callback) {}
	Promise!ModelSpec setModel(ModelChange change) { assert(false, "Copilot subagents have no model control"); }
	void invalidatePendingSubmittedMessages() {}
	@property ImageInputCapability imageInputCapability() { return ImageInputCapability.refused(unsupportedImageInput); }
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
	@property bool startupSettled() { return true; }
	@property string startupFailure() { return null; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	@property Nullable!ExecFailure execFailure() { return Nullable!ExecFailure.init; }
	@property Nullable!MemoryKill memoryKill() { return Nullable!MemoryKill.init; }
	@property void onToolCallsAbandoned(void delegate() callback) {}
	@property bool toolCallsSurviveStdinClose() { return true; }
	@property bool backgroundWorkObservable() { return false; }
	@property bool toolCallWaitUnbounded() { return true; }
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

version (unittest) package(cydo) final class CopilotSubagentRunFixture
{
	private CopilotSubagentRuns runs;
	private string status = "idle";
	private Promise!JsonRpcResponse cancellation;
	size_t cancels;

	this()
	{
		import ae.utils.promise : resolve;

		runs = new CopilotSubagentRuns("owner", (string method, string params) {
			switch (method)
			{
			case "session.tasks.list":
				assert(params == `{"sessionId":"owner"}`);
				return resolve(reply(`{"tasks":[{"type":"agent","id":"child","status":"` ~ status ~ `"}]}`));
			case "session.tasks.cancel":
				assert(params == `{"sessionId":"owner","id":"child"}`);
				++cancels;
				assert(cancellation is null, "Duplicate native cancellation");
				return cancellation = new Promise!JsonRpcResponse;
			default: assert(0, method);
			}
		});
	}

	@property NativeResourceEndHost host() { return runs; }

	void report(string status)
	{
		this.status = status;
		runs.refresh();
	}

	void declineCancellation()
	{
		auto pending = cancellation;
		cancellation = null;
		pending.fulfill(reply(`{"cancelled":false,"error":"child declined cancellation"}`));
	}

	private static JsonRpcResponse reply(string payload)
	{
		import cydo.foundation.json : jsonParse;

		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))(payload);
		return response;
	}
}

@("A Copilot child stays ending through an idle refresh and can retry a declined End")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto fixture = new CopilotSubagentRunFixture;
	NativeRunView view;
	auto watch = fixture.host.watch("child", (NativeRunView current) { view = current; });
	scope (exit) watch.cancel();
	fixture.report("idle");
	drainNextTicks();
	assert(view.acceptsInput && !view.endPending);

	string error;
	fixture.host.endResource("child").except((Exception failure) { error = failure.msg; }).ignoreResult();
	assert(fixture.cancels == 1 && view.endPending);
	fixture.report("idle");
	drainNextTicks();
	assert(fixture.cancels == 1 && view.endPending);

	fixture.declineCancellation();
	drainNextTicks();
	assert(error == "child declined cancellation");
	assert(view.acceptsInput && !view.endPending);
}

unittest // A subagent's text-only route refuses an image before sending.
{
	import cydo.foundation.testing : drainNextTicks;

	auto projection = new CopilotSubagentProjection(new CopilotAgentScopes, "child");
	auto route = projection.attach(() => false, (string) { assert(false); return null; });
	string refusal;
	route.sendMessage([ContentBlock(type: "image", data: "AA==", media_type: "image/png")])
		.except((Exception error) { refusal = error.msg; }).ignoreResult();
	drainNextTicks();
	assert(refusal == unsupportedImageInput);
}

unittest // Terminal cancellation waits for receipts and settles accepted messages in FIFO order.
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : translatedEventHead;

	foreach (type; ["subagent.completed", "subagent.failed"])
	{
		auto projection = new CopilotSubagentProjection(new CopilotAgentScopes, "child");
		Promise!void[] replies;
		auto route = projection.attach(() => false, (string) {
			auto reply = new Promise!void;
			replies ~= reply;
			return reply;
		});
		string[] received, cancelled, rejected;
		auto terminal = jsonParse!SdkEvent(`{"id":"terminal","type":` ~ toJson(type)
			~ `,"agentId":"child","data":{"cancelled":true,"error":"failed"}}`);
		route.onOutput = (row) {
			if (translatedEventHead(row.translated).type != "user_message/consumed")
				return;
			auto consumed = jsonParse!UserMessageConsumedEvent(row.translated);
			assert(consumed.consumed_as == "cancelled" && consumed.uuid == consumed.correlation_id);
			assert(cancelled.length < received.length && received[cancelled.length] == consumed.correlation_id);
			assert(jsonParse!SdkEvent(row.raw).id == terminal.id);
			cancelled ~= consumed.correlation_id;
		};
		void submit(string id)
		{
			route.sendMessage([ContentBlock("text", id)], id)
				.then((AgentSubmissionReceipt receipt) {
					assert(receipt == AgentSubmissionReceipt.appServerAccepted);
					received ~= id;
				}, (Exception error) { rejected ~= error.msg; }).ignoreResult();
		}
		foreach (nonce; ["first", "second", "refused"])
			submit(nonce);
		replies[0].fulfill();
		drainNextTicks();
		assert(received == ["first"]);
		projection.feed(terminal, true);
		projection.feed(terminal, true);
		assert(!cancelled.length);
		replies[1].fulfill();
		replies[2].reject(new Exception("refused"));
		drainNextTicks();
		assert(received == ["first", "second"] && cancelled == received && rejected == ["refused"]);
		assert(!(cast(CopilotSubagentRoute) route).submissions.length);
	}
}

unittest // Normal completion allows a later echo and route end rejects only outstanding receipts.
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : translatedEventHead;

	auto projection = new CopilotSubagentProjection(new CopilotAgentScopes, "child");
	Promise!void[] replies;
	auto route = projection.attach(() => false, (string) {
		auto reply = new Promise!void;
		replies ~= reply;
		return reply;
	});
	UserMessageConsumedEvent[] consumed;
	route.onOutput = (row) {
		if (translatedEventHead(row.translated).type == "user_message/consumed")
			consumed ~= jsonParse!UserMessageConsumedEvent(row.translated);
	};

	route.sendMessage([ContentBlock("text", "queued")], "queued").ignoreResult();
	replies[0].fulfill();
	drainNextTicks();
	projection.feed(jsonParse!SdkEvent(`{"id":"complete","type":"subagent.completed","agentId":"child","data":{}}`), false);
	assert(!consumed.length);
	projection.feed(jsonParse!SdkEvent(
		`{"id":"echo","type":"user.message","agentId":"child","data":{"content":"queued","delivery":"queued"}}`), false);
	assert(consumed.length == 1 && consumed[0].consumed_as == "steering" && consumed[0].correlation_id == "queued");

	bool accepted;
	string refusal;
	route.sendMessage([ContentBlock("text", "accepted")], "accepted")
		.then((AgentSubmissionReceipt) { accepted = true; }).ignoreResult();
	route.sendMessage([ContentBlock("text", "unanswered")], "unanswered")
		.except((Exception error) { refusal = error.msg; }).ignoreResult();
	replies[1].fulfill();
	drainNextTicks();
	route.end(EndMode.finishTurn);
	replies[2].fulfill();
	drainNextTicks();
	assert(accepted && refusal == "Copilot subagent route ended before accepting message submission");
	assert(consumed.length == 1 && !(cast(CopilotSubagentRoute) route).submissions.length);
}
