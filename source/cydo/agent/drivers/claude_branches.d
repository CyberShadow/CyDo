/// Claude Code session files are trees, not logs: every message row names
/// its parent (`parentUuid`), and the conversation is the chain of ancestors
/// of the latest leaf. A rewind (`rewind_conversation`, the TUI's /rewind)
/// does not rewrite the file. It appends a `last-prompt` marker with
/// `"rewound":true` whose `leafUuid` is the last user or assistant message
/// before the cut. Turns
/// written later chain onto a row before the cut, and the rows of the undone
/// turns stay in the file as a dead branch.
///
/// CyDo reads session files line by line, so it must leave those rows out
/// to show the conversation the CLI continues.
module cydo.agent.drivers.claude_branches;

import std.algorithm : canFind;
import std.exception : enforce;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import cydo.foundation.text.jsonl : jsonlRows;

/// The 1-based lines of a Claude session file that belong to rewound
/// branches, i.e. are not part of the conversation the CLI continues.
///
/// Only rows the file itself proves abandoned are reported. Each rewind
/// marker spans the rows after its leaf up to the marker. It retains UUIDs
/// on the final leaf's chain and, when available, ancestors of its cut UUID.
/// Rows without a UUID follow the next UUID-bearing row's verdict. The
/// marker itself is rewound. Rows outside these spans are never reported.
bool[int] claudeRewoundLines(string content)
{
	if (!content.canFind(`"rewound":true`))
		return null;

	static struct Row
	{
		string uuid;
		string parent; // parentUuid, else logicalParentUuid across compactions
		bool rewindMarker;
		bool hasLeaf; // the marker includes leafUuid, possibly null
		string leaf;
		bool hasCut;
		string cut;
	}

	Row[] rows;
	size_t[string] lineOfUuid; // 0-based row index
	string finalLeaf;
	foreach (line; content.jsonlRows)
	{
		Row row;
		scope(success) rows ~= row;
		if (line.length == 0)
			continue;
		bool lastPrompt = line.canFind(`"last-prompt"`);
		if (!lastPrompt && !line.canFind(`"uuid"`))
			continue;
		JSONValue json;
		try
			json = parseJSON(line);
		catch (JSONException)
			continue; // the last line may still be being written
		if (json.type != JSONType.object)
			continue;
		string str(string key)
		{
			auto value = key in json.object;
			return value !is null && value.type == JSONType.string ? value.str : null;
		}
		if (str("type") == "last-prompt")
		{
			auto leaf = "leafUuid" in json.object;
			row.hasLeaf = leaf !is null;
			row.leaf = row.hasLeaf && leaf.type == JSONType.string ? leaf.str : null;
			auto rewound = "rewound" in json.object;
			row.rewindMarker = rewound !is null && rewound.type == JSONType.true_;
			row.hasCut = ("cutUuid" in json.object) !is null;
			row.cut = str("cutUuid");
			if (row.hasLeaf)
				finalLeaf = row.leaf;
			continue;
		}
		row.uuid = str("uuid");
		if (row.uuid.length == 0)
			continue;
		row.parent = str("parentUuid");
		if (row.parent.length == 0)
			row.parent = str("logicalParentUuid");
		lineOfUuid[row.uuid] = rows.length;
		auto sidechain = "isSidechain" in json.object;
		if (sidechain is null || sidechain.type != JSONType.true_)
			finalLeaf = row.uuid;
	}

	bool[string] ancestorChain(string uuid)
	{
		bool[string] chain;
		for (; uuid.length > 0 && uuid !in chain; )
		{
			chain[uuid] = true;
			auto index = uuid in lineOfUuid;
			if (index is null)
				break;
			uuid = rows[*index].parent;
		}
		return chain;
	}
	auto active = ancestorChain(finalLeaf);

	bool[int] rewound;
	foreach (markerIndex, marker; rows)
	{
		if (!marker.rewindMarker)
			continue;
		bool[string] cutAncestors;
		if (marker.hasCut)
		{
			auto cutIndex = marker.cut in lineOfUuid;
			enforce(cutIndex !is null && *cutIndex < markerIndex,
				"Claude rewind marker names a cut not recorded before it: " ~ marker.cut);
			cutAncestors = ancestorChain(rows[*cutIndex].parent);
		}
		enforce(marker.hasLeaf, "Claude rewind marker lacks leafUuid");
		size_t start = 0;
		if (marker.leaf.length > 0)
		{
			auto leafIndex = marker.leaf in lineOfUuid;
			enforce(leafIndex !is null && *leafIndex < markerIndex,
				"Claude rewind marker names a leaf not recorded before it: " ~ marker.leaf);
			start = *leafIndex + 1;
		}
		// Walk backwards so each row without a UUID can follow the next
		// message row's verdict.
		bool nextRewound = true;
		foreach_reverse (i; start .. markerIndex)
		{
			if (rows[i].uuid.length > 0)
				nextRewound = rows[i].uuid !in active && rows[i].uuid !in cutAncestors;
			if (nextRewound)
				rewound[cast(int) i + 1] = true;
		}
		rewound[cast(int) markerIndex + 1] = true;
	}
	return rewound;
}

// The shape written by Claude Code 2.1.319: rewinding the second turn and
// then sending a third. The third chains onto the attachment that follows
// the first turn's reply, although the marker names the reply itself.
version (unittest) package(cydo) enum attachmentRewindRows = [
	/* 1 */ `{"type":"queue-operation","operation":"enqueue","content":"first"}`,
	/* 2 */ `{"type":"queue-operation","operation":"dequeue"}`,
	/* 3 */ `{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"first"}}`,
	/* 4 */ `{"type":"assistant","uuid":"a1","parentUuid":"u1"}`,
	/* 5 */ `{"type":"attachment","uuid":"at1","parentUuid":"a1"}`,
	/* 6 */ `{"type":"last-prompt","lastPrompt":"first","leafUuid":"at1"}`,
	/* 7 */ `{"type":"queue-operation","operation":"enqueue","content":"second"}`,
	/* 8 */ `{"type":"queue-operation","operation":"dequeue"}`,
	/* 9 */ `{"type":"user","uuid":"u2","parentUuid":"at1","message":{"role":"user","content":"second"}}`,
	/* 10 */ `{"type":"file-history-snapshot","messageId":"u2"}`,
	/* 11 */ `{"type":"assistant","uuid":"a2","parentUuid":"u2"}`,
	/* 12 */ `{"type":"last-prompt","lastPrompt":"second","leafUuid":"a1","explicit":true,"rewound":true,"cutUuid":"u2"}`,
	/* 13 */ `{"type":"last-prompt","lastPrompt":"second","leafUuid":"a1"}`,
	/* 14 */ `{"type":"cost-state"}`,
	/* 15 */ `{"type":"queue-operation","operation":"enqueue","content":"third"}`,
	/* 16 */ `{"type":"queue-operation","operation":"dequeue"}`,
	/* 17 */ `{"type":"user","uuid":"u3","parentUuid":"at1","message":{"role":"user","content":"third"}}`,
	/* 18 */ `{"type":"assistant","uuid":"a3","parentUuid":"u3"}`,
	/* 19 */ `{"type":"last-prompt","lastPrompt":"third","leafUuid":"a3"}`,
];

unittest
{
	import std.array : join;

	auto content = attachmentRewindRows.join("\n") ~ "\n";

	import std.algorithm : sort;
	import std.array : array;
	assert(claudeRewoundLines(content).keys.sort.array == [6, 7, 8, 9, 10, 11, 12]);

	// The cut's parent is retained even before the third turn is written.
	auto rewoundOnly = content.jsonlRows.array[0 .. 13].join("\n") ~ "\n";
	assert(claudeRewoundLines(rewoundOnly).keys.sort.array == [6, 7, 8, 9, 10, 11, 12]);

	// Older markers without a cut still use the leaf-only rule.
	auto legacy = attachmentRewindRows[0 .. 12].dup;
	legacy[11] = `{"type":"last-prompt","leafUuid":"a1","rewound":true}`;
	assert(claudeRewoundLines(legacy.join("\n") ~ "\n").keys.sort.array == [5, 6, 7, 8, 9, 10, 11, 12]);

	// Without a rewind marker nothing is rewound, whatever the chain says.
	assert(claudeRewoundLines(content.jsonlRows.array[0 .. 11].join("\n")) is null);
}

// Rewinding to the first message leaves no leaf: everything up to the
// marker is rewound. A second rewind in the new branch nests.
version (unittest) private enum nestedRewindRows = [
	/* 1 */ `{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"first"}}`,
	/* 2 */ `{"type":"assistant","uuid":"a1","parentUuid":"u1"}`,
	/* 3 */ `{"type":"last-prompt","leafUuid":null,"explicit":true,"rewound":true,"cutUuid":"u1"}`,
	/* 4 */ `{"type":"user","uuid":"u2","parentUuid":null,"message":{"role":"user","content":"again"}}`,
	/* 5 */ `{"type":"assistant","uuid":"a2","parentUuid":"u2"}`,
	/* 6 */ `{"type":"user","uuid":"u3","parentUuid":"a2","message":{"role":"user","content":"more"}}`,
	/* 7 */ `{"type":"assistant","uuid":"a3","parentUuid":"u3"}`,
	/* 8 */ `{"type":"last-prompt","leafUuid":"a2","explicit":true,"rewound":true,"cutUuid":"u3"}`,
];

unittest
{
	import std.algorithm : sort;
	import std.array : array, join;

	auto content = nestedRewindRows.join("\n") ~ "\n";
	assert(claudeRewoundLines(content).keys.sort.array == [1, 2, 3, 6, 7, 8]);
}

// A marker whose leaf was never recorded is a format this reader does not
// understand: refuse rather than guess.
unittest
{
	import std.exception : assertThrown;

	assertThrown(claudeRewoundLines(
		`{"type":"last-prompt","leafUuid":"missing","rewound":true}`));
	assertThrown(claudeRewoundLines(
		`{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"missing"}`));
	assertThrown(claudeRewoundLines(
		`{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"later"}` ~ "\n" ~
		`{"type":"user","uuid":"later","parentUuid":null}`));
}

@("Claude validates cuts on rewind markers lacking the leaf key")
unittest
{
	import std.exception : collectExceptionMsg;

	enum row = `{"type":"user","uuid":"cut","parentUuid":null}`;
	enum marker = `{"type":"last-prompt","rewound":true,"cutUuid":"cut"}`;
	enum cutError = "Claude rewind marker names a cut not recorded before it: cut";
	assert(collectExceptionMsg(claudeRewoundLines(marker)) == cutError);
	assert(collectExceptionMsg(claudeRewoundLines(marker ~ "\n" ~ row)) == cutError);
	assert(collectExceptionMsg(claudeRewoundLines(row ~ "\n" ~ marker))
		== "Claude rewind marker lacks leafUuid");
}

// Keep only the first turn's tool exchange and final reply from the capture.
version (unittest) enum claudeQueueCutRows = [
	`{"type":"user","version":"2.1.330","uuid":"prior","message":{"role":"user","content":"prior"}}`,
	`{"type":"assistant","uuid":"tool","parentUuid":"prior","message":{"id":"P","content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"true"}}]}}`,
	`{"type":"user","uuid":"result","parentUuid":"tool","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t","content":"ok"}]}}`,
	`{"type":"queue-operation","operation":"enqueue","content":"X"}`,
	`{"type":"assistant","uuid":"A","parentUuid":"result","message":{"id":"P2","content":[{"type":"text","text":"prior reply"}]}}`,
	`{"type":"queue-operation","operation":"dequeue"}`,
	`{"type":"user","uuid":"x","parentUuid":"A","message":{"role":"user","content":"X"}}`,
	`{"type":"assistant","uuid":"reply","parentUuid":"x","message":{"id":"reply","content":[{"type":"text","text":"X reply"}]}}`,
	`{"type":"last-prompt","lastPrompt":"X"}`,
];

version (unittest) private enum rewindFirstTurnMetadata = ()
{
	auto rows = new string[](25);
	rows[] = `{"type":"api-request","version":"2.1.330"}`;
	return rows;
}();

version (unittest) enum claudeQueueRewindRows = claudeQueueCutRows[0 .. 3]
	~ rewindFirstTurnMetadata ~ claudeQueueCutRows[3 .. 5] ~ [
	`{"type":"queue-operation","operation":"enqueue","content":"Y"}`,
] ~ claudeQueueCutRows[5 .. 7] ~ [
	`{"type":"file-history-snapshot","messageId":"x"}`,
	`{"type":"api-request","version":"2.1.330"}`,
	`{"type":"queue-operation","operation":"enqueue","content":"steer abandoned turn"}`,
	`{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"steer abandoned turn","commandUuid":"10000000-0000-4000-8000-000000000013"}`,
	`{"type":"attachment","uuid":"attach","parentUuid":"x","attachment":{"type":"queued_command","prompt":"steer abandoned turn","source_uuid":"10000000-0000-4000-8000-000000000013"}}`,
	claudeQueueCutRows[7],
	`{"type":"last-prompt","lastPrompt":"X","rewound":true,"leafUuid":"A","cutUuid":"x"}`,
];

version (unittest) enum claudeLegacyQueueRewindRows = claudeQueueRewindRows[0 .. 30]
	~ claudeQueueRewindRows[31 .. 34] ~ [
	`{"type":"api-request","version":"2.1.249"}`,
	claudeQueueRewindRows[35],
	claudeQueueCutRows[5],
	claudeQueueRewindRows[30],
] ~ claudeQueueRewindRows[$ - 2 .. $];

@("Claude native rewind inactivates the enqueue before the retained leaf")
unittest
{
	import std.algorithm : sort;
	import std.array : array, join;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto agent = new ClaudeCodeAgent();
	auto content = claudeQueueRewindRows.join("\n") ~ "\n";
	assert(agent.inactiveHistoryLines(content).keys.sort.array == [29, 32, 33, 34, 35, 36, 37, 38, 39, 40]);
	assert(claudeRewoundLines(content).keys.sort.array == [31, 32, 33, 34, 35, 36, 37, 38, 39, 40]);
	assert(agent.inactiveHistoryLines(claudeQueueRewindRows[0 .. $ - 1].join("\n")) is null);
}

@("Claude native rewind inactivates legacy dequeue steering")
unittest
{
	import std.algorithm : sort;
	import std.array : array, join;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto content = claudeLegacyQueueRewindRows.join("\n") ~ "\n";
	assert((new ClaudeCodeAgent()).inactiveHistoryLines(content).keys.sort.array
		== [29, 31, 32, 33, 34, 35, 36, 38, 39]);
	assert(claudeRewoundLines(content).keys.sort.array == [31, 32, 33, 34, 35, 36, 37, 38, 39]);
}

@("Claude inactive history is stable across prefixes after the last rewind")
unittest
{
	import std.algorithm : filter, sort;
	import std.array : array, join;
	import std.format : format;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_transcript_fixtures : nativeRewind;

	static bool isRewindMarker(string line)
	{
		auto row = parseJSON(line);
		auto rewound = "rewound" in row.object;
		return row["type"].str == "last-prompt" && rewound !is null && rewound.type == JSONType.true_;
	}

	auto agent = new ClaudeCodeAgent();
	auto captured = nativeRewind.jsonlRows.array;
	assert(captured.length == 34 && isRewindMarker(captured[27]));
	foreach (length; 28 .. captured.length + 1)
		assert(19 !in agent.inactiveHistoryLines(captured[0 .. length].join("\n") ~ "\n"));
	foreach (fixture, rows; [attachmentRewindRows, nestedRewindRows,
		claudeQueueRewindRows, claudeLegacyQueueRewindRows, captured])
	{
		auto full = agent.inactiveHistoryLines(rows.join("\n") ~ "\n").keys.sort.array;
		auto prefixLength = rows.length;
		while (!isRewindMarker(rows[prefixLength - 1]))
			--prefixLength;
		foreach (length; prefixLength .. rows.length + 1)
		{
			auto expected = full.filter!(line => line <= length).array;
			auto actual = agent.inactiveHistoryLines(rows[0 .. length].join("\n") ~ "\n").keys.sort.array;
			assert(actual == expected, format("fixture %s, prefix %s: got %s, expected %s",
				fixture + 1, length, actual, expected));
		}
	}
}
