module cydo.web.history_delivery_test;

version (unittest):

import std.format : format;
import std.string : representation;
import std.typecons : Nullable;
import std.uuid : randomUUID;

import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.data : Data;
import ae.utils.json : JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.time.types : AbsTime;

import cydo.agent.contract : Agent, DriverHistory;
import cydo.domain.tasks.history_operations : HistoryOperations;
import cydo.domain.tasks.model : HistoryOperationsMessage, TaskData, TaskHistoryEndMessage,
	TaskHistoryStartMessage, Watermark, parseRawTaskEnvelope;
import cydo.foundation.testing : drainNextTicks;
import cydo.protocol : TaskEventEnvelope, TaskEventSeqEnvelope, TranslatedEvent, historyFrame;
import cydo.workflow.history.native_history : HistoryAccess, TaskHistoryResolution;
import cydo.workflow.history.operations : HistoryBoundaryEvent;
import cydo.workflow.history.pipeline : DriverHistoryPipelineFixture, HistoryBroadcastPlan,
	HistoryEventPipeline, HistoryEventPipelineHost, StubWebSocketAdapter, finishEnrichmentHistoryRead;

unittest
{
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import ae.net.asockets : DisconnectType;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.web.client_hub : ClientHub;

	enum tid = 74;
	enum rawFrame = `{"tid":74, "unconfirmedUserEvent":{"type":"item/started","item_type":"user_message"}}`;
	enum supplemental = `{"type":"session/status","tid":74}`;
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
	auto operations = HistoryOperations.init;
	auto operationsFrame = toJson(HistoryOperationsMessage("history_operations", tid, operations));
	auto endFrame = toJson(TaskHistoryEndMessage("task_history_end", tid));

	auto ws = new StubWebSocketAdapter();
	scope(exit) ws.disconnect("test complete", DisconnectType.requested);
	auto hub = new ClientHub();
	hub.add(ws);

	size_t subscribeCalls;
	HistoryEventPipelineHost host;
	host.getTask = (int t) => t == tid ? &td : null;
	host.resolveTaskHistory = (int t) => resolution;
	host.normalizeKnownSystemMessageMeta = (string event, int t) => event;
	host.historyOperations = (int t, Agent a) => operations;
	host.sendReplaySupplementalState = (WebSocketAdapter socket, int t) {
		assert(ws.sent[$ - 1] == endFrame);
		socket.send(Data(supplemental.representation));
	};
	host.subscribe = (WebSocketAdapter socket, int t, Nullable!HistoryOperations sentOperations) {
		assert(ws.sent[$ - 2 .. $] == [endFrame, supplemental]);
		assert(sentOperations.get == operations);
		++subscribeCalls;
		hub.subscribe(socket, t, sentOperations);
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
		assert(ws.sent[1 .. $] == expectedFrames ~ [operationsFrame, endFrame, supplemental, live]);
		ws.sent = null;
	}

	pipeline.handleRequestHistory(ws, tid, 3);
	assertBundle(6, true, frames[0 .. 2] ~ frames[6 .. $]);
	assert(subscribeCalls == 1 && hub.hasSubscribers(tid));

	pipeline.handleRequestHistory(ws, tid, 6, 6);
	assertBundle(3, false, frames[0 .. 2] ~ frames[3 .. $]);
	assert(subscribeCalls == 2 && hub.hasSubscribers(tid));

	// An omitted budget replays the whole history with its stored indices.
	pipeline.handleRequestHistory(ws, tid);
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
	pipeline.handleRequestHistory(ws, tid, 1, 6);
	assertBundle(3, false, frames[0 .. 2] ~ frames[3 .. $]);
	assert(subscribeCalls == 4);
}

unittest
{
	import ae.net.asockets : DisconnectType;
	import ae.utils.json : JSONFragment, jsonParse, toJson;
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity;
	import cydo.web.client_hub : ClientHub;

	// A synthesized diagnostic is an in-memory history event, rather than a
	// transient broadcast. Keep its typed payload intact so request_history can
	// replay the same event kind the client received live.
	enum tid = 73;
	enum subject = "Failed to load session history";
	enum body = "The Codex session is unavailable.";
	auto td = TaskData(tid, "local", "/tmp");
	td.history.reset(Watermark.none());
	auto ws = new StubWebSocketAdapter();
	scope(exit) ws.disconnect("test complete", DisconnectType.requested);
	auto hub = new ClientHub();
	hub.add(ws);
	hub.subscribe(ws, tid);
	HistoryEventPipelineHost host;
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
	host.subscribe = (WebSocketAdapter ws, int t, Nullable!HistoryOperations) {};
	host.historyOperations = (int t, Agent agent) => HistoryOperations.init;
	host.broadcastHistoryOperations = (int t) {};
	host.sendReplaySupplementalState = (WebSocketAdapter ws, int t) {};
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
	pipeline.handleRequestHistory(ws, tid);
	assert(ws.sent.length == 5, "replay must send start, three events, and end");
	assert(ws.sent[1 .. $ - 1] == live,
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
	import cydo.agent.drivers.codex.rpc : ThreadMetadata, Turn;
	import cydo.agent.drivers.codex.thread_items : translateThreadHistory;
	import cydo.protocol : SessionInitEvent, SessionMetadataEvent;
	import cydo.web.client_hub : ClientHub;

	foreach (status; ["completed", "inProgress"])
	foreach (resumeBeforeLoad; [true, false])
	{
		auto fixture = new DriverHistoryPipelineFixture;
		auto pipeline = fixture.pipeline;
		enum tid = DriverHistoryPipelineFixture.tid;
		pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) => event;
		pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
		pipeline.host_.sendReplaySupplementalState = (WebSocketAdapter, int) {};
		pipeline.host_.onHistorySubscribed = (int) {};

		auto recordUnavailable = pipeline.host_.reportUnavailableHistory;
		pipeline.host_.makeTaskDiagnosticEventJson =
			(string subject, string body) => `{"type":"cydo/task_diagnostic"}`;
		pipeline.host_.reportUnavailableHistory = (int t, const ref TaskHistoryResolution resolution) {
			recordUnavailable(t, resolution);
			pipeline.appendTaskDiagnostic(t, "Failed to load session history", "");
		};
		auto ws = new StubWebSocketAdapter();
		scope(exit) ws.disconnect("test complete", DisconnectType.requested);
		auto hub = new ClientHub;
		hub.add(ws);
		pipeline.host_.subscribe = &hub.subscribe;
		auto recordBroadcast = pipeline.host_.sendToSubscribed;
		pipeline.host_.sendToSubscribed = (int t, Data data) {
			recordBroadcast(t, data);
			hub.sendToSubscribed(t, data);
		};
		pipeline.handleRequestHistory(ws, tid);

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
				DriverHistory(translateThreadHistory(thread, [turn], [], "SYSTEM"), 1));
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
	import cydo.web.client_hub : ClientHub;

	auto fixture = new DriverHistoryPipelineFixture;
	auto ws = new StubWebSocketAdapter;
	scope (exit) ws.disconnect("test complete", DisconnectType.requested);
	fixture.pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) => event;
	fixture.pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
	fixture.pipeline.host_.sendReplaySupplementalState = (WebSocketAdapter, int) {};
	auto hub = new ClientHub;
	hub.add(ws);
	int subscriptions;
	fixture.pipeline.host_.subscribe = (WebSocketAdapter socket, int tid, Nullable!HistoryOperations operations) {
		hub.subscribe(socket, tid, operations);
		subscriptions++;
	};
	fixture.pipeline.host_.lastHistoryDelivery = &hub.lastHistoryDelivery;
	fixture.pipeline.host_.recordHistoryDelivery = &hub.recordHistoryDelivery;
	fixture.pipeline.host_.onHistorySubscribed = (int) {
		if (subscriptions != 1)
			return;
		assert(hub.isSubscribed(ws, fixture.tid));
		fixture.pipeline.handleRequestHistory(ws, fixture.tid);
		fixture.pipeline.handleRequestHistory(ws, fixture.tid, 40, 80);
		fixture.task.history.reset(Watermark.driverServed());
		hub.unsubscribeAll(fixture.tid);
		hub.broadcast(toJson(TaskReloadMessage(tid: fixture.tid, reason: TaskReloadReason.exit)));
	};
	fixture.pipeline.handleRequestHistory(ws, fixture.tid);

	auto oldEvents = new TranslatedEvent[140];
	oldEvents[] = TranslatedEvent(`{"type":"item/started","item_type":"user_message"}`, "old");
	fixture.reads[0].fulfill(DriverHistory(oldEvents, 1));
	drainNextTicks();
	assert(fixture.reads.length == 2 && subscriptions == 1 && !hub.isSubscribed(ws, fixture.tid));
	// This request was still on the wire when the store was reset.
	fixture.pipeline.handleRequestHistory(ws, fixture.tid, 40, 80);
	auto newEvents = new TranslatedEvent[140];
	newEvents[] = TranslatedEvent(`{"type":"item/started","item_type":"user_message"}`, "new");
	fixture.reads[1].fulfill(DriverHistory(newEvents, 1));
	drainNextTicks();
	assert(subscriptions == 4 && hub.isSubscribed(ws, fixture.tid));
	fixture.pipeline.handleRequestHistory(ws, fixture.tid, 40, 80);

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
	import cydo.web.client_hub : ClientHub;

	auto f = new DriverHistoryPipelineFixture;
	auto hub = new ClientHub;
	auto ws = new StubWebSocketAdapter;
	scope (exit) ws.disconnect("test complete", DisconnectType.requested);
	hub.add(ws);
	auto pipeline = f.pipeline;
	pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int tid) => event;
	pipeline.host_.historyOperations = (int tid, Agent agent) => HistoryOperations.init;
	pipeline.host_.sendReplaySupplementalState = (WebSocketAdapter ws, int tid) {};
	pipeline.host_.onHistorySubscribed = (int tid) {};
	pipeline.host_.subscribe = &hub.subscribe;
	pipeline.host_.sendToSubscribed = &hub.sendToSubscribed;

	pipeline.handleRequestHistory(ws, f.tid);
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
	pipeline.handleRequestHistory(ws, f.tid);
	auto header = jsonParse!TaskHistoryStartMessage(ws.sent[0]);
	assert(header.total == 2, "replay must keep different delta types in separate frames");
	assertDelta(ws.sent[1], 0, "text_delta", "first second");
	assertDelta(ws.sent[2], 1, "output_delta", "tool output");
	assertDelta(mixedTypeLiveFrame, 1, "output_delta", "tool output");
}
