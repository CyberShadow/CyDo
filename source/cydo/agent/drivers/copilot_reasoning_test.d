module cydo.agent.drivers.copilot_reasoning_test;

version (unittest):

import std.algorithm : filter, map;
import std.array : array;
import std.exception : assertThrown;
import std.string : lineSplitter;

import cydo.agent.drivers.copilot : CopilotAgent, TestCopilotEchoOrder;
import cydo.agent.sdk : SdkEvent;
import cydo.foundation.json : JSONPartial, jsonParse, toJson;
import cydo.foundation.testing : drainNextTicks;
import cydo.protocol : ItemCompletedEvent, TranslatedEvent, translatedEventHead;

package(cydo) SdkEvent[] copilotCapture(string capture)()
{
	return import("copilot-subagents/" ~ capture ~ ".jsonl")
		.lineSplitter.map!(line => jsonParse!SdkEvent(line)).array;
}

@JSONPartial private struct CapturedPrompt
{
	string messageId;
	string content;
}

package(cydo) void feedCopilotCapture(TestCopilotEchoOrder test, SdkEvent event)
{
	const rootEcho = !event.agentId.length && event.type == "user.message";
	if (rootEcho)
	{
		auto prompt = jsonParse!CapturedPrompt(event.data.toJson());
		auto response = TestCopilotEchoOrder.success();
		response.result = jsonParse!(typeof(response.result))(toJson(["messageId": prompt.messageId]));
		test.connection.respond(test.request, response);
		drainNextTicks();
	}
	test.session.handleEvent(event);
	if (rootEcho)
		drainNextTicks();
}

unittest // A repeated persisted assistant message restores one thinking item before its answer.
{
	auto events = copilotCapture!"control-idle-bg/owner"();
	SdkEvent[] prefix;
	foreach (event; events.filter!(event => !event.agentId.length))
	{
		prefix ~= event;
		if (event.type == "assistant.message" && jsonParse!CapturedAnswer(event.data.toJson()).content == "Owner first Owner last")
			break;
	}
	auto replay = (new CopilotAgent).createHistoryReplay();
	TranslatedEvent[] rows;
	foreach (i, event; prefix)
		rows ~= replay.translateHistoryLine(toJson(event), cast(int) i + 1);
	auto message = toJson(prefix[$ - 1]);
	rows ~= replay.translateHistoryLine(message, cast(int) prefix.length + 1);
	assertThrown!Exception(replay.translateHistoryLine("{ " ~ message[1 .. $], cast(int) prefix.length + 2));
	rows ~= replay.finishHistoryReplay();

	string[] completedText;
	foreach (row; rows)
		if (translatedEventHead(row.translated).type == "item/completed")
		{
			auto completed = jsonParse!ItemCompletedEvent(row.translated);
			if (completed.text.length)
				completedText ~= completed.text;
		}
	assert(completedText == ["Owner thought", "Owner first Owner last"], toJson(completedText));
}

@JSONPartial private struct CapturedAnswer
{
	string content;
}

unittest // The native ephemeral reasoning event completes the streamed thinking item once.
{
	auto test = new TestCopilotEchoOrder(false, "SYSTEM", false, "SPIKE OWNER run Alpha and Beta");
	string[string] itemKinds;
	string[] completedThoughts;
	test.session.onOutput = (TranslatedEvent row) {
		auto head = translatedEventHead(row.translated);
		if (head.type == "item/started")
			itemKinds[head.item_id] = head.item_type;
		if (head.type == "item/completed" && itemKinds.get(head.item_id, "") == "thinking")
			completedThoughts ~= jsonParse!ItemCompletedEvent(row.translated).text;
	};
	foreach (event; copilotCapture!"control-idle-bg/live"().filter!(event => !event.agentId.length))
	{
		test.feedCopilotCapture(event);
		if (event.ephemeral && event.type == "assistant.reasoning")
		{
			assertThrown!Exception(test.session.handleEvent(event));
			break;
		}
	}
	assert(completedThoughts == ["Owner thought"], toJson(completedThoughts));
}
