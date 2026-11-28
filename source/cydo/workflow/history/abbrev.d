module cydo.workflow.history.abbrev;

import std.logger : tracef;

import ae.utils.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;

import cydo.domain.tasks.model : extractEventFromEnvelope, parseRawTaskEnvelope;
import cydo.protocol : translatedEventAs;

/// Fields used to extract message text after the site's outer parse.
package(cydo) mixin template MessageTextFields()
{
	@JSONOptional JSONFragment text, result, content, message, params;
	@JSONOptional bool pending;
	@JSONOptional string delta_type;
}

/// Read the first available message text from the already-parsed event.
package(cydo) string messageText(P)(const ref P event)
{
	static string stringText(JSONFragment value)
	{
		return value.json.length && value.json[0] == '"' ? jsonParse!string(value.json) : null;
	}
	static string blockText(JSONFragment value)
	{
		@JSONPartial static struct Block { string type, text; }
		string text;
		foreach (ref block; jsonParse!(Block[])(value.json))
			if (block.type == "text")
				text ~= block.text;
		return text;
	}

	string text;
	if (!event.pending && (text = stringText(event.text)).length)
		return text;
	if ((text = stringText(event.result)).length)
		return text;
	if (event.delta_type == "text_delta" && (text = stringText(event.content)).length)
		return text;

	JSONFragment wrappedContent;
	if (event.message.json.length && event.message.json[0] == '{')
	{
		@JSONPartial static struct Message { JSONFragment content; }
		wrappedContent = jsonParse!Message(event.message.json).content;
		if (!event.pending && (text = stringText(wrappedContent)).length)
			return text;
	}

	if (event.params.json.length && event.params.json[0] == '{')
	{
		@JSONPartial static struct Params { JSONFragment item; }
		auto item = jsonParse!Params(event.params.json).item;
		if (item.json.length && item.json[0] == '{')
		{
			@JSONPartial static struct Item { JSONFragment text; }
			if ((text = stringText(jsonParse!Item(item.json).text)).length)
				return text;
		}
	}

	if (event.content.json.length && event.content.json[0] == '[')
	{
		try
		{
			if ((text = blockText(event.content)).length)
				return text;
		}
		catch (Exception) {}
	}
	if (wrappedContent.json.length && wrappedContent.json[0] == '[')
	{
		try return blockText(wrappedContent);
		catch (Exception e)
			tracef("messageText: wrapped block parse error: %s", e.msg);
	}
	return "";
}

private string abbreviateText(string text, size_t threshold)
{
	import std.regex : replaceAll;
	import ae.utils.regex : re;

	text = text.replaceAll(re!`\s+`, " ");
	if (text.length <= threshold)
		return text;
	auto keepEach = threshold / 2 - 3;
	return text[0 .. keepEach] ~ " [...] " ~ text[$ - keepEach .. $];
}

/// Build an abbreviated conversation history string from raw history envelope strings.
/// Performs two passes: first counting stats for the header, then building abbreviated
/// entries walking history in reverse.
package(cydo) string buildAbbreviatedHistoryFromStrings(string[] envelopes, string sourcePath = null)
{
	// First pass: classify events and count stats for the header.
	import std.format : format;
	import std.string : strip;

	@JSONPartial static struct HistoryEventHead
	{
		string type;
		@JSONOptional string item_type;
		@JSONOptional JSONFragment tool_result;
		mixin MessageTextFields;
	}
	HistoryEventHead[] history;
	int userMsgCount = 0;
	int toolUseCount = 0;
	foreach (i, envelope; envelopes)
	{
		if (sourcePath !is null && envelope.strip.length == 0)
			continue;

		string event;
		HistoryEventHead head;
		if (sourcePath is null)
		{
			auto view = parseRawTaskEnvelope(envelope);
			if (view.isUnconfirmed)
				continue;
			event = view.event;
			head = translatedEventAs!HistoryEventHead(event);
		}
		else
		{
			try
			{
				event = extractEventFromEnvelope(envelope);
				if (event.length == 0)
					continue;
				head = jsonParse!HistoryEventHead(event);
			}
			catch (Exception e)
				throw new Exception(format!"%s:%d: %s"(sourcePath, i + 1, e.msg));
		}
		history ~= head;
		if (head.type == "item/started" && head.item_type == "user_message")
			userMsgCount++;
		if (head.type == "item/started" && head.item_type == "tool_use")
			toolUseCount++;
	}

	// Second pass: build entries walking history in reverse
	string[] entries;
	size_t totalLen = 0;
	enum maxLen = 2_500;
	enum truncThreshold = 256;

	bool seenAssistantText = false;
	bool turnCollapsed = false;
	// True when the most-recent "A:" entry came from a non-streaming source
	// (turn/result or item/completed) that can be superseded by a later
	// item/delta text_delta event for the same turn.  This prevents spurious
	// "[...]" entries when multiple event types carry the same assistant text:
	//   Claude live:   item/delta (set) -> item/completed (no text) -> turn/result (skip)
	//   Claude history: item/completed (set, no delta follows) -> correct
	//   Codex:         turn/result (set, no delta follows) -> correct
	//   Copilot:       turn/result (set) -> item/completed (replace) -> item/delta (replace)
	bool lastEntryFromNonDelta = false;

	foreach_reverse (ref head; history)
	{
		string entry;

		if (head.type == "item/started" && head.item_type == "user_message")
		{
			auto text = messageText(head);
			if (text.length > 0)
			{
				seenAssistantText = false;
				turnCollapsed = false;
				lastEntryFromNonDelta = false;
				entry = "USER: " ~ abbreviateText(text, truncThreshold);
			}
			else
				continue;
		}
		else if (head.type == "turn/result")
		{
			// turn/result echoes the full assistant response. Used as a fallback source
			// when no item/delta text_delta events are present (e.g. Codex). For Claude
			// and Copilot, item/delta text_delta arrives later in the reverse scan and
			// replaces this entry, so we mark it as supersedable (lastEntryFromNonDelta).
			if (seenAssistantText)
				continue;
			auto text = messageText(head);
			if (text.length == 0)
				continue;
			seenAssistantText = true;
			lastEntryFromNonDelta = true;
			entry = "A: " ~ abbreviateText(text, truncThreshold);
		}
		else if (head.type == "item/completed" ||
		         (head.type == "item/delta" && head.delta_type == "text_delta"))
		{
			auto text = messageText(head);
			if (text.length == 0)
				continue;

			if (!seenAssistantText)
			{
				seenAssistantText = true;
				lastEntryFromNonDelta = head.type == "item/completed";
				entry = "A: " ~ abbreviateText(text, truncThreshold);
			}
			else if (lastEntryFromNonDelta && !turnCollapsed)
			{
				entries[$ - 1] = "A: " ~ abbreviateText(text, truncThreshold);
				lastEntryFromNonDelta = head.type == "item/completed";
				continue;
			}
			else
			{
				if (!turnCollapsed)
				{
					turnCollapsed = true;
					entry = "[...]";
				}
				else
					continue;
			}
		}
		else if ((head.type == "item/started" && head.item_type == "tool_use")
			|| (head.type == "item/result" && head.tool_result.json !is null))
		{
			if (seenAssistantText)
			{
				if (!turnCollapsed)
				{
					turnCollapsed = true;
					lastEntryFromNonDelta = false;
					entry = "[...]";
				}
				else
					continue;
			}
			else
				continue;
		}
		else
			continue;

		totalLen += entry.length;
		if (totalLen > maxLen)
			break;

		entries ~= entry;
	}

	import std.algorithm : reverse;
	entries.reverse();

	enum maxTurns = 4;
	int turnCount = 0;
	size_t sliceFrom = 0;
	foreach_reverse (i, ref e; entries)
	{
		if (e.length > 5 && e[0 .. 5] == "USER:")
		{
			turnCount++;
			if (turnCount <= maxTurns)
				sliceFrom = i;
		}
	}
	if (turnCount > maxTurns)
		entries = entries[sliceFrom .. $];

	import std.conv : to;
	import std.array : join;
	string header = "[Session: " ~ userMsgCount.to!string ~ " user messages, "
		~ toolUseCount.to!string ~ " tool uses]\n\n";

	return header ~ entries.join("\n\n");
}

@("Claude context is excluded from the abbreviated conversation")
unittest
{
	string envelope(string event)
	{
		return `{"sid":1,"timestamp":0,"event":` ~ event ~ `}`;
	}

	enum promptContext = `{"type":"agent/context","anchor_kind":"user_message","text":"prompt hook"}`;
	enum toolContext = `{"type":"agent/context","anchor_kind":"tool_result","text":"tool hook","extras":{"type":"item/started","item_type":"user_message"}}`;
	auto prompt = envelope(`{"type":"item/started","item_type":"user_message","text":"prompt"}`);
	auto reply = envelope(`{"type":"turn/result","result":"reply"}`);
	auto history = buildAbbreviatedHistoryFromStrings([
		prompt, envelope(promptContext), reply, envelope(toolContext),
	]);
	assert(history == buildAbbreviatedHistoryFromStrings([prompt, reply]), history);
}

unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto history = buildAbbreviatedHistoryFromStrings([
		envelope(`{"type":"item/started","item_type":"user_message","text":"hello from user"}`),
	]);

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello from user");
}

unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto history = buildAbbreviatedHistoryFromStrings([
		envelope(`{"type":"turn/result","result":"assistant reply"}`),
	]);

	assert(history == "[Session: 0 user messages, 0 tool uses]\n\nA: assistant reply");
}

unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto history = buildAbbreviatedHistoryFromStrings([
		envelope(`{"type":"item/started","item_type":"user_message","text":"Run the command"}`),
		envelope(`{"type":"item/started","item_type":"tool_use","text":"shell"}`),
		envelope(`{"type":"item/result","tool_result":{"ok":true}}`),
		envelope(`{"type":"turn/result","result":"Command finished."}`),
	]);

	assert(history == "[Session: 1 user messages, 1 tool uses]\n\nUSER: Run the command\n\n[...]\n\nA: Command finished.");
}

unittest
{
	import std.array : replicate;
	import std.algorithm : canFind;

	auto original = ("a" ~ "\n") ~ ("b" ~ " ").replicate(200);
	auto abbreviated = abbreviateText(original, 256);

	assert(abbreviated.canFind(" [...] "));
	assert(abbreviated.length == 257);
	assert(!abbreviated.canFind("\n"));
}

@("Message text decodes fields in priority order and preserves legacy fallbacks")
unittest
{
	@JSONPartial static struct Probe
	{
		mixin MessageTextFields;
	}
	foreach (event, expected; [
		`{"text":"top","result":"later"}`: "top",
		`{"text":"","result":"result"}`: "result",
		`{"content":"delta","delta_type":"text_delta"}`: "delta",
		`{"message":{"content":"wrapped"}}`: "wrapped",
		`{"params":{"item":{"text":"item"}}}`: "item",
		`{"content":[{"type":"text","text":"flat"}]}`: "flat",
		`{"message":{"content":[{"type":"text","text":"wrapped blocks"}]}}`: "wrapped blocks",
		`{}`: "",
		`{"pending":true,"text":"ignore","content":[{"type":"text","text":"blocks"}]}`: "blocks",
		`{"content":"thought","delta_type":"thinking_delta"}`: "",
		`{"content":[[],{"type":"text","text":"ignore"}],"message":{"content":[{"type":"text","text":"fallback"}]}}`: "fallback",
	])
	{
		auto probe = jsonParse!Probe(event);
		assert(messageText(probe) == expected, event);
	}
}

unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"user_message","text":"Run the command"}}`,
		`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"tool_use","text":"shell","input":{"query":"user_message"}}}`,
	]);

	assert(history == "[Session: 1 user messages, 1 tool uses]\n\nUSER: Run the command");
}

unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"item_type":"user_message","text":"hello from user","type":"item\/started"}}`,
	]);

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello from user");
}

unittest
{
	string historyWithResult(string result)
	{
		return buildAbbreviatedHistoryFromStrings([
			`{"tid":1,"ts":0,"event":` ~ result ~ `}`,
			`{"tid":1,"ts":0,"event":{"type":"turn/result","result":"Command finished."}}`,
		]);
	}

	enum header = "[Session: 0 user messages, 0 tool uses]\n\n";
	assert(historyWithResult(`{"tool_result":{"ok":true},"type":"item\/result"}`)
		== header ~ "[...]\n\nA: Command finished.");
	assert(historyWithResult(`{"type":"item/result"}`)
		== header ~ "A: Command finished.");
	assert(historyWithResult(`{"type":"item/result","metadata":{"tool_result":{"ok":true}}}`)
		== header ~ "A: Command finished.");
}

@("Abbreviated history counts and collapses only outer tool starts")
unittest
{
	enum tool = `{"tid":1,"event":{"item_type":"tool_use","type":"item\/started"}}`;
	enum decoy = `{"tid":1,"event":{"item_type":"text","input":{"item_type":"tool_use"},"type":"item/started"}}`;
	enum reply = `{"tid":1,"event":{"result":"reply","type":"turn/result"}}`;
	enum oneTool = "[Session: 0 user messages, 1 tool uses]\n\n";
	enum noTools = "[Session: 0 user messages, 0 tool uses]\n\n";

	assert(buildAbbreviatedHistoryFromStrings([tool]) == oneTool);
	assert(buildAbbreviatedHistoryFromStrings([decoy]) == noTools);
	assert(buildAbbreviatedHistoryFromStrings([tool, reply]) == oneTool ~ "[...]\n\nA: reply");
	assert(buildAbbreviatedHistoryFromStrings([decoy, reply]) == noTools ~ "A: reply");
}

@("Abbreviated history ignores nested text_delta on a non-text delta")
unittest
{
	assert(buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"event":{"text":"observable if misclassified","delta_type":"thinking_delta",`
			~ `"input":{"delta_type":"text_delta"},"type":"item/delta"}}`,
	]) == "[Session: 0 user messages, 0 tool uses]\n\n");
}

@("Abbreviated history recognizes escaped assistant event types")
unittest
{
	enum header = "[Session: 0 user messages, 0 tool uses]\n\n";
	assert(buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"result":"turn reply","type":"turn\/result"}}`,
	]) == header ~ "A: turn reply");
	assert(buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"item_type":"text","text":"completed reply","type":"item\/completed"}}`,
	]) == header ~ "A: completed reply");
	assert(buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"content":"streamed reply","delta_type":"text_delta","type":"item\/delta"}}`,
	]) == header ~ "A: streamed reply");
}

@("Abbreviated history ignores assistant event types in tool inputs")
unittest
{
	enum header = "[Session: 0 user messages, 1 tool uses]\n\n";
	foreach (input; [
		`{"type":"turn/result","result":"nested reply"}`,
		`{"type":"item/completed","item_type":"text","text":"nested reply"}`,
		`{"type":"item/delta","delta_type":"text_delta","content":"nested reply"}`,
	])
	{
		auto envelope = `{"tid":1,"ts":0,"event":{"item_type":"tool_use","text":"tool label","input":`
			~ input ~ `,"type":"item/started"}}`;
		assert(buildAbbreviatedHistoryFromStrings([envelope]) == header);
	}
}

@("Abbreviated live history skips unconfirmed user messages")
unittest
{
	import ae.utils.json : JSONFragment, toJson;
	import cydo.protocol : TaskEventEnvelope, UnconfirmedUserEventEnvelope;

	auto unconfirmed = UnconfirmedUserEventEnvelope(1, JSONFragment(
		`{"type":"item/started","item_type":"user_message","text":"queued"}`), "nonce");
	auto canonical = TaskEventEnvelope(1, 0, JSONFragment(
		`{"type":"item/started","item_type":"user_message","text":"confirmed"}`));
	auto history = buildAbbreviatedHistoryFromStrings([toJson(unconfirmed), toJson(canonical)]);

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: confirmed");
}

@("Abbreviated live history rejects envelopes without a history event")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	assertThrown!AssertError(buildAbbreviatedHistoryFromStrings([`{"tid":1,"ts":0}`]));
}

@("Abbreviated live history rejects a malformed translated event")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	assertThrown!AssertError(buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":[]}}`,
	]));
}

@("replay history reports malformed rows at their physical line")
unittest
{
	import std.algorithm : startsWith;
	import std.exception : collectExceptionMsg;

	enum path = "/replay/context.jsonl";
	foreach (badRow; [
		`{"sid":1,"timestamp":0,`,
		`{"sid":1,"timestamp":0,"event":{"type":"item/started","item_type":[]}}`,
	])
	{
		auto message = collectExceptionMsg(buildAbbreviatedHistoryFromStrings([
			`{"sid":1,"timestamp":0}`,
			" \t",
			badRow,
		], path));
		assert(message.startsWith(path ~ ":3: "), message);
	}
}

@("replay history skips blank lines and valid envelopes without events")
unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"sid":1,"timestamp":0}`,
		"",
		`{"sid":1,"timestamp":0,"event":{"type":"item/started","item_type":"user_message","text":"hello"}}`,
		" \t",
		`{"sid":1,"timestamp":0,"metadata":{"event":{"type":"turn/result","result":"hidden"}}}`,
	], "/replay/context.jsonl");

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello");
}

@("Abbreviated history parses one translated event per live envelope")
unittest
{
	import cydo.protocol : translatedEventParses;
	import cydo.domain.tasks.model : taskEnvelopeParses;
	auto envelopesBefore = taskEnvelopeParses;
	auto before = translatedEventParses;
	auto text = buildAbbreviatedHistoryFromStrings([
		`{"tid":7,"event":{"type":"item/started","item_type":"user_message","text":"hello"}}`,
		`{"tid":7,"event":{"type":"turn/result","result":"reply"}}`,
	]);
	assert(translatedEventParses == before + 2);
	assert(taskEnvelopeParses == envelopesBefore + 2);
	assert(text == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello\n\nA: reply");
}
