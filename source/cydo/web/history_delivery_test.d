module cydo.web.history_delivery_test;

version (unittest):

import std.algorithm : canFind;
import cydo.foundation.testing.websocket : TestWebSocket;

import std.format : format;
import std.path : buildPath;
import std.json : parseJSON;
import std.string : representation;
import std.typecons : Nullable;
import std.uuid : randomUUID;

import ae.net.asockets : DisconnectType;
import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise, resolve;
import ae.utils.time.types : AbsTime;

import cydo.agent.contract : Agent, DriverHistory, HistoryTarget;

import cydo.domain.tasks.model : PendingPermission, permissionPromptPayload;
import cydo.protocol : AskQuestion, AskUserQuestionDraft, AskUserQuestionDraftAnswer, PermissionPromptDraft;
import cydo.domain.tasks.model : TaskData, Watermark, parseRawTaskEnvelope;
import cydo.foundation.testing : TestDir, drainNextTicks;
import cydo.protocol : TaskStateMessage, AskUserQuestionPayload, PermissionPromptPayload;
import cydo.protocol : TaskEventEnvelope, TaskEventSeqEnvelope, TranslatedEvent, historyFrame, ErrorMessage, HistoryOperations, HistoryOperationsMessage, TaskHistoryEndMessage, TaskHistoryStartMessage;
import cydo.agent.contract : HistoryAccess, TaskHistoryResolution;
import cydo.workflow.history.operations : HistoryBoundaryEvent;
import cydo.workflow.history.pipeline : DriverHistoryPipelineFixture, HistoryBroadcastPlan,
	HistoryEventPipeline, HistoryEventPipelineHost, ResourceFeedPipelineFixture,
	SyntheticResourceReplayAgent, finishEnrichmentHistoryRead;

unittest
{
	import std.datetime.systime : SysTime, unixTimeToStdTime;
	import std.datetime.timezone : UTC;
	import cydo.domain.policy.permissions : PermissionPrompt;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import ae.net.asockets : DisconnectType;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.web.client_hub : ClientHub, addTestClient;

	enum tid = 74;
	enum rawFrame = `{"tid":74, "unconfirmedUserEvent":{"type":"item/started","item_type":"user_message"}}`;
	enum live = `{"type":"live-test","tid":74}`;
	auto td = TaskData(tid, "local", tempDir());
	td.history.reset(Watermark.none());
	auto events = [
		`{"type":"session/init"}`,
		`{"type":"session/metadata"}`,
		`{"type":"process/stderr","text":"before the first message"}`,
		`{"type":"item/started","item_type":"user_message","text":"earlier"}`,
		`{"type":"item/started","item_type":"text"}`,
		`{"type":"turn/stop"}`,
		`{"type":"item/started","item_type":"user_message","text":"latest"}`,
		`{"type":"item/started","item_type":"text"}`,
	];
	string[] frames;
	foreach (seq, event; events)
	{
		long ts = 100 + seq;
		auto stored = toJson(TaskEventEnvelope(tid, ts, JSONFragment(event)));
		td.history.appendLive(Data(stored.representation), null);
		frames ~= toJson(historyFrame(tid, seq, ts, JSONFragment(event), td.history.baseAt(seq)));
	}
	td.history.appendLive(Data(rawFrame.representation), null);
	frames ~= `{"tid":74, "unconfirmedUserEvent":{"type":"item/started","item_type":"user_message"},"seq":8}`;

	auto path = buildPath(tempDir(), "cydo-window-" ~ randomUUID().toString() ~ ".jsonl");
	write(path, "");
	scope(exit) remove(path);
	auto agent = new ClaudeCodeAgent();
	auto resolution = TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, tempDir()), "session", path));
	auto operations = HistoryOperations(edit_message: true);
	auto endFrame = toJson(TaskHistoryEndMessage("task_history_end", tid));

	auto ws = new TestWebSocket();
	scope(exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
	auto hub = new ClientHub();
	addTestClient(hub, ws);

	size_t subscribeCalls;
	HistoryEventPipelineHost host;
	host.sendTo = &hub.sendTo;
	host.clientConnected = &hub.isConnected;
	host.getTask = (int t) => t == tid ? &td : null;
	host.resolveTaskHistory = (int t) => resolution;
	host.normalizeKnownSystemMessageMeta = (string event, int t) => event;
	host.historyOperations = (int t, Agent a) => operations;
	auto question = AskUserQuestionPayload("ask", [AskQuestion(question: "Where?")],
		AskUserQuestionDraft([AskUserQuestionDraftAnswer(["Here"])]));
	auto permission = PendingPermission(
		PermissionPrompt("permission", "Bash", JSONFragment(`{"command":"pwd"}`), null,
			allowForSession: false, denyReason: true),
		SysTime(unixTimeToStdTime(1_700_000_000), UTC()),
		PermissionPromptDraft(true, ""));
	host.taskState = (int t) => TaskStateMessage(tid: t,
		ask_user_question: Nullable!AskUserQuestionPayload(question),
		permission_prompt: Nullable!PermissionPromptPayload(permissionPromptPayload(permission)),
		suggestion_trace_id: Nullable!string("trace-74"));
	host.subscribe = (Client socket, int t, Nullable!HistoryOperations sentOperations, ulong generation) {
		assert(ws.sent[$ - 1] == endFrame);
		assert(sentOperations.get == operations);
		++subscribeCalls;
		hub.subscribe(socket, t, sentOperations, generation);
	};
	host.lastHistoryDelivery = &hub.lastHistoryDelivery;
	host.recordHistoryDelivery = &hub.recordHistoryDelivery;
	host.onHistorySubscribed = (int t) {
		hub.sendToSubscribed(t, Data(live.representation));
	};

	auto pipeline = new HistoryEventPipeline(host);
	void assertBundle(int start, bool earlierUser, string[] expectedFrames)
	{
		auto header = jsonParse!TaskHistoryStartMessage(ws.sent[0]);
		assert(header.type == "task_history_start" && header.tid == tid);
		assert(header.total == expectedFrames.length);
		assert(header.window_start == start && header.history_length == frames.length);
		assert(header.user_before_window == earlierUser);
		assert(ws.sent.length == expectedFrames.length + 4);
		assert(ws.sent[1 .. expectedFrames.length + 1] == expectedFrames);
		auto snapshot = parseJSON(ws.sent[$ - 3]);
		assert(snapshot["type"].str == "task_state" && snapshot["tid"].integer == tid);
		assert(snapshot["suggestion_trace_id"].str == "trace-74");
		assert(snapshot["history_operations"] == parseJSON(toJson(operations)));
		assert(snapshot["ask_user_question"]["draft"]["answers"][0]["selectedOptions"][0].str == "Here");
		auto prompt = snapshot["permission_prompt"];
		assert(prompt["tool_use_id"].str == "permission");
		assert(prompt["draft"]["reasonOpen"].boolean);
		assert(prompt["draft"]["reason"].str == "");
		if (permission.deadline == SysTime.init)
			assert("expires_at" !in prompt);
		else
			assert(prompt["expires_at"].integer == 1_700_000_000_000);
		assert(ws.sent[$ - 2 .. $] == [endFrame, live]);
		ws.sent = null;
	}

	pipeline.handleRequestHistory(ws.client, tid, 3);
	assertBundle(6, true, frames[0 .. 2] ~ frames[6 .. $]);
	assert(subscribeCalls == 1 && hub.hasSubscribers(tid));

	permission.deadline = SysTime.init;
	pipeline.handleRequestHistory(ws.client, tid, 6, 6);
	assertBundle(3, false, frames[0 .. 2] ~ frames[3 .. $]);
	assert(subscribeCalls == 2 && hub.hasSubscribers(tid));

	// An omitted budget replays the whole history with its stored indices.
	pipeline.handleRequestHistory(ws.client, tid);
	assertBundle(0, false, frames);

	// Load more was sent for the old nine-entry lineage. The replay now
	// runs against the shorter store installed by task_reload.
	td.history.reset(Watermark.none());
	hub.unsubscribeAll(tid);
	frames = frames[0 .. 4];
	foreach (seq, event; events[0 .. 4])
	{
		auto stored = toJson(TaskEventEnvelope(tid, 100 + seq, JSONFragment(event)));
		td.history.appendLive(Data(stored.representation), null);
	}
	pipeline.handleRequestHistory(ws.client, tid, 1, 6);
	assertBundle(3, false, frames[0 .. 2] ~ frames[3 .. $]);
	assert(subscribeCalls == 4);
}

unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.json : JSONFragment, jsonParse, toJson;
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity;
	import cydo.web.client_hub : ClientHub, addTestClient;

	// A synthesized diagnostic is an in-memory history event, rather than a
	// transient broadcast. Keep its typed payload intact so request_history can
	// replay the same event kind the client received live.
	enum tid = 73;
	enum subject = "Failed to load session history";
	enum body = "The Codex session is unavailable.";
	auto td = TaskData(tid, "local", "/tmp");
	td.history.reset(Watermark.none());
	auto ws = new TestWebSocket();
	scope(exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
	auto hub = new ClientHub();
	addTestClient(hub, ws);
	hub.subscribe(ws.client, tid, Nullable!HistoryOperations.init, td.history.generation);
	HistoryEventPipelineHost host;
	host.sendTo = &hub.sendTo;
	host.clientConnected = &hub.isConnected;
	host.getTask = (int t) => t == tid ? &td : null;
	host.resolveTaskHistory = (int t) => TaskHistoryResolution.noSession();
	host.injectAgentNameIntoSessionInit = (string translated, string agentName) => translated;
	host.normalizeKnownSystemMessageMeta = (string translated, int t) => translated;
	host.makeTaskDiagnosticEventJson = (string actualSubject, string actualBody) {
		assert(actualSubject == subject);
		assert(actualBody == body);
		TaskDiagnosticEvent diagnostic;
		diagnostic.severity = TaskDiagnosticSeverity.error;
		diagnostic.subject = actualSubject;
		diagnostic.body = actualBody;
		return toJson(diagnostic);
	};
	host.sendToSubscribed = &hub.sendToSubscribed;
	host.subscribe = (Client ws, int t, Nullable!HistoryOperations, ulong generation) {};
	host.historyOperations = (int t, Agent agent) => HistoryOperations.init;
	host.broadcastHistoryOperations = (int t) {};
	host.taskState = (int tid) => TaskStateMessage(tid: tid);
	host.onHistorySubscribed = (int t) {};
	host.planBroadcast = (int t, TranslatedEvent ev) => HistoryBroadcastPlan.init;

	auto pipeline = new HistoryEventPipeline(host);
	pipeline.appendAndBroadcastTaskEvent(tid,
		TranslatedEvent(`{"type":"process/stderr","text":"before diagnostic"}`,
			null, AbsTime(4241)));
	pipeline.appendTaskDiagnostic(tid, subject, body);
	pipeline.appendAndBroadcastTaskEvent(tid,
		TranslatedEvent(`{"type":"process/stderr","text":"after diagnostic"}`,
			null, AbsTime(4242)));

	assert(td.history.length == 3, "diagnostic must precede later task output");
	assert(td.history.rawAt(1) is null, "synthesized diagnostic must have no raw agent line");
	assert(td.history.sourceLineAt(1) == 0, "synthesized diagnostic must not claim a JSONL line");

	auto persisted = cast(string) td.history[1].toGC();
	assert(parseRawTaskEnvelope(persisted).ts > 0,
		"synthesized diagnostic must receive an append timestamp");
	auto persistedEvent = parseRawTaskEnvelope(persisted).event;

	@JSONPartial static struct DiagnosticProbe
	{
		string type;
		string subject;
		string body;
		string severity;
	}
	@JSONPartial static struct EnvelopeProbe
	{
		int tid;
		long ts;
		JSONFragment event;
	}
	auto envelope = jsonParse!EnvelopeProbe(persisted);
	auto replayed = jsonParse!DiagnosticProbe(envelope.event.json);
	assert(envelope.tid == tid && envelope.ts > 0);
	assert(replayed.type == "cydo/task_diagnostic");
	assert(replayed.subject == subject && replayed.body == body);
	assert(replayed.severity == "error");

	auto later = cast(string) td.history[2].toGC();
	assert(parseRawTaskEnvelope(later).ts == 4242,
		"later task event must retain its producer timestamp");
	assert(ws.sent.length == 3, "the subscribed socket must receive the stored diagnostic");
	auto live = ws.sent;
	ws.sent = null;
	pipeline.handleRequestHistory(ws.client, tid);
	assert(ws.sent.length == 6, "replay must send start, three events, task state, and end");
	assert(jsonParse!TaskHistoryStartMessage(ws.sent[0]).type == "task_history_start");
	assert(jsonParse!TaskHistoryEndMessage(ws.sent[$ - 1]).type == "task_history_end");
	assert(parseJSON(ws.sent[$ - 2]) == parseJSON(`{
		"type":"task_state",
		"tid":73,
		"session_status":null,
		"session_status_ts":null,
		"permission_mode":null,
		"turn_working_ts":null,
		"ask_user_question":null,
		"permission_prompt":null,
		"agent_dialog":null,
		"history_operations":null,
		"suggestion_trace_id":null
	}`));
	assert(ws.sent[1 .. $ - 2] == live,
		"live and replay must have the same stderr and intervening diagnostic");
	@JSONPartial static struct ReplayProbe
	{
		int tid;
		int seq;
		long ts;
		JSONFragment event;
	}
	auto replayEnvelope = jsonParse!ReplayProbe(ws.sent[2]);
	auto replayedDiagnostic = jsonParse!DiagnosticProbe(replayEnvelope.event.json);
	assert(replayEnvelope.tid == tid && replayEnvelope.seq == 1,
		"diagnostic must replay before later task output");
	assert(replayEnvelope.ts == envelope.ts,
		"replay must preserve the diagnostic timestamp");
	assert(replayEnvelope.event.json == persistedEvent,
		"generic replay must preserve the exact inner event");
	assert(replayedDiagnostic.type == "cydo/task_diagnostic");
	assert(replayedDiagnostic.subject == subject && replayedDiagnostic.body == body);
	assert(replayedDiagnostic.severity == "error");
}

// Resume provides an init even when the driver read cannot supply one.
@("codex-child-history-init-order")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.agent.drivers.codex.rpc : Sourced, ThreadMetadata, Turn;
	import cydo.agent.drivers.codex.thread_items : translateThreadHistory;
	import cydo.protocol : SessionInitEvent, SessionMetadataEvent;
	import cydo.web.client_hub : ClientHub, addTestClient;

	foreach (status; ["completed", "inProgress"])
	foreach (resumeBeforeLoad; [true, false])
	{
		auto fixture = new DriverHistoryPipelineFixture;
		auto pipeline = fixture.pipeline;
		enum tid = DriverHistoryPipelineFixture.tid;
		pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) => event;
		pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
		pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
		pipeline.host_.onHistorySubscribed = (int) {};

		auto recordUnavailable = pipeline.host_.reportUnavailableHistory;
		pipeline.host_.makeTaskDiagnosticEventJson =
			(string subject, string body) => `{"type":"cydo/task_diagnostic"}`;
		pipeline.host_.reportUnavailableHistory = (int t, const ref TaskHistoryResolution resolution) {
			recordUnavailable(t, resolution);
			pipeline.appendTaskDiagnostic(t, "Failed to load session history", "");
		};
		auto ws = new TestWebSocket();
		scope(exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
		auto hub = new ClientHub;
		addTestClient(hub, ws);
		pipeline.host_.sendTo = &hub.sendTo;
		pipeline.host_.clientConnected = &hub.isConnected;
		pipeline.host_.subscribe = &hub.subscribe;
		auto recordBroadcast = pipeline.host_.sendToSubscribed;
		pipeline.host_.sendToSubscribed = (int t, Data data, Nullable!ulong generation, scope void delegate() onEnqueued) {
			recordBroadcast(t, data, generation, null);
			hub.sendToSubscribed(t, data, generation, onEnqueued);
		};
		pipeline.handleRequestHistory(ws.client, tid);

		void resume()
		{
			SessionInitEvent init;
			init.session_id = fixture.sessionId;
			init.model = "resume-model";
			pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(toJson(init), "resume raw"));
			if (resumeBeforeLoad)
				pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(toJson(init), "duplicate raw"));

			SessionMetadataEvent metadata;
			metadata.model = "resume-model";
			pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(toJson(metadata), "metadata raw"));
		}
		if (resumeBeforeLoad)
			resume();

		ThreadMetadata thread;
		thread.id = fixture.sessionId;
		Turn turn;
		turn.id = "test-turn";
		turn.status = status;
		try
		{
			fixture.reads[0].fulfill(
				DriverHistory(translateThreadHistory(jsonParse!(Sourced!ThreadMetadata)(toJson(thread)),
					[jsonParse!(Sourced!Turn)(toJson(turn))], [], "SYSTEM"), 1));
		}
		catch (Exception failure)
		{
			fixture.reads[0].reject(failure);
		}
		drainNextTicks();
		auto replayFrames = ws.sent;
		if (!resumeBeforeLoad)
			resume();

		if (status == "inProgress")
		{
			assert(fixture.reports.length == 1);
			assert(fixture.reports[0].detail ==
				"Codex turn test-turn is inProgress but no live session runs it and no later turn is known");
		}
		else
			assert(fixture.reports.length == 0);
		assert(jsonParse!TaskHistoryStartMessage(replayFrames[0]).type == "task_history_start");
		assert(jsonParse!TaskHistoryEndMessage(replayFrames[$ - 1]).type == "task_history_end");

		string[] types(string[] frames)
		{
			import cydo.domain.tasks.model : extractEventFromEnvelope;

			string[] result;
			foreach (frame; frames)
			{
				auto event = extractEventFromEnvelope(frame);
				if (event.length > 0)
					result ~= jsonParse!HistoryBoundaryEvent(event).type;
			}
			return result;
		}

		auto replay = types(replayFrames);
		auto broadcastTypes = types(fixture.sent);
		auto prefix = status == "completed" ? ["session/init", "turn/result"] : [];
		auto resumed = ["session/init", "session/metadata"];
		if (status == "completed")
			resumed = resumed[1 .. $];
		auto expectedReplay = resumeBeforeLoad ? prefix ~ resumed : prefix;
		if (status == "inProgress")
			expectedReplay ~= "cydo/task_diagnostic";
		auto expectedLive = resumeBeforeLoad ? [] : resumed;
		assert(replay == expectedReplay, format("%s", replay));
		assert(broadcastTypes == expectedLive, format("%s", broadcastTypes));
		assert(types(ws.sent[replayFrames.length .. $]) == expectedLive);
		assert(fixture.task.history.rawAt(status == "inProgress" && !resumeBeforeLoad ? 1 : 0) ==
			(status == "completed" ? toJson(thread) : "resume raw"));
		assert(fixture.task.history.rawAt(fixture.task.history.length
			- (status == "inProgress" && resumeBeforeLoad ? 2 : 1)) == "metadata raw");
	}
}

@("expansions queued before reset or received before re-subscription drop the old cut")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.protocol : TaskReloadMessage, TaskReloadReason;
	import cydo.web.client_hub : ClientHub, addTestClient;

	auto fixture = new DriverHistoryPipelineFixture;
	auto ws = new TestWebSocket;
	scope (exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) => event;
	fixture.pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
	fixture.pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
	auto hub = new ClientHub;
	addTestClient(hub, ws);
	fixture.pipeline.host_.sendTo = &hub.sendTo;
	fixture.pipeline.host_.clientConnected = &hub.isConnected;
	int subscriptions;
	fixture.pipeline.host_.subscribe = (Client socket, int tid, Nullable!HistoryOperations operations, ulong generation) {
		hub.subscribe(socket, tid, operations, generation);
		subscriptions++;
	};
	fixture.pipeline.host_.lastHistoryDelivery = &hub.lastHistoryDelivery;
	fixture.pipeline.host_.recordHistoryDelivery = &hub.recordHistoryDelivery;
	fixture.pipeline.host_.onHistorySubscribed = (int) {
		if (subscriptions != 1)
			return;
		assert(hub.isSubscribed(ws.client, fixture.tid));
		fixture.pipeline.handleRequestHistory(ws.client, fixture.tid);
		fixture.pipeline.handleRequestHistory(ws.client, fixture.tid, 40, 80);
		fixture.task.history.reset(Watermark.driverServed());
		hub.unsubscribeAll(fixture.tid);
		hub.broadcast(toJson(TaskReloadMessage(tid: fixture.tid, reason: TaskReloadReason.exit)));
	};
	fixture.pipeline.host_.lastHistoryDelivery = &hub.lastHistoryDelivery;
	fixture.pipeline.host_.recordHistoryDelivery = &hub.recordHistoryDelivery;
	fixture.pipeline.handleRequestHistory(ws.client, fixture.tid);

	auto oldEvents = new TranslatedEvent[140];
	oldEvents[] = TranslatedEvent(`{"type":"item/started","item_type":"user_message"}`, "old");
	fixture.reads[0].fulfill(DriverHistory(oldEvents, 1));
	drainNextTicks();
	assert(fixture.reads.length == 2 && subscriptions == 1 && !hub.isSubscribed(ws.client, fixture.tid));
	// This request was still on the wire when the store was reset.
	fixture.pipeline.handleRequestHistory(ws.client, fixture.tid, 40, 80);
	auto newEvents = new TranslatedEvent[140];
	newEvents[] = TranslatedEvent(`{"type":"item/started","item_type":"user_message"}`, "new");
	fixture.reads[1].fulfill(DriverHistory(newEvents, 1));
	drainNextTicks();
	assert(subscriptions == 4 && hub.isSubscribed(ws.client, fixture.tid));
	fixture.pipeline.handleRequestHistory(ws.client, fixture.tid, 40, 80);

	@JSONPartial static struct FrameType { @JSONOptional string type; }
	int[] starts;
	int[] totals;
	foreach (payload; ws.sent)
		if (jsonParse!FrameType(payload).type == "task_history_start")
		{
			auto header = jsonParse!TaskHistoryStartMessage(payload);
			starts ~= header.window_start;
			totals ~= header.total;
		}
	assert(starts == [0, 0, 100, 100, 79], format("Replay windows arrived in order %s", starts));
	assert(totals == [140, 140, 40, 40, 61]);
}

// Replay can combine fragments only when their delta types match.
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.protocol : ItemDeltaEvent;
	import cydo.web.client_hub : ClientHub, addTestClient;

	auto f = new DriverHistoryPipelineFixture;
	auto hub = new ClientHub;
	auto ws = new TestWebSocket;
	scope (exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
	addTestClient(hub, ws);
	auto pipeline = f.pipeline;
	pipeline.host_.sendTo = &hub.sendTo;
	pipeline.host_.clientConnected = &hub.isConnected;
	pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int tid) => event;
	pipeline.host_.historyOperations = (int tid, Agent agent) => HistoryOperations.init;
	pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
	pipeline.host_.onHistorySubscribed = (int tid) {};
	pipeline.host_.subscribe = &hub.subscribe;
	pipeline.host_.sendToSubscribed = &hub.sendToSubscribed;

	pipeline.handleRequestHistory(ws.client, f.tid);
	finishEnrichmentHistoryRead(f, []);
	ws.sent = null;

	void append(string deltaType, string content)
	{
		auto delta = ItemDeltaEvent(item_id: "x", delta_type: deltaType, content: content);
		pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(toJson(delta), null));
	}

	void assertDelta(string frame, int seq, string deltaType, string content)
	{
		auto envelope = jsonParse!TaskEventSeqEnvelope(frame);
		assert(envelope.tid == f.tid);
		assert(envelope.seq == seq, "each new delta type must have its own sequence number");
		auto delta = jsonParse!ItemDeltaEvent(envelope.event.json);
		assert(delta.type == "item/delta" && delta.item_id == "x");
		assert(delta.delta_type == deltaType && delta.content == content);
	}

	append("text_delta", "first ");
	append("text_delta", "second");
	append("output_delta", "tool output");

	assert(ws.sent.length == 3);
	assertDelta(ws.sent[0], 0, "text_delta", "first ");
	assertDelta(ws.sent[1], 0, "text_delta", "second");
	auto mixedTypeLiveFrame = ws.sent[2];

	ws.sent = null;
	pipeline.handleRequestHistory(ws.client, f.tid);
	auto header = jsonParse!TaskHistoryStartMessage(ws.sent[0]);
	assert(header.total == 2, "replay must keep different delta types in separate frames");
	assertDelta(ws.sent[1], 0, "text_delta", "first second");
	assertDelta(ws.sent[2], 1, "output_delta", "tool output");
	assertDelta(mixedTypeLiveFrame, 1, "output_delta", "tool output");
}

version (unittest) private final class ResourceHistoryTabs
{
	import ae.net.asockets : DisconnectType;
	import cydo.web.client_hub : ClientHub, addTestClient;

	ClientHub hub;
	TestWebSocket requester;
	TestWebSocket survivor;

	this(HistoryEventPipeline pipeline)
	{
		hub = new ClientHub;
		requester = new TestWebSocket;
		scope (failure) requester.disconnectIfConnected("fixture setup failed", DisconnectType.requested);
		survivor = new TestWebSocket;
		scope (failure) survivor.disconnectIfConnected("fixture setup failed", DisconnectType.requested);
		addTestClient(hub, requester);
		addTestClient(hub, survivor);
		pipeline.host_.sendTo = &hub.sendTo;
		pipeline.host_.clientConnected = &hub.isConnected;
		pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) => event;
		pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
		pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
		pipeline.host_.subscribe = &hub.subscribe;
		pipeline.host_.onHistorySubscribed = (int) {};
		pipeline.host_.isSubscribed = &hub.isSubscribed;
		pipeline.host_.subscribers = &hub.subscribers;
		pipeline.host_.reloadResourceSubscriber = (Client ws, int tid) {
			hub.unsubscribe(ws, tid);
			hub.sendTo(ws, Data(resourceHistoryReloadFrame(tid).representation));
		};
		pipeline.host_.lastHistoryDelivery = &hub.lastHistoryDelivery;
		pipeline.host_.recordHistoryDelivery = &hub.recordHistoryDelivery;
		pipeline.host_.sendToSubscribed = &hub.sendToSubscribed;
		pipeline.host_.sendBufferedHistory = &hub.sendToSubscribedExcept;
	}

	void close()
	{
		requester.disconnectIfConnected("test complete", DisconnectType.requested);
		survivor.disconnectIfConnected("test complete", DisconnectType.requested);
	}

	static void assertRows(int tid, string[] frames, string[] expected)
	{
		assert(frames.length == expected.length);
		foreach (seq, event; expected)
		{
			auto frame = jsonParse!TaskEventSeqEnvelope(frames[seq]);
			assert(frame.tid == tid && frame.seq == seq && frame.event.json == event);
		}
	}

	static void assertReply(int tid, string[] frames, string[] expected, bool hasOperations = true)
	{
		assert(frames.length == expected.length + 3);
		auto start = jsonParse!TaskHistoryStartMessage(frames[0]);
		assert(start.type == "task_history_start" && start.tid == tid && start.total == expected.length);
		assertRows(tid, frames[1 .. 1 + expected.length], expected);
		auto state = jsonParse!TaskStateMessage(frames[$ - 2]);
		assert(state.type == "task_state" && state.tid == tid);
		assert(state.history_operations.isNull == !hasOperations);
		assert(frames[$ - 1] == toJson(TaskHistoryEndMessage("task_history_end", tid)));
	}
}

@("Superseded resource driver reads each settle against the current lineage")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.web.client_hub : addTestClient;

	foreach (rejectOld; [false, true])
	foreach (settleStaleFirst; [false, true])
	{
		auto f = new DriverHistoryPipelineFixture(true);
		auto pipeline = f.pipeline;
		auto tabs = new ResourceHistoryTabs(pipeline);
		scope (exit) tabs.close();
		pipeline.handleRequestHistory(tabs.survivor.client, f.tid);
		f.reads[0].fulfill(DriverHistory.init);
		drainNextTicks();
		tabs.assertReply(f.tid, tabs.survivor.sent, []);
		tabs.survivor.sent = null;
		auto reload = resourceHistoryReloadFrame(f.tid);
		pipeline.host_.resourceHistoryInvalidated = (int tid, Client[] awaitingReply) {
			tabs.hub.unsubscribeAll(tid);
			tabs.hub.broadcast(reload, awaitingReply);
		};
		pipeline.resolveResource(f.tid, invalidate: true);
		assert(tabs.survivor.sent == [reload] && tabs.requester.sent == [reload]);
		tabs.requester.sent = null;
		pipeline.host_.makeTaskDiagnosticEventJson = delegate string(string subject, string body) {
			assert(0, "The superseded read cannot publish its error");
		};
		auto first = tabs.requester;
		auto second = new TestWebSocket;
		scope (exit) second.disconnectIfConnected("test complete", DisconnectType.requested);
		addTestClient(tabs.hub, second);
		pipeline.handleRequestHistory(first.client, f.tid);
		auto access = f.resolution.requireAccess();
		access.profile = NativeHistoryProfile(access.agent.driver, "/new-profile");
		f.resolution = TaskHistoryResolution.access(access);
		pipeline.resolveResource(f.tid);
		pipeline.handleRequestHistory(second.client, f.tid);
		assert(f.reads.length == 3);
		void settleStale()
		{
			if (rejectOld)
				f.reads[1].reject(new Exception("stale read failed"));
			else
				f.reads[1].fulfill(DriverHistory([TranslatedEvent(`{"type":"turn/stop","uuid":"stale"}`, "stale")], 1));
			drainNextTicks();
		}
		if (settleStaleFirst)
		{
			settleStale();
			assert(first.sent.length == 0 && second.sent.length == 0 && tabs.survivor.sent == [reload]);
		}

		enum current = `{"type":"turn/stop","uuid":"current"}`;
		f.reads[2].fulfill(DriverHistory([TranslatedEvent(current, "current")], 2));
		drainNextTicks();
		if (!settleStaleFirst)
			settleStale();
		foreach (ws; [first, second])
			tabs.assertReply(f.tid, ws.sent, [current]);
		assert(tabs.survivor.sent == [reload]);
		pipeline.handleRequestHistory(tabs.survivor.client, f.tid);
		tabs.assertReply(f.tid, tabs.survivor.sent[1 .. $], [current]);
		assert(f.task.history.length == 1 && f.task.history.rawAt(0) == "current");
	}
}


@("Virtual history expands within a resource generation and drops a stale expansion on reset")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.agent.contract : TaskResource;
	import cydo.protocol : TaskResourceKind;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.web.client_hub : ClientHub, addTestClient;
	import std.array : join;
	import std.file : write;

	enum tid = 1;
	enum init = `{"type":"session/init"}`;
	enum earlier = `{"type":"item/started","item_type":"user_message","uuid":"earlier"}`;
	enum latest = `{"type":"item/started","item_type":"user_message","uuid":"latest"}`;
	enum replacement = `{"type":"item/started","item_type":"user_message","uuid":"replacement"}`;
	enum assistant = `{"type":"item/started","item_type":"text"}`;
	enum stop = `{"type":"turn/stop"}`;
	auto events = [init, earlier, assistant, stop, latest, assistant, stop];

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto path = buildPath(root, "first.jsonl");
	auto replacementPath = buildPath(root, "replacement.jsonl");
	write(path, events.join("\n") ~ "\n");
	write(replacementPath, (events[0 .. 4] ~ [replacement, assistant, stop]).join("\n") ~ "\n");

	auto task = TaskData(tid, "local", root);
	task.resource = TaskResource(TaskResourceKind.claude_subagent, "child");
	auto agent = new SyntheticResourceReplayAgent;
	auto profile = NativeHistoryProfile(agent.driver, root);
	auto target = HistoryTarget(task.resource.kind, task.resource.id);
	auto hub = new ClientHub;
	auto ws = new TestWebSocket;
	scope(exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
	addTestClient(hub, ws);

	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &hub.sendTo,
		clientConnected: &hub.isConnected,
		subscribers: &hub.subscribers,
		getTask: (int) => &task,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, profile, "session", path, target)),
		resourceHistoryInvalidated: (int tid, Client[]) => hub.unsubscribeAll(tid),
		injectAgentNameIntoSessionInit: (string event, string) => event,
		broadcastHistoryOperations: (int) {},
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		historyOperations: (int, Agent) => HistoryOperations.init,
		taskState: (int tid) => TaskStateMessage(tid: tid),
		lastHistoryDelivery: &hub.lastHistoryDelivery,
		recordHistoryDelivery: &hub.recordHistoryDelivery,
		subscribe: &hub.subscribe,
		onHistorySubscribed: (int) {},
	));

	void assertReplay(int start, bool earlierUser, string[] expected)
	{
		assert(ws.sent.length == expected.length + 3);
		auto header = jsonParse!TaskHistoryStartMessage(ws.sent[0]);
		assert(header.type == "task_history_start" && header.tid == tid);
		assert(header.window_start == start && header.history_length == events.length);
		assert(header.user_before_window == earlierUser && header.total == expected.length);
		foreach (i, event; expected)
		{
			auto frame = jsonParse!TaskEventSeqEnvelope(ws.sent[i + 1]);
			assert(frame.seq == (i == 0 ? 0 : start + i - 1));
			assert(frame.event.json == event);
		}
		assert(jsonParse!TaskHistoryEndMessage(ws.sent[$ - 1]).type == "task_history_end");
		ws.sent = null;
	}

	pipeline.handleRequestHistory(ws.client, tid, 3);
	assertReplay(4, true, [init, latest, assistant, stop]);

	pipeline.handleRequestHistory(ws.client, tid, 6, 4);
	assertReplay(1, false, events);

	// The expansion reaches the queue with a valid cut. Resolving the resource
	// while processing it discovers a replacement with the same length.
	path = replacementPath;
	pipeline.handleRequestHistory(ws.client, tid, 3, 4);
	assertReplay(4, true, [init, replacement, assistant, stop]);
}


@("Resource installation replays buffered events to the requester and publishes them to other tabs")
unittest
{
	import std.file : write;

	auto scratch = TestDir("a");
	auto path = buildPath(scratch.path, "child.jsonl");
	write(path, "");
	auto f = new ResourceFeedPipelineFixture(path);
	f.observe();
	auto pipeline = f.pipeline;
	auto tabs = new ResourceHistoryTabs(pipeline);
	scope (exit) tabs.close();
	auto requester = tabs.requester;
	auto other = tabs.survivor;

	foreach (ws; [requester, other])
	{
		pipeline.handleRequestHistory(ws.client, f.tid);
		assert(tabs.hub.isSubscribed(ws.client, f.tid));
		ws.sent = null;
	}
	assert(f.activity == 0);
	auto reload = resourceHistoryReloadFrame(f.tid);
	pipeline.host_.resourceHistoryInvalidated = (int tid, Client[] awaitingReply) {
		tabs.hub.unsubscribeAll(tid);
		tabs.hub.broadcast(reload, awaitingReply);
	};
	pipeline.resolveResource(f.tid, invalidate: true);
	assert(requester.sent == [reload] && other.sent == [reload]);
	write(path, f.prefix ~ "\n");
	enum pending = `{"type":"turn/stop","uuid":"pending"}`;
	f.agent.onTranslate = (string row, int line) {
		if (line != 1)
			return;
		pipeline.appendLive(f.tid, TranslatedEvent(pending, pending));
		pipeline.appendResourceRows(f.tid, [f.live]);
		f.exit();
		assert(requester.sent == [reload] && other.sent == [reload]);
		assert(f.activity == 3); // appendLive, accepted mirror batch, and exit of the open run each count at arrival.
	};
	pipeline.handleRequestHistory(requester.client, f.tid);

	auto expected = [pending, f.prefix, f.live];
	f.assertEvents(expected);
	assert(f.activity == 3); // Settling the load adds no further activity.
	tabs.assertReply(f.tid, requester.sent[1 .. $], expected);
	assert(other.sent == [reload]);
	pipeline.handleRequestHistory(other.client, f.tid);
	tabs.assertReply(f.tid, other.sent[1 .. $], expected);
}

@("File resource resets announce every outcome before subscribers replay it")
unittest
{
	import std.file : mkdir, remove, write;

	enum diagnostic = `{"type":"turn/stop","uuid":"diagnostic"}`;
	enum Outcome { success, missing, readError, unavailable }
	foreach (outcome; [Outcome.success, Outcome.missing, Outcome.readError, Outcome.unavailable])
	{
		auto scratch = TestDir("a");
		auto path = buildPath(scratch.path, "child.jsonl");
		write(path, "");
		auto f = new ResourceFeedPipelineFixture(path);
		auto pipeline = f.pipeline;
		auto tabs = new ResourceHistoryTabs(pipeline);
		scope (exit) tabs.close();
		pipeline.host_.publishTaskSnapshot = (int) {};
		pipeline.host_.makeTaskDiagnosticEventJson = (string subject, string detail) => diagnostic;
		pipeline.handleRequestHistory(tabs.survivor.client, f.tid);
		tabs.assertReply(f.tid, tabs.survivor.sent, []);
		tabs.survivor.sent = null;

		auto resolution = TaskHistoryResolution.access(f.access);
		string[] expected;
		final switch (outcome)
		{
		case Outcome.success:
			write(path, f.prefix ~ "\n");
			expected = [f.prefix];
			break;
		case Outcome.missing:
			remove(path);
			break;
		case Outcome.readError:
			// A directory at the file path raises EISDIR even when run as root.
			remove(path);
			mkdir(path);
			expected = [diagnostic];
			break;
		case Outcome.unavailable:
			resolution = TaskHistoryResolution.unavailableResourceLookup("resource unavailable");
			expected = [diagnostic];
			break;
		}
		pipeline.host_.resolveTaskHistory = (int) => resolution;
		auto reload = resourceHistoryReloadFrame(f.tid);
		pipeline.host_.resourceHistoryInvalidated = (int tid, Client[] awaitingReply) {
			tabs.hub.unsubscribeAll(tid);
			tabs.hub.broadcast(reload, awaitingReply);
		};
		pipeline.resolveResource(f.tid, invalidate: true);
		pipeline.handleRequestHistory(tabs.requester.client, f.tid);

		assert(f.task.resourceMissing == (outcome == Outcome.missing));
		f.assertEvents(expected);
		assert(tabs.survivor.sent == [reload]);
		assert(tabs.requester.sent[0] == reload);
		tabs.assertReply(f.tid, tabs.requester.sent[1 .. $], expected,
			outcome == Outcome.success || outcome == Outcome.readError);
		if (outcome == Outcome.missing)
			resolution.markResourceMissing();
		pipeline.handleRequestHistory(tabs.survivor.client, f.tid);
		tabs.assertReply(f.tid, tabs.survivor.sent[1 .. $], expected,
			outcome == Outcome.success || outcome == Outcome.readError);
	}
}

@("Driver resource completion publishes pending live rows only after a new replay cut")
unittest
{
	auto f = new DriverHistoryPipelineFixture(true);
	auto pipeline = f.pipeline;
	auto tabs = new ResourceHistoryTabs(pipeline);
	scope (exit) tabs.close();
	pipeline.host_.resourceFeedActivity = (int) {};

	pipeline.handleRequestHistory(tabs.survivor.client, f.tid);
	f.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();
	tabs.assertReply(f.tid, tabs.survivor.sent, []);
	tabs.survivor.sent = null;
	auto reload = resourceHistoryReloadFrame(f.tid);
	pipeline.host_.resourceHistoryInvalidated = (int tid, Client[] awaitingReply) {
		tabs.hub.unsubscribeAll(tid);
		tabs.hub.broadcast(reload, awaitingReply);
	};
	pipeline.resolveResource(f.tid, invalidate: true);

	enum prefix = `{"type":"turn/stop","uuid":"driver-prefix"}`;
	enum live = `{"type":"turn/stop","uuid":"pending-live"}`;
	pipeline.handleRequestHistory(tabs.requester.client, f.tid);
	assert(f.reads.length == 2);
	pipeline.appendLive(f.tid, TranslatedEvent(live, live));
	assert(tabs.requester.sent == [reload] && tabs.survivor.sent == [reload]);

	f.reads[1].fulfill(DriverHistory([TranslatedEvent(prefix, prefix)], 2));
	drainNextTicks();

	assert(tabs.survivor.sent == [reload]);
	tabs.assertReply(f.tid, tabs.requester.sent[1 .. $], [prefix, live]);
	pipeline.handleRequestHistory(tabs.survivor.client, f.tid);
	tabs.assertReply(f.tid, tabs.survivor.sent[1 .. $], [prefix, live]);
}

version (unittest) private string resourceHistoryReloadFrame(int tid)
{
	import cydo.protocol : TaskReloadMessage, TaskReloadReason;

	return toJson(TaskReloadMessage("task_reload", tid, TaskReloadReason.history_lineage));
}

version (unittest) private void wireProvisionalResourceReload(DriverHistoryPipelineFixture f,
	ResourceHistoryTabs tabs)
{
	f.pipeline.host_.resourceHistoryInvalidated = (int tid, Client[] awaitingReply) {
		assert(tid == f.tid);
		assert(f.task.history.isLoaded && !f.task.history.needsResourceRecheck);
		tabs.hub.unsubscribeAll(tid);
		tabs.hub.broadcast(resourceHistoryReloadFrame(tid), awaitingReply);
	};
}

version (unittest) private void openProvisionalResourceTabs(DriverHistoryPipelineFixture f,
	ResourceHistoryTabs tabs)
{
	wireProvisionalResourceReload(f, tabs);
	foreach (ws; [tabs.requester, tabs.survivor])
	{
		f.pipeline.handleRequestHistory(ws.client, f.tid);
		f.reads[$ - 1].fulfill(DriverHistory(recheckResource: true));
		drainNextTicks();
		tabs.assertReply(f.tid, ws.sent, []);
		assert(tabs.hub.isSubscribed(ws.client, f.tid));
		ws.sent = null;
	}
	assert(f.reads.length == 2 && f.task.history.needsResourceRecheck);
	assert(tabs.requester.sent == [resourceHistoryReloadFrame(f.tid)]);
	f.pipeline.handleRequestHistory(tabs.requester.client, f.tid);
	drainNextTicks();
	assert(f.reads.length == 2);
	tabs.assertReply(f.tid, tabs.requester.sent[1 .. $], []);
	assert(tabs.hub.isSubscribed(tabs.requester.client, f.tid));
	tabs.requester.sent = null;
}

@("A detached virtual history subscriber replays the new resource generation on revisit")
unittest
{
	import cydo.protocol : ResumePoint;

	auto f = new DriverHistoryPipelineFixture(true);
	auto pipeline = f.pipeline;
	auto tabs = new ResourceHistoryTabs(pipeline);
	scope (exit) tabs.close();
	pipeline.host_.resourceFeedActivity = (int) {};
	wireProvisionalResourceReload(f, tabs);
	auto detached = tabs.survivor;
	pipeline.handleRequestHistory(detached.client, f.tid);
	f.reads[0].fulfill(DriverHistory(recheckResource: true));
	drainNextTicks();
	tabs.assertReply(f.tid, detached.sent, []);
	auto start = jsonParse!TaskHistoryStartMessage(detached.sent[0]);
	auto point = ResumePoint(start.epoch, start.generation, start.history_length);
	detached.sent = null;
	pipeline.unsubscribe(detached.client, f.tid, &tabs.hub.unsubscribe);

	enum current = `{"type":"turn/stop","uuid":"replacement-child-row"}`;
	pipeline.handleRequestHistory(tabs.requester.client, f.tid);
	f.reads[1].fulfill(DriverHistory([TranslatedEvent(current, current)], 2, recheckResource: true));
	drainNextTicks();
	tabs.assertReply(f.tid, tabs.requester.sent, [current]);
	assert(detached.sent.length == 0, "Detached socket received a directed resource reload");
	assert(!tabs.hub.isSubscribed(detached.client, f.tid));

	pipeline.handleRequestHistory(detached.client, f.tid, resume: Nullable!ResumePoint(point));
	tabs.assertReply(f.tid, detached.sent, [current]);
	auto replacement = jsonParse!TaskHistoryStartMessage(detached.sent[0]);
	assert(replacement.generation != start.generation);
	assert(tabs.hub.isSubscribed(detached.client, f.tid));
}

@("A failed provisional child read reloads the peer and replays the diagnostic to the requester")
unittest
{
	enum diagnostic = `{"type":"turn/stop","uuid":"diagnostic"}`;
	enum row = `{"type":"turn/stop","uuid":"untranslatable"}`;
	foreach (translationFails; [false, true])
	{
		auto f = new DriverHistoryPipelineFixture(true);
		auto pipeline = f.pipeline;
		auto tabs = new ResourceHistoryTabs(pipeline);
		scope (exit) tabs.close();
		openProvisionalResourceTabs(f, tabs);
		pipeline.host_.makeTaskDiagnosticEventJson = (string subject, string detail) {
			assert(detail.canFind("child history fault"));
			return diagnostic;
		};
		pipeline.handleRequestHistory(tabs.requester.client, f.tid);
		assert(f.reads.length == 3);
		if (translationFails)
		{
			pipeline.host_.injectAgentNameIntoSessionInit = (string event, string agentName) {
				throw new Exception("child history fault");
			};
			f.reads[2].fulfill(DriverHistory([TranslatedEvent(row, row)]));
		}
		else
			f.reads[2].reject(new Exception("child history fault"));
		drainNextTicks();

		auto reload = resourceHistoryReloadFrame(f.tid);
		assert(tabs.survivor.sent == [reload]);
		assert(!tabs.hub.isSubscribed(tabs.survivor.client, f.tid));
		tabs.assertReply(f.tid, tabs.requester.sent, [diagnostic]);
		pipeline.handleRequestHistory(tabs.survivor.client, f.tid);
		tabs.assertReply(f.tid, tabs.survivor.sent[1 .. $], [diagnostic]);
	}
}

@("A definitive child recheck settles queued replays and reloads the passive tab")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.web.client_hub : addTestClient;

	enum prefix = `{"type":"turn/stop","uuid":"child-prefix"}`;
	enum live = `{"type":"turn/stop","uuid":"child-live"}`;
	auto f = new DriverHistoryPipelineFixture(true);
	auto pipeline = f.pipeline;
	auto tabs = new ResourceHistoryTabs(pipeline);
	scope (exit) tabs.close();
	pipeline.host_.resourceFeedActivity = (int) {};
	openProvisionalResourceTabs(f, tabs);
	auto queued = new TestWebSocket;
	scope (exit) queued.disconnectIfConnected("test complete", DisconnectType.requested);
	addTestClient(tabs.hub, queued);

	pipeline.resolveResource(f.tid);
	assert(f.task.history.needsResourceRecheck);
	pipeline.handleRequestHistory(tabs.requester.client, f.tid);
	pipeline.handleRequestHistory(queued.client, f.tid);
	assert(f.reads.length == 3);
	pipeline.appendLive(f.tid, TranslatedEvent(live, live));
	f.reads[2].fulfill(DriverHistory([TranslatedEvent(prefix, prefix)], 2));
	drainNextTicks();

	auto reload = resourceHistoryReloadFrame(f.tid);
	assert(tabs.survivor.sent == [reload]);
	assert(!tabs.hub.isSubscribed(tabs.survivor.client, f.tid));
	tabs.assertReply(f.tid, tabs.requester.sent, [prefix, live]);
	tabs.assertReply(f.tid, queued.sent, [prefix, live]);

	enum later = `{"type":"turn/stop","uuid":"after-reload"}`;
	pipeline.appendLive(f.tid, TranslatedEvent(later, later));
	assert(tabs.survivor.sent == [reload]);

	auto requesterFrames = tabs.requester.sent.length;
	pipeline.handleRequestHistory(tabs.survivor.client, f.tid);
	drainNextTicks();
	assert(f.reads.length == 3 && !f.task.history.needsResourceRecheck);
	assert(tabs.requester.sent.length == requesterFrames);
	tabs.assertReply(f.tid, tabs.survivor.sent[1 .. $], [prefix, live, later]);
	assert(tabs.hub.isSubscribed(tabs.survivor.client, f.tid));
}

@("Queued resource replies omit live rows from an earlier generation")
unittest
{
	enum live = `{"type":"turn/stop","uuid":"first-generation-live"}`;
	enum current = `{"type":"turn/stop","uuid":"current-prefix"}`;
	enum Reply { success, invalidBound, normalizationFault }
	foreach (reply; [Reply.success, Reply.invalidBound, Reply.normalizationFault])
	{
		auto f = new DriverHistoryPipelineFixture(true);
		auto pipeline = f.pipeline;
		auto tabs = new ResourceHistoryTabs(pipeline);
		scope (exit) tabs.close();
		openProvisionalResourceTabs(f, tabs);
		pipeline.host_.resourceFeedActivity = (int) {};
		pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) {
			if (reply == Reply.normalizationFault && event == current)
				throw new Exception("replay normalization fault");
			return event;
		};

		pipeline.handleRequestHistory(tabs.survivor.client, f.tid);
		pipeline.handleRequestHistory(tabs.requester.client, f.tid, 0, reply == Reply.invalidBound ? 100 : 0);
		assert(f.reads.length == 3);
		const firstGeneration = f.task.history.generation;
		pipeline.appendLive(f.tid, TranslatedEvent(live, live));
		assert(tabs.survivor.sent.length == 0 && tabs.requester.sent.length == 0);

		f.reads[2].fulfill(DriverHistory(recheckResource: true));
		drainNextTicks();
		tabs.assertReply(f.tid, tabs.survivor.sent, [live]);
		tabs.survivor.sent = null;
		assert(tabs.requester.sent.length == 0 && f.reads.length == 4);
		assert(f.task.history.generation != firstGeneration);

		f.reads[3].fulfill(DriverHistory([TranslatedEvent(current, current)]));
		drainNextTicks();
		auto reload = resourceHistoryReloadFrame(f.tid);
		assert(tabs.survivor.sent == [reload]);
		assert(!tabs.hub.isSubscribed(tabs.survivor.client, f.tid));
		if (reply == Reply.success)
			tabs.assertReply(f.tid, tabs.requester.sent, [current]);
		else
		{
			assert(tabs.requester.sent.length == 2 && tabs.requester.sent[1] == reload);
			assert(!tabs.hub.isSubscribed(tabs.requester.client, f.tid));
			auto error = jsonParse!ErrorMessage(tabs.requester.sent[0]);
			assert(error.type == "error" && error.operation == "request_history");
			if (reply == Reply.normalizationFault)
				assert(error.message.canFind("replay normalization fault"));
		}
	}
}

@("A child run or resolution change cannot drop a pending lineage reload")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum prefix = `{"type":"turn/stop","uuid":"replacement-prefix"}`;
	foreach (changeResolution; [false, true])
	{
		auto f = new DriverHistoryPipelineFixture(true);
		auto pipeline = f.pipeline;
		auto tabs = new ResourceHistoryTabs(pipeline);
		scope (exit) tabs.close();
		openProvisionalResourceTabs(f, tabs);
		pipeline.handleRequestHistory(tabs.requester.client, f.tid, 0, changeResolution ? 100 : 0);
		assert(f.reads.length == 3);

		if (changeResolution)
		{
			auto access = f.resolution.requireAccess();
			access.profile = NativeHistoryProfile(access.agent.driver, "/replacement-profile");
			f.resolution = TaskHistoryResolution.access(access);
			pipeline.resolveResource(f.tid);
		}
		else
			pipeline.resourceHistoryStale(f.tid);
		drainNextTicks();
		assert(f.reads.length == 4);
		f.reads[2].fulfill(DriverHistory([TranslatedEvent(prefix, prefix)]));
		drainNextTicks();
		assert(tabs.requester.sent.length == 0 && tabs.survivor.sent.length == 0);

		f.reads[3].fulfill(DriverHistory([TranslatedEvent(prefix, prefix)]));
		drainNextTicks();
		auto reload = resourceHistoryReloadFrame(f.tid);
		assert(tabs.survivor.sent == [reload]);
		assert(!tabs.hub.isSubscribed(tabs.survivor.client, f.tid));
		if (changeResolution)
		{
			assert(tabs.requester.sent.length == 2 && tabs.requester.sent[1] == reload);
			assert(jsonParse!ErrorMessage(tabs.requester.sent[0]).operation == "request_history");
			assert(!tabs.hub.isSubscribed(tabs.requester.client, f.tid));
		}
		else
			tabs.assertReply(f.tid, tabs.requester.sent, [prefix]);

		pipeline.handleRequestHistory(tabs.survivor.client, f.tid);
		assert(f.reads.length == 4);
		tabs.assertReply(f.tid, tabs.survivor.sent[1 .. $], [prefix]);
	}
}

@("A route-less Codex child reloads superseded subscribers without re-reading on reopen")
unittest
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode, JsonRpcResponse;
	import cydo.agent.drivers.codex.rpc : codexWireResponse;
	import cydo.agent.drivers.codex.history : readThreadHistory;
	import ae.utils.promise : resolve;
	import ae.net.asockets : DisconnectType;

	auto f = new DriverHistoryPipelineFixture(true);
	bool indexReady;
	int requests;
	f.pipeline.host_.loadDriverHistory = (int tid, HistoryAccess access) {
		++requests;
		return readThreadHistory((string method, string params) {
			auto pending = new Promise!JsonRpcResponse;
			JsonRpcResponse response;
			switch (method)
			{
				case "thread/read":
					response = codexWireResponse(`{"id":1,"result":{"thread":{"id":"child","historyMode":"paginated","cwd":"/work","cliVersion":"0.171.0","modelProvider":"openai","preview":""}}}`);
					break;
				case "thread/turns/list":
					if (!indexReady)
						response.error = JsonRpcError.fromCode(JsonRpcErrorCode.methodNotFound, "index not ready");
					else
						response = codexWireResponse(`{"id":1,"result":{"data":[{"id":"turn","status":"completed"}],"nextCursor":null}}`);
					break;
				case "thread/items/list":
					response = codexWireResponse(`{"id":1,"result":{"data":[{"turnId":"turn","item":{"type":"agentMessage","id":"reply","text":"ready"}}],"nextCursor":null}}`);
					break;
				default: assert(0, method);
			}
			pending.fulfill(response);
			return pending;
		}, access.target.id, "SYSTEM", delegate const(bool[string])() => null,
			delegate Promise!void() => resolve(), delegate string(string path) {
			assert(0, "Child history is paginated");
		});
	};
	auto pipeline = f.pipeline;
	auto tabs = new ResourceHistoryTabs(pipeline);
	scope (exit) tabs.close();
	wireProvisionalResourceReload(f, tabs);
	auto first = tabs.survivor;
	auto requester = tabs.requester;
	auto reload = resourceHistoryReloadFrame(f.tid);

	pipeline.handleRequestHistory(first.client, f.tid);
	drainNextTicks();
	tabs.assertReply(f.tid, first.sent, []);
	assert(requests == 1 && tabs.hub.isSubscribed(first.client, f.tid));
	auto firstHeader = jsonParse!TaskHistoryStartMessage(first.sent[0]);
	first.sent = null;

	pipeline.handleRequestHistory(requester.client, f.tid);
	drainNextTicks();
	assert(requests == 2 && f.task.history.needsResourceRecheck);
	assert(first.sent == [reload] && !tabs.hub.isSubscribed(first.client, f.tid));
	tabs.assertReply(f.tid, requester.sent, []);
	auto replacement = jsonParse!TaskHistoryStartMessage(requester.sent[0]);
	assert(firstHeader.generation < replacement.generation);
	assert(tabs.hub.isSubscribed(requester.client, f.tid));

	pipeline.handleRequestHistory(first.client, f.tid);
	drainNextTicks();
	assert(requests == 2 && f.task.history.needsResourceRecheck);
	tabs.assertReply(f.tid, first.sent[1 .. $], []);
	assert(first.sent[1 .. $] == requester.sent);
	assert(tabs.hub.isSubscribed(first.client, f.tid));
	first.sent = requester.sent = null;

	indexReady = true;
	pipeline.handleRequestHistory(requester.client, f.tid);
	drainNextTicks();
	assert(requests == 3 && !f.task.history.needsResourceRecheck);
	assert(first.sent == [reload] && !tabs.hub.isSubscribed(first.client, f.tid));
	assert(requester.sent[0] != reload);
	assert(requester.sent.canFind!(frame => frame.canFind(`"anchor":"through:turn"`)));
	pipeline.handleRequestHistory(first.client, f.tid);
	drainNextTicks();
	assert(requests == 3 && first.sent[1 .. $] == requester.sent);
}

@("A rejected expansion reloads its subscriber after a resource recheck")
unittest
{
	import std.conv : to;

	enum prefix = `{"type":"turn/stop","uuid":"replacement-prefix"}`;
	enum live = `{"type":"turn/stop","uuid":"after-rejected-expansion"}`;
	foreach (recheckResource; [false, true])
	{
		auto f = new DriverHistoryPipelineFixture(true);
		auto pipeline = f.pipeline;
		auto tabs = new ResourceHistoryTabs(pipeline);
		scope (exit) tabs.close();
		openProvisionalResourceTabs(f, tabs);
		auto requester = tabs.requester;

		pipeline.handleRequestHistory(requester.client, f.tid, 1, 100);
		assert(f.reads.length == 3 && requester.sent.length == 0);
		auto replacement = recheckResource
			? DriverHistory(recheckResource: true)
			: DriverHistory([TranslatedEvent(prefix, prefix)]);
		f.reads[2].fulfill(replacement);
		drainNextTicks();

		auto reload = resourceHistoryReloadFrame(f.tid);
		assert(tabs.survivor.sent == [reload]);
		assert(requester.sent.length == 2 && requester.sent[1] == reload,
			"A rejected expansion must send the error before the reload, got: " ~ to!string(requester.sent));
		auto error = jsonParse!ErrorMessage(requester.sent[0]);
		assert(error.type == "error" && error.operation == "request_history");
		assert(error.message == "History start_before exceeds history length");
		assert(!tabs.hub.isSubscribed(requester.client, f.tid));

		requester.sent = null;
		pipeline.handleRequestHistory(requester.client, f.tid);
		drainNextTicks();
		assert(f.reads.length == 3);
		tabs.assertReply(f.tid, requester.sent, recheckResource ? [] : [prefix]);

		pipeline.host_.resourceFeedActivity = (int) {};
		requester.sent = null;
		pipeline.appendLive(f.tid, TranslatedEvent(live, live));
		assert(requester.sent.length == 1);
		auto row = jsonParse!TaskEventSeqEnvelope(requester.sent[0]);
		assert(row.tid == f.tid && row.seq == (recheckResource ? 0 : 1) && row.event.json == live);
	}
}

@("A route attaching during a provisional recheck must clear old subscribers")
unittest
{
	import std.conv : to;
	enum prefix = `{"type":"turn/stop","uuid":"attached-prefix"}`;
	auto f = new DriverHistoryPipelineFixture(true);
	auto tabs = new ResourceHistoryTabs(f.pipeline);
	scope (exit) tabs.close();
	openProvisionalResourceTabs(f, tabs);
	f.pipeline.handleRequestHistory(tabs.requester.client, f.tid);
	assert(f.reads.length == 3);
	auto recheckGeneration = f.task.history.generation;

	f.pipeline.resourceRouteAttached(f.tid);
	drainNextTicks();
	assert(f.reads.length == 4 && f.task.history.generation != recheckGeneration);
	assert(tabs.survivor.sent.length == 0 && tabs.requester.sent.length == 0);
	f.reads[2].fulfill(DriverHistory(recheckResource: true));
	drainNextTicks();
	assert(tabs.survivor.sent.length == 0 && tabs.requester.sent.length == 0);

	f.reads[3].fulfill(DriverHistory([TranslatedEvent(prefix, prefix)]));
	drainNextTicks();
	assert(f.task.history.isLoaded && !f.task.history.needsResourceRecheck);
	auto reload = resourceHistoryReloadFrame(f.tid);
	assert(tabs.survivor.sent == [reload],
		"survivor must receive only the lineage reset, got: " ~ to!string(tabs.survivor.sent));
	assert(!tabs.hub.isSubscribed(tabs.survivor.client, f.tid));
	tabs.assertReply(f.tid, tabs.requester.sent, [prefix]);
}

@("a sequenced frame cannot reach a subscriber from another generation")
unittest
{
	import core.exception : AssertError;
	import cydo.web.client_hub : ClientHub, addTestClient;
	import ae.net.asockets : DisconnectType;
	import std.exception : assertThrown;

	auto hub = new ClientHub;
	auto ws = new TestWebSocket;
	scope(exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
	addTestClient(hub, ws);
	hub.subscribe(ws.client, 1, Nullable!HistoryOperations.init, 42);
	auto payload = Data(`{"tid":1,"seq":0,"event":{"type":"session/init"}}`.representation);

	assertThrown!AssertError(hub.sendToSubscribed(1, payload, Nullable!ulong(43)));
	assertThrown!AssertError(hub.sendToSubscribedExcept(1, payload, [], 43));
	assert(ws.sent.length == 0);
	hub.sendToSubscribed(1, payload, Nullable!ulong(42));
	assert(ws.sent.length == 1);
}
