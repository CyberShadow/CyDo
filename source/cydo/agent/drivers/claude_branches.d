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

import std.exception : enforce;

import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;
import cydo.foundation.text.jsonl : completeJsonlPrefix, jsonlRows;
import cydo.protocol : HistoryBoundaryKind;

import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
version (unittest) import std.json : JSONType, parseJSON;

@JSONPartial
package struct ClaudeRewindRow
{
	// An absent marker field must be distinguishable from an explicit null.
	package enum absent = "\0";
	string type, parentUuid, logicalParentUuid;
	JSONFragment uuid;
	string leafUuid = absent;
	string cutUuid = absent;
	bool isSidechain, rewound;
}

// Identify the field only after the typed probe fails. Visit every occurrence,
// including an invalid field followed by a duplicate of the right kind.
package struct ClaudeRewindFailure
{
	string field, kind;

	void handle(V)(V value)
	{
		import cydo.foundation.json : jsonCustomDeserializer;
		import cydo.foundation.json : isProtocolField, isProtocolMap;
		import cydo.agent.drivers.claude_history_user : claudeHistoryValueKind;

		static if (isProtocolMap!V)
			value.reader(&this);
		else static if (isProtocolField!V)
		{
			if (field.length)
				return;
			string name;
			value.nameReader(jsonCustomDeserializer(&name));
			static foreach (i; 0 .. ClaudeRewindRow.tupleof.length)
			{{
				alias T = typeof(ClaudeRewindRow.tupleof[i]);
				static if (is(T == string) || is(T == bool))
					if (name == __traits(identifier, ClaudeRewindRow.tupleof[i]))
					{
						JSONFragment fragment;
						value.valueReader(jsonCustomDeserializer(&fragment));
						try jsonParse!T(fragment.json);
						catch (Exception)
						{
							field = name;
							kind = (is(T == string) ? "expected string, got " : "expected boolean, got ")
								~ claudeHistoryValueKind(fragment);
						}
						return;
					}
			}}
		}
	}
}

/// One rewind recorded in a session file. `offset` bounds the bytes that
/// preceded it.
struct ClaudeRewindMarker
{
	string cutUuid;
	string prompt;
	string source;
	ulong offset;
	int line;
	int retainedLine;
	long firstWorkAt;
	long lastWorkAt;

	string title() const
	{
		return prompt.length ? "Before undo: " ~ prompt : "Before undo";
	}
}

ClaudeRewindMarker[] claudeRewindMarkers(string content, string path = null)
{
	import std.typecons : Nullable;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryUser;
	import cydo.protocol : parseIso8601Timestamp;

	@JSONPartial static struct MarkerPrompt
	{
		@JSONOptional string lastPrompt;
	}

	ClaudeRewindMarker[] markers;
	string[string] prompts;
	int[string] physicalLines;
	Nullable!string firstWork, lastWork;
	int lineNum;
	foreach (line; content.jsonlRows)
	{
		lineNum++;
		if (!line.length)
			continue;
		ClaudeRewindRow probe;
		ClaudeHistoryUser.Decoded user;
		auto history = ClaudeCodeAgent.parseHistoryStructure(line, probe, user);
		ClaudeCodeAgent.requireHistoryStructure(history, path, line, lineNum);

		auto workTs = ClaudeCodeAgent.workTimestampText(history);
		if (!workTs.isNull)
		{
			if (firstWork.isNull)
				firstWork = workTs;
			lastWork = workTs;
		}
		if (history.uuid.length)
		{
			physicalLines[history.uuid] = lineNum;
			if (history.type == "user")
				foreach (item; user.items)
					if (item.type == "text" && item.text.length)
					{
						prompts[history.uuid] = item.text;
						break;
					}
		}
		if (probe.type == "last-prompt" && probe.rewound)
		{
			auto cut = probe.cutUuid is ClaudeRewindRow.absent ? null : probe.cutUuid;
			markers ~= ClaudeRewindMarker(cut,
				prompts.get(cut, jsonParse!MarkerPrompt(line).lastPrompt), line,
				line.ptr - content.ptr, lineNum, physicalLines.get(probe.leafUuid, 0),
				firstWork.isNull ? 0 : parseIso8601Timestamp(firstWork.get).stdTime,
				lastWork.isNull ? 0 : parseIso8601Timestamp(lastWork.get).stdTime);
		}
	}
	return markers;
}

/// The 1-based lines of a Claude session file that belong to rewound
/// branches, i.e. are not part of the conversation the CLI continues.
///
/// Only rows the file itself proves abandoned are reported. Each rewind
/// marker spans the rows after its leaf up to the marker. It retains rows
/// on the final leaf's chain and, when available, ancestors of its cut UUID.
/// Rows without a UUID follow the next UUID-bearing row's verdict. The
/// marker itself is rewound. Rows outside these spans are never reported.
bool[int] claudeRewoundLines(string content, string path = null)
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryUser;

	static struct Row
	{
		bool hasUuid;
		size_t parentLine, leafLine, cutLine;
		string leaf, cut;
	}

	Row[] rows;
	size_t[] markers;
	size_t finalLeaf;
	size_t[string] previous;
	foreach (line; content.jsonlRows)
	{
		Row row;
		scope(success) rows ~= row;
		ClaudeRewindRow probe;
		ClaudeHistoryUser.Decoded user;
		if (!line.length)
			continue;
		auto history = ClaudeCodeAgent.parseHistoryStructure(line, probe, user);
		ClaudeCodeAgent.requireHistoryStructure(history, path, line, cast(int) rows.length + 1);

		if (probe.type == "last-prompt")
		{
			row.leafLine = previous.get(probe.leafUuid, 0);
			row.cutLine = previous.get(probe.cutUuid, 0);
			if (probe.rewound)
			{
				row.cut = probe.cutUuid;
				row.leaf = probe.leafUuid;
				markers ~= rows.length;
			}
			if (probe.leafUuid !is ClaudeRewindRow.absent)
				finalLeaf = row.leafLine;
			continue;
		}
		auto uuid = ClaudeCodeAgent.transcriptUuid(probe.uuid);
		if (uuid.length == 0)
			continue;
		row.hasUuid = true;
		row.parentLine = previous.get(probe.parentUuid.length ? probe.parentUuid : probe.logicalParentUuid, 0);
		previous[uuid] = rows.length + 1;
		if (!probe.isSidechain)
			finalLeaf = rows.length + 1;
	}
	if (markers.length == 0)
		return null;

	bool[size_t] ancestorChain(size_t line)
	{
		bool[size_t] chain;
		for (; line > 0; line = rows[line - 1].parentLine)
			chain[line] = true;
		return chain;
	}
	auto active = ancestorChain(finalLeaf);

	bool[int] rewound;
	foreach (markerIndex; markers)
	{
		auto marker = rows[markerIndex];
		auto lineNum = cast(int) markerIndex + 1;
		if (marker.cut !is ClaudeRewindRow.absent && marker.cutLine == 0)
			throw new ClaudeHistoryError("Claude rewind marker names a cut not recorded before it: " ~ marker.cut,
				lineNum, "cutUuid");
		if (marker.leaf.length > 0 && marker.leafLine == 0)
			throw new ClaudeHistoryError("Claude rewind marker names a leaf not recorded before it: " ~ marker.leaf,
				lineNum, "leafUuid");
		auto cutAncestors = marker.cutLine ? ancestorChain(rows[marker.cutLine - 1].parentLine) : null;
		auto start = marker.leafLine;
		// Walk backwards so each row without a UUID can follow the next
		// message row's verdict.
		bool nextRewound = true;
		foreach_reverse (i; start .. markerIndex)
		{
			if (rows[i].hasUuid)
				nextRewound = (i + 1) !in active && (i + 1) !in cutAncestors;
			if (nextRewound)
				rewound[cast(int) i + 1] = true;
		}
		rewound[cast(int) markerIndex + 1] = true;
	}
	return rewound;
}

@("Claude rewind probing ignores oversized unknown integers and distinguishes leaf forms")
unittest
{
	import std.algorithm : sort;
	import std.array : array;
	import std.exception : assertThrown;

	enum rows = `{"type":"user","uuid":"u","parentUuid":null,"unknown":100000000000000000000000000000000000000000}`
		~ "\n" ~ `{"type":"assistant","uuid":"a","parentUuid":"u"}` ~ "\n";
	enum marker = `{"type":"last-prompt","rewound":true`;
	assertThrown(claudeRewoundLines(rows ~ marker ~ "}"));
	assert(claudeRewoundLines(rows ~ marker ~ `,"leafUuid":null}`).keys.sort.array == [1, 2, 3]);
	assert(claudeRewoundLines(rows ~ marker ~ `,"leafUuid":"u"}`).keys.sort.array == [2, 3]);
}

struct ClaudeAppendUndo
{
	string cutUuid;
	string leafUuid;
	string lastPrompt;

	@property bool append() const { return cutUuid.length != 0; }

	string marker(string sessionId) const
	{
		import cydo.foundation.json : toJson;
		import std.typecons : Nullable;

		static struct Marker
		{
			string type = "last-prompt";
			string lastPrompt;
			Nullable!string leafUuid;
			bool explicit = true;
			bool rewound = true;
			string cutUuid;
			string sessionId;
		}

		assert(append);
		return toJson(Marker(lastPrompt: lastPrompt,
			leafUuid: leafUuid.length ? Nullable!string(leafUuid) : Nullable!string.init,
			cutUuid: cutUuid, sessionId: sessionId));
	}
}

/// Select the verified append-only shapes, using the same boundary matcher
/// that the truncation path uses. An assistant anchor names the API message,
/// whereas the marker names the actual transcript row.
ClaudeAppendUndo classifyClaudeUndo(string content, string anchor, HistoryBoundaryKind boundary,
	scope bool delegate(string, int, string) matches)
{
	import cydo.foundation.json : JSONOptional, JSONPartial, jsonParse;
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryUser, isCanonicalClaudeQueueUuid;
	import std.range : enumerate;

	if (boundary != HistoryBoundaryKind.user && boundary != HistoryBoundaryKind.agent_turn)
		return ClaudeAppendUndo.init;

	// Appending after an interrupted write would leave an invalid JSONL row.
	if (content.completeJsonlPrefix.length != content.length)
		return ClaudeAppendUndo.init;

	@JSONPartial static struct Row
	{
		string type;
		@JSONOptional string subtype;
		@JSONOptional string uuid;
		@JSONOptional string parentUuid;
		@JSONOptional string logicalParentUuid;
		@JSONOptional bool isMeta;
		@JSONOptional bool isSynthetic;
		@JSONOptional bool isSidechain;
		@JSONOptional JSONFragment message, origin;
	}

	enum RowKind { metadata, prompt, assistant, toolResult, compactBoundary }
	struct Link
	{
		Row row;
		int line;
		RowKind kind;
		string prompt;
	}

	Link[string] links;
	Link cut;
	string tip;
	auto inactive = claudeRewoundLines(content);
	foreach (index, line; content.jsonlRows.enumerate(1))
	{
		auto lineNum = cast(int) index;
		if (!line.length || lineNum in inactive)
			continue;
		auto row = jsonParse!Row(line);
		if (!row.uuid.length || row.isSidechain)
			continue;
		auto link = Link(row, lineNum);
		if (row.type == "system" && row.subtype == "compact_boundary")
			link.kind = RowKind.compactBoundary;
		else if (row.type == "assistant" && !row.isMeta && !row.isSynthetic)
			link.kind = RowKind.assistant;
		else if (row.type == "user")
		{
			auto decoded = ClaudeHistoryUser.parse(line, row.message);
			auto message = decoded.user.message.content.json;
			ClaudeHistoryUser.QueueEcho prompt;
			if (decoded.toolResultCount)
				link.kind = RowKind.toolResult;
			else if (!row.isMeta && !row.isSynthetic && decoded.user.canEchoQueue(decoded.items,
				message.length && message[0] == '"', !ClaudeHistoryUser.decodeOriginKind(row.origin).isNull, prompt))
			{
				link.kind = RowKind.prompt;
				link.prompt = prompt.text;
			}
		}
		links[row.uuid] = link;
		tip = row.uuid;
		if (!cut.row.uuid.length && matches(line, lineNum, anchor))
			cut = link;
	}
	if (!isCanonicalClaudeQueueUuid(cut.row.uuid)
		|| cut.kind != (boundary == HistoryBoundaryKind.user ? RowKind.prompt : RowKind.assistant))
		return ClaudeAppendUndo.init;

	Link predecessor;
	bool reachedCut;
	auto childLine = int.max;
	for (auto uuid = tip; uuid.length; )
	{
		auto link = uuid in links;
		if (link is null || link.kind == RowKind.compactBoundary)
			return ClaudeAppendUndo.init;
		enforce(link.line < childLine, "Claude history parent must precede its child");
		bool userLeaf = link.kind == RowKind.prompt || link.kind == RowKind.assistant;
		bool assistantPredecessor = link.kind == RowKind.prompt
			|| link.row.type == "assistant" || link.kind == RowKind.toolResult;
		if (reachedCut && !predecessor.row.uuid.length
			&& (boundary == HistoryBoundaryKind.user ? userLeaf : assistantPredecessor))
			predecessor = *link;
		reachedCut = reachedCut || uuid == cut.row.uuid;
		childLine = link.line;
		uuid = link.row.parentUuid.length ? link.row.parentUuid : link.row.logicalParentUuid;
	}
	if (!reachedCut)
		return ClaudeAppendUndo.init;
	if (boundary == HistoryBoundaryKind.user)
		return ClaudeAppendUndo(cut.row.uuid, predecessor.row.uuid, cut.prompt);
	if (predecessor.kind == RowKind.prompt)
		return ClaudeAppendUndo(cut.row.uuid, cut.row.parentUuid, predecessor.prompt);
	return ClaudeAppendUndo.init;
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

@("Claude rewind accepts a spaced marker with reordered fields")
unittest
{
	import std.algorithm : sort;
	import std.array : array, join;

	auto content = [
		`{"parentUuid":null,"uuid":"u1","type":"user"}`,
		`{"parentUuid":"u1","uuid":"a1","type":"assistant"}`,
		`{"rewound" : true,"leafUuid":"u1","type":"last-prompt"}`,
	].join("\n");
	assert(claudeRewoundLines(content).keys.sort.array == [2, 3]);
}

@("Claude rewind reports malformed history before resolving leaf and cut references")
unittest
{
	import std.array : join;
	import std.exception : collectExceptionMsg;

	enum path = "/session.jsonl";
	enum root = `{"type":"user","uuid":"root","parentUuid":12}`;
	enum child = `{"type":"user","uuid":"child","parentUuid":"root"}`;
	foreach (marker; [
		`{"type":"last-prompt","leafUuid":"root","rewound":true}`,
		`{"type":"last-prompt","leafUuid":null,"cutUuid":"root","rewound":true}`,
	])
		assert(collectExceptionMsg(claudeRewoundLines([root, child, marker].join("\n"), path))
			== "Claude history /session.jsonl (uuid root): expected string, got number [line 1, field parentUuid]");
}

// A marker whose leaf was never recorded is a format this reader does not
// understand: refuse rather than guess.
unittest
{
	import std.exception : assertThrown;

	assertThrown!ClaudeHistoryError(claudeRewoundLines(
		`{"type":"last-prompt","leafUuid":"missing","rewound":true}`));
	assertThrown!ClaudeHistoryError(claudeRewoundLines(
		`{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"missing"}`));
	assertThrown!ClaudeHistoryError(claudeRewoundLines(
		`{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"later"}` ~ "\n" ~
		`{"type":"user","uuid":"later","parentUuid":null}`));
}

@("Claude rewind validates the required leaf before resolving a cut")
unittest
{
	import std.exception : collectExceptionMsg;

	enum path = "/session.jsonl";
	enum row = `{"type":"user","uuid":"cut","parentUuid":null}`;
	enum marker = `{"type":"last-prompt","rewound":true,"cutUuid":"cut"}`;
	enum error = "Claude history /session.jsonl: missing required field";
	assert(collectExceptionMsg(claudeRewoundLines(marker, path)) == error ~ " [line 1, field leafUuid]");
	assert(collectExceptionMsg(claudeRewoundLines(marker ~ "\n" ~ row, path))
		== error ~ " [line 1, field leafUuid]");
	assert(collectExceptionMsg(claudeRewoundLines(row ~ "\n" ~ marker, path))
		== error ~ " [line 2, field leafUuid]");
	assert(claudeRewoundLines(row ~ "\n" ~ `{"type":"last-prompt","rewound":true,"leafUuid":null,"cutUuid":"cut"}`,
		path) == [1: true, 2: true]);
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
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryUser;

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
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryUser;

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
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryUser;
	import cydo.agent.drivers.claude_transcript_fixtures : nativeRewind;
	import std.json : JSONType, parseJSON;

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

@("Claude rewind resolves repeated UUIDs relative to each reference")
unittest
{
	import std.algorithm : sort;
	import std.array : array;

	enum content = q"JSONL
{"type":"user","uuid":"u","parentUuid":null}
{"type":"assistant","uuid":"a1","parentUuid":"u"}
{"type":"user","uuid":"u","parentUuid":"a1"}
{"type":"assistant","uuid":"a2","parentUuid":"u"}
{"type":"last-prompt","rewound":true,"leafUuid":"u","cutUuid":"a2"}
{"type":"user","uuid":"u","parentUuid":"a1"}
{"type":"assistant","uuid":"a3","parentUuid":"u"}
JSONL";
	assert(claudeRewoundLines(content).keys.sort.array == [4, 5]);
}

version (unittest) private enum undoSessionId = "10000000-0000-4000-8000-000000000001";
version (unittest) private enum undoFirstUser = "10000000-0000-4000-8000-000000000002";
version (unittest) private enum undoFirstReply = "10000000-0000-4000-8000-000000000003";
version (unittest) private enum undoAttachment = "10000000-0000-4000-8000-000000000004";
version (unittest) private enum undoSecondUser = "10000000-0000-4000-8000-000000000005";
version (unittest) private enum undoResultRow = "10000000-0000-4000-8000-000000000006";

version (unittest) private enum undoPrompt =
	`{"type":"user","uuid":"` ~ undoFirstUser ~ `","parentUuid":null,"message":{"role":"user","content":"first"}}` ~ "\n";
version (unittest) private enum undoReply =
	`{"type":"assistant","uuid":"` ~ undoFirstReply ~ `","parentUuid":"` ~ undoFirstUser
	~ `","message":{"id":"msg_first","role":"assistant","content":[{"type":"text","text":"reply"}]}}` ~ "\n";

@("Claude append undo keeps the prior reply for a user cut")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto agent = new ClaudeCodeAgent;
	foreach (parent; [undoFirstReply, undoAttachment])
	{
		auto content = undoPrompt ~ undoReply
			~ (parent == undoAttachment ? `{"type":"attachment","uuid":"` ~ undoAttachment
				~ `","parentUuid":"` ~ undoFirstReply ~ `"}` ~ "\n" : "")
			~ `{"type":"user","uuid":"` ~ undoSecondUser ~ `","parentUuid":"` ~ parent
			~ `","message":{"role":"user","content":"second"}}` ~ "\n"
			~ `{"type":"user","uuid":"` ~ undoResultRow ~ `","parentUuid":"` ~ undoSecondUser
			~ `","message":{"role":"user","content":"later"}}` ~ "\n";
		auto undo = classifyClaudeUndo(content, undoSecondUser, HistoryBoundaryKind.user, &agent.forkIdMatchesLine);
		assert(undo.append);
		auto marker = parseJSON(undo.marker(undoSessionId));
		assert(marker["leafUuid"].str == undoFirstReply);
		assert(marker["cutUuid"].str == undoSecondUser);
		assert(marker["lastPrompt"].str == "second");
		assert(marker["sessionId"].str == undoSessionId);
		assert(marker["explicit"].type == JSONType.true_);
		assert(marker["rewound"].type == JSONType.true_);
		assert(marker["type"].str == "last-prompt");
	}
}

@("Claude append undo serializes a null leaf for the first user")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto agent = new ClaudeCodeAgent;
	auto undo = classifyClaudeUndo(undoPrompt ~ undoReply, undoFirstUser,
		HistoryBoundaryKind.user, &agent.forkIdMatchesLine);
	assert(undo.append);
	auto marker = parseJSON(undo.marker(undoSessionId));
	assert(marker["leafUuid"].type == JSONType.null_);
	assert(marker["cutUuid"].str == undoFirstUser);
	assert(marker["lastPrompt"].str == "first");
}

@("Claude append undo uses the assistant row UUID and its actual attachment parent")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.array : replace;

	auto agent = new ClaudeCodeAgent;
	enum attachment = `{"type":"attachment","uuid":"` ~ undoAttachment
		~ `","parentUuid":"` ~ undoFirstUser ~ `"}` ~ "\n";
	enum later = `{"type":"user","uuid":"` ~ undoSecondUser ~ `","parentUuid":"` ~ undoFirstReply
		~ `","message":{"role":"user","content":"later"}}` ~ "\n";
	auto undo = classifyClaudeUndo(undoPrompt ~ attachment ~ undoReply.replace(undoFirstUser, undoAttachment) ~ later,
		"msg_first", HistoryBoundaryKind.agent_turn, &agent.forkIdMatchesLine);
	assert(undo.append);
	auto marker = parseJSON(undo.marker(undoSessionId));
	assert(marker["leafUuid"].str == undoAttachment);
	assert(marker["cutUuid"].str == undoFirstReply);
	assert(marker["lastPrompt"].str == "first");
}

@("Claude append undo rejects tool results, mid-turn assistants, and provisional anchors")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.array : replace;

	auto agent = new ClaudeCodeAgent;
	enum tool = `{"type":"assistant","uuid":"` ~ undoFirstReply ~ `","parentUuid":"` ~ undoFirstUser
		~ `","message":{"id":"msg_tool","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Read","input":{}}]}}` ~ "\n";
	enum result = `{"type":"user","uuid":"` ~ undoResultRow ~ `","parentUuid":"` ~ undoFirstReply
		~ `","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"result"}]}}` ~ "\n";
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","content":"pending"}` ~ "\n";
	auto content = undoPrompt ~ tool ~ result
		~ undoReply.replace(undoFirstReply, undoSecondUser).replace(undoFirstUser, undoResultRow) ~ enqueue;
	assert(!classifyClaudeUndo(content, undoResultRow, HistoryBoundaryKind.user, &agent.forkIdMatchesLine).append);
	assert(!classifyClaudeUndo(content, "msg_first", HistoryBoundaryKind.agent_turn, &agent.forkIdMatchesLine).append);
	assert(!classifyClaudeUndo(content, "enqueue-5", HistoryBoundaryKind.provisional_user,
		&agent.forkIdMatchesLine).append);
}

@("Claude append undo skips tool results for user leaves and rejects flagged results before assistants")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.array : replace;

	auto agent = new ClaudeCodeAgent;
	enum result = `{"type":"user","isMeta":true,"isSynthetic":true,"uuid":"` ~ undoResultRow
		~ `","parentUuid":"` ~ undoFirstUser
		~ `","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"result"}]}}` ~ "\n";
	enum nextPrompt = `{"type":"user","uuid":"` ~ undoSecondUser ~ `","parentUuid":"` ~ undoResultRow
		~ `","message":{"content":"next"}}` ~ "\n";
	auto user = classifyClaudeUndo(undoPrompt ~ result ~ nextPrompt, undoSecondUser,
		HistoryBoundaryKind.user, &agent.forkIdMatchesLine);
	assert(user.append && user.leafUuid == undoFirstUser);
	auto assistant = classifyClaudeUndo(undoPrompt ~ result ~ undoReply.replace(undoFirstUser, undoResultRow),
		"msg_first", HistoryBoundaryKind.agent_turn, &agent.forkIdMatchesLine);
	assert(!assistant.append);
}

@("Flagged assistant rows block an assistant cut and are skipped for a user leaf")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.array : replace;

	auto agent = new ClaudeCodeAgent;
	foreach (flag; ["isMeta", "isSynthetic"])
	{
		auto flagged = undoReply.replace(`"type":"assistant"`,
			`"type":"assistant","` ~ flag ~ `":true`).replace("msg_first", "msg_flagged");
		auto assistant = undoReply.replace(undoFirstReply, undoSecondUser).replace(undoFirstUser, undoFirstReply);
		assert(!classifyClaudeUndo(undoPrompt ~ flagged ~ assistant, "msg_first",
			HistoryBoundaryKind.agent_turn, &agent.forkIdMatchesLine).append);
		auto user = `{"type":"user","uuid":"` ~ undoSecondUser ~ `","parentUuid":"` ~ undoFirstReply
			~ `","message":{"content":"next"}}` ~ "\n";
		auto undo = classifyClaudeUndo(undoPrompt ~ flagged ~ user, undoSecondUser,
			HistoryBoundaryKind.user, &agent.forkIdMatchesLine);
		assert(undo.append && undo.leafUuid == undoFirstUser);
	}
}

@("Claude append undo rejects cuts before and after compaction on the active branch")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto agent = new ClaudeCodeAgent;
	enum compact = `{"type":"system","subtype":"compact_boundary","uuid":"` ~ undoAttachment
		~ `","parentUuid":null,"logicalParentUuid":"` ~ undoFirstReply ~ `"}` ~ "\n";
	enum promptAfterCompact = `{"type":"user","uuid":"` ~ undoSecondUser ~ `","parentUuid":"` ~ undoAttachment
		~ `","message":{"role":"user","content":"after compaction"}}` ~ "\n";
	foreach (cut; [undoFirstUser, undoSecondUser])
		assert(!classifyClaudeUndo(undoPrompt ~ undoReply ~ compact ~ promptAfterCompact, cut,
			HistoryBoundaryKind.user, &agent.forkIdMatchesLine).append);
}

@("Claude rewind markers record prefix work timestamp spans")
unittest
{
	import std.datetime : SysTime;
	import std.json : JSONType, parseJSON;

	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	auto markers = claudeRewindMarkers(capture);
	assert(markers.length == 2);
	assert(markers[0].firstWorkAt == SysTime.fromISOExtString("2026-11-29T10:09:50.686Z").stdTime);

	foreach (marker; markers)
	{
		long expectedFirst = 0, expectedLast = 0;
		foreach (line; capture[0 .. cast(size_t) marker.offset].jsonlRows)
		{
			if (!line.length)
				continue;
			auto obj = parseJSON(line);
			if (obj.type != JSONType.object)
				continue;
			auto typeVal = "type" in obj;
			if (typeVal is null || typeVal.type != JSONType.string)
				continue;
			if (typeVal.str != "user" && typeVal.str != "assistant")
				continue;
			auto tsVal = "timestamp" in obj;
			if (tsVal is null || tsVal.type != JSONType.string)
				continue;
			auto t = SysTime.fromISOExtString(tsVal.str).stdTime;
			if (expectedFirst == 0)
				expectedFirst = t;
			expectedLast = t;
		}
		assert(expectedFirst != 0 && expectedLast >= expectedFirst);
		assert(marker.firstWorkAt == expectedFirst);
		assert(marker.lastWorkAt == expectedLast);
	}

	// Marker preceded only by attachment rows yields 0/0.
	enum attachmentOnly = `{"type":"attachment","uuid":"att-1","timestamp":"2026-11-29T10:00:00.000Z"}` ~ "\n"
		~ `{"type":"last-prompt","rewound":true,"cutUuid":"cut-1","leafUuid":"att-1","lastPrompt":"hi"}` ~ "\n";
	auto emptyMarkers = claudeRewindMarkers(attachmentOnly);
	assert(emptyMarkers.length == 1);
	assert(emptyMarkers[0].firstWorkAt == 0 && emptyMarkers[0].lastWorkAt == 0);
}
