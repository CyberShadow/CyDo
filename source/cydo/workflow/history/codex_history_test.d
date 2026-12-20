module cydo.workflow.history.codex_history_test;

version (unittest):

import ae.sys.data : Data;
import cydo.foundation.json : JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.jsonrpc : JsonRpcResponse;
import ae.utils.promise : Promise;

import cydo.agent.contract : DriverHistory, DriverHistoryLaunch, SessionConfig;
import cydo.agent.drivers.codex : CodexAgent, RouteOwnerKind, SO, TestCodexConnection, makeCodexSessionForTest;
import cydo.agent.drivers.codex.history : decodeLegacy, taggedLegacyUser;
import cydo.agent.drivers.codex.rpc : SessionThreadStartResult, Sourced, TurnStartedParams;
import cydo.agent.session : AgentSession, EndMode;
import cydo.protocol : ContentBlock, ItemStartedEvent, TranslatedEvent;
import cydo.runtime.config : AgentDriver;
import cydo.runtime.launch.types : NativeHistoryProfile;

@("Repeated Codex terminal polls publish and merge empty stdin deltas")
unittest
{
	import cydo.agent.drivers.codex : CodexChildRouteFixture;
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : ItemDeltaEvent, TaskEventEnvelope;
	import cydo.workflow.history.pipeline : DriverHistoryPipelineFixture;

	auto codex = new CodexChildRouteFixture("owner");
	codex.status("owner", "active");
	codex.connection.receiveNotification(
		`{"method":"turn/started","params":{"threadId":"owner","turn":{"id":"t","rootTurnId":"t"}}}`);

	auto before = codex.output.get("owner", null).length;
	enum poll = `{"method":"item/commandExecution/terminalInteraction","params":`
		~ `{"threadId":"owner","turnId":"t","itemId":"command","processId":"123","stdin":""}}`;
	codex.connection.receiveNotification(poll);
	codex.connection.receiveNotification(poll);
	auto events = codex.output["owner"][before .. $];
	assert(events.length == 2);
	codex.connection.receiveNotification(
		`{"method":"turn/completed","params":{"threadId":"owner","turn":{"id":"t","status":"completed"}}}`);
	codex.status("owner", "idle");

	auto history = new DriverHistoryPipelineFixture;
	history.task.history.reset(Watermark.none());
	foreach (event; events)
		history.pipeline.appendAndBroadcastTaskEvent(history.tid, event);
	assert(history.task.history.length == 1);

	foreach (event; events)
	{
		auto delta = jsonParse!ItemDeltaEvent(event.translated);
		assert(delta.type == "item/delta" && delta.item_id == "command" && delta.delta_type == "stdin_delta");
		assert(delta.content !is null && delta.content.length == 0, event.translated);
	}
	auto stored = jsonParse!TaskEventEnvelope(history.task.history.lastEventContents());
	auto merged = jsonParse!ItemDeltaEvent(stored.event.json);
	assert(merged.content !is null && merged.content.length == 0, stored.event.json);
}

// History can observe a running turn before its live owner disappears.
@("codex-history-owner-race")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.domain.tasks.model : HistoryStore, Watermark;
	import cydo.protocol : SessionInitEvent;

	JsonRpcResponse result(string json)
	{
		JsonRpcResponse response;
		response.result = jsonParse!SO(json);
		return response;
	}

	foreach (loseOwner; [false, true])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		scope (exit) server.shutdown();
		auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
		HistoryStore history;
		history.reset(Watermark.driverServed());
		session.onLiveTurn = &history.noteLiveNativeTurn;
		session.noteLiveTurn("turn-1");
		AgentSession owner = session;
		auto agent = new CodexAgent;
		TranslatedEvent[] loaded;
		string failure;
		auto profile = NativeHistoryProfile(AgentDriver.codex, "/unused-profile");
		agent.loadHistory("thread", profile, () => owner, () => history.liveNativeTurnIds,
			delegate Promise!DriverHistoryLaunch() { assert(false, "expected the live session's server"); })
			.then((DriverHistory value) { loaded = value.events; }, (Exception e) { failure = e.msg; }).ignoreResult();
		drainNextTicks();

		connection.respond(connection.takeRequest("thread/read"), result(
			`{"thread":{"id":"thread","historyMode":"paginated","cwd":"/work",`
			~ `"cliVersion":"test","modelProvider":"test","preview":""}}`));
		drainNextTicks();
		connection.respond(connection.takeRequest("thread/turns/list"), result(
			`{"data":[{"id":"turn-1","status":"inProgress"}],"nextCursor":null}`));
		drainNextTicks();
		auto items = connection.takeRequest("thread/items/list");
		assert(loaded.length == 0 && failure is null);
		if (loseOwner)
			owner = null;
		connection.respond(items, result(`{"data":[],"nextCursor":null}`));
		drainNextTicks();
		connection.respond(connection.takeRequest("thread/list"),
			result(`{"data":[],"nextCursor":null}`));
		drainNextTicks();

		assert(loaded.length == 1, "Expected only the thread init after excluding turn-1: " ~ failure);
		assert(jsonParse!SessionInitEvent(loaded[0].translated).session_id == "thread");
	}
}

@("codex-history-pending-turn-start")
unittest
{
	import ae.utils.array : asBytes;
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.domain.tasks.model : HistoryStore, Watermark;
	import cydo.foundation.testing : drainNextTicks;
	@JSONPartial static struct Result { string end_reason; }
	JsonRpcResponse result(string json)
	{
		JsonRpcResponse response;
		response.result = jsonParse!SO(json);
		return response;
	}

	enum Outcome { reply, notification, rejected, closed, invalidated, unlisted }
	foreach (outcome; [Outcome.reply, Outcome.notification, Outcome.rejected, Outcome.closed,
		Outcome.invalidated, Outcome.unlisted])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		scope (exit) server.shutdown();
		auto agent = new CodexAgent;
		auto owner = agent.makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
		HistoryStore history;
		history.reset(Watermark.driverServed());
		owner.onLiveTurn = &history.noteLiveNativeTurn;
		TranslatedEvent[] workingEvents;
		owner.onOutput = (TranslatedEvent event) {
			if (event.translated == `{"type":"turn/working"}`)
				workingEvents ~= event;
		};
		SessionThreadStartResult started;
		started.thread.id = "thread";
		started.model = "gpt-6.2-sol";
		owner.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), "thread", "/work");
		owner.sendMessage([ContentBlock("text", "start")], "nonce").ignoreResult();
		auto start = connection.takeRequest("turn/start");

		TranslatedEvent[] loaded;
		string failure;
		auto profile = NativeHistoryProfile(AgentDriver.codex, "/unused-profile");
		agent.loadHistory("thread", profile, () => owner, () => history.liveNativeTurnIds,
			delegate Promise!DriverHistoryLaunch() { assert(false, "expected the live session's server"); })
			.then((DriverHistory value) { loaded = value.events; },
				(Exception e) { failure = e.msg; }).ignoreResult();
		connection.respond(connection.takeRequest("thread/read"), result(
			`{"thread":{"id":"thread","historyMode":"paginated","cwd":"/work",`
			~ `"cliVersion":"test","modelProvider":"test","preview":""}}`));
		drainNextTicks();
		connection.respond(connection.takeRequest("thread/turns/list"), result(
			`{"data":[{"id":"turn-1","status":"inProgress"}],"nextCursor":null}`));
		drainNextTicks();
		connection.respond(connection.takeRequest("thread/items/list"),
			result(`{"data":[],"nextCursor":null}`));
		drainNextTicks();
		connection.respond(connection.takeRequest("thread/list"),
			result(`{"data":[],"nextCursor":null}`));
		drainNextTicks();
		assert(loaded.length == 0 && failure is null, "History must wait for the turn ID");

		final switch (outcome)
		{
		case Outcome.reply:
		case Outcome.unlisted:
			connection.respond(start, result(outcome == Outcome.reply
				? `{"turn":{"id":"turn-1"}}` : `{"turn":{"id":"turn-2"}}`));
			break;
		case Outcome.notification:
			connection.readDataHandler(Data(
				`{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"turn-1","rootTurnId":"turn-1","status":"inProgress"}}}`.asBytes));
			drainNextTicks();
			assert(loaded.length == 1 && failure is null, "The notification supplies the turn ID");
			assert(workingEvents.length == 1);
			@JSONPartial struct Notification { string method; TurnStartedParams params; }
			auto source = jsonParse!Notification(workingEvents[0].raw);
			assert(source.method == "turn/started");
			assert(source.params.threadId == "thread" && source.params.turn.id == "turn-1");
			connection.respond(start, result(`{"turn":{"id":"turn-1"}}`));
			break;
		case Outcome.rejected:
			JsonRpcResponse refused;
			refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "start rejected");
			connection.respond(start, refused);
			break;
		case Outcome.closed:
			owner.end(EndMode.finishTurn);
			drainNextTicks();
			assert(owner.alive && loaded.length == 0 && failure is null);
			JsonRpcResponse refused;
			refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "start rejected during End");
			connection.respond(start, refused);
			break;
		case Outcome.invalidated:
			owner.invalidatePendingSubmittedMessages();
			bool settled;
			owner.whenTurnStartSettled().then(() { settled = true; }).ignoreResult();
			drainNextTicks();
			assert(settled, "A cancelled start cannot leave a new waiter pending");
			break;
		}

		drainNextTicks();
		final switch (outcome)
		{
		case Outcome.reply:
		case Outcome.notification:
			assert(loaded.length == 1 && failure is null, "Only the thread init is historical");
			break;
		case Outcome.rejected:
		case Outcome.closed:
		case Outcome.invalidated:
			assert(loaded.length == 0 && failure ==
				"Codex turn turn-1 is inProgress but no live session runs it and no later turn is known");
			break;
		case Outcome.unlisted:
			assert(loaded.length == 2 && failure is null);
			assert(jsonParse!Result(loaded[1].translated).end_reason == "interrupted");
			break;
		}
	}
}

// A replayed mode-switch prompt still gets CyDo's own display metadata.
unittest
{
	import cydo.workflow.system_message_normalizer : SystemMessageNormalizer,
		SystemMessageNormalizerHost;

	@JSONPartial static struct Normalized
	{
		static struct Meta { string label; }
		Meta[] meta;
		@JSONOptional string[] meta_kinds;
	}

	enum prompt = "[SYSTEM: Mode switch: plan_mode -> execute]\n\nContinue the task.\n\n[/SYSTEM]";
	auto content = "[{\"type\":\"input_text\",\"text\":" ~ toJson(prompt) ~ "}]";
	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM"));
	foreach (kinds, expected; [
		"[\"user.text\"]": cast(string[]) null,
		"[\"agents_md.instructions\"]": ["agents_md.instructions"],
	])
	{
		auto events = decodeLegacy(taggedLegacyUser(content, kinds));
		auto translated = events[$ - 1].translated;
		auto user = jsonParse!ItemStartedEvent(translated);
		assert(user.is_meta == (expected.length > 0) && user.meta_kinds == expected);
		assert(user.content.length == 1 && user.content[0].text == prompt);

		auto normalized = jsonParse!Normalized(normalizer.normalizeKnownSystemMessageMeta(translated));
		assert(normalized.meta[0].label == "Mode switch: execute");
		assert(normalized.meta_kinds == expected);
	}
}
