module cydo.agent.drivers.claude_context_test;

version (unittest):

import std.algorithm : canFind;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : splitLines, startsWith;

import cydo.agent.drivers.claude : ClaudeCodeAgent, translateLocalCommand;
import cydo.agent.drivers.claude_context : ClaudeContextChains, contextDiagnosticPrefix;
import cydo.agent.drivers.claude_transcript_fixtures : manualCompaction, mirrorCombined, nativeRewind;
import cydo.protocol : TranslatedEvent, parseIso8601Timestamp;

private TranslatedEvent[][] replay(string[] rows)
{
	auto history = (new ClaudeCodeAgent).createHistoryReplay();
	TranslatedEvent[][] batches;
	foreach (i, row; rows)
		batches ~= history.translateHistoryLine(row, cast(int) i + 1);
	batches ~= [history.finishHistoryReplay()];
	return batches;
}

private string field(JSONValue body, string key)
{
	auto value = key in body;
	return value is null ? null : value.str;
}

private JSONValue[] bodies(TranslatedEvent[] events, string type)
{
	JSONValue[] result;
	foreach (event; events)
	{
		auto body = parseJSON(event.translated);
		if (body["type"].str == type)
			result ~= body;
	}
	return result;
}

private TranslatedEvent[] chainEvents(TranslatedEvent[] events)
{
	TranslatedEvent[] result;
	foreach (event; events)
	{
		auto body = parseJSON(event.translated);
		auto type = body["type"].str;
		if (type == "agent/context" ||
			(type == "agent/unrecognized" && body["reason"].str.startsWith(contextDiagnosticPrefix)))
			result ~= event;
	}
	return result;
}

private string uuid(string row)
{
	return parseJSON(row)["uuid"].str;
}

private JSONValue expectRecord(TranslatedEvent[] events, string raw, string ownerKind,
	string ownerId, string anchor = null)
{
	auto row = parseJSON(raw);
	foreach (event; events)
	{
		auto body = parseJSON(event.translated);
		if (body["type"].str != "agent/context" || body["uuid"].str != row["uuid"].str)
			continue;
		assert(body["owner"]["kind"].str == ownerKind, raw);
		assert(body["owner"]["id"].str == ownerId, raw);
		assert(field(body, "setup_anchor") == anchor, raw);
		assert(body["category"] == row["attachment"]["type"], raw);
		assert(event.raw == raw, raw);
		assert(event.ts == parseIso8601Timestamp(row["timestamp"].str), raw);
		if (auto rendered = "rendered" in row)
		{
			assert(body["kind"].str == "model_context", raw);
			JSONValue[] expectedText;
			foreach (block; rendered.array)
			{
				auto content = block["content"];
				if (content.type == JSONType.array)
					foreach (item; content.array)
						expectedText ~= item["text"];
				else
					expectedText ~= content;
			}
			assert(body["model_text"].array == expectedText, raw);
		}
		else
		{
			assert(body["kind"].str == "bookkeeping", raw);
			assert("model_text" !in body, raw);
		}
		return body;
	}
	assert(0, "missing context record: " ~ raw);
}

@("Claude captured context has exactly one record per attachment and all owners are displayed")
unittest
{
	foreach (capture; [mirrorCombined, manualCompaction, nativeRewind])
	{
		auto rows = capture.splitLines();
		string[] expected;
		foreach (raw; rows)
		{
			auto row = parseJSON(raw);
			auto sidechain = "isSidechain" in row;
			if (row["type"].str == "attachment" && (sidechain is null || !sidechain.boolean))
				expected ~= row["uuid"].str;
		}

		bool[string] messages, tools, records;
		JSONValue[] context;
		foreach (batch; replay(rows))
			foreach (event; batch)
			{
				auto body = parseJSON(event.translated);
				switch (body["type"].str)
				{
					case "agent/context": context ~= body; break;
					case "item/started":
						if (field(body, "item_type") == "tool_use")
							tools[body["item_id"].str] = true;
						if (field(body, "item_type") == "user_message")
							goto case "turn/stop";
						break;
					case "turn/stop", "session/compacted", "agent/notice", "agent/command_output":
						if (auto id = field(body, "uuid"))
							messages[id] = true;
						break;
					default: break;
				}
			}
		foreach (body; context)
		{
			auto id = body["uuid"].str;
			assert(expected.canFind(id) && id !in records, body.toString());
			records[id] = true;
			auto owner = body["owner"];
			assert((owner["kind"].str == "tool" ? tools : messages).get(owner["id"].str, false),
				body.toString());
		}
		assert(records.length == expected.length);
	}
}

@("Claude mirror capture routes startup, prompt, tool and queued records")
unittest
{
	auto rows = mirrorCombined.splitLines();
	auto batches = replay(rows);
	auto prompt = uuid(rows[4]);
	assert(batches[2].length == 0 && batches[3].length == 0);
	auto first = batches[4];
	assert(first.length >= 3 && parseJSON(first[$ - 3].translated)["item_type"].str == "user_message");
	assert(uuid(first[$ - 2].translated) == uuid(rows[2]));
	assert(uuid(first[$ - 1].translated) == uuid(rows[3]));
	foreach (i; 2 .. 4)
		expectRecord(first, rows[i], "message", prompt, prompt);
	foreach (i; 5 .. 19)
		if (i != 13) // atis-latch
			expectRecord(batches[i], rows[i], "message", prompt, prompt);
	foreach (i; 30 .. 33)
		expectRecord(batches[i], rows[i], "tool", "toolu_mock_00001");
	foreach (i; [49, 50, 51, 53, 54])
		expectRecord(batches[i], rows[i], "tool", "toolu_mock_00002");
}

@("Claude manual compaction opens a setup epoch through the next real prompt")
unittest
{
	auto rows = manualCompaction.splitLines();
	auto batches = replay(rows);
	auto first = uuid(rows[4]);
	foreach (i; 2 .. 4)
		expectRecord(batches[4], rows[i], "message", first, first);
	foreach (i; 5 .. 15)
		if (i != 10) // atis-latch
			expectRecord(batches[i], rows[i], "message", first, first);

	auto tool = parseJSON(rows[22])["message"]["content"].array[0]["tool_use_id"].str;
	foreach (i; 23 .. 27)
		expectRecord(batches[i], rows[i], "tool", tool);

	enum boundary = "6bba4846-a14c-4df9-bc55-ccabfb88fabf";
	auto compacted = bodies(batches[37], "session/compacted");
	assert(compacted.length == 1 && compacted[0]["uuid"].str == boundary);
	auto output = uuid(rows[41]);
	assert(output == "795af0ed-6de6-4a64-a46d-b1c785197c2c");
	foreach (i; 42 .. 47)
		expectRecord(batches[i], rows[i], "message", output, boundary);
	assert(expectRecord(batches[42], rows[42], "message", output, boundary)["model_text"].array.length == 2);
	foreach (i; 50 .. 57)
		expectRecord(batches[i], rows[i], "message", uuid(rows[49]), boundary);
	expectRecord(batches[64], rows[64], "message", parseJSON(rows[63])["message"]["id"].str);
}

@("Claude retained rewind snapshot belongs to the kept assistant reply")
unittest
{
	auto rows = nativeRewind.splitLines();
	// The fixture's snapshot and parent are lines 19 and 18, respectively.
	auto parent = parseJSON(rows[17]);
	assert(parseJSON(rows[18])["parentUuid"] == parent["uuid"]);
	assert(expectRecord(replay(rows)[18], rows[18], "message", parent["message"]["id"].str)
		["kind"].str == "bookkeeping");
}

private enum timestamp = "2026-11-25T15:44:35.537Z";

private string attachment(string id, string parent, string payload, string rendered = "")
{
	return format(`{"type":"attachment","uuid":"%s","parentUuid":"%s","timestamp":"%s","attachment":%s%s}`,
		id, parent, timestamp, payload, rendered.length ? `,"rendered":` ~ rendered : "");
}

private string prompt(string id, string parent)
{
	return format(`{"type":"user","uuid":"%s","parentUuid":"%s","timestamp":"%s","message":{"content":"prompt"}}`,
		id, parent, timestamp);
}

private enum reply = `{"type":"assistant","uuid":"reply","parentUuid":"summary-record","timestamp":"`
	~ timestamp ~ `","message":{"id":"assistant-id","content":[{"type":"text","text":"reply"}]}}`;

@("Claude auto-compaction keeps boundary and summary records in one setup epoch")
unittest
{
	string[] rows = [
		`{"type":"system","subtype":"compact_boundary","uuid":"boundary","timestamp":"` ~ timestamp ~ `"}`,
		attachment("date", "boundary", `{"type":"date"}`),
		attachment("instructions", "date", `{"type":"instructions"}`),
		attachment("session-context", "instructions", `{"type":"session_context"}`),
		`{"type":"user","uuid":"summary","parentUuid":"session-context","timestamp":"` ~ timestamp
			~ `","isCompactSummary":true,"message":{"content":"summary"}}`,
		attachment("summary-record", "summary", `{"type":"file"}`),
		reply,
		prompt("later", "reply"),
		attachment("tokens", "later", `{"type":"total_tokens_reminder"}`),
	];
	auto batches = replay(rows);
	foreach (i; 1 .. 4)
		expectRecord(batches[i], rows[i], "message", "boundary", "boundary");
	expectRecord(batches[5], rows[5], "message", "summary", "boundary");
	expectRecord(batches[8], rows[8], "message", "later");
}

@("Claude defers unknown ancestry and resumed hooks until a real prompt")
unittest
{
	auto unknown = attachment("unknown", "unseen", `{"type":"date"}`);
	enum resume = `{"type":"attachment","uuid":"resume","parentUuid":null,"timestamp":"` ~ timestamp
		~ `","attachment":{"type":"hook_additional_context"},"rendered":[{"content":"resumed"}]}`;
	auto orphan = attachment("orphan", "never-seen", `{"type":"date"}`);
	auto batches = replay([unknown, prompt("first", "unknown"), reply, resume, prompt("next", "resume"), orphan]);
	assert(batches[0].length == 0);
	expectRecord(batches[1], unknown, "message", "first", "first");
	assert(batches[3].length == 0);
	expectRecord(batches[4], resume, "message", "next");
	assert(batches[5].length == 0 && batches[6].length == 0);
}

@("Claude local command attachments belong to the command output UUID")
unittest
{
	enum command = `{"type":"system","subtype":"local_command","uuid":"usage","timestamp":"` ~ timestamp
		~ `","content":"<local-command-stdout>Usage report</local-command-stdout>","commandRun":{"command":"usage","args":""}}`;
	auto row = attachment("usage-context", "usage", `{"type":"date"}`);
	auto batches = replay([command, row]);
	auto output = bodies(batches[0], "agent/command_output");
	assert(output.length == 1 && output[0]["uuid"].str == "usage");
	assert(parseJSON(translateLocalCommand(command)) == output[0]);
	expectRecord(batches[1], row, "message", "usage", "usage");
}

@("Claude reports malformed attachment records as unrecognized")
unittest
{
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
	import std.exception : assertThrown, collectException;

	enum base = `"type":"attachment","uuid":"bad","timestamp":"` ~ timestamp ~ `"`;
	foreach (raw; [
		`{"type":"attachment","timestamp":"` ~ timestamp ~ `","attachment":{"type":"date"}}`,
		`{"type":"attachment","uuid":"bad","attachment":{"type":"date"}}`,
		"{" ~ base ~ `,"parentUuid":42,"attachment":{"type":"date"}}`,
		"{" ~ base ~ `,"subtype":null,"attachment":{"type":"date"}}`,
		"{" ~ base ~ `,"isSidechain":null,"attachment":{"type":"date"}}`,
		`{"type":"attachment","uuid":null,"timestamp":"` ~ timestamp ~ `","attachment":{"type":"date"}}`,
		`{"type":"attachment","uuid":"bad","timestamp":null,"attachment":{"type":"date"}}`,
		attachment("bad", "first", `{"type":"queued_command","source_uuid":null}`),
		attachment("bad", "first", `{"type":"date"}`, "null"),
		attachment("bad", "first", `{"type":"date"}`, `[{"content":null}]`),
		attachment("bad", "first", `{"type":"date"}`, "{}"),
		attachment("bad", "first", `{"type":"date"}`, "[]"),
		attachment("bad", "first", `{"type":"date"}`, "[{}]"),
		attachment("bad", "first", `{"type":"date"}`, `[{"content":42}]`),
	])
	{
		auto first = prompt("first", "");
		auto batch = chainEvents(replay([first, raw])[1]);
		assert(batch.length == 1 && bodies(batch, "agent/unrecognized").length == 1, raw);
		ClaudeContextChains chain;
		auto parsed = ClaudeCodeAgent.parseHistoryRow(first);
		chain.observe(first, parsed, 1);
		parsed = ClaudeCodeAgent.parseHistoryRow(raw);
		assert(chain.translate(raw, parsed, 2) == batch, raw);
	}
	enum undecodable = "{" ~ base ~ `,"isMeta":[],"attachment":{"type":"date"}}`;
	auto error = collectException!ClaudeHistoryError(replay([prompt("first", ""), undecodable]));
	assert(error !is null && error.field == "isMeta" && error.physicalLine == 2);
	ClaudeContextChains live;
	auto first = prompt("first", "");
	auto firstRow = ClaudeCodeAgent.parseHistoryRow(first);
	live.observe(first, firstRow, 1);
	auto undecodableRow = ClaudeCodeAgent.parseHistoryRow(undecodable);
	auto diagnostic = chainEvents(live.translate(undecodable, undecodableRow, 2));
	assert(diagnostic.length == 1 && bodies(diagnostic, "agent/unrecognized").length == 1);

	foreach (raw; [
		"{" ~ base ~ `,"attachment":[]}`,
		"{" ~ base ~ `,"attachment":{"type":42}}`,
		"{" ~ base ~ `,"attachment":{"type":null}}`,
		"{" ~ base ~ `,"attachment":null}`,
	])
		assertThrown(replay([raw]), raw);
}

@("Claude hook failures keep their notices alongside the context record")
unittest
{
	foreach (testCase; [
		[`"type":"hook_non_blocking_error","exitCode":2,"stdout":"out","stderr":"err"`,
			"PostToolUse failed (exit code 2)", "error", "out", "err", ""],
		[`"type":"hook_blocking_error","blockingError":{"blockingError":"blocked"}`,
			"PostToolUse failed", "error", "", "", "blocked"],
		[`"type":"hook_error_during_execution","content":"execution error"`,
			"PostToolUse failed", "error", "", "", "execution error"],
		[`"type":"hook_cancelled"`, "PostToolUse cancelled", "warning", "", "", ""],
	])
	{
		auto row = attachment("hook", "first", `{"hookName":"PostToolUse","hookEvent":"PostToolUse",`
			~ testCase[0] ~ "}");
		auto batch = replay([prompt("first", ""), row])[1];
		assert(batch.length == 2);
		auto notices = bodies(batch, "agent/notice");
		assert(notices.length == 1);
		assert(notices[0]["subject"].str == testCase[1]);
		assert(notices[0]["severity"].str == testCase[2]);
		foreach (i, key; ["stdout", "stderr", "output"])
			assert(field(notices[0], key) == testCase[3 + i], row);
		expectRecord(batch, row, "message", "first", "first");
	}
	auto row = attachment("hook", "first", `{"type":"hook_system_message"}`, `[{"content":"hook message"}]`);
	expectRecord(replay([prompt("first", ""), row])[1], row, "message", "first", "first");
}

@("Claude observed prefix and replay agree at every capture split")
unittest
{
	foreach (capture; [mirrorCombined, manualCompaction, nativeRewind])
	{
		auto rows = capture.splitLines();
		auto batches = replay(rows);
		foreach (split; 0 .. rows.length + 1)
		{
			ClaudeContextChains chain;
			foreach (i, raw; rows[0 .. split])
			{
				auto row = ClaudeCodeAgent.parseHistoryRow(raw);
				chain.observe(raw, row, cast(int) i + 1);
			}
			foreach (i; split .. rows.length)
			{
				auto row = ClaudeCodeAgent.parseHistoryRow(rows[i]);
				auto actual = chain.translate(rows[i], row, cast(int) i + 1);
				TranslatedEvent[] expected;
				foreach (event; batches[i])
					if (parseJSON(event.translated)["type"].str == "agent/context")
						expected ~= event;
				assert(actual == expected, format("split %s, line %s", split, i + 1));
			}
		}
	}
}

@("Claude replay fails fast on malformed hook notices while live retains context")
unittest
{
	import std.exception : assertThrown;

	foreach (payload; [
		`{"type":"hook_non_blocking_error","hookName":"UserPromptSubmit","hookEvent":"UserPromptSubmit","exitCode":"invalid"}`,
		`{"type":"hook_blocking_error","hookName":"UserPromptSubmit","hookEvent":"UserPromptSubmit","blockingError":"hook failed"}`,
		`{"type":"hook_error_during_execution","hookName":"UserPromptSubmit","hookEvent":"UserPromptSubmit","content":[]}`,
		`{"type":"hook_cancelled","hookEvent":"UserPromptSubmit"}`,
		`{"type":"hook_cancelled","hookName":null,"hookEvent":"UserPromptSubmit"}`,
	])
	{
		auto hook = attachment("hook", "first", payload, `[{"content":"added context"}]`);
		auto child = attachment("child", "hook", `{"type":"date"}`);
		auto rows = [prompt("first", ""), hook, child];
		assertThrown(replay(rows), hook);
		foreach (split; 0 .. rows.length + 1)
		{
			ClaudeContextChains chain;
			foreach (i, raw; rows)
			{
				auto row = ClaudeCodeAgent.parseHistoryRow(raw);
				if (i < split)
					chain.observe(raw, row, cast(int) i + 1);
				else
				{
					auto events = chain.translate(raw, row, cast(int) i + 1);
					if (i > 0)
					{
						assert(events.length == 1);
						expectRecord(events, raw, "message", "first", "first");
					}
				}
			}
		}
	}
}

@("Claude context inherits through rows without a displayed owner")
unittest
{
	foreach (hidden; [
		`{"type":"assistant","uuid":"hidden","parentUuid":"first","message":{"id":"empty","content":[]}}`,
		`{"type":"user","uuid":"hidden","parentUuid":"first","message":{"content":[{"type":"unsupported"}]}}`,
		`{"type":"user","uuid":"hidden","parentUuid":"first","isMeta":true,"message":{"content":"<local-command-caveat>x"}}`,
		`{"type":"system","subtype":"local_command","uuid":"hidden","parentUuid":"first","content":"no output wrapper"}`,
	])
	{
		auto child = attachment("child", "hidden", `{"type":"date"}`);
		auto rows = [prompt("first", ""), hidden, child];
		auto batches = replay(rows);
		expectRecord(batches[2], child, "message", "first", "first");
		ClaudeContextChains chain;
		foreach (i, raw; rows[0 .. 2])
		{
			auto parsed = ClaudeCodeAgent.parseHistoryRow(raw);
			chain.observe(raw, parsed, cast(int) i + 1);
		}
		auto parsed = ClaudeCodeAgent.parseHistoryRow(child);
		assert(bodies(chain.translate(child, parsed, 3), "agent/context")
			== bodies(batches[2], "agent/context"));
	}
}

private enum mixedResult = `{"type":"user","uuid":"mixed","message":{"content":[{"type":"text","text":"user prose"},{"type":"tool_result","tool_use_id":"tool","content":"result"}]}}`;

@("Claude replay treats a mixed user row as one tool result for context")
unittest
{
	import std.exception : assertThrown;

	auto deferred = attachment("startup", "", `{"type":"date"}`);
	auto child = attachment("child", "mixed", `{"type":"date"}`);
	auto next = prompt("next", "child");
	auto rows = [deferred, mixedResult, child, next];
	auto batches = replay(rows);
	assert(bodies(batches[1], "item/result").length == 1);
	assert(bodies(batches[1], "item/started").length == 1);
	assert(bodies(batches[1], "agent/context").length == 0);
	expectRecord(batches[2], child, "tool", "tool");
	expectRecord(batches[3], deferred, "message", "next");
	ClaudeContextChains chain;
	foreach (i, raw; rows)
	{
		auto row = ClaudeCodeAgent.parseHistoryRow(raw);
		assert(bodies(chain.translate(raw, row, cast(int) i + 1), "agent/context")
			== bodies(batches[i], "agent/context"));
	}
	foreach (ids; [[`"first"`, `"second"`], ["42", `"second"`], [`"first"`, "42"]])
		foreach (metadata; ["", `"isCompactSummary":null,`])
		{
			auto raw = `{"type":"user","uuid":"multiple",` ~ metadata
				~ `"message":{"content":[{"type":"tool_result","tool_use_id":` ~ ids[0]
				~ `},{"type":"tool_result","tool_use_id":` ~ ids[1] ~ `}]}}`;
			assertThrown(replay([raw]), raw);
			auto parsed = ClaudeCodeAgent.parseHistoryRow(raw);
			ClaudeContextChains rejected;
			assertThrown(rejected.translate(raw, parsed, 1), raw);
		}
}

@("Claude rejects multiple tool results even when their fields fail to decode")
unittest
{
	import std.exception : collectException;

	enum good = `{"type":"tool_result","tool_use_id":"valid","content":"ok"}`;
	foreach (bad; [
		`{"type":"tool_result"}`,
		`{"type":"tool_result","tool_use_id":null}`,
		`{"type":"tool_result","tool_use_id":42}`,
		`{"type":"tool_result","tool_use_id":{}}`,
		`{"type":"tool_result","tool_use_id":[]}`,
		`{"type":"tool_result","tool_use_id":"bad","is_error":[]}`,
		`{"type":"tool_result","tool_use_id":"bad","source":[]}`,
	])
	foreach (pair; [good ~ "," ~ bad, bad ~ "," ~ good, bad ~ "," ~ bad])
	{
		auto raw = `{"type":"user","uuid":"row","message":{"content":[` ~ pair ~ `]}}`;
		enum expected = "Claude tool result row must contain at most one tool result";
		auto parsed = ClaudeCodeAgent.parseHistoryRow(raw);
		ClaudeContextChains translated, observed;
		foreach (error; [
			collectException(replay([raw])),
			collectException(translated.translate(raw, parsed, 1)),
			collectException(observed.observe(raw, parsed, 1)),
		])
			assert(error !is null && error.msg == expected, raw);
	}
}

@("Claude context uses the last tool result identifier when all occurrences are strings")
unittest
{
	enum hook = `{"type":"attachment","uuid":"child","parentUuid":"result","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	foreach (ids; [
		[`"first"`, `"last"`],
		["42", `"last"`],
		[`"first"`, "42"],
	])
	{
		auto result = `{"type":"user","uuid":"result","message":{"content":[{"type":"tool_result","tool_use_id":`
			~ ids[0] ~ `,"tool_use_id":` ~ ids[1] ~ `}]}}`;
		auto batches = replay([result, hook, prompt("next", "")]);
		if (ids.canFind("42"))
		{
			assert(!bodies(batches[1], "agent/context").length);
			expectRecord(batches[2], hook, "message", "next", "next");
		}
		else
			expectRecord(batches[1], hook, "tool", "last");
	}
}

@("Claude ownerless rows leave the startup and post-compaction setup epochs open")
unittest
{
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
	import std.exception : collectException;


	enum brokenPrompt = `{"type":"user","uuid":"broken","pending":[],"message":{"content":"not displayed"}}`;
	enum numericReply = `{"type":"assistant","uuid":"broken","message":{"id":42,"content":[{"type":"text","text":"still displayed"}]}}`;
	enum boundary = `{"type":"system","subtype":"compact_boundary","uuid":"boundary"}`;
	foreach (hidden; [
		brokenPrompt,
		`{"type":"user","uuid":"broken","isCompactSummary":null,"message":{"content":"still displayed"}}`,
		numericReply,
		`{"type":"assistant","uuid":"broken","message":{"id":"empty","content":[]}}`,
		`{"type":"user","uuid":"broken","message":{"content":[{"type":"text","text":"prose"},{"type":null}]}}`,
		`{"type":"user","uuid":null,"message":{"content":"no identity"}}`,
		`{"type":"system","subtype":null,"uuid":"broken","content":"no subtype"}`,
	])
		foreach (compacted; [false, true])
		{
			auto startup = attachment("startup", "", `{"type":"date"}`);
			auto next = prompt("next", "");
			auto rows = (compacted ? [boundary] : []) ~ [startup, hidden, next];
			auto displayRows = rows;
			if (hidden == numericReply)
			{
				auto error = collectException!ClaudeHistoryError(replay(rows));
				assert(error !is null && error.field == "message.id" && error.physicalLine == rows.length - 1);
				displayRows = rows.dup;
				displayRows[$ - 2] = `{"type":"progress"}`;
			}
			auto batches = replay(displayRows);
			auto anchor = compacted ? "boundary" : "next";
			auto records = bodies(batches[rows.length - 1], "agent/context");
			assert(records.length == 1 && field(records[0], "setup_anchor") == anchor,
				format("expected setup anchor %s after %s, got %s", anchor, hidden, records));
			expectRecord(batches[rows.length - 1], startup, "message", "next", anchor);
			ClaudeContextChains chain;
			foreach (i, raw; rows)
			{
				auto parsed = ClaudeCodeAgent.parseHistoryRow(raw);
				auto events = chain.translate(raw, parsed, cast(int) i + 1);
				assert(bodies(events, "agent/context") == bodies(batches[i], "agent/context"), hidden);
			}
		}
}

@("Claude validates compact summary metadata without changing canonical prompt projection")
unittest
{
	enum ordinary = `{"type":"user","uuid":"prompt","message":{"content":"prompt"}}`;
	auto base = replay([ordinary])[0];
	assert(bodies(base, "item/started").length == 1);
	foreach (summary; ["null", "[]", "42", `"true"`])
	{
		auto raw = ordinary[0 .. $ - 1] ~ `,"isCompactSummary":` ~ summary ~ "}";
		auto parsed = ClaudeCodeAgent.parseHistoryRow(raw);
		assert(parsed.kind == ClaudeCodeAgent.HistoryRowKind.prompt);
		assert(parsed.uuid == "prompt");
		assert(bodies(replay([raw])[0], "item/started") == bodies(base, "item/started"), raw);
		ClaudeContextChains chain;
		auto live = chain.translate(raw, parsed, 1);
		assert(live.length == 0, raw);
		assert(replay([raw])[0].length == base.length, raw);
	}
}

@("Claude rejects malformed owner rows atomically on replay and live")
unittest
{
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
	import std.exception : collectException;

	enum undecodable = `{"type":"assistant","uuid":"hidden","parentUuid":"first","message":{"id":{},"content":[{"type":"text","text":"hidden"}]}}`;
	foreach (raw; [
		`{"type":"assistant","uuid":"hidden","parentUuid":"first","message":{"id":"missing","content":[{"type":{}}]}}`,
		undecodable,
		`{"type":"system","subtype":"compact_boundary","uuid":"hidden","parentUuid":"first","compact_metadata":{"pre_tokens":"bad"}}`,
		`{"type":"user","uuid":"hidden","parentUuid":"first","message":{"content":[{"type":"tool_result","tool_use_id":null}]}}`,
		`{"type":"user","uuid":"hidden","parentUuid":"first","message":{"content":[{"type":"tool_result","tool_use_id":42}]}}`,
		`{"type":"user","uuid":"hidden","parentUuid":"first","message":{"content":[{"type":"tool_result","tool_use_id":{}}]}}`,
	])
	{
		auto child = attachment("child", "hidden", `{"type":"date"}`);
		auto rows = [prompt("first", ""), raw, child, prompt("next", "")];
		auto displayRows = rows;
		if (raw == undecodable)
		{
			auto error = collectException!ClaudeHistoryError(replay(rows));
			assert(error !is null && error.field == "message.id" && error.physicalLine == 2);
			displayRows = rows.dup;
			displayRows[1] = `{"type":"progress"}`;
		}
		auto batches = replay(displayRows);
		assert(chainEvents(batches[1]).length == 0, raw);
		assert(bodies(batches[2], "agent/context").length == 0, raw);
		expectRecord(batches[3], child, "message", "next");
		foreach (split; 0 .. rows.length + 1)
		{
			ClaudeContextChains chain;
			foreach (i, line; rows)
			{
				auto parsed = ClaudeCodeAgent.parseHistoryRow(line);
				if (i < split)
					chain.observe(line, parsed, cast(int) i + 1);
				else
				{
					auto live = chain.translate(line, parsed, cast(int) i + 1);
					assert(chainEvents(live) == chainEvents(batches[i]), line);
				}
			}
		}
	}
}

@("Claude display failures propagate on replay and leave context ownership unset")
unittest
{
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
	import std.exception : assertThrown;

	enum invalidTimestamp = `{"type":"user","uuid":"hidden","parentUuid":"first","timestamp":"now","message":{"content":"visible"}}`;
	enum invalidLevel = `{"type":"system","subtype":"informational","uuid":"hidden","parentUuid":"first","level":false,"content":"notice"}`;
	enum missingId = `{"type":"assistant","uuid":"broken","message":{"id":null,"content":[{"type":"text","text":"hidden"}]}}`;
	assertThrown(replay([invalidTimestamp]));
	assertThrown(replay([invalidLevel]));
	enum boundary = `{"type":"system","subtype":"compact_boundary","uuid":"boundary"}`;
	foreach (prefix; [[], [boundary]])
		assertThrown!ClaudeHistoryError(replay(prefix ~ [attachment("startup", "", `{"type":"date"}`), missingId]));

	foreach (raw; [invalidTimestamp, invalidLevel, missingId])
	{
		auto parsed = ClaudeCodeAgent.parseHistoryRow(raw);
		auto child = attachment("child", parsed.uuid, `{"type":"date"}`);
		auto rows = [prompt("first", ""), raw, child, prompt("next", "")];
		ClaudeContextChains chain;
		foreach (i, line; rows)
		{
			auto row = ClaudeCodeAgent.parseHistoryRow(line);
			auto live = chain.translate(line, row, cast(int) i + 1);
			if (i < rows.length - 1)
				assert(live.length == 0, line);
			else
				expectRecord(live, child, "message", "next");
		}
	}
}

@("Claude context classifies transcript field types atomically at every split")
unittest
{
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
	import std.datetime.stopwatch : StopWatch, AutoStart;
	import std.exception : assertThrown, collectException, enforce;
	import std.digest.sha : SHA256;
	import std.digest : toHexString, LetterCase;
	import std.array : join;
	import std.json : JSONType;
	import std.stdio : stderr;
	import std.string : split;

	auto timer = StopWatch(AutoStart.yes);

	auto startup = parseJSON(attachment("startup", "", `{"type":"date"}`));
	startup.object.remove("parentUuid");
	auto rows = [startup.toString(), prompt("first", ""), "",
		attachment("child", "subject", `{"type":"date"}`), prompt("next", "")];
	auto omitted = (new ClaudeCodeAgent).createHistoryReplay();
	omitted.translateHistoryLine(rows[0], 1);
	omitted.translateHistoryLine(rows[1], 2);
	auto withoutChild = chainEvents(omitted.translateHistoryLine(rows[3], 4));
	auto withoutNext = chainEvents(omitted.translateHistoryLine(rows[4], 5));

	// Each field lists the leading tokens of its allowed JSON types.
	string[2][] fields = [
		["type", "\""], ["uuid", "\""], ["parentUuid", "\"n"], ["timestamp", "\""],
		["subtype", "\""], ["isSidechain", "t"], ["isMeta", "t"], ["isCompactSummary", "t"],
		["isApiErrorMessage", "t"], ["is_api_error_message", "t"], ["joinedApiReply", "t"],
		["apiBlockIndex", "4"], ["parent_tool_use_id", "\"n"], ["operation", "\""],
		["message", "{"], ["message.id", "\""], ["message.content", "\"["],
		["attachment", "{"], ["attachment.type", "\""], ["attachment.source_uuid", "\""],
		["rendered", "["], ["rendered[].content", "\""], ["message.content[]", "{"],
		["message.content[].type", "\""], ["message.content[].tool_use_id", "\""],
		["isSteering", ""], ["isReplay", ""], ["pending", ""],
		["attachment.hookName", ""], ["compactMetadata.trigger", ""], ["text", ""],
	];
	string[2][] subjects = [
		["attachment", `"type":"attachment","attachment":{"type":"date"}`],
		["rendered", `"type":"attachment","attachment":{"type":"date"},"rendered":[{"content":"context"}]`],
		["queued", `"type":"attachment","attachment":{"type":"queued_command","source_uuid":"source"}`],
		["hook", `"type":"attachment","attachment":{"type":"hook_cancelled","hookName":"UserPromptSubmit","hookEvent":"UserPromptSubmit"}`],
		["string-prompt", `"type":"user","message":{"content":"prompt"}`],
		["array-prompt", `"type":"user","message":{"content":[{"type":"text","text":"prompt"}]}`],
		["tool-result", `"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tool","content":"output"}]}`],
		["meta", `"type":"user","isMeta":true,"message":{"content":"meta"}`],
		["summary", `"type":"user","isCompactSummary":true,"message":{"content":"summary"}`],
		["stdout", `"type":"user","message":{"content":"<local-command-stdout>output</local-command-stdout>"}`],
		["assistant", `"type":"assistant","apiBlockIndex":0,"message":{"id":"assistant-id","content":[{"type":"text","text":"reply"}]}`],
		["tool-use", `"type":"assistant","message":{"id":"assistant-id","content":[{"type":"tool_use","id":"tool","name":"Read","input":{}}]}`],
		["boundary", `"type":"system","subtype":"compact_boundary","compactMetadata":{"trigger":"manual","preTokens":15}`],
		["informational", `"type":"system","subtype":"informational","content":"notice","level":"info"`],
		["local-command", `"type":"system","subtype":"local_command","content":"<local-command-stdout>output</local-command-stdout>"`],
		["queue", `"type":"queue-operation","operation":"enqueue"`],
	];

	// SHA-256 of the display payloads on 94ec016a1, with null strings written
	// as "" and the undecodable classification cases excluded. Context events
	// are excluded below.
	auto baseDisplays = [
		"attachment": "ed986130399acfb282993eb256dac52178340d27c7f5b1450967989b61b5a238",
		"rendered": "d8b9fe88c66aed597cceb1661d12defa927ded8603b4199781d3adedd103d403",
		"queued": "f1e0efd18ea5088ec77e400f5f3facc01613c6bf46194ede27178d5df13a07b2",
		"hook": "8a0eb58b245ca914275e8d059bdbc0043758cedf346a24f8d50bb7366c9da8af",
		"string-prompt": "38a214497767ffa9b12e91d1f574f9bd3b00ba69aee0da4005209331e6d3dec8",
		"array-prompt": "4e53941408816f8bc8423216d12e1a4818c18cb52e10fb7783f5779a91438cf5",
		"tool-result": "4031afa75c5af268db1c5ee3c64ec3a1158c266bccea2e2364ac4b0116c5bc96",
		"meta": "84b584d777f411c54d80e54484e5b8be9ae2cb2195584bec1e7dbb68f5304a66",
		"summary": "e8377e927c3264506a33587725ecd3850cf4b98e1f20303fcbd3c12edfab8e5e",
		"stdout": "b1f6abf9711f3f3c448ffc7f4ce573300e362004341deffa357cfd060e22b774",
		"assistant": "336c9431ae5ef6e83c39b5770d1533747a7b93cdb122bb55c2c633f9b36955a2",
		"tool-use": "6c5f41c1b48ce11caccb009151550e5b1eaf26d0fe3e0c7c2aeefce66417ee3a",
		"boundary": "4d90c957497eb3ac0f6893ea31a13577e5b6fa6fc020d8b8091571d0f73ea770",
		"informational": "f1c3347ba6072d66b1f53fdee55084bf340f2ac1a55d17225d98804cef87a3e0",
		"local-command": "76bb810b4dc2f208c4ed8edc38357f56086109addd267eb5a846afcf05dc3ca6",
		"queue": "67b5ee024607b12083b0e01b8eb760af2fd96347d3666ab63f1363800056a646",
	];

	size_t cases, failures;
	SHA256[string] displays;
	foreach (subject; subjects)
	{
		SHA256 hash;
		hash.start();
		displays[subject[0]] = hash;
	}

	foreach (subject; subjects)
	foreach (spec; fields)
	foreach (token; ["null", "true", "42", `"s"`, `"true"`, `"42"`, "{}", "[]", "2147483648"])
	{
		// This integer token is valid lexically but fails the canonical int decode.
		if (token == "2147483648" ? spec[0] != "apiBlockIndex" : spec[1].canFind(token[0]))
			continue;
		auto value = parseJSON(token);
		auto row = parseJSON(`{"uuid":"subject","parentUuid":"first","timestamp":"` ~ timestamp ~ `",` ~ subject[1] ~ "}");
		auto path = spec[0].split(".");
		if (spec[0] == "rendered[].content")
			row["rendered"] = parseJSON("[{\"content\":" ~ token ~ "}]");
		else if (spec[0].startsWith("message.content[]"))
		{
			if (row["type"].str != "user")
				continue;
			if ("message" !in row)
				row["message"] = parseJSON("{}");
			switch (spec[0])
			{
				case "message.content[]":
					row["message"]["content"] = parseJSON("[" ~ token ~ "]");
					break;
				case "message.content[].type":
					row["message"]["content"] = parseJSON("[{\"type\":" ~ token ~ "}]");
					break;
				case "message.content[].tool_use_id":
					row["message"]["content"] = parseJSON("[{\"type\":\"tool_result\",\"tool_use_id\":" ~ token ~ "}]");
					break;
				default: assert(0);
			}
		}
		else if (spec[0] == "text")
		{
			auto message = "message" in row;
			if (message is null || (*message)["content"].type != JSONType.array ||
				(*message)["content"][0]["type"].str != "text")
				continue;
			row["message"]["content"][0]["text"] = value;
		}
		else if (path.length == 2)
		{
			if (path[0] !in row)
				row[path[0]] = parseJSON("{}");
			row[path[0]][path[1]] = value;
		}
		else
			row[path[0]] = value;

		++cases;
		rows[2] = row.toString();
		auto subjectRow = ClaudeCodeAgent.parseHistoryRow(rows[2]);
		if (subjectRow.classificationError.length)
		{
			auto error = collectException!ClaudeHistoryError(replay(rows));
			assert(error !is null && error.field == subjectRow.classificationErrorField, rows[2]);
			continue;
		}
		auto hash = &displays[subject[0]];
		hash.put(cast(const(ubyte)[]) rows[2]);
		scope (exit) hash.put(cast(const(ubyte)[]) "\n");
		// The base attachment projector throws on malformed payloads and hook names.
		if (row["type"].type == JSONType.string && row["type"].str == "attachment" &&
			(spec[0] == "attachment" || spec[0] == "attachment.type" ||
			 (subject[0] == "hook" && spec[0] == "attachment.hookName" && value.type != JSONType.string)))
		{
			assertThrown(replay(rows), rows[2]);
			continue;
		}
		if ((subject[0] == "assistant" || subject[0] == "tool-use")
			&& spec[0] == "message.id" && token == "null")
		{
			assertThrown!ClaudeHistoryError(replay(rows), rows[2]);
			continue;
		}
		string[] errors;
		try
		{
			auto expected = replay(rows);
			auto subjectChain = chainEvents(expected[2]);
			foreach (event; expected.join())
			{
				if (event.raw != rows[2])
					continue;
				auto body = parseJSON(event.translated);
				auto type = body["type"].str;
				if (type == "agent/context" ||
					(type == "agent/unrecognized" && body["reason"].str.startsWith(contextDiagnosticPrefix)))
					continue;
				// These three protocol events gained native UUIDs for context ownership.
				if (type == "session/compacted" || type == "agent/command_output" ||
					(type == "agent/notice" && subject[0] == "informational"))
					body.object.remove("uuid");
				// Recovery metadata does not change the displayed event.
				if (type == "item/started")
					body.object.remove("local_command_recovery");
				// Exclude the compact-summary badge from the base projection.
				if (type == "item/started" && subject[0] == "summary")
					if (auto badge = "isCompactSummary" in body.object)
					{
						assert(badge.boolean);
						body.object.remove("isCompactSummary");
					}
				hash.put(cast(const(ubyte)[]) body.toString());
			}
			if (spec[1].length)
			{
				if (row["type"].type == JSONType.string && row["type"].str == "attachment")
				{
					if (subjectChain.length != 1 || !bodies(subjectChain, "agent/unrecognized").length)
						errors ~= "P2 replay diagnostic";
				}
				else if (subjectChain.length)
					errors ~= "P2 rejected non-attachment emitted context";
				if (chainEvents(expected[3]) != withoutChild || chainEvents(expected[4]) != withoutNext)
					errors ~= "P2 replay state";
			}
			else
			{
				string owner, kind = "message";
				foreach (event; expected[2])
				{
					auto body = parseJSON(event.translated);
					switch (body["type"].str)
					{
						case "item/started":
							if (body["item_type"].str == "user_message")
								owner = field(body, "uuid");
							else if (row["type"].str == "assistant")
								owner = row["message"]["id"].str;
							break;
						case "session/compacted", "agent/notice", "agent/command_output":
							owner = field(body, "uuid");
							break;
						case "item/result":
							owner = field(body, "item_id");
							kind = "tool";
							break;
						default: break;
					}
				}
				if (owner.length)
				{
					auto child = bodies(expected[3], "agent/context");
					if (child.length != 1 || child[0]["owner"]["id"].str != owner ||
						child[0]["owner"]["kind"].str != kind)
						errors ~= "P3 display owner";
				}
			}
			foreach (splitAt; 0 .. rows.length + 1)
			{
				ClaudeContextChains chain;
				foreach (i, line; rows)
				{
					auto parsed = ClaudeCodeAgent.parseHistoryRow(line);
					auto lineNumber = cast(int) i + 1;
					if (i < splitAt)
						chain.observe(line, parsed, lineNumber);
					else
					{
						auto actual = chain.translate(line, parsed, lineNumber);
						if (chainEvents(actual) != chainEvents(expected[i]))
							errors ~= format("P1 split %s row %s", splitAt, i);
					}
				}
			}
		}
		catch (Exception e)
			errors ~= e.msg;
		if (errors.length)
		{
			++failures;
			stderr.writefln("FIELD CASE %s %s %s %s", subject[0], spec[0], token, errors);
		}
	}
	foreach (subject; subjects)
	{
		auto digest = displays[subject[0]].finish();
		auto actual = toHexString!(LetterCase.lower)(digest);
		if (actual != baseDisplays[subject[0]])
		{
			++failures;
			stderr.writefln("BASE DISPLAY mismatch for %s: expected %s, got %s",
				subject[0], baseDisplays[subject[0]], actual);
		}
	}
	stderr.writefln("FIELD TOTAL %s cases, %s failures, %s", cases, failures, timer.peek());
	enforce(!failures, format("%s field substitutions failed", failures));
}

@("Claude context owners survive assistant continuation at every split")
unittest
{
	auto continuation = parseJSON(reply);
	continuation["uuid"] = "continuation";
	continuation["parentUuid"] = "reply";
	auto child = attachment("child", "continuation", `{"type":"date"}`);
	auto rows = [prompt("first", ""), reply, continuation.toString(), child, prompt("next", "")];
	auto expected = replay(rows);
	expectRecord(expected[3], child, "message", "assistant-id");
	foreach (splitAt; 0 .. rows.length + 1)
	{
		ClaudeContextChains chain;
		foreach (i, raw; rows)
		{
			auto parsed = ClaudeCodeAgent.parseHistoryRow(raw);
			auto sourceLine = cast(int) i + 1;
			if (i < splitAt)
				chain.observe(raw, parsed, sourceLine);
			else
			{
				auto actual = chain.translate(raw, parsed, sourceLine);
				assert(chainEvents(actual) == chainEvents(expected[i]), raw);
				if (i == 3)
					expectRecord(actual, child, "message", "assistant-id");
			}
		}
	}
}

@("Claude replay rejects boundary decode errors")
unittest
{
	import std.exception : collectException;
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;

	foreach (subject; [prompt("subject", ""), reply])
	{
		auto row = parseJSON(subject);
		row["apiBlockIndex"] = parseJSON("{}");
		auto error = collectException!ClaudeHistoryError(replay([row.toString()]));
		assert(error !is null && error.field == "apiBlockIndex" && error.physicalLine == 1);
	}
}

@("Claude replay rejects numeric assistant and tool identities")
unittest
{
	import std.exception : collectException;
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;

	enum raw = `{"type":"assistant","uuid":"reply","message":{"id":42,"content":[{"type":"tool_use","id":73,"name":"Bash","input":{}}]}}`;
	auto error = collectException!ClaudeHistoryError(replay([raw]));
	assert(error !is null && error.field == "message.id" && error.physicalLine == 1);
}

@("Claude preserves the assistant timestamp display diagnostic without grouping a reply")
unittest
{
	enum raw = `{"type":"assistant","uuid":"reply","timestamp":{},"message":{"id":"reply-id","content":[{"type":"text","text":"reply"}]}}`;
	auto child = attachment("child", "reply", `{"type":"date"}`);
	auto batches = replay([raw, child, prompt("next", "")]);
	auto diagnostics = bodies(batches[0], "agent/unrecognized");
	assert(batches[0].length == 1 && diagnostics.length == 1);
	assert(diagnostics[0]["reason"].str.startsWith("history parse error: "));
	assert(!chainEvents(batches[1]).length && !bodies(batches[2], "turn/stop").length);
	expectRecord(batches[2], child, "message", "next", "next");
}

@("Claude deferred context preserves empty category and model text strings")
unittest
{
	enum rendered = `[{"content":"before"},{"content":""},{"content":"é"}]`;
	auto deferred = attachment("deferred", "", `{"type":""}`, rendered).idup;
	auto immediate = attachment("immediate", "owner", `{"type":""}`, rendered).idup;
	auto batches = replay([deferred, prompt("owner", "deferred"), immediate]);
	assert(bodies(batches[0], "agent/context").length == 0);
	auto held = expectRecord(batches[1], deferred, "message", "owner", "owner");
	auto direct = expectRecord(batches[2], immediate, "message", "owner", "owner");
	assert(held["category"] == direct["category"]);
	assert(held["model_text"] == direct["model_text"]);
}

@("Claude decodes block-array rendered context in order")
unittest
{
	enum instructions = `{"parentUuid":"first","isSidechain":false,"attachment":{"type":"instructions","files":[{"path":"/project/CLAUDE.md","type":"Project","content":"redacted"}]},"type":"attachment","uuid":"instructions-blocks","timestamp":"` ~ timestamp ~ `","rendered":[{"content":[{"type":"text","text":"<system-reminder>\nFirst instruction block\n</system-reminder>"},{"type":"text","text":"<system-reminder>\nSecond instruction block\n</system-reminder>"}]}],"renderedRole":"user","userType":"external","entrypoint":"sdk-cli","cwd":"/project","sessionId":"session-1","version":"2.1.348","gitBranch":"next","dataFlowOn":true}`;
	enum queued = `{"parentUuid":"instructions-blocks","isSidechain":false,"attachment":{"type":"queued_command","prompt":[{"type":"text","text":"redacted prompt"}],"source_uuid":"source-1","delivery_id":"delivery-1","commandMode":"prompt","rowSource":"local","timestamp":"` ~ timestamp ~ `","hostsOwnTurn":true},"type":"attachment","uuid":"queued-blocks","timestamp":"` ~ timestamp ~ `","rendered":[{"content":[{"type":"text","text":"<system-reminder>\nQueued reminder\n</system-reminder>"}]}],"renderedRole":"system","userType":"external","entrypoint":"sdk-cli","cwd":"/project","sessionId":"session-1","version":"2.1.346","gitBranch":"next","dataFlowOn":true}`;
	auto stringRow = attachment("string-row", "queued-blocks", `{"type":"date"}`, `[{"content":"plain string"}]`);

	auto rows = [prompt("first", ""), instructions, queued, stringRow];
	auto batches = replay(rows);

	auto instrRec = expectRecord(batches[1], instructions, "message", "first", "first");
	assert(instrRec["model_text"].array.length == 2);
	assert(instrRec["model_text"][0].str == "<system-reminder>\nFirst instruction block\n</system-reminder>");
	assert(instrRec["model_text"][1].str == "<system-reminder>\nSecond instruction block\n</system-reminder>");

	auto queuedRec = expectRecord(batches[2], queued, "message", "first", "first");
	assert(queuedRec["model_text"].array.length == 1);
	assert(queuedRec["model_text"][0].str == "<system-reminder>\nQueued reminder\n</system-reminder>");

	auto stringRec = expectRecord(batches[3], stringRow, "message", "first", "first");
	assert(stringRec["model_text"].array.length == 1);
	assert(stringRec["model_text"][0].str == "plain string");
}

@("Claude rejects malformed block-array rendered context with diagnostic reason")
unittest
{
	struct Case
	{
		string content;
		string expectedSubstring;
	}

	foreach (tc; [
		Case(`[]`, "non-empty"),
		Case(`[{"type":"image","source":{}}]`, "source"),
		Case(`[{"type":"image","text":"a"}]`, `rendered[].content[].type`),
		Case(`[{"type":"text"}]`, "rendered[].content[].text is required"),
		Case(`[{"type":"text","text":1}]`, "rendered[].content[].text must be a string"),
		Case(`["x"]`, "RenderedTextBlock"),
		Case(`[{"type":"text","text":"a","cache_control":{}}]`, "cache_control"),
	])
	{
		auto first = prompt("first", "");
		auto raw = attachment("bad", "first", `{"type":"instructions"}`, `[{"content":` ~ tc.content ~ `}]`);
		auto batch = chainEvents(replay([first, raw])[1]);
		assert(batch.length == 1, raw);
		auto diag = bodies(batch, "agent/unrecognized");
		assert(diag.length == 1, raw);
		auto reason = diag[0]["reason"].str;
		assert(reason.startsWith(contextDiagnosticPrefix), reason);
		assert(reason.canFind(tc.expectedSubstring),
			format("expected %s to mention %s", reason, tc.expectedSubstring));

		ClaudeContextChains chain;
		auto parsed = ClaudeCodeAgent.parseHistoryRow(first);
		chain.observe(first, parsed, 1);
		parsed = ClaudeCodeAgent.parseHistoryRow(raw);
		assert(chain.translate(raw, parsed, 2) == batch, raw);
	}
}
