module cydo.agent.drivers.pi.translate;

import cydo.foundation.json : JSONExtras, JSONFragment, jsonParse, toJson;
import ae.utils.time.types : AbsTime;
import cydo.agent.contract : HistoryReplay;
import cydo.agent.drivers.pi.rpc : AgentMessage, MessageContent, SessionEntry, entryHasExtras, knownEntry, messageBlocks;
import cydo.agent.drivers.pi.tree : parseHeader;
import cydo.protocol : ContentBlock, ItemCompletedEvent, ItemResultEvent, ItemStartedEvent,
	SessionCompactedEvent, SessionInitEvent, SessionMetadataEvent, TranslatedEvent, TurnEndReason, TurnResultEvent,
	TurnStopEvent, decomposeToolName, extractContentText, makeUnrecognizedEvent, parseIso8601Timestamp;
import std.conv : to;

private JSONFragment extraFields(JSONExtras extras)
{
	return extras.length == 0 ? JSONFragment.init : JSONFragment(toJson(extras._data));
}

private ContentBlock[] displayBlocks(MessageContent[] blocks)
{
	ContentBlock[] result;
	foreach (ref block; blocks)
	{
		switch (block.type)
		{
		case "text":
			result ~= ContentBlock("text", block.text, extras: extraFields(block.extras));
			break;
		case "image":
			result ~= ContentBlock("image", data: block.data, media_type: block.mimeType,
				extras: extraFields(block.extras));
			break;
		default:
			throw new Exception("Unknown Pi message content type: " ~ block.type);
		}
	}
	return result;
}

/// Use a stream-local message ID for live input and the entry ID for replay.
/// Assistant text and thinking items use the content index. Tool items always
/// use the provider's tool-call ID, which is also the MCP invocation identity.
TranslatedEvent[] translateMessage(AgentMessage message, string messageId, string raw,
	AbsTime timestamp = AbsTime.init, int sourceLine = 0)
{
	TranslatedEvent[] events;
	void emit(T)(T event)
	{
		events ~= TranslatedEvent(toJson(event), raw, timestamp, sourceLine);
	}
	void unrecognized(string reason)
	{
		events ~= TranslatedEvent(makeUnrecognizedEvent(reason), raw, timestamp, sourceLine);
	}

	switch (message.role)
	{
	case "system":
	case "bashExecution":
	case "branchSummary":
	case "compactionSummary":
		break;
	case "custom":
		if (message.customType != "cydo" && !message.display)
			break;
		goto case "user";
	case "user":
		auto content = displayBlocks(messageBlocks(message.content));
		auto text = extractContentText(content);
		string[] metaKinds;
		if (message.role == "custom" && message.customType != "cydo" && message.customType.length)
			metaKinds = [message.customType];
		emit(ItemStartedEvent(item_id: messageId, item_type: "user_message",
			text: text, content: content, is_meta: message.role == "custom",
			meta_kinds: metaKinds, extras: extraFields(message.extras)));
		break;
	case "assistant":
		foreach (index, ref block; messageBlocks(message.content))
		{
			auto id = messageId ~ "-" ~ index.to!string;
			auto extras = extraFields(block.extras);
			switch (block.type)
			{
			case "text":
				emit(ItemStartedEvent(item_id: id, item_type: "text", text: block.text,
					extras: extras));
				emit(ItemCompletedEvent(item_id: id, text: block.text));
				break;
			case "thinking":
				emit(ItemStartedEvent(item_id: id, item_type: "thinking", text: block.thinking,
					extras: extras));
				emit(ItemCompletedEvent(item_id: id, text: block.thinking));
				break;
			case "toolCall":
				if (!block.id.length || !block.name.length)
				{
					if (message.stopReason != "aborted" && message.stopReason != "error")
						unrecognized("Pi completed a tool call without an ID or name");
					break;
				}
				auto item = ItemStartedEvent(item_id: block.id, item_type: "tool_use",
					input: block.arguments, extras: extras);
				decomposeToolName(block.name, item.name, item.tool_server, item.tool_source);
				emit(item);
				emit(ItemCompletedEvent(item_id: block.id, input: block.arguments));
				break;
			default:
				unrecognized("Unknown Pi assistant content type: " ~ block.type);
				break;
			}
		}
		if (message.extras.length != 0)
			unrecognized("Unknown fields in Pi assistant message: " ~ toJson(message.extras._data));
		break;
	case "toolResult":
		emit(ItemResultEvent(item_id: message.toolCallId,
			content: JSONFragment(toJson(displayBlocks(messageBlocks(message.content)))),
			is_error: message.isError, tool_result: message.details, extras: extraFields(message.extras)));
		break;
	default:
		unrecognized("Unknown Pi message role: " ~ message.role);
		break;
	}
	return events;
}

TurnResultEvent turnResult(string stopReason, string errorMessage, bool aborted = false)
{
	auto result = TurnResultEvent(subtype: "success", stop_reason: stopReason);
	if (aborted || stopReason == "aborted")
	{
		result.subtype = "interrupted";
		result.end_reason = TurnEndReason.interrupted;
		return result;
	}
	switch (stopReason)
	{
	case "stop":
	case "deferred":
		// Pi settles the run after handing back the provider's deferred request.
		result.end_reason = TurnEndReason.completed;
		break;
	case "length":
		result.end_reason = TurnEndReason.context_limit;
		goto case "error";
	case "error":
		result.subtype = "error";
		result.is_error = true;
		if (errorMessage.length > 0)
			result.errors = [errorMessage];
		break;
	default:
		throw new Exception("Unexpected Pi turn stop reason: " ~ stopReason);
	}
	return result;
}

package TranslatedEvent translateCompaction(const ref SessionEntry entry, string raw, int lineNumber = 0)
{
	auto compacted = SessionCompactedEvent(uuid: entry.id);
	compacted.compact_metadata.pre_tokens = entry.tokensBefore;
	return TranslatedEvent(toJson(compacted), raw, parseIso8601Timestamp(entry.timestamp), lineNumber);
}

/// The caller feeds active lines only, in physical order.
HistoryReplay createHistoryReplay()
{
	TranslatedEvent[] pendingResult;

	TranslatedEvent[] finish()
	{
		auto result = pendingResult;
		pendingResult = null;
		return result;
	}

	TranslatedEvent[] translateLine(string line, int lineNumber)
	{
		if (lineNumber == 1)
		{
			auto header = parseHeader(line);
			const timestamp = parseIso8601Timestamp(header.timestamp);
			auto init = SessionInitEvent(session_id: header.id, model: "", cwd: header.cwd,
				tools: [], agent_version: "", permission_mode: "", agent: "pi");
			auto events = [TranslatedEvent(toJson(init), line, timestamp, lineNumber)];
			if (header.extras.length)
				events ~= TranslatedEvent(makeUnrecognizedEvent("Unknown fields in Pi session header"),
					line, timestamp, lineNumber);
			return events;
		}
		if (!knownEntry(JSONFragment(line)))
			return [TranslatedEvent(makeUnrecognizedEvent("Unknown Pi session entry or message"),
				line, AbsTime.init, lineNumber)];
		auto entry = jsonParse!SessionEntry(line);
		const timestamp = parseIso8601Timestamp(entry.timestamp);
		TranslatedEvent event(T)(T payload)
		{
			return TranslatedEvent(toJson(payload), line, timestamp, lineNumber);
		}

		TranslatedEvent[] diagnostics;
		if (entryHasExtras(entry))
			diagnostics ~= TranslatedEvent(makeUnrecognizedEvent("Unknown fields in Pi session entry"),
				line, timestamp, lineNumber);

		switch (entry.type)
		{
		case "message":
			TranslatedEvent[] events;
			// A steer after an assistant stop has two replayed results even
			// when Pi reported only one live settlement.
			if (entry.message.role == "user")
				events = finish();
			events ~= translateMessage(entry.message, entry.id, line, timestamp, lineNumber);
			if (entry.message.role == "assistant")
			{
				pendingResult = null;
				if (entry.message.stopReason != "toolUse")
					pendingResult = [
						event(TurnStopEvent(model: entry.message.model)),
						event(turnResult(entry.message.stopReason, entry.message.errorMessage)),
					];
			}
			return diagnostics ~ events;
		case "custom_message":
			return diagnostics ~ translateMessage(AgentMessage(role: "custom", content: entry.content,
				customType: entry.customType, display: entry.display, extras: entry.extras),
				entry.id, line, timestamp, lineNumber);
		case "model_change":
			return diagnostics ~ [event(SessionMetadataEvent(model: entry.provider ~ "/" ~ entry.modelId))];
		case "compaction":
			return diagnostics ~ [translateCompaction(entry, line, lineNumber)];
		case "context_edit", "label", "usage", "custom", "session_info", "thinking_level_change":
			return diagnostics;
		default:
			return [TranslatedEvent(makeUnrecognizedEvent("Unknown Pi session entry: " ~ entry.type),
				line, timestamp, lineNumber)];
		}
	}
	return HistoryReplay(&translateLine, &finish);
}

@("Pi journal replay emits a user row without a block completion")
unittest
{
	import cydo.protocol : translatedEventHead;

	auto replay = createHistoryReplay();
	auto events = replay.translateHistoryLine(
		`{"type":"message","id":"user","parentId":null,"timestamp":"2026-12-05T00:00:00Z","message":{"role":"user","content":"Hello"}}`, 2);
	events ~= replay.finishHistoryReplay();
	auto users = 0;
	foreach (ref event; events)
	{
		auto head = translatedEventHead(event.translated);
		assert(head.type != "item/completed");
		if (head.type == "item/started" && head.item_type == "user_message")
			++users;
	}
	assert(users == 1);
}

@("Pi replay emits one final result per prompt across retries and aborts")
unittest
{
	import cydo.protocol : translatedEventHead;
	import std.algorithm.searching : startsWith;
	import std.string : lineSplitter;

	auto replay = createHistoryReplay();
	TurnResultEvent[][] turns;

	void collectResults(TranslatedEvent[] events)
	{
		foreach (ref event; events)
		{
			auto head = translatedEventHead(event.translated);
			if (head.type == "item/started" && head.item_type == "user_message")
				turns ~= cast(TurnResultEvent[]) null;
			if (head.type == "turn/result")
			{
				assert(turns.length > 0, "Replay emitted a result before the first prompt");
				turns[$ - 1] ~= jsonParse!TurnResultEvent(event.translated);
			}
		}
	}

	size_t lineNumber;
	foreach (line; import("pi/retries.jsonl").lineSplitter)
		collectResults(replay.translateHistoryLine(line, cast(int) ++lineNumber));
	collectResults(replay.finishHistoryReplay());

	assert(turns.length == 9);
	foreach (index, results; turns)
		assert(results.length == 1, "Expected one result for prompt " ~ (index + 1).to!string);
	assert(turns[2][0].end_reason == TurnEndReason.interrupted);
	assert(turns[3][0].subtype == "success" && !turns[3][0].is_error);
	assert(turns[4][0].is_error && turns[4][0].errors.length == 1);
	assert(turns[4][0].errors[0].startsWith("429 "));
}

@("Pi replay ignores retry context edits and thinking-level changes")
unittest
{
	import std.string : lineSplitter;

	auto replay = createHistoryReplay();
	size_t lineNumber;
	size_t contextEdits, thinkingChanges;
	foreach (line; import("pi/retries.jsonl").lineSplitter)
	{
		auto events = replay.translateHistoryLine(line, cast(int) ++lineNumber);
		if (lineNumber == 1)
			continue;
		switch (jsonParse!SessionEntry(line).type)
		{
		case "context_edit":
			++contextEdits;
			assert(events.length == 0);
			break;
		case "thinking_level_change":
			++thinkingChanges;
			assert(events.length == 0);
			break;
		default:
			break;
		}
	}
	assert(contextEdits > 0 && thinkingChanges > 0);
}

@("Pi replay links the native read item to its result using the tool call ID")
unittest
{
	import cydo.protocol : translatedEventHead;
	import std.string : lineSplitter;

	auto replay = createHistoryReplay();
	size_t lineNumber;
	ItemStartedEvent[] tools;
	string[] resultIds;
	foreach (line; import("pi/retries.jsonl").lineSplitter)
		foreach (event; replay.translateHistoryLine(line, cast(int) ++lineNumber))
		{
			auto head = translatedEventHead(event.translated);
			if (head.type == "item/started" && head.item_type == "tool_use")
				tools ~= jsonParse!ItemStartedEvent(event.translated);
			if (head.type == "item/result")
				resultIds ~= head.item_id;
		}

	// The capture's read call and its toolResult both use this ID.
	assert(resultIds == ["toolu_mock_00001"]);
	assert(tools.length == 1 && tools[0].name == "read");
	assert(tools[0].item_id == resultIds[0]);
}

@("Pi replays an aborted tool's error before the interrupted turn result")
unittest
{
	import cydo.protocol : translatedEventHead;
	import std.string : lineSplitter;

	auto replay = createHistoryReplay();
	size_t lineNumber;
	TranslatedEvent[] events;
	foreach (line; import("pi/aborted-tool.jsonl").lineSplitter)
		events ~= replay.translateHistoryLine(line, cast(int) ++lineNumber);
	events ~= replay.finishHistoryReplay();

	string[] outcomes;
	foreach (ref event; events)
	{
		switch (translatedEventHead(event.translated).type)
		{
		case "item/result":
			auto result = jsonParse!ItemResultEvent(event.translated);
			assert(result.item_id == "toolu_fixture_8" && result.is_error);
			outcomes ~= "tool error";
			break;
		case "turn/result":
			assert(jsonParse!TurnResultEvent(event.translated).end_reason == TurnEndReason.interrupted);
			outcomes ~= "interrupted";
			break;
		default:
			break;
		}
	}
	assert(outcomes == ["tool error", "interrupted"]);
}

@("Pi settles a deferred provider response in live translation and replay")
unittest
{
	enum assistant = `{"role":"assistant","content":[],"stopReason":"deferred","deferred":{"provider":"faux","api":"faux","modelId":"faux-1","id":"request"}}`;
	auto message = jsonParse!AgentMessage(assistant);
	auto live = turnResult(message.stopReason, message.errorMessage);
	assert(!live.is_error && live.end_reason == TurnEndReason.completed && live.stop_reason == "deferred");

	auto replay = createHistoryReplay();
	auto row = `{"type":"message","id":"deferred","parentId":null,"timestamp":"2026-12-05T00:00:00Z","message":`
		~ assistant ~ "}";
	assert(replay.translateHistoryLine(row, 2).length == 0);
	auto events = replay.finishHistoryReplay();
	assert(events.length == 2);
	assert(events[1].translated == toJson(live));
	assert(replay.finishHistoryReplay().length == 0);
}

@("Pi translates a CyDo MCP call with its canonical tool name and native call ID")
unittest
{
	auto message = AgentMessage(role: "assistant", content: JSONFragment(
		`[{"type":"toolCall","id":"toolu_ask","name":"mcp__cydo__Ask","arguments":{}}]`));
	auto event = translateMessage(message, "assistant", null)[0];
	auto item = jsonParse!ItemStartedEvent(event.translated);
	assert(item.item_id == "toolu_ask");
	assert(item.name == "Ask" && item.tool_server == "cydo" && item.tool_source == "mcp");
}

@("Pi replay reports extra fields on metadata entries and the session header")
unittest
{
	auto replay = createHistoryReplay();
	auto header = `{"type":"session","version":3,"id":"s","cwd":"/work","timestamp":"2026-12-05T00:00:00Z","future":true}`;
	auto entry = `{"type":"model_change","id":"m","timestamp":"2026-12-05T00:00:00Z","provider":"anthropic","modelId":"fixture","future":true}`;
	import cydo.protocol : translatedEventHead;
	auto events = replay.translateHistoryLine(header, 1);
	assert(translatedEventHead(events[0].translated).type == "session/init");
	assert(translatedEventHead(events[1].translated).type == "agent/unrecognized");
	events = replay.translateHistoryLine(entry, 2);
	assert(translatedEventHead(events[0].translated).type == "agent/unrecognized");
	assert(translatedEventHead(events[1].translated).type == "session/metadata");
}
