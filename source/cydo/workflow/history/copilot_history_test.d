module cydo.workflow.history.copilot_history_test;

version (unittest):

import ae.utils.json : jsonParse;

import cydo.agent.drivers.copilot : CopilotAgent, TestCopilotEchoOrder;
import cydo.foundation.testing : TestDir;
import cydo.protocol : ItemStartedEvent;

@("Copilot Undo accepts an echo held before its send reply and removes it from replay")
unittest
{
	import std.file : mkdir, readText, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.workflow.history.jsonl_store : truncateJsonl;

	auto test = new TestCopilotEchoOrder;
	test.echo();
	assert(test.order.length == 0 && test.rejections.length == 0);
	test.session.invalidatePendingSubmittedMessages();
	drainNextTicks();
	assert(test.order == ["accepted", "user_message"] && test.rejections.length == 0);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "user_message"] && test.rejections.length == 0);
	assert(test.session.inFlightMessages.length == 0);

	auto scratch = TestDir("cp");
	auto root = scratch.path;
	auto path = buildPath(root, "events.jsonl");
	enum retained = `{"type":"user.message","id":"first","data":{"content":"retained"}}`;
	enum removed = `{"type":"user.message","id":"native","data":{"content":"prompt"}}`;
	auto agent = new CopilotAgent;
	auto replay = agent.createHistoryReplay();
	assert(replay.translateHistoryLine(removed, 2).length == 1);
	write(path, retained ~ "\n" ~ removed ~ "\n");
	assert(truncateJsonl(path, readText(path), 2, &agent.historyLinesDependentOn) == 1);
	auto replayed = replay.translateHistoryLine(readText(path), 1);
	assert(replayed.length == 1);
	assert(jsonParse!ItemStartedEvent(replayed[0].translated).uuid == "first");
}

@("Copilot classifies correction provenance consistently in live output and replay")
unittest
{
	import ae.utils.json : JSONPartial, toJson;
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
			assert(recorded.length == 1);
			foreach (row; [rows[$ - 1], recorded[0]])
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
					assert(jsonParse!Meta(wireHead.meta.json).label == systemMessageSubject(kind));
				}
				else
					assert(wireHead.meta.json is null);
			}
			auto human = expected == UserMessageOrigin.Kind.human;
			assert(agent.isHistoryPrompt(journal) == human);
			assert(agent.isForkableLine(journal) == human);
			assert(agent.extractPersistedHistoryBoundaries(journal).length == (human ? 1 : 0));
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
		test.connection.respond(send, test.success());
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
	import ae.utils.json : toJson;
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
