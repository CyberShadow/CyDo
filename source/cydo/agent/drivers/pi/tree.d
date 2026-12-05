module cydo.agent.drivers.pi.tree;

import ae.utils.json : JSONExtras, JSONName, JSONOptional, JSONPartial, jsonParse;
import ae.utils.time.types : AbsTime;
import cydo.agent.drivers.pi.rpc : EntriesReply, TypeProbe;
import cydo.protocol : parseIso8601Timestamp;
import std.exception : enforce;
import std.algorithm.searching : findSplit;
import std.typecons : Nullable;

@JSONPartial struct SessionHeader
{
	string type;
	@JSONName("version") int sessionVersion;
	string id;
	string cwd;
	@JSONOptional string parentSession;
	string timestamp;
	JSONExtras extras;
}

SessionHeader parseHeader(string line)
{
	auto header = jsonParse!SessionHeader(line);
	enforce(header.type == "session", "Missing Pi session header");
	enforce(header.sessionVersion == 3, "Unsupported Pi session version");
	return header;
}

/// One-based physical line numbers outside the active history.
int[] inactiveLines(string content)
{
	struct Node
	{
		string parentId;
		int line;
		bool validated;
	}
	Node[string] nodes;
	string leaf;
	bool[] active;

	auto remainder = content;
	int lineNumber = 1;
	for (; ; ++lineNumber)
	{
		auto parts = remainder.findSplit("\n");
		if (parts[1].length == 0)
			break;
		auto line = parts[0];
		remainder = parts[2];
		active ~= lineNumber == 1;
		if (lineNumber == 1)
		{
			parseHeader(line);
			continue;
		}
		@JSONPartial static struct AncestryProbe
		{
			string id;
			@JSONOptional string parentId;
		}
		auto entry = jsonParse!AncestryProbe(line);
		enforce(entry.id.length > 0 && entry.id !in nodes, "Missing or duplicate Pi entry ID");
		nodes[entry.id] = Node(entry.parentId, lineNumber);
		leaf = entry.id;
	}
	enforce(active.length > 0, "Missing complete Pi session header");
	if (remainder.length > 0)
		active ~= false;

	// Validate all branches, including those that will be inactive.
	foreach (id, ref node; nodes)
	{
		string current = id;
		string[] path;
		while (current.length > 0)
		{
			auto next = current in nodes;
			enforce(next !is null, "Missing Pi entry parent: " ~ current);
			if (next.validated)
				break;
			// A node visited from this start remains unvalidated until the walk ends.
			enforce(next.line > 0, "Cycle in Pi session history");
			next.line = -next.line;
			path ~= current;
			current = next.parentId;
		}
		foreach (visited; path)
		{
			auto next = visited in nodes;
			next.line = -next.line;
			next.validated = true;
		}
	}
	while (leaf.length > 0)
	{
		auto node = leaf in nodes;
		active[node.line - 1] = true;
		leaf = node.parentId;
	}

	int[] inactive;
	foreach (index, isActive; active)
		if (!isActive)
			inactive ~= cast(int) index + 1;
	return inactive;
}

@JSONPartial private struct WorkRecord
{
	string timestamp;
	@JSONPartial static struct MessageRole
	{
		string role;
	}
	MessageRole message;
}

bool isPrompt(string line)
{
	return jsonParse!TypeProbe(line).type == "message"
		&& jsonParse!WorkRecord(line).message.role == "user";
}

Nullable!AbsTime workRecordTime(string line)
{
	if (jsonParse!TypeProbe(line).type != "message")
		return Nullable!AbsTime.init;
	auto entry = jsonParse!WorkRecord(line);
	switch (entry.message.role)
	{
	case "user", "assistant", "toolResult":
		return Nullable!AbsTime(parseIso8601Timestamp(entry.timestamp));
	default:
		return Nullable!AbsTime.init;
	}
}

/// Validate a get_entries response before accepting its advertised leaf.
bool extendsLeaf(string previousLeaf, EntriesReply batch)
{
	auto parent = previousLeaf;
	bool[string] seen;
	if (parent.length > 0)
		seen[parent] = true;
	foreach (ref entry; batch.entries)
	{
		if (entry.parentId != parent || entry.id.length == 0 || entry.id in seen)
			return false;
		parent = entry.id;
		seen[parent] = true;
	}
	return batch.leafId == parent;
}

@("Pi history retains only the active branch")
unittest
{
	import std.array : array;
	import std.range : iota;

	assert(inactiveLines(import("pi/branched.jsonl")) == iota(9, 32).array);
}

@("Pi history excludes an unterminated final record")
unittest
{
	enum fixture = import("pi/retries.jsonl");
	static assert(fixture[$ - 1] == '\n');
	assert(inactiveLines(fixture[0 .. $ - 1]) == [31]);
}

@("Pi rejects unsupported session versions")
unittest
{
	import std.exception : assertThrown;

	assertThrown!Exception(inactiveLines(
		`{"type":"session","version":2,"id":"session","cwd":"/work","timestamp":"2026-12-05T00:00:00.000Z"}` ~ "\n"));
}

@("Pi rejects invalid session ancestry")
unittest
{
	import std.exception : collectException;

	enum header = `{"type":"session","version":3,"id":"session","cwd":"/work","timestamp":"2026-12-05T00:00:00.000Z"}` ~ "\n";
	enum root = `{"type":"label","id":"a","parentId":null,"timestamp":"2026-12-05T00:00:00.000Z"}` ~ "\n";
	enum orphan = `{"type":"label","id":"b","parentId":"missing","timestamp":"2026-12-05T00:00:00.000Z"}` ~ "\n";
	enum cycle = `{"type":"label","id":"a","parentId":"b","timestamp":"2026-12-05T00:00:00.000Z"}` ~ "\n"
		~ `{"type":"label","id":"b","parentId":"a","timestamp":"2026-12-05T00:00:00.000Z"}` ~ "\n";

	assert(inactiveLines(header ~ root).length == 0);
	foreach (invalid; [
		root ~ root,
		root ~ orphan,
		cycle,
	])
		assert(collectException(inactiveLines(header ~ invalid)) !is null, invalid);
}

@("Pi accepts consecutive entry batches and rejects a different branch")
unittest
{
	auto first = jsonParse!EntriesReply(
		`{"entries":[{"type":"label","id":"a","parentId":null,"timestamp":"2026-12-05T00:00:00.000Z"}],"leafId":"a"}`);
	auto second = jsonParse!EntriesReply(
		`{"entries":[{"type":"label","id":"b","parentId":"a","timestamp":"2026-12-05T00:00:00.000Z"},`
		~ `{"type":"label","id":"c","parentId":"b","timestamp":"2026-12-05T00:00:00.000Z"}],"leafId":"c"}`);

	assert(extendsLeaf(null, first));
	assert(extendsLeaf(first.leafId, second));
	assert(!extendsLeaf("other-leaf", second));
}
