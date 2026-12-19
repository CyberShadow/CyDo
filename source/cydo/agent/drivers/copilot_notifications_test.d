module cydo.agent.drivers.copilot_notifications_test;

version (unittest):

import std.algorithm : canFind, filter, map;
import std.array : array;

import cydo.agent.drivers.copilot : CopilotAgent, TestCopilotEchoOrder;
import cydo.agent.drivers.copilot_reasoning_test : copilotCapture, feedCopilotCapture;
import cydo.agent.sdk : SdkEvent;
import cydo.agent.session : InputState, InputStateObserver;
import cydo.foundation.json : jsonParse, toJson;
import cydo.protocol : ItemCompletedEvent, ItemStartedEvent,
	TranslatedEvent, TurnResultEvent, translatedEventHead;

private struct TranscriptItem
{
	string kind;
	string text;
}

private TranscriptItem[] transcript(TranslatedEvent[] rows)
{
	TranscriptItem[] items;
	size_t[string] index;
	foreach (row; rows)
	{
		auto head = translatedEventHead(row.translated);
		switch (head.type)
		{
			case "item/started":
				auto item = jsonParse!ItemStartedEvent(row.translated);
				index[item.item_id] = items.length;
				if (item.is_meta)
				{
					assert(item.item_type == "user_message" && item.is_synthetic && !item.history_boundary.anchor.length);
					assert(jsonParse!SdkEvent(row.raw).type == "system.notification");
					items ~= TranscriptItem("notification", item.content[0].text);
				}
				else if (item.item_type == "user_message")
					items ~= TranscriptItem(item.item_type, item.content[0].text);
				else
					items ~= TranscriptItem(item.item_type, item.name);
				break;
			case "item/completed":
				auto completed = jsonParse!ItemCompletedEvent(row.translated);
				if (completed.text.length)
					items[index[completed.item_id]].text = completed.text;
				break;
			case "item/abandoned":
				// A provisional block can disappear when the native message settles.
				items[index[head.item_id]] = TranscriptItem.init;
				break;
			case "turn/result":
				auto result = jsonParse!TurnResultEvent(row.translated);
				assert(!result.is_error);
				items ~= TranscriptItem("result", result.result);
				break;
			default:
				break;
		}
	}
	return items.filter!(item => item.kind.length).array;
}

private TranslatedEvent[] playLive(SdkEvent[] events)
{
	auto test = new TestCopilotEchoOrder(false, "SYSTEM", false, "SPIKE OWNER run Alpha and Beta");
	TranslatedEvent[] rows;
	test.session.onOutput = (row) { rows ~= row; };
	foreach (event; events)
		test.feedCopilotCapture(event);
	return rows;
}

private TranslatedEvent[] replay(SdkEvent[] events)
{
	return (new CopilotAgent).translatePersistedHistory(events, null).events;
}

unittest // Notifications render inline in the current run or open a new run after idle.
{
	auto rows = playLive(copilotCapture!"control-idle-bg/live"());
	auto results = rows.filter!(row => translatedEventHead(row.translated).type == "turn/result")
		.map!(row => jsonParse!SdkEvent(row.raw)).array;
	assert(results.length == 2 && results[0].type == "session.idle" && results[1].type == "session.idle");
	auto activity = transcript(rows).filter!(item => item.kind == "notification" || item.kind == "text"
		|| item.kind == "result" || (item.kind == "tool_use" && item.text == "read_agent")).array;
	assert(activity.map!(item => item.kind).array ==
		["text", "notification", "tool_use", "text", "result", "notification", "tool_use", "text", "result"],
		toJson(activity));
	foreach (answer; activity.filter!(item => item.kind == "text" || item.kind == "result"))
		assert(answer.text == "Owner first Owner last");
}

unittest // Replay keeps the transcript and omits the intermediate idle result.
{
	auto live = transcript(playLive(copilotCapture!"control-idle-bg/live"()));
	auto history = transcript(replay(copilotCapture!"control-idle-bg/owner"()));
	size_t firstResult;
	while (live[firstResult].kind != "result")
		++firstResult;
	assert(history == live[0 .. firstResult] ~ live[firstResult + 1 .. $],
		toJson(history) ~ "\n" ~ toJson(live));
}

unittest // A promoted sync child can notify the owner in both live and persisted history.
{
	auto live = transcript(playLive(copilotCapture!"control-promote/live"()));
	auto history = transcript(replay(copilotCapture!"control-promote/owner"()));
	assert(live.canFind!(item => item.kind == "notification" && item.text.canFind("Alpha")));
	assert(history.canFind!(item => item.kind == "notification" && item.text.canFind("Alpha")));
}

unittest // The second notification marks input busy before the SDK emits any assistant message.
{
	auto test = new TestCopilotEchoOrder(false, "SYSTEM", false, "SPIKE OWNER run Alpha and Beta");
	string[] working;
	test.session.onOutput = (row) {
		if (translatedEventHead(row.translated).type == "turn/working")
			working ~= jsonParse!SdkEvent(row.raw).id;
	};
	InputState[] states;
	InputStateObserver readiness;
	readiness.bind(test.session.inputState, { states ~= readiness.published; });
	test.session.onPublishedStateChanged = { readiness.update(test.session.inputState); };

	// The initial answer only gets assistant.idle. The first session.idle
	// follows the first notification and its answer.
	size_t idles;
	bool sawNotification;
	foreach (event; copilotCapture!"control-idle-bg/live"())
	{
		if (idles == 1 && event.type == "system.notification")
		{
			assert(test.session.inputState == InputState.ready);
			states = null;
			working = null;
			test.feedCopilotCapture(event);
			assert(working == [event.id]);
			assert(states == [InputState.busy]);
			sawNotification = true;
			continue;
		}
		test.feedCopilotCapture(event);
		if (event.type == "session.idle" && ++idles == 2)
			break;
	}
	assert(idles == 2 && sawNotification && states == [InputState.busy, InputState.ready]);
}

unittest // Replaying the resumed owner's notification turns yields no unknown-event rows.
{
	auto rows = replay(copilotCapture!"interaction-durable/after-restart.disk.events"());
	assert(!rows.canFind!(row => translatedEventHead(row.translated).type == "agent/unrecognized"));
}
