module cydo.workflow.history.jsonl_store;

version (unittest) import cydo.foundation.testing : TestDir;

import core.lifetime : move;

import cydo.agent.contract : Agent;

import cydo.workflow.history.jsonl_edit : replaceUserMessageContent;

import std.format : format;
import std.string : representation;

import ae.sys.data : Data;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, isOwnedJson, jsonParse, toJson;

import cydo.foundation.text.jsonl : completeJsonlPrefix, jsonlRows, readCompleteJsonl;
import cydo.protocol : HistoryBoundary, HistoryBoundaryKind, TaskEventEnvelope, TranslatedEvent, translatedEventAs;
import cydo.protocol.context_order : ContextOrder;
import cydo.agent.contract : InterruptedToolCallRepair;
import cydo.domain.storage.persistence : Durability, LoadedHistory, Persistence, createForkTask, noSourceLine;
import cydo.agent.contract : HistoryAccess;
import cydo.runtime.config : AgentDriver;

struct HistorySnapshotBoundary
{
	HistoryBoundary boundary;
	bool opensConversation;
	int firstLine;
	int lastLine;
}

/// A validated read of a file-backed history. Operations derive their
/// changes from these complete rows, including when the file has since grown.
struct HistorySnapshot
{
	string content;
	bool[int] ineligible;
	HistorySnapshotBoundary[] boundaries;
	bool lastUserAnchorAmbiguous;
	bool hasPartialTail;

	bool find(string anchor, out HistorySnapshotBoundary result) const
	{
		bool found;
		foreach (ref candidate; boundaries)
		{
			if (candidate.boundary.anchor != anchor)
				continue;
			assert(!found, "persisted history boundary anchor must be unique");
			result = candidate;
			found = true;
		}
		return found;
	}

	int completeRowCount() const
	{
		import std.algorithm : count;
		return cast(int) content.count('\n');
	}

	string lastUserAnchor() const
	{
		assert(!lastUserAnchorAmbiguous, "Native conversation undo requires an unambiguous user UUID");
		foreach_reverse (ref entry; boundaries)
			if (entry.boundary.kind == HistoryBoundaryKind.user)
				return entry.boundary.anchor;
		assert(false, "Native conversation undo requires a user boundary");
	}
}

static assert(isOwnedJson!HistorySnapshot);

package(cydo)
/// Inject agent_name into session/init events whose translation pipeline
/// didn't have per-task agent name (history replay paths).
string injectAgentNameIntoSessionInit(string translated, string agentName)
{
	if (agentName.length == 0)
		return translated;
	@JSONPartial static struct InitHead { string type; @JSONOptional string agent_name; }
	auto head = translatedEventAs!InitHead(translated);
	if (head.type != "session/init" || head.agent_name.length > 0)
		return translated;
	return translated[0 .. $ - 1] ~ `,"agent_name":` ~ toJson(agentName) ~ `}`;
}

/// Load task history from a JSONL file.
/// Returns events wrapped in file-event envelopes paired with raw source lines.
/// translateLine is called for each line to allow agent-specific translation.
/// The delegate receives (line, 1-based lineNum) and returns zero or more translated
/// event pairs (empty array = skip, one element = normal, two = compaction injection).
/// A bounded snapshot ends at the last complete record within maxBytes.
/// finishReplay flushes translated events deferred beyond the last line.
LoadedHistory loadTaskHistory(int tid, string jsonlPath,
	TranslatedEvent[] delegate(string, int) translateLine,
	ulong maxBytes = ulong.max,
	TranslatedEvent[] delegate() finishReplay = null)
{
	import std.file : read;
	import cydo.foundation.platform.fs : exists = pathExists;

	if (jsonlPath.length == 0 || !exists(jsonlPath))
		return LoadedHistory();

	auto content = cast(string) read(jsonlPath, cast(size_t) maxBytes);
	if (maxBytes != ulong.max)
		content = completeJsonlPrefix(content);
	return toLoadedHistory(loadTaskHistoryContent(tid, content, translateLine, finishReplay));
}

package(cydo) struct StagedHistory
{
	string[] envelopes;
	string[] rawSource;
	int[] sourceLine;
}

static assert(isOwnedJson!StagedHistory);

package(cydo) LoadedHistory toLoadedHistory(StagedHistory staged)
{
	LoadedHistory result;
	foreach (envelope; staged.envelopes)
		result.history ~= Data(envelope.representation);
	result.rawSource = staged.rawSource;
	result.sourceLine = staged.sourceLine;
	return move(result);
}

package(cydo) StagedHistory loadTaskHistoryContent(int tid, string content,
	TranslatedEvent[] delegate(string, int) translateLine,
	TranslatedEvent[] delegate() finishReplay = null,
	scope void delegate(size_t, string) onStaged = null)
{
	StagedHistory result;
	ContextOrder contextOrder;
	int lineNum = 0;
	void appendTranslated(TranslatedEvent[] translated, int sourceLine)
	{
		foreach (t; contextOrder.order(translated))
		{
			auto injected = toJson(TaskEventEnvelope(tid, t.ts.stdTime,
				JSONFragment(t.translated)));
			if (onStaged !is null)
				onStaged(result.envelopes.length, t.translated);
			result.envelopes ~= injected;
			result.rawSource ~= t.raw;
			result.sourceLine ~= t.raw is null
				? noSourceLine
				: (t.sourceLine != noSourceLine ? t.sourceLine : sourceLine);
		}
	}
	foreach (line; content.jsonlRows)
	{
		lineNum++;
		if (line.length == 0)
			continue;

		appendTranslated(translateLine(line, lineNum), lineNum);
	}
	if (finishReplay !is null)
	{
		auto flushed = finishReplay();
		foreach (t; flushed)
			assert(t.raw is null || t.sourceLine != noSourceLine,
				"Deferred history events must carry their source line");
		appendTranslated(flushed, noSourceLine);
	}
	return result;
}

@("Stored Claude capture context follows its owner and setup anchor")
unittest
{
	import ae.utils.array : as;
	import cydo.foundation.json : JSONOptional;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_transcript_fixtures : manualCompaction, mirrorCombined, nativeRewind;
	import cydo.domain.tasks.model : extractEventFromEnvelope;
	import cydo.protocol.context_order : ContextTarget;

	@JSONPartial static struct Probe
	{
		string type;
		@JSONOptional string item_type, item_id, uuid, setup_anchor;
		@JSONOptional ContextTarget owner;
	}
	foreach (capture; [manualCompaction, mirrorCombined, nativeRewind])
	{
		auto driver = new ClaudeCodeAgent;
		auto replay = driver.createHistoryReplay();
		auto inactive = driver.inactiveHistoryLines(capture);
		auto loaded = toLoadedHistory(loadTaskHistoryContent(1, capture,
			(string row, int line) => line in inactive ? null : replay.translateHistoryLine(row, line),
			replay.finishHistoryReplay));
		bool[ContextTarget] established;
		int records;
		foreach (ref frame; loaded.history)
			frame.enter((scope const(ubyte)[] bytes) {
				auto probe = jsonParse!Probe(extractEventFromEnvelope(bytes.as!(char[])));
				if (probe.type == "agent/context")
				{
					assert(probe.owner in established, probe.uuid);
					assert(!probe.setup_anchor.length ||
						ContextTarget("message", probe.setup_anchor) in established, probe.uuid);
					++records;
				}
				else
				{
					auto target = ContextOrder.target(probe.type, probe.item_type, probe.item_id, probe.uuid);
					if (target.id.length)
						established[ContextTarget(target.kind, target.id.idup)] = true;
				}
			});
		assert(records > 0);
	}
}

@("Stored Pi history initializes the session before metadata, the prompt and the interrupted turn")
unittest
{
	import cydo.agent.drivers.pi.translate : createHistoryReplay;
	import cydo.agent.drivers.pi.tree : inactiveLines;
	import cydo.protocol : translatedEventHead;
	import std.algorithm.searching : canFind;

	enum capture = import("pi/aborted-tool.jsonl");
	auto inactive = inactiveLines(capture);
	auto replay = createHistoryReplay();
	auto loaded = toLoadedHistory(loadTaskHistoryContent(1, capture,
		(string row, int line) => inactive.canFind(line) ? null : replay.translateHistoryLine(row, line),
		replay.finishHistoryReplay));

	assert(loaded.history.length > 0);
	string[] lifecycle;
	foreach (index, ref frame; loaded.history)
	{
		auto envelope = jsonParse!TaskEventEnvelope(cast(string) frame.toGC());
		auto head = translatedEventHead(envelope.event.json);
		if (index == 0)
			assert(head.type == "session/init", head.type);
		switch (head.type)
		{
		case "session/init", "session/metadata", "turn/stop", "turn/result":
			lifecycle ~= head.type;
			break;
		case "item/started":
			if (head.item_type == "user_message")
				lifecycle ~= head.item_type;
			break;
		default:
			break;
		}
	}
	assert(lifecycle == ["session/init", "session/metadata", "user_message", "turn/stop", "turn/result"]);
}

version (unittest) package(cydo) enum translateTestHistoryRow = delegate TranslatedEvent[](string line, int)
{
	import cydo.protocol : ProcessStderrEvent;
	return [TranslatedEvent(toJson(ProcessStderrEvent.init), line)];
};


struct ForkResult
{
	int tid = -1;
	string agentSessionId;
	string destinationPath;
}

struct HistoryForkDestination
{
	string sessionId;
	string path;
}

/// Fork a task through the resolved 1-based physical line.
/// Creates a new JSONL file at an explicit target and a corresponding DB row.
/// rewriteSessionIdFn rewrites session ID references in each JSONL line.
ForkResult forkTask(ref Persistence persistence, int sourceTid,
	const ref HistoryAccess source, string content, int lastKeptLine, string projectPath,
	string workspace, string title, const ref HistoryForkDestination destination,
	string delegate(string line, string oldId, string newId) rewriteSessionIdFn,
	bool[int] delegate(string content, scope bool delegate(int line) dropped, string path) dependentFn,
	string description = "", string taskType = "", string agentName = "claude",
	int settingsTid = -1)
{
	import std.algorithm : splitter;
	import std.file : mkdirRecurse, write;
	import std.path : dirName, isAbsolute;
	assert(destination.sessionId.length > 0 && destination.path.length > 0
		&& isAbsolute(destination.path),
		"History fork destination must provide an absolute path and session ID");

	assert(lastKeptLine > 0, "History fork requires a resolved physical line");
	auto dependent = dependentFn(content, line => line > lastKeptLine, source.path);
	string output;
	int lineNum;
	foreach (line; content.splitter('\n'))
	{
		lineNum++;
		if (lineNum > lastKeptLine)
			break;
		if (lineNum !in dependent)
			output ~= rewriteSessionIdFn(line, source.sessionId, destination.sessionId) ~ "\n";
	}

	// Ensure the destination directory exists (e.g. copilot creates per-session
	// subdirectories: COPILOT_HOME/session-state/{newSessionId}/events.jsonl).
	{
		auto destDir = dirName(destination.path);
		if (destDir.length > 0)
			mkdirRecurse(destDir);
	}
	write(destination.path, output);

	// Create DB entry with the new agent session ID
	return ForkResult(createForkTask(persistence, sourceTid, destination.sessionId,
		projectPath, workspace, title, description, taskType, agentName, settingsTid),
		destination.sessionId, destination.path);
}

class AmbiguousClaudePromptUuid : Exception
{
	this(string uuid)
	{
		super("Message UUID is ambiguous in history: " ~ uuid);
	}
}

bool editClaudeJsonlMessage(string path, Agent agent, string uuid, string content)
{
	import std.file : exists, write;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	if (path.length == 0 || !exists(path))
		return false;
	string tail;
	auto prefix = readCompleteJsonl(path, tail);
	auto verdict = ClaudeCodeAgent.historyPromptUuids(prefix);
	if (verdict.ambiguous(uuid))
		throw new AmbiguousClaudePromptUuid(uuid);
	auto isPrompt = verdict.contains(uuid);
	auto output = editJsonlMessageContent(prefix, uuid,
		(line, number, id) => agent.historyRecordIdMatchesLine(line, number, id)
			&& (!isPrompt || agent.isHistoryPrompt(line)),
		line => replaceUserMessageContent(line, content), isPrompt);
	if (output.length == 0)
		return false;
	write(path, output ~ tail);
	return true;
}

/// Edit the first matching message in a JSONL file.
bool editJsonlMessage(string jsonlPath, string targetId,
	bool delegate(string line, int lineNum, string id) matchFn,
	string delegate(string line) editFn)
{
	import std.file : exists, readText, write;
	if (jsonlPath.length == 0 || !exists(jsonlPath))
		return false;
	auto output = editJsonlMessageContent(readText(jsonlPath), targetId, matchFn, editFn, false);
	if (output.length == 0)
		return false;
	write(jsonlPath, output);
	return true;
}

private string editJsonlMessageContent(string content, string targetId,
	bool delegate(string, int, string) matchFn, string delegate(string) editFn, bool editIdenticalCopies)
{
	string output, matched, replacement;
	int lineNum;
	foreach (line; content.jsonlRows)
	{
		++lineNum;
		if (line.length == 0)
			continue;

		if (matched.length == 0 && matchFn(line, lineNum, targetId))
		{
			matched = line;
			replacement = editFn(line);
			output ~= replacement ~ "\n";
		}
		else if (editIdenticalCopies && line == matched)
			output ~= replacement ~ "\n";
		else
			output ~= line ~ "\n";
	}
	return matched.length ? output : null;
}

/// Apply a driver's interrupted-tool-call repair to an on-disk session file.
///
/// This is deliberately best-effort: Claude 2.1.220 and Codex 0.144.1 own
/// these third-party session formats, and their real behavior is pinned by the
/// continuation e2e tests. A vendor-format change must not make process exit
/// fail, but no-match and exception logging keeps that degradation visible.
/// Returns the removed native interruption UUID only after the file was
/// successfully rewritten. Every no-match or I/O failure returns null.
string repairInterruptedToolCallFile(lazy string resolvePath,
	InterruptedToolCallRepair delegate(string[] lines) repairFn, void delegate() beforeRewrite)
{
	import std.array : array, join;
	import std.file : exists, write;
	import std.logger : infof, warningf;
	string jsonlPath;
	try
	{
		jsonlPath = resolvePath;
		if (jsonlPath.length == 0 || !exists(jsonlPath))
			return null;

		string tail;
		auto prefix = readCompleteJsonl(jsonlPath, tail);
		auto repaired = repairFn(prefix.jsonlRows.array);
		if (repaired is null)
		{
			infof("Interrupted tool-call repair did not match %s", jsonlPath);
			return null;
		}

		auto content = repaired.lines.length ? repaired.lines.join("\n") ~ "\n" : "";
		beforeRewrite();
		write(jsonlPath, content ~ tail);
		return repaired.removedInterruptionUuid.length > 0
			? repaired.removedInterruptionUuid
			: null;
	}
	catch (Exception e)
	{
		warningf("Interrupted tool-call repair failed for %s: %s", jsonlPath,
			e.msg);
		return null;
	}
}

unittest
{
	import core.sys.posix.sys.stat : chmod;
	import std.file : mkdirRecurse, readText, rmdirRecurse, write;
	import std.path : buildPath;
	import std.string : toStringz;

	auto scratch = TestDir("js");
	auto dir = buildPath(scratch.path, "cydo-persist-interrupted-tool-call-repair");
	mkdirRecurse(dir);
	scope(exit) rmdirRecurse(dir);

	auto jsonlPath = buildPath(dir, "events.jsonl");
	write(jsonlPath, "not json\n");
	InterruptedToolCallRepair delegate(string[]) noRepair =
		(string[] lines) { return null; };
	assert(repairInterruptedToolCallFile(jsonlPath, noRepair,
		() { assert(0, "No rewrite expected"); }) is null);
	assert(repairInterruptedToolCallFile(buildPath(dir, "missing.jsonl"), noRepair,
		() { assert(0, "No rewrite expected"); }) is null);

	InterruptedToolCallRepair delegate(string[]) rewriteWithoutMarker =
		(string[] lines) {
			return new InterruptedToolCallRepair(["rewritten"]);
		};
	size_t rewrites;
	assert(repairInterruptedToolCallFile(jsonlPath, rewriteWithoutMarker,
		() {
			assert(readText(jsonlPath) == "not json\n");
			++rewrites;
		}) is null);
	assert(rewrites == 1 && readText(jsonlPath) == "rewritten\n");

	InterruptedToolCallRepair delegate(string[]) rewriteMarker =
		(string[] lines) {
			return new InterruptedToolCallRepair(["repaired"], "u2");
		};
	assert(repairInterruptedToolCallFile(jsonlPath, rewriteMarker,
		() { ++rewrites; }) == "u2");
	assert(rewrites == 2 && readText(jsonlPath) == "repaired\n");

	auto readOnlyPath = buildPath(dir, "read-only.jsonl");
	write(readOnlyPath, "before\n");
	assert(chmod(readOnlyPath.toStringz, 256) == 0); // 0400
	scope(exit) chmod(readOnlyPath.toStringz, 384); // 0600
	assert(repairInterruptedToolCallFile(readOnlyPath, rewriteMarker,
		() {}) is null);
}

@("Claude interrupted tool-call repair preserves the unfinished transcript tail")
unittest
{
	import std.array : join;
	import std.file : getSize, readText, remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.protocol : translatedEventHead;

	auto scratch = TestDir("js");
	auto path = buildPath(scratch.path, "history.jsonl");
	scope(exit) remove(path);

	enum assistant = `{"type":"assistant","uuid":"a1","message":{"id":"m1","role":"assistant","content":[{"type":"tool_use","id":"toolu_switch","name":"mcp__cydo__SwitchMode","input":{}}]}}`;
	enum rejected = `{"type":"user","uuid":"u1","parentUuid":"a1","message":{"role":"user","content":[{"type":"tool_result","content":"The user doesn't want to proceed with this tool use.","is_error":true,"tool_use_id":"toolu_switch"}]},"toolUseResult":"User rejected tool use","toolDenialKind":"user-rejected"}`;
	enum interrupted = `{"type":"user","uuid":"u2","parentUuid":"u1","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}`;
	enum tail = `  {"type":"last-prompt","leafUuid":`;
	write(path, [assistant, rejected, interrupted].join("\n") ~ "\n" ~ tail);

	auto agent = new ClaudeCodeAgent;
	assert(repairInterruptedToolCallFile(path,
		lines => agent.repairInterruptedToolCall(lines, "mcp__cydo__SwitchMode", "RESULT", JSONFragment.init),
		() {}) == "u2");

	auto content = readText(path);
	auto prefix = completeJsonlPrefix(content);
	assert(content[prefix.length .. $] == tail);
	assert(agent.inactiveHistoryLines(prefix, path) is null);

	auto replay = agent.createHistoryReplay();
	auto loaded = loadTaskHistory(1, path, replay.translateHistoryLine, getSize(path), replay.finishHistoryReplay);
	assert(loaded.history.length > 0);
	foreach (ref event; loaded.history)
	{
		auto envelope = jsonParse!TaskEventEnvelope(cast(string) event.toGC());
		assert(translatedEventHead(envelope.event.json).type != "agent/unrecognized");
	}
}

/// Replace the JSONL line at 1-based lineNum with zero, one, or many lines.
/// Returns true if the target line was found and spliced.
bool spliceJsonlByLine(string jsonlPath, int lineNum, string[] newLines, bool completeOnly = false)
{
	import std.file : exists, readText, write;
	if (jsonlPath.length == 0 || !exists(jsonlPath) || lineNum == noSourceLine)
		return false;

	string tail;
	auto prefix = completeOnly ? readCompleteJsonl(jsonlPath, tail) : readText(jsonlPath);
	string output;
	bool found = false;
	int currentLineNum = 0;
	foreach (line; prefix.jsonlRows)
	{
		currentLineNum++;
		if (line.length == 0)
			continue;

		if (!found && currentLineNum == lineNum)
		{
			found = true;
			foreach (newLine; newLines)
				output ~= newLine ~ "\n";
		}
		else
			output ~= line ~ "\n";
	}

	if (!found)
		return false;

	write(jsonlPath, output ~ tail);
	return true;
}

unittest
{
	import std.array : join;
	import std.file : mkdirRecurse, rmdirRecurse, write, readText;
	import std.path : buildPath;

	auto scratch = TestDir("js");
	auto dir = buildPath(scratch.path, "cydo-persist-splice-jsonl-by-line");
	mkdirRecurse(dir);
	scope(exit) rmdirRecurse(dir);

	auto jsonlPath = buildPath(dir, "events.jsonl");
	write(jsonlPath, [`{"a":1}`, "", `{"b":2}`, `{"c":3}`].join("\n") ~ "\n");

	assert(spliceJsonlByLine(jsonlPath, 3,
		[`{"x":1}`, `{"y":2}`]));
	assert(readText(jsonlPath) == [`{"a":1}`, `{"x":1}`, `{"y":2}`, `{"c":3}`, ""].join("\n"));

	assert(spliceJsonlByLine(jsonlPath, 0, [`{"ignored":true}`]) == false);
	assert(spliceJsonlByLine(jsonlPath, 2, []));
	assert(readText(jsonlPath) == [`{"a":1}`, `{"y":2}`, `{"c":3}`, ""].join("\n"));

	assert(spliceJsonlByLine(jsonlPath, 99, [`{"ignored":true}`]) == false);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, write, readText;
	import std.path : buildPath;
	import std.string : replace;
	import cydo.agent.contract : Agent;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("js");
	auto root = buildPath(scratch.path, "cydo-explicit-history-fork");
	scope(exit)
		if (exists(root))
			rmdirRecurse(root);

	auto dbPath = buildPath(root, "cydo.db");
	mkdirRecurse(root);
	auto persistence = Persistence(dbPath, Durability.fast);
	auto sourceTid = persistence.createTask("", "/tmp/fork-project", "claude");
	enum overrides = `{"effort":"high","read_only":false}`;
	persistence.setOverrides(sourceTid, overrides);
	Agent agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, buildPath(root, "profile"));
	auto sourcePath = buildPath(profile.root, "projects", "-tmp-fork-project",
		"source-session.jsonl");
	mkdirRecurse(buildPath(profile.root, "projects", "-tmp-fork-project"));
	enum first = `{"type":"system","sessionId":"source-session","content":"first"}`;
	enum second = `{"type":"system","sessionId":"source-session","content":"second"}`;
	enum tail = `{"type":"last-prompt","rewound":true,"leafUuid":`;
	auto prefix = first ~ "\n" ~ second ~ "\n";
	write(sourcePath, prefix ~ tail);
	auto source = HistoryAccess(agent, profile, "source-session", sourcePath);
	auto destination = HistoryForkDestination("child-session",
		buildPath(root, "explicit", "nested", "child.jsonl"));

	string rewrite(string line, string oldId, string newId)
	{
		return line.replace(oldId, newId);
	}

	auto validated = readCompleteJsonl(source.path);
	write(source.path, validated.replace("first", "changed") ~ "source-session first\n");
	auto result = forkTask(persistence, sourceTid, source, validated, 1, "/tmp/fork-project",
		"", "parent", destination, &rewrite, &agent.historyLinesDependentOn);
	assert(result.tid > 0);
	assert(result.agentSessionId == destination.sessionId);
	assert(result.destinationPath == destination.path);
	assert(readText(destination.path) == first.replace("source-session", "child-session") ~ "\n");
	import std.algorithm : find;
	auto forkRows = persistence.loadTasks().find!(row => row.tid == result.tid);
	assert(forkRows.length > 0 && forkRows[0].overrides == overrides);

	import std.exception : collectException;
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
	write(sourcePath, prefix ~ tail ~ "\n");
	auto error = collectException!ClaudeHistoryError(
		truncateJsonl(sourcePath, readCompleteJsonl(sourcePath), 2,
			&agent.historyLinesDependentOn));
	assert(error !is null && error.sessionPath == sourcePath && error.physicalLine.get == 3
		&& error.field == "record");
	assert(readText(sourcePath) == prefix ~ tail ~ "\n");

	write(sourcePath, prefix ~ tail);
	assert(truncateJsonl(sourcePath, readCompleteJsonl(sourcePath), 2,
			&agent.historyLinesDependentOn) == 1);
	assert(readText(sourcePath) == first ~ "\n");
}

/// Truncate a task's JSONL beginning at the resolved 1-based physical line.
int truncateJsonl(string jsonlPath, string content, int firstRemovedLine,
	bool[int] delegate(string content, scope bool delegate(int line) dropped, string path) dependentFn)
{
	import std.algorithm : splitter;
	import std.file : write;
	assert(firstRemovedLine > 0, "History truncation requires a resolved physical line");
	auto dependent = dependentFn(content, line => line >= firstRemovedLine, jsonlPath);
	int removedCount = 0;
	string output;
	int lineNum;
	foreach (line; content.splitter('\n'))
	{
		lineNum++;
		if (lineNum >= firstRemovedLine || lineNum in dependent)
			removedCount += line.length > 0 && line != "\r";
		else
			output ~= line ~ "\n";
	}

	write(jsonlPath, output);
	return removedCount;
}

/// Replay-eligible records after the resolved 1-based physical line.
string[] countedHistoryRowsAfter(string content, int targetLine,
	bool delegate(string line) countFn, const bool[int] ineligible)
{
	assert(targetLine > 0, "History preview requires a resolved physical line");
	string[] rows;
	int lineNum;
	foreach (line; content.jsonlRows)
		if (++lineNum > targetLine && line.length && lineNum !in ineligible && countFn(line))
			rows ~= line;
	return rows;
}

int countHistoryLinesAfter(string content, int targetLine,
	bool delegate(string line) countFn, const bool[int] ineligible)
{
	return cast(int) countedHistoryRowsAfter(content, targetLine, countFn, ineligible).length;
}

string historyRowAt(string content, int targetLine)
{
	int lineNum;
	foreach (line; content.jsonlRows)
		if (++lineNum == targetLine)
			return line;
	assert(false, "History row must be a resolved physical line");
}

unittest
{
	bool forkable(string row) { return row != "meta"; }
	enum content = "kept\nselected\ncounted\nmeta\nineligible\nlast\n";
	auto rows = countedHistoryRowsAfter(content, 2, &forkable, [5: true]);
	assert(rows == ["counted", "last"]);
	assert(rows.length == countHistoryLinesAfter(content, 2, &forkable, [5: true]));
	assert(historyRowAt(content, 2) == "selected");
}

/// Find the UUID of the first type:"user" message appearing after the line
/// matching forkId.  Returns null if not found.
string findNextUserUuid(string jsonlPath, string forkId,
	bool delegate(string line, int lineNum, string forkId) matchFn)
{
	import std.file : exists;
	import cydo.foundation.json : SerializedObject;
	if (jsonlPath.length == 0 || !exists(jsonlPath))
		return null;

	@JSONPartial static struct UserProbe { JSONFragment type, uuid; }
	alias Value = SerializedObject!();

	bool pastTarget = false;
	int lineNum = 0;
	foreach (line; readCompleteJsonl(jsonlPath).jsonlRows)
	{
		lineNum++;
		if (line.length == 0)
			continue;

		if (!pastTarget)
		{
			if (matchFn(line, lineNum, forkId))
				pastTarget = true;
			continue;
		}

		UserProbe probe;
		try
			probe = jsonParse!UserProbe(line);
		catch (Exception)
			continue;
		if (probe.type.json is null || probe.uuid.json is null)
			continue;
		auto type = jsonParse!Value(probe.type.json);
		if (type.type != Value.Type.string_ || type.deserializeTo!string != "user")
			continue;
		auto uuid = jsonParse!Value(probe.uuid.json);
		if (uuid.type == Value.Type.string_)
		{
			auto id = uuid.deserializeTo!string;
			if (id.length > 0)
				return id;
		}
	}
	return null;
}

unittest
{
	import std.algorithm : canFind;
	import std.array : join;
	import std.file : mkdirRecurse, readText, rmdirRecurse, write;
	import std.path : buildPath;

	auto scratch = TestDir("js");
	auto dir = buildPath(scratch.path, "cydo-persist-find-next-user-uuid");
	mkdirRecurse(dir);
	scope(exit) rmdirRecurse(dir);

	auto jsonlPath = buildPath(dir, "events.jsonl");
	auto jsonl = [
		`{"type":"queue-operation","operation":"enqueue","content":"steer"}`,
		`{"type":"progress","stage":"queued"}`,
		`{"type":"user","uuid":"user-echo-1","message":{"content":"steer"}}`,
		`{"type":"assistant","uuid":"assistant-1","message":{"content":"ok"}}`,
	].join("\n") ~ "\n";
	write(jsonlPath, jsonl);

	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	auto agent = new ClaudeCodeAgent();
	auto matchEnqueue = &agent.forkIdMatchesLine;

	assert(findNextUserUuid(jsonlPath, "enqueue-1", matchEnqueue) == "user-echo-1");

	bool delegate(string) countForkable = (string line) =>
		line.canFind(`"type":"user"`) || line.canFind(`"type":"assistant"`);
	assert(countHistoryLinesAfter(readText(jsonlPath), 1, countForkable, null) == 2);
}

@("Claude fork lookup skips nested users and non-string UUIDs")
unittest
{
	import std.array : join;
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto scratch = TestDir("js");
	auto dir = scratch.path;

	auto path = buildPath(dir, "events.jsonl");
	write(path, [
		`{"type":"queue-operation","operation":"enqueue","content":"steer"}`,
		`{"data":{"type":"user","uuid":"nested"},"type":"progress","uuid":"progress-1"}`,
		`{"type":"user","uuid":123}`,
		`{"uuid":"user-echo-1","type":"user","message":{"content":"steer"}}`,
	].join("\n") ~ "\n");

	auto agent = new ClaudeCodeAgent();
	assert(findNextUserUuid(path, "enqueue-1", &agent.forkIdMatchesLine) == "user-echo-1");
}

unittest
{
	import std.array : join;
	import std.file : mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath;

	auto scratch = TestDir("js");
	auto dir = buildPath(scratch.path, "cydo-persist-load-history-maxbytes");
	mkdirRecurse(dir);
	scope(exit) rmdirRecurse(dir);

	auto jsonlPath = buildPath(dir, "events.jsonl");
	// Three lines; first two are exactly N bytes, third is M bytes beyond.
	auto line1 = `{"type":"user","uuid":"u1","message":{"content":"a"}}`;
	auto line2 = `{"type":"assistant","uuid":"a1","message":{"content":"b"}}`;
	auto line3 = `{"type":"user","uuid":"u2","message":{"content":"c"}}`;
	auto jsonl = line1 ~ "\n" ~ line2 ~ "\n" ~ line3 ~ "\n";
	write(jsonlPath, jsonl);

	// N bytes: just the first two lines (including both newlines).
	ulong n = (line1 ~ "\n" ~ line2 ~ "\n").length;

	// The test translator emits one event per row with its original source.
	auto partial = loadTaskHistory(1, jsonlPath, translateTestHistoryRow, n);
	assert(partial.history.length == 2, "expected 2 events for partial read");
	assert(partial.sourceLine == [1, 2], "expected source lines for partial read");

	auto full = loadTaskHistory(1, jsonlPath, translateTestHistoryRow, ulong.max);
	assert(full.history.length == 3, "expected 3 events for full read");
	assert(full.sourceLine == [1, 2, 3], "expected source lines for full read");
}

unittest
{
	import std.file : mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath;

	auto scratch = TestDir("js");
	auto dir = buildPath(scratch.path, "cydo-persist-load-history-null-raw-source-line");
	mkdirRecurse(dir);
	scope(exit) rmdirRecurse(dir);

	auto jsonlPath = buildPath(dir, "events.jsonl");
	auto line = `{"type":"assistant","message":{"content":"file-backed line"}}`;
	write(jsonlPath, line ~ "\n");

	auto loaded = loadTaskHistory(1, jsonlPath, (string rawLine, int lineNum) {
		return [TranslatedEvent(`{"type":"cydo/task_diagnostic","severity":"warning","subject":"Agent warning","body":"synthetic from file line"}`, null)];
	});

	assert(loaded.history.length == 1, "expected one translated event");
	assert(loaded.rawSource.length == 1 && loaded.rawSource[0] is null,
		"expected translated event to keep null raw source");
	assert(loaded.sourceLine == [noSourceLine],
		"expected null-raw translated event to keep the no-source sentinel");
}

/// Generate a random v4 UUID string.
private string generateUUID()
{
	import std.random : uniform;

	ubyte[16] bytes;
	foreach (ref b; bytes)
		b = cast(ubyte) uniform(0, 256);
	bytes[6] = (bytes[6] & 0x0F) | 0x40; // version 4
	bytes[8] = (bytes[8] & 0x3F) | 0x80; // variant 1
	return format!"%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x"(
		bytes[0], bytes[1], bytes[2], bytes[3],
		bytes[4], bytes[5], bytes[6], bytes[7],
		bytes[8], bytes[9], bytes[10], bytes[11],
		bytes[12], bytes[13], bytes[14], bytes[15]);
}

unittest
{
	import std.file : exists, mkdirRecurse, readText, rmdirRecurse, write;
	import std.path : buildPath;
	import cydo.agent.contract : Agent;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("js");
	auto root = buildPath(scratch.path, "cydo-multiple-record-anchor-fork");
	if (exists(root)) rmdirRecurse(root);
	mkdirRecurse(root);
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto persistence = Persistence(buildPath(root, "cydo.db"), Durability.fast);
	auto sourceTid = persistence.createTask("", "/tmp/fork-project", "claude");
	Agent agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, buildPath(root, "profile"));
	auto path = buildPath(profile.root, "projects", "-tmp-fork-project", "source.jsonl");
	mkdirRecurse(buildPath(profile.root, "projects", "-tmp-fork-project"));
	import std.algorithm : map;
	import std.array : array, join;
	auto rows = ["one", "two", "three", "four", "five"]
		.map!(word => `{"type":"system","content":"` ~ word ~ `"}`).array;
	write(path, rows.join("\n") ~ "\n");
	string rewrite(string line, string, string) { return line; }
	bool count(string) { return true; }
	auto source = HistoryAccess(agent, profile, "source", path);
	auto dest = HistoryForkDestination("child", buildPath(root, "child.jsonl"));
	auto result = forkTask(persistence, sourceTid, source, readCompleteJsonl(source.path), 4, "/tmp/fork-project",
		"", "parent", dest, &rewrite, &agent.historyLinesDependentOn);
	assert(result.tid > 0);
	assert(readText(dest.path) == rows[0 .. 4].join("\n") ~ "\n");
	assert(countHistoryLinesAfter(readText(path), 2, &count, null) == 3);
	assert(truncateJsonl(path, readText(path), 3, &agent.historyLinesDependentOn) == 3);
	assert(readText(path) == rows[0 .. 2].join("\n") ~ "\n");
	write(path, rows.join("\n") ~ "\n");
	assert(truncateJsonl(path, readText(path), 2, &agent.historyLinesDependentOn) == 4);
	assert(readText(path) == rows[0] ~ "\n");
}

@("JSONL replay and fork preview use physical source lines")
unittest
{
	import std.file : readText, remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	enum first = `{"type":"user","content":"` ~ "a\u2028b\u2029c\u0085d" ~ `"}`;
	enum anchor = `{"type":"assistant","content":"anchor"}`;
	enum last = `{"type":"user","content":"next"}`;
	auto scratch = TestDir("js");
	auto path = buildPath(scratch.path, "cydo-jsonl-physical-lines.jsonl");
	write(path, first ~ "\r\n\r\n" ~ anchor ~ "\r\n" ~ last ~ "\n");
	scope(exit) remove(path);

	auto replay = loadTaskHistory(1, path, translateTestHistoryRow);
	assert(replay.rawSource == [first, anchor, last]);
	assert(replay.sourceLine == [1, 3, 4]);

	assert(countHistoryLinesAfter(readText(path), replay.sourceLine[1], line => line == last, null) == 1);
}

@("Claude fork and undo cut at the last and first root message records")
unittest
{
	import std.array : join;
	import std.file : exists, mkdirRecurse, readText, rmdirRecurse, write;
	import std.path : buildPath;
	import cydo.agent.contract : Agent;
	import cydo.agent.drivers.claude : ClaudeCodeAgent, claudeHistoryAgreementFixture;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("js");
	auto root = buildPath(scratch.path, "cydo-claude-classified-cut");
	if (exists(root)) rmdirRecurse(root);
	mkdirRecurse(root);
	scope(exit) rmdirRecurse(root);
	auto persistence = Persistence(buildPath(root, "cydo.db"), Durability.fast);
	auto sourceTid = persistence.createTask("", "/tmp/fork-project", "claude");
	Agent agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, root);
	auto path = buildPath(root, "source.jsonl");
	auto source = HistoryAccess(agent, profile, "source", path);
	foreach (toolInputType; ["ordinary", "user", "queue-operation"])
	{
		auto rows = claudeHistoryAgreementFixture(toolInputType);
		write(path, rows.join("\n") ~ "\n");
		auto dest = HistoryForkDestination(toolInputType, buildPath(root, toolInputType ~ ".jsonl"));
		auto result = forkTask(persistence, sourceTid, source, readCompleteJsonl(source.path), 11, "/tmp/fork-project",
			"", "parent", dest, &agent.rewriteSessionId,
			&agent.historyLinesDependentOn);
		assert(result.tid > 0);
		assert(readText(dest.path) == rows[0 .. 11].join("\n") ~ "\n");
		assert(countHistoryLinesAfter(readText(path), 4, &agent.isForkableLine, null) == 1);
		assert(truncateJsonl(path, readText(path), 4, &agent.historyLinesDependentOn) == rows.length - 3);
		assert(readText(path) == rows[0 .. 3].join("\n") ~ "\n");

		// The next prompt's run-up is trimmed, while the complete retained
		// reply and any companion rows for its surviving tool results remain.
		foreach (end; [11, 13])
		{
			auto kept = rows[0 .. end].join("\n") ~ "\n";
			write(path, kept
				~ `{"type":"queue-operation","operation":"enqueue","content":"next"}` ~ "\n"
				~ `{"type":"queue-operation","operation":"dequeue"}` ~ "\n"
				~ `{"type":"user","uuid":"next","message":{"content":"next"}}` ~ "\n");
			assert(truncateJsonl(path, readText(path), end + 3, &agent.historyLinesDependentOn) == 3);
			assert(readText(path) == kept);
		}
	}
}


@("Editing a Claude meta image companion preserves both assistant members")
unittest
{
	import std.file : readText, remove, tempDir, write;
	import std.json : parseJSON;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent, claudeHistoryAgreementFixture;
	import cydo.workflow.history.jsonl_edit : replaceUserMessageContent;

	auto fixture = claudeHistoryAgreementFixture("ordinary");
	auto before = fixture[3 .. 13];
	auto scratch = TestDir("js");
	auto path = buildPath(scratch.path, "cydo-edit-companion.jsonl");
	import std.array : array, join;
	write(path, before.join("\n") ~ "\n");
	scope(exit) remove(path);

	auto agent = new ClaudeCodeAgent();
	enum replacement = "[Image: updated]";
	assert(editJsonlMessage(path, "companion", &agent.historyRecordIdMatchesLine,
		(string line) => replaceUserMessageContent(line, replacement)),
		"editJsonlMessage did not find the meta image companion by UUID");

	auto after = readText(path).jsonlRows.array;
	assert(after.length == before.length);
	enum companionIndex = 3;
	assert(after[0 .. companionIndex] == before[0 .. companionIndex]);
	auto edited = parseJSON(after[companionIndex]);
	assert(edited["uuid"].str == "companion");
	assert(edited["message"]["content"].str == replacement);
	assert(after[companionIndex + 1 .. $] == before[companionIndex + 1 .. $],
		"editing the companion changed later history rows");
}

@("Claude undo trims parent-linked queue run-up before the removed prompt")
unittest
{
	import std.file : readText, remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent, claudeParentLinkedQueueFixture;

	auto scratch = TestDir("js");
	auto path = buildPath(scratch.path, "cydo-undo-queue-run-up.jsonl");
	scope(exit) remove(path);
	auto agent = new ClaudeCodeAgent();
	enum kept = `{"type":"assistant","message":{"id":"keep"}}` ~ "\n";
	write(path, kept
		~ claudeParentLinkedQueueFixture("queue-operation") ~ "\n"
		~ claudeParentLinkedQueueFixture("queue/operation", "dequeue") ~ "\n"
		~ `{"type":"user","uuid":"undo","message":{"role":"user","content":"queued"}}` ~ "\n");

	assert(truncateJsonl(path, readText(path), 4, &agent.historyLinesDependentOn) == 3);
	assert(readText(path) == kept);
}

@("Claude history cuts remove only queue records whose recorded outcome was cut")
unittest
{
	import std.array : join;
	import std.file : mkdirRecurse, readText, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_branches : claudeQueueCutRows;
	import cydo.agent.drivers.claude_queue : ClaudeQueueOutcomeKind, classifyClaudeQueueRecords;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("js");
	auto root = buildPath(scratch.path, "cydo-queue-dependencies");
	mkdirRecurse(root);
	scope(exit) rmdirRecurse(root);
	auto persistence = Persistence(buildPath(root, "cydo.db"), Durability.fast);
	auto sourceTid = persistence.createTask("", root, "claude");
	auto agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, root);
	auto path = buildPath(root, "source.jsonl");
	auto source = HistoryAccess(agent, profile, "source", path);
	auto dest = HistoryForkDestination("child", buildPath(root, "child.jsonl"));

	enum rows = claudeQueueCutRows;
	auto history = rows.join("\n") ~ "\n";
	auto retainedTurn = (rows[0 .. 3] ~ rows[4]).join("\n") ~ "\n";

	write(path, history);
	auto fork = forkTask(persistence, sourceTid, source, readCompleteJsonl(source.path), 5, root,
		"", "child", dest, &agent.rewriteSessionId,
		&agent.historyLinesDependentOn);
	assert(fork.tid > 0);
	assert(readText(dest.path) == retainedTurn);
	assert(readText(path) == history);

	assert(countHistoryLinesAfter(readText(path), 7, &agent.isForkableLine, null) == 1);
	assert(truncateJsonl(path, readText(path), 7, &agent.historyLinesDependentOn) == 5);
	assert(readText(path) == retainedTurn);
	assert(classifyClaudeQueueRecords(readText(path), null).outcomes.length == 0);

	enum priorEnqueue = `{"type":"queue-operation","operation":"enqueue","content":"prior"}` ~ "\n";
	enum pending = `{"type":"queue-operation","operation":"enqueue","content":"Y"}` ~ "\n";
	enum neutral = `{"type":"file-history-snapshot"}` ~ "\n" ~ `{"type":"progress"}` ~ "\n";
	auto priorQueue = priorEnqueue ~ rows[5] ~ "\n";
	write(path, priorQueue ~ rows[0 .. 5].join("\n") ~ "\n"
		~ pending ~ rows[5] ~ "\n" ~ neutral ~ rows[6 .. $].join("\n") ~ "\n");

	assert(countHistoryLinesAfter(readText(path), 12, &agent.isForkableLine, null) == 1);
	assert(truncateJsonl(path, readText(path), 12, &agent.historyLinesDependentOn) == 5);
	auto kept = readText(path);
	assert(kept == priorQueue ~ retainedTurn ~ pending ~ neutral);
	auto outcomes = classifyClaudeQueueRecords(kept, null).outcomes;
	assert(outcomes.length == 2);
	assert(outcomes[1].kind == ClaudeQueueOutcomeKind.turnStart);
	assert(outcomes[7].kind == ClaudeQueueOutcomeKind.queued);
}

@("Claude editing uses prompt ambiguity and selects the prompt over a tool result")
unittest
{
	import std.array : array;
	import std.file : readText, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto scratch = TestDir("js");
	auto path = buildPath(scratch.path, "history.jsonl");
	auto agent = new ClaudeCodeAgent();
	enum tool = `{"type":"user","uuid":"shared","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu","content":"result"}]}}` ~ "\n";
	enum prompt = `{"type":"user","uuid":"shared","message":{"role":"user","content":"before"}}` ~ "\n";
	write(path, tool ~ prompt);
	assert(editClaudeJsonlMessage(path, agent, "shared", "after"));
	@JSONPartial static struct EditedPrompt
	{
		@JSONPartial static struct Message { string role, content; }
		string type, uuid;
		Message message;
	}
	auto rows = readText(path).jsonlRows.array;
	assert(rows.length == 2 && rows[0] == tool[0 .. $ - 1]);
	auto edited = jsonParse!EditedPrompt(rows[1]);
	assert(edited.type == "user" && edited.uuid == "shared");
	assert(edited.message.role == "user" && edited.message.content == "after");
}

@("Three generations of Claude pre-undo forks retain only ordered source rows")
unittest
{
	import std.array : array;
	import std.file : append, exists, mkdirRecurse, readText, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_branches : claudeRewindMarkers;
	import cydo.agent.contract : TaskResource;
	import cydo.protocol : TaskResourceKind;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.agent.contract : HistoryTarget;

	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	enum sessionId = "c52ee7be-ca44-4591-927e-25814c861168";
	enum fourth = "7994d3bf-4ede-40ad-8a8f-af9f62ffa330";
	string anchor = "msg_mock_00009";
	string leaf = "c1dafc36-aa3b-4760-b67d-b126504e0751";
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto persistence = Persistence(buildPath(root, "cydo.db"), Durability.fast);
	auto tid = persistence.createTask("", root, "claude");
	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, root);
	auto source = HistoryAccess(agent, profile, sessionId, buildPath(root, "source.jsonl"));
	string content = capture;
	write(source.path, content);
	auto physicalMarkers = claudeRewindMarkers(content);
	assert(physicalMarkers.length == 2);

	foreach (depth; 0 .. 3)
	{
		auto discoveries = agent.discoverResources(source, content);
		assert(discoveries.length == physicalMarkers.length);
		foreach (i, marker; physicalMarkers)
			assert(discoveries[i].resource == TaskResource(TaskResourceKind.claude_pre_undo, marker.cutUuid));

		auto view = discoveries[$ - 1];
		auto bounded = source;
		bounded.target = HistoryTarget(view.resource.kind, view.resource.id);
		bounded.byteLimit = view.historyByteLimit;
		ForkResult forkAt(string boundary, HistoryForkDestination destination)
		{
			auto prefix = content[0 .. cast(size_t) bounded.byteLimit.get];
			int line, lastKeptLine;
			foreach (row; prefix.jsonlRows)
				if (agent.forkIdMatchesLine(row, ++line, boundary))
					lastKeptLine = line;
			if (lastKeptLine == 0)
				return ForkResult(-1);
			return forkTask(persistence, tid, bounded, prefix, lastKeptLine, root,
				"", "fork", destination, &agent.rewriteSessionId, &agent.historyLinesDependentOn);
		}

		if (depth == 0)
		{
			// The fourth prompt exists in the owner, after the selected rewind marker.
			auto rejected = HistoryForkDestination(randomUUID().toString(), buildPath(root, "rejected.jsonl"));
			assert(forkAt(fourth, rejected).tid < 0);
			assert(!exists(rejected.path));
		}

		auto childId = randomUUID().toString();
		auto destination = HistoryForkDestination(childId, buildPath(root, childId ~ ".jsonl"));
		auto fork = forkAt(anchor, destination);
		assert(fork.tid > 0);
		auto child = readText(destination.path);
		auto prefix = content[0 .. cast(size_t) physicalMarkers[$ - 1].offset];
		assert(child.length <= prefix.length);
		assert(readText(source.path) == content);

		// The copied rows must be an ordered subset through the requested boundary.
		auto rows = prefix.jsonlRows.array;
		size_t boundaryIndex;
		foreach (i, row; rows)
			if (agent.forkIdMatchesLine(row, cast(int) i + 1, anchor))
				boundaryIndex = i + 1;
		assert(boundaryIndex > 0);
		auto remaining = rows[0 .. boundaryIndex];
		auto childRows = child.jsonlRows.array;
		assert(childRows.length > 0);
		assert(agent.forkIdMatchesLine(childRows[$ - 1], cast(int) childRows.length, anchor));
		foreach (line; childRows)
		{
			while (remaining.length && agent.rewriteSessionId(remaining[0], source.sessionId, childId) != line)
				remaining = remaining[1 .. $];
			assert(remaining.length > 0);
			remaining = remaining[1 .. $];
		}
		assert(claudeRewindMarkers(child).length == physicalMarkers.length - 1);

		// Append one completed turn and rewind it before forking its pre-undo view.
		auto prompt = randomUUID().toString();
		auto reply = randomUUID().toString();
		auto appended = `{"type":"user","uuid":"` ~ prompt ~ `","parentUuid":"` ~ leaf
			~ `","sessionId":"` ~ childId ~ `","message":{"role":"user","content":"New turn"}}` ~ "\n"
			~ `{"type":"assistant","uuid":"` ~ reply ~ `","parentUuid":"` ~ prompt
			~ `","sessionId":"` ~ childId ~ `","message":{"id":"` ~ reply
			~ `","role":"assistant","content":[{"type":"text","text":"New reply"}]}}` ~ "\n"
			~ `{"type":"last-prompt","rewound":true,"cutUuid":"` ~ prompt
			~ `","leafUuid":"` ~ leaf ~ `","lastPrompt":"New turn"}` ~ "\n";
		append(destination.path, appended);
		content = readText(destination.path);
		assert(content == child ~ appended);
		source = HistoryAccess(agent, profile, childId, destination.path);
		physicalMarkers = claudeRewindMarkers(content);
		assert(physicalMarkers.length == 2 && physicalMarkers[$ - 1].cutUuid == prompt);
		assert(agent.discoverResources(source, content).length == physicalMarkers.length);
		anchor = leaf = reply;
		tid = fork.tid;
	}
}
