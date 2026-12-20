module cydo.agent.history_index;

import std.exception : enforce;
import cydo.foundation.json : isOwnedJson;

struct HistoryIndex
{
	string[string] paths;
	bool[string] ambiguous;
	string failure;
}

static assert(isOwnedJson!HistoryIndex);

alias HistoryIndexScan = HistoryIndex function(string root);

final class HistoryLocatorIndex
{
	immutable HistoryIndexScan scan;
	private string[string][string] registered;
	private immutable(HistoryIndex)*[string] scanned;

	this(HistoryIndexScan scan) { this.scan = scan; }

	bool installed(string root) { return (root in scanned) !is null; }

	void install(string root, HistoryIndex snapshot)
	{
		assert(!installed(root), root);
		scanned[root] = cast(immutable(HistoryIndex)*) new HistoryIndex(
			snapshot.paths, snapshot.ambiguous, snapshot.failure);
	}

	string lookup(string root, string id)
	{
		return lookup(root, id, true);
	}

	string lookupForRegistration(string root, string id)
	{
		return lookup(root, id, false);
	}

	private string lookup(string root, string id, bool requireSnapshot)
	{
		auto installedSnapshot = root in scanned;
		assert(installedSnapshot !is null, "History index not prepared for " ~ root);
		if (auto paths = root in registered)
			if (auto path = id in *paths)
				return *path;
		auto snapshot = *installedSnapshot;
		if (snapshot.failure !is null)
		{
			enforce(!requireSnapshot, snapshot.failure);
			return null;
		}
		enforce(!snapshot.ambiguous.get(id, false), "Duplicate Pi history path for " ~ id);
		return snapshot.paths.get(id, null);
	}

	void register(string root, string id, string path)
	{
		if (auto paths = root in registered)
			if (auto existing = id in *paths)
				enforce(*existing == path, "Claude session " ~ id ~ " is already registered at a different history path");
		assign(root, id, path);
	}

	void assign(string root, string id, string path)
	{
		registered[root][id] = path;
	}
}

@("History lookup requires an installed snapshot")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto index = new HistoryLocatorIndex(root => HistoryIndex.init);
	index.register("profile", "session", "registered.jsonl");
	assertThrown!AssertError(index.lookup("profile", "session"));
}

@("History registration precedes the snapshot and rejects conflicting paths")
unittest
{
	import std.exception : assertThrown;

	auto index = new HistoryLocatorIndex(root => HistoryIndex.init);
	index.register("profile", "session", "registered.jsonl");
	index.install("profile", HistoryIndex(["session": "scanned.jsonl"]));
	assert(index.lookup("profile", "session") == "registered.jsonl");
	assertThrown(index.register("profile", "session", "conflict.jsonl"));
}

@("An installed history miss does not rescan for a later transcript")
unittest
{
	import cydo.foundation.testing : TestDir;
	import std.file : exists, write;
	import std.path : buildPath;

	static size_t scans;
	static HistoryIndex scan(string root)
	{
		++scans;
		auto transcript = buildPath(root, "session.jsonl");
		return exists(transcript) ? HistoryIndex(["session": transcript]) : HistoryIndex.init;
	}

	auto scratch = TestDir("history-index");
	scans = 0;
	auto index = new HistoryLocatorIndex(&scan);
	index.install(scratch.path, index.scan(scratch.path));
	assert(index.lookup(scratch.path, "session") is null);
	write(buildPath(scratch.path, "session.jsonl"), "");
	assert(index.lookup(scratch.path, "session") is null);
	assert(scans == 1);
}

@("History lookup rejects an ambiguous ID")
unittest
{
	import std.exception : assertThrown;

	auto index = new HistoryLocatorIndex(root => HistoryIndex.init);
	index.install("profile", HistoryIndex(ambiguous: ["session": true]));
	assertThrown(index.lookup("profile", "session"));
}

@("A failed history snapshot reports its error only for unregistered IDs")
unittest
{
	import std.exception : collectException;

	auto index = new HistoryLocatorIndex(root => HistoryIndex.init);
	index.install("profile", HistoryIndex(failure: "history directory is unreadable"));
	index.register("profile", "known", "registered.jsonl");
	assert(index.lookup("profile", "known") == "registered.jsonl");
	auto error = collectException(index.lookup("profile", "unknown"));
	assert(error !is null && error.msg == "history directory is unreadable");
}
