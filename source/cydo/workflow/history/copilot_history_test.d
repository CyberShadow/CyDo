module cydo.workflow.history.copilot_history_test;

version (unittest):

import cydo.foundation.json : jsonParse, toJson;

import cydo.agent.drivers.copilot : CopilotAgent, TestCopilotEchoOrder;
import cydo.protocol : ItemStartedEvent, TurnResultEvent;

@("Copilot Undo accepts a held echo and reloads the SDK-retained prefix")
unittest
{
	import cydo.agent.contract : DriverHistory, DriverHistoryLaunch;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : HistoryBoundary, HistoryBoundaryKind;
	import cydo.runtime.config : AgentDriver;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto test = new TestCopilotEchoOrder;
	test.echo();
	assert(test.order.length == 0 && test.rejections.length == 0);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "user_message"] && test.rejections.length == 0);
	test.session.invalidatePendingSubmittedMessages();
	drainNextTicks();
	assert(test.order == ["accepted", "user_message"] && test.rejections.length == 0);
	assert(!test.session.hasDispatchedSubmission);

	test.idle();
	drainNextTicks();
	bool truncated;
	test.session.truncateHistory(HistoryBoundary("native", HistoryBoundaryKind.user))
		.then(() { truncated = true; }).ignoreResult();
	drainNextTicks();
	auto request = test.connection.takeRequest("session.history.truncate");
	assert(jsonParse!(string[string])(request.params.toJson())
		== ["sessionId": "echo-order", "eventId": "native"]);
	auto response = test.success();
	response.result = jsonParse!(typeof(response.result))(`{"removedEvents":1}`);
	test.connection.respond(request, response);
	drainNextTicks();
	assert(truncated);

	const profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	DriverHistory loaded;
	(new CopilotAgent).loadHistory("echo-order", profile,
		() => test.session, delegate const(bool[string])() => null,
		delegate DriverHistoryLaunch() { assert(false, "Expected the live SDK host"); })
		.then((DriverHistory history) { loaded = history; }).ignoreResult();
	drainNextTicks();
	request = test.connection.takeRequest("sessions.readPersistedEvents");
	response.result = jsonParse!(typeof(response.result))(
		`{"events":[{"type":"user.message","id":"first","timestamp":"2026-07-24T00:00:01Z",`
		~ `"data":{"content":"retained"}}],"hasMore":false,"cursorStatus":"ok"}`);
	test.connection.respond(request, response);
	drainNextTicks();
	assert(loaded.events.length == 2);
	assert(jsonParse!ItemStartedEvent(loaded.events[0].translated).uuid == "first");
	assert(jsonParse!TurnResultEvent(loaded.events[1].translated).type == "turn/result");
}

@("Copilot classifies correction provenance consistently in live output and replay")
unittest
{
	import cydo.foundation.json : JSONPartial;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind, systemMessageSubject, wrapKnownSystemMessage;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : TranslatedEvent, translatedEventHead;
	import cydo.workflow.history.user_message_origin :
		UserMessageOrigin, UserMessageOriginHead, classifyUserMessageOrigin;
	import cydo.workflow.system_message_normalizer :
		SystemMessageNormalizer, SystemMessageNormalizerHost;

	enum kind = KnownSystemMessageKind.abortedToolCallCorrection;
	enum body = "The Bash call was interrupted.";
	foreach (keywords; [
		["SYSTEM", "VERIFY"], ["FIRSTCUSTOM", "FIRSTCUSTOM"],
		["FIRSTCUSTOM", "SECONDCUSTOM"], ["FIRSTCUSTOM", "SYSTEM"],
	])
	{
		auto framed = wrapKnownSystemMessage(keywords[0], kind, body);
		auto agent = new CopilotAgent;
		agent.setSystemKeyword(keywords[1]);
		auto replay = agent.createHistoryReplay();
		auto test = new TestCopilotEchoOrder(false, keywords[0]);
		auto normalizer = new SystemMessageNormalizer(
			SystemMessageNormalizerHost(systemKeyword: () => keywords[1]));
		TranslatedEvent[] rows;
		test.session.onOutput = (TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "item/started")
				rows ~= event;
		};

		void check(string id, string data, UserMessageOrigin.Kind expected)
		{
			auto journal = `{"type":"user.message","id":` ~ toJson(id) ~ `,"data":` ~ data ~ "}";
			auto recorded = replay.translateHistoryLine(journal, 1);
			assert(recorded.length == (id == "ordinary" ? 2 : 1));
			if (id == "ordinary")
				assert(jsonParse!TurnResultEvent(recorded[0].translated).type == "turn/result");
			foreach (row; [rows[$ - 1], recorded[$ - 1]])
			{
				auto head = jsonParse!UserMessageOriginHead(row.translated);
				assert(head.uuid == id);
				auto origin = classifyUserMessageOrigin(head, keywords[1]);
				assert(origin.kind == expected);
				if (expected == UserMessageOrigin.Kind.cydoSystem)
					assert(origin.systemKind == kind);
				auto normalized = normalizer.normalizeKnownSystemMessageMeta(row.translated);
				assert(normalized == row.translated);
				auto wireHead = jsonParse!UserMessageOriginHead(normalized);
				assert(classifyUserMessageOrigin(wireHead, keywords[1]).kind == expected);
				if (expected == UserMessageOrigin.Kind.cydoSystem)
				{
					@JSONPartial static struct Meta { string label; }
					assert(jsonParse!(Meta[])(wireHead.meta.json)[0].label == systemMessageSubject(kind));
				}
				else
					assert(wireHead.meta.json is null);
			}
			auto human = expected == UserMessageOrigin.Kind.human;
			foreach (row; [rows[$ - 1], recorded[$ - 1]])
				assert((jsonParse!ItemStartedEvent(row.translated).history_boundary.anchor == id) == human);
		}

		test.echo("legacy");
		test.connection.respond(test.request, test.success());
		drainNextTicksAndDueTimers();
		check("legacy", `{"content":"prompt"}`, UserMessageOrigin.Kind.human);
		test.idle();
		drainNextTicksAndDueTimers();

		test.submit(framed);
		auto send = test.connection.takeRequest("session.send");
		auto ordinary = toJson(["content": framed, "messageId": "native-prompt"]);
		test.event("user.message", "ordinary", ordinary);
		auto ordinaryReply = test.success();
		ordinaryReply.result = jsonParse!(typeof(ordinaryReply.result))(`{"messageId":"native-prompt"}`);
		test.connection.respond(send, ordinaryReply);
		drainNextTicksAndDueTimers();
		check("ordinary", ordinary, UserMessageOrigin.Kind.human);
		test.idle();
		drainNextTicksAndDueTimers();

		test.session.correctAbortedToolCall(body).ignoreResult();
		auto importRequest = test.connection.takeRequest("session.history.importConversation");
		auto correction = toJson(["content": framed]);
		test.event("user.message", "correction", correction);
		auto reply = test.success();
		reply.result = jsonParse!(typeof(reply.result))("null");
		test.connection.respond(importRequest, reply);
		drainNextTicksAndDueTimers();
		check("correction", correction, UserMessageOrigin.Kind.cydoSystem);
		assert(rows.length == 3);
	}
}

@("An ordinary SYSTEM-framed prompt keeps its existing behavior under a custom keyword")
unittest
{
	import cydo.foundation.json : toJson;
	import cydo.foundation.system.framing : wrapSystemMessage;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.workflow.history.user_message_origin :
		UserMessageOrigin, UserMessageOriginHead, classifyUserMessageOrigin;
	import cydo.workflow.system_message_normalizer :
		SystemMessageNormalizer, SystemMessageNormalizerHost;
	import cydo.protocol : ContentBlock;

	enum keyword = "VERIFY";
	auto user = toJson(ItemStartedEvent(item_id: "prompt", item_type: "user_message",
		content: [ContentBlock("text", wrapSystemMessage("SYSTEM", "Approve and retry", "Ordinary user text."))]));
	auto normalizer = new SystemMessageNormalizer(
		SystemMessageNormalizerHost(systemKeyword: () => keyword));
	auto normalized = normalizer.normalizeKnownSystemMessageMeta(user);
	assert(normalized == user);
	auto head = jsonParse!UserMessageOriginHead(normalized);
	assert(head.meta.json is null);
	auto origin = classifyUserMessageOrigin(head, keyword);
	assert(origin.kind == UserMessageOrigin.Kind.cydoSystem);
	assert(origin.systemKind == KnownSystemMessageKind.approveRetry && !origin.hasEvidence);
}
