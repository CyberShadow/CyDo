module cydo.workflow.history.file_load;

import std.traits : FieldNameTuple;
import core.time : Duration, MonoTime;
import std.algorithm : min;
import std.file : FileException, read;
import std.format : format;
import std.logger : tracef;
import std.algorithm : startsWith;
import ae.utils.time.types : AbsTime;
import std.typecons : Nullable;

import cydo.agent.contract : Agent, HistoryAccess, HistoryTarget, PersistedHistoryBoundary,
	PersistedHistoryBoundaryKind, ResourceDiscovery;
import cydo.agent.queue_operation : QueueOperationProbe, parseQueueOperation;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.drivers.claude_branches : ClaudeRewindMarker, claudeRewindMarkers;
import cydo.agent.drivers.claude_queue : ClaudeQueueClassification, ClaudeHistoryError, ClaudeQueueOutcome,
	ClaudeQueueOutcomeKind, classifyClaudeQueueRecords, replayHistoryRowEligible;
import cydo.domain.tasks.model : ResourceHistoryReplay, buildSyntheticUserEvent, parseRawTaskEnvelope,
	parseTaskEnvelope;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, OwnedJSONFragment, isOwnedJson, jsonParse, toJson;
import cydo.foundation.platform.fs : exists = pathExists, getSize = pathSize, isMissingPathError;
import cydo.foundation.text.jsonl : completeJsonlPrefix;
import cydo.protocol : RawHistorySource, TaskDiagnosticEvent, TaskDiagnosticSeverity, TaskEventEnvelope,
	TaskResourceKind, TranslatedEvent, UserMessageConsumedEvent, UserMessageOriginEvent, translatedEventAs;
import cydo.runtime.config : AgentDriver;
import cydo.workflow.history.jsonl_store : StagedHistory, injectAgentNameIntoSessionInit, loadTaskHistoryContent;
import cydo.workflow.history.operations : HistoryBoundaryEvent, UnjournaledHistoryRecovery, unjournaledHistoryRecovery;

package(cydo):

struct FileHistoryJob
{
	Agent agent;
	HistoryAccess owner;
	string path;
	HistoryTarget target;
	ulong maxBytes;
	Nullable!ulong byteLimit;
	bool discover;
	bool resource;
	bool rethrowHistoryErrors;
	int tid;
	string agentName;
}

static foreach (field; FieldNameTuple!FileHistoryJob)
	static if (field != "agent" && field != "owner")
		static assert(isOwnedJson!(typeof(__traits(getMember, FileHistoryJob, field))));

final class FileHistoryRead
{
	Duration elapsed;
	string content;
	size_t claudeVerdictBytes;
	size_t claudeObservedBytes;
	bool readClaudeFile;
	ClaudeRewindMarker[] markers;
	ResourceDiscovery[] discoveries;
	bool discovered;
	bool missing;
	string historyLoadError;
	StagedHistory staged;
	Nullable!PersistedHistoryBoundary[] persistedBoundaries;
	size_t[] enqueueIndices;
	ClaudeCodeAgent.HistoryPromptUuids claudePromptUuids;
	string[] ambiguousClaudePrompts;
	bool hasQueueOps;
	int userMsgFromJsonl;
	bool[int] ineligible;
	int[int] firstByLastLine;
	bool lastUserAnchorAmbiguous;
	ResourceHistoryReplay replay;
}

static foreach (field; FieldNameTuple!FileHistoryRead)
	static if (field != "replay")
		static assert(isOwnedJson!(typeof(__traits(getMember, FileHistoryRead, field))));

// These aggregates own their contents when the worker hands them back.
static assert(isOwnedJson!ResourceDiscovery);
static assert(isOwnedJson!ClaudeRewindMarker);
static assert(isOwnedJson!PersistedHistoryBoundary);
static assert(isOwnedJson!(ClaudeCodeAgent.HistoryPromptUuids));

FileHistoryRead runFileHistoryJob(FileHistoryJob job)
{
	auto start = MonoTime.currTime;
	auto result = new FileHistoryRead;
	scope(exit) result.elapsed = MonoTime.currTime - start;
	string claudeVerdictContent;
	if (job.resource)
	{
		try
		{
			auto bytes = getSize(job.path);
			if (!job.byteLimit.isNull)
				bytes = min(bytes, job.byteLimit.get);
			result.content = completeJsonlPrefix(cast(string) read(job.path, cast(size_t) bytes));
		}
		catch (FileException error)
		{
			if (!isMissingPathError(error.errno))
				throw error;
			result.missing = true;
			return result;
		}
	}
	else
	{
		auto bytes = job.byteLimit.isNull ? job.maxBytes : min(job.maxBytes, job.byteLimit.get);
		if (job.path.length > 0 && bytes > 0 && exists(job.path))
		{
			if (job.agent.driver == AgentDriver.claude && job.byteLimit.isNull)
			{
				auto physicalContent = cast(string) read(job.path);
				result.claudeObservedBytes = physicalContent.length;
				claudeVerdictContent = completeJsonlPrefix(physicalContent);
				result.readClaudeFile = true;
				result.content = completeJsonlPrefix(
					claudeVerdictContent[0 .. min(bytes, claudeVerdictContent.length)]);
			}
			else
				result.content = completeJsonlPrefix(cast(string) read(job.path, cast(size_t) bytes));
		}
	}
	prepareFileHistory(job, result, claudeVerdictContent);
	return result;
}

FileHistoryRead runFileHistoryJob(FileHistoryJob job, string content)
{
	auto start = MonoTime.currTime;
	auto result = new FileHistoryRead;
	scope(exit) result.elapsed = MonoTime.currTime - start;
	result.content = content;
	prepareFileHistory(job, result);
	return result;
}

private void prepareFileHistory(FileHistoryJob job, FileHistoryRead result, string claudeVerdictContent = null)
{
	try
	{
		if (job.agent.driver == AgentDriver.claude && job.target.kind != TaskResourceKind.claude_subagent)
			result.markers = claudeRewindMarkers(result.content, job.path);
		if (job.discover)
		{
			auto claude = cast(ClaudeCodeAgent) job.agent;
			result.discoveries = claude is null ? job.agent.discoverResources(job.owner, result.content)
				: claude.discoverResourcesFromMarkers(job.owner, result.markers);
			result.discovered = true;
		}
		replayFileHistory(job, result, claudeVerdictContent);
		foreach (ref marker; result.markers)
			retainRewindMarker(job.tid, result.staged, marker, result.persistedBoundaries, result.enqueueIndices);
	}
	catch (ClaudeHistoryError error)
	{
		if (job.rethrowHistoryErrors)
			throw error;
		result.historyLoadError = error.msg;
	}
}

/// The user_message/consumed confirmations recorded at `lineNum`.
private TranslatedEvent[] queueConfirmations(const ClaudeQueueOutcome[int] outcomes,
const string[][int] targets, int lineNum)
{
auto here = lineNum in targets;
if (here is null)
	return null;
TranslatedEvent[] result;
foreach (enqueueUuid; *here)
{
	import std.conv : to;
	auto enqueueLine = enqueueUuid["enqueue-".length .. $].to!int;
	string consumedAs;
	auto outcome = outcomes[enqueueLine];
	final switch (outcome.kind)
	{
		case ClaudeQueueOutcomeKind.queued:
			assert(false, "a queued message records no outcome");
		case ClaudeQueueOutcomeKind.turnStart: consumedAs = "turn_start"; break;
		case ClaudeQueueOutcomeKind.steering: consumedAs = "steering"; break;
		case ClaudeQueueOutcomeKind.removed: consumedAs = "removed"; break;
		case ClaudeQueueOutcomeKind.cancelled: consumedAs = "cancelled"; break;
	}
	result ~= TranslatedEvent(toJson(UserMessageConsumedEvent(
		uuid: enqueueUuid, consumed_as: consumedAs,
		native_uuid: outcome.kind == ClaudeQueueOutcomeKind.steering ? outcome.nativeUuid : null,
		native_origin: outcome.originLine <= lineNum ? outcome.nativeOrigin : null)),
		null, AbsTime.init, lineNum);
}
return result;
}

private void retainRewindMarker(int tid, ref StagedHistory loaded, const ref ClaudeRewindMarker marker,
	ref Nullable!PersistedHistoryBoundary[] boundaries, size_t[] enqueueIndices)
{
	import std.datetime : Clock;

	size_t host = size_t.max;
	size_t insertion = loaded.envelopes.length;
	int latestLine;
	foreach (i, line; loaded.sourceLine)
	{
		if (line > marker.line)
		{
			insertion = i;
			break;
		}
		if (line <= latestLine || line > marker.retainedLine || !loaded.rawSource[i].length)
			continue;
		auto event = parseTaskEnvelope!HistoryBoundaryEvent(loaded.envelopes[i]).event;
		if (event.isConversationUser || (event.type == "turn/stop"
			&& !event.is_sidechain && !event.parent_tool_use_id.length))
		{
			host = i;
			latestLine = line;
		}
	}
	if (host != size_t.max)
	{
		auto raw = loaded.rawSource[host];
		auto source = jsonParse!RawHistorySource(raw);
		if (!source.cydo_primary.json.length)
			source.cydo_primary = JSONFragment(raw);
		source.cydo_attached ~= JSONFragment(marker.source);
		loaded.rawSource[host] = toJson(source);
		return;
	}

	auto notice = TaskDiagnosticEvent(severity: TaskDiagnosticSeverity.info,
		subject: "Conversation rewound", body: marker.title);
	auto envelope = toJson(TaskEventEnvelope(tid, Clock.currStdTime, JSONFragment(toJson(notice))));
	foreach (ref index; enqueueIndices)
		if (index >= insertion)
			++index;
	loaded.envelopes = loaded.envelopes[0 .. insertion] ~ envelope ~ loaded.envelopes[insertion .. $];
	boundaries = boundaries[0 .. insertion] ~ Nullable!PersistedHistoryBoundary.init ~ boundaries[insertion .. $];
	auto source = toJson(RawHistorySource(cydo_attached: [JSONFragment(marker.source)]));
	loaded.rawSource = loaded.rawSource[0 .. insertion] ~ source ~ loaded.rawSource[insertion .. $];
	loaded.sourceLine = loaded.sourceLine[0 .. insertion] ~ marker.line ~ loaded.sourceLine[insertion .. $];
}

private void replayFileHistory(FileHistoryJob job, FileHistoryRead result, string claudeVerdictContent)
{
	auto ta = job.agent;
	auto tid = job.tid;
	auto target = job.target;
	auto jsonlPath = job.path;
	auto content = result.content;
	const recoverHistoryRows = unjournaledHistoryRecovery(ta.driver) == UnjournaledHistoryRecovery.historyRows;
	// Queue rows close the open API message before queue events (Rule E).
	// The enqueue record is the authoritative "user
	// sent this" fact and emits the message immediately (pending
	// presentation, identity enqueue-N). Its outcome, classified up front
	// from the whole file (classifyClaudeQueueRecords), is reported where
	// it is recorded by a user_message/consumed confirmation: the echo of
	// a turn opener is swallowed and re-emitted after its confirmation;
	// steering, legacy removal and withdrawal confirm in place. Entries
	// still queued at EOF stay pending — a killed session's unconsumed
	// steer remains visible.
	ClaudeQueueClassification queueClassification;
	// Outcome line → the enqueue identities whose outcome it records.
	string[][int] queueOutcomeTargets;
	auto stripTransientStatus = (TranslatedEvent[] events) {
		foreach (ref e; events)
			e.translated = injectAgentNameIntoSessionInit(e.translated, job.agentName);
		return filterTransientStatusEvents(events);
	};

	auto claude = cast(ClaudeCodeAgent) ta;
	bool[string] reentered;
	auto replay = claude !is null && target.kind != TaskResourceKind.claude_subagent
		? claude.createHistoryReplay((int first, int last) {
			if (job.rethrowHistoryErrors)
				result.firstByLastLine[last] = first;
		}, (string id) { reentered[id] = true; })
		: ta.createHistoryReplay(target);
	if (replay.flushHistoryReplay !is null)
	{
		assert(!target.isSession, "Continuing replay requires a resource target");
		auto feed = new ResourceHistoryReplay(replay);
		result.replay = feed;
		result.staged = loadTaskHistoryContent(tid, content, delegate TranslatedEvent[](string row, int lineNum) {
			feed.lineNum = lineNum;
			feed.recordRow(row);
			return stripTransientStatus(feed.replay.translateHistoryLine(row, lineNum));
		});
		return;
	}
	auto inactiveLines = ta.inactiveHistoryLines(content, jsonlPath, target);
	TranslatedEvent[][int] queueOriginUpdates;
	if (ta.driver == AgentDriver.claude && (result.readClaudeFile || content.length > 0))
	{
		auto verdictContent = result.readClaudeFile ? claudeVerdictContent : completeJsonlPrefix(content);
		result.claudePromptUuids = ClaudeCodeAgent.historyPromptUuids(verdictContent,
			(string uuid) { result.ambiguousClaudePrompts ~= uuid; });
		result.claudeVerdictBytes = verdictContent.length;
	}
	if (ta.driver == AgentDriver.claude && content.length > 0)
	{
		queueClassification = classifyClaudeQueueRecords(content, inactiveLines, jsonlPath);
		foreach (enqueueLine, outcome; queueClassification.outcomes)
			if (outcome.kind != ClaudeQueueOutcomeKind.queued)
			{
				auto enqueueUuid = format!"enqueue-%d"(enqueueLine);
				queueOutcomeTargets[outcome.line] ~= enqueueUuid;
				// Claude 2.1.330 sends no live user echo for native task notifications.
				if (outcome.originLine > outcome.line)
					queueOriginUpdates[outcome.originLine] ~= TranslatedEvent(
						toJson(UserMessageOriginEvent(uuid: enqueueUuid, native_uuid: outcome.nativeUuid,
							native_origin: outcome.nativeOrigin)), null, AbsTime.init, outcome.originLine);
			}
	}

	if (job.rethrowHistoryErrors)
	{
		result.ineligible = inactiveLines.dup;
		foreach (line, _; queueClassification.duplicateRows)
			result.ineligible[line] = true;
	}
	string enqueueEvent;
	auto loaded = loadTaskHistoryContent(tid, content, delegate TranslatedEvent[](string line, int lineNum) {
		if (!replayHistoryRowEligible(line, (lineNum in inactiveLines) !is null,
			(lineNum in queueClassification.duplicateRows) !is null))
			return [];
		auto confirmations = queueConfirmations(queueClassification.outcomes,
			queueOutcomeTargets, lineNum);
		QueueOperationProbe op;
		if (parseQueueOperation(line, op))
		{
			TranslatedEvent[] closed;
			try closed = replay.translateHistoryLine(line, lineNum);
			catch (Exception error)
				throw new ClaudeHistoryError("Failed to translate Claude queue operation: " ~ error.msg,
					lineNum, "timestamp");
			if (op.operation == "enqueue")
			{
				result.hasQueueOps = true;
				auto enqueueUuid = format!"enqueue-%d"(lineNum);
				auto synEv = buildSyntheticUserEvent(op.content, false, true);
				synEv.uuid = enqueueUuid;
				enqueueEvent = toJson(synEv);
				return stripTransientStatus(closed ~ [TranslatedEvent(
					enqueueEvent,
					line, AbsTime.init, lineNum)]);
			}
			return stripTransientStatus(closed ~ confirmations);
		}
		if (confirmations.length > 0)
		{
			// The consumption echo is the canonical message record:
			// emit it exactly as the pre-queue-primary pipeline did
			// (anchors, checkpoints and truncation semantics attach to
			// it), preceded by the confirmation that tells the UI to
			// drop the provisional enqueue-emitted bubble.
			TranslatedEvent[] events;
			try
				events = replay.translateHistoryLine(line, lineNum);
			catch (Exception error)
				throw new ClaudeHistoryError("Failed to translate Claude queue echo: " ~ error.msg, lineNum, "timestamp");
			auto merged = lineNum in queueClassification.mergedSendUuids;
			assert(confirmations.length == 1 + (merged is null ? 0 : (*merged).length),
				"one confirmation is required per consumed send");
			@JSONPartial static struct EchoProbe
			{
				string type;
				@JSONOptional string item_type;
				@JSONOptional string uuid;
			}
			foreach (i, ref event; events)
			{
				auto echo = translatedEventAs!EchoProbe(event.translated);
				if (echo.type != "item/started" || echo.item_type != "user_message")
					continue;
				foreach (ref confirmation; confirmations)
				{
					auto consumed = translatedEventAs!UserMessageConsumedEvent(confirmation.translated);
					assert(consumed.consumed_as == "turn_start",
						"queue echo can only confirm turn starts");
					import cydo.agent.drivers.claude_history_user : isCanonicalClaudeQueueUuid;
					if (isCanonicalClaudeQueueUuid(echo.uuid))
					{
						consumed.native_uuid = echo.uuid;
						confirmation.translated = toJson(consumed);
					}
				}
				// Legacy echoes need the enqueue identity for reload matching,
				// without advertising an editable UUID for the persisted row.
				if (echo.uuid.length == 0)
				{
					assert(confirmations.length == 1);
					auto consumed = translatedEventAs!UserMessageConsumedEvent(confirmations[0].translated);
					event.translated = event.translated[0 .. $ - 1]
						~ `,"native_submission_uuid":` ~ toJson(consumed.uuid) ~ "}";
				}
				return stripTransientStatus(events[0 .. i] ~ confirmations ~ events[i .. $]);
			}
			throw new ClaudeHistoryError("Claude queue echo did not translate to a user message", lineNum, "message.content");
		}
		if (recoverHistoryRows && ta.isHistoryPrompt(line))
			result.userMsgFromJsonl++;
		return stripTransientStatus(replay.translateHistoryLine(line, lineNum)
			~ queueOriginUpdates.get(lineNum, null));
	}, replay.finishHistoryReplay, (size_t index, string translated) {
		if (translated is enqueueEvent)
			result.enqueueIndices ~= index;
	});
	result.persistedBoundaries.length = loaded.rawSource.length;
	bool[string] claudeAnchors;
	foreach (i, raw; loaded.rawSource)
	{
		auto line = loaded.sourceLine[i];
		if (raw.length == 0 || line == 0)
			continue;
		auto boundaries = ta.extractPersistedHistoryBoundaries(raw, line - 1);
		if (boundaries.length != 1)
			continue;
		auto boundary = boundaries[0];
		auto view = parseTaskEnvelope!HistoryBoundaryEvent(loaded.envelopes[i]);
		if (view.isUnconfirmed)
			continue;
		auto probe = view.event;
		// A turn opener's boundary belongs to its canonical echo; a
		// withdrawn message has left the conversation.
		if (boundary.kind == PersistedHistoryBoundaryKind.provisional_user
			&& boundary.sourceLine in queueClassification.outcomes
			&& (queueClassification.outcomes[boundary.sourceLine].kind == ClaudeQueueOutcomeKind.turnStart
				|| queueClassification.outcomes[boundary.sourceLine].kind == ClaudeQueueOutcomeKind.cancelled))
		{
			tracef("queue replay: suppressing boundary %s", boundary.anchor);
			continue;
		}
		auto isProvisionalUser = probe.type == "item/started"
			&& probe.item_type == "user_message" && probe.pending
			&& !probe.is_meta && !probe.is_synthetic && !probe.is_sidechain
			&& probe.parent_tool_use_id.length == 0
			&& boundary.anchor.startsWith("enqueue-");
		auto isTurn = probe.type == "turn/stop" && !probe.is_sidechain
			&& probe.parent_tool_use_id.length == 0;
		if ((boundary.kind == PersistedHistoryBoundaryKind.user && !probe.isConversationUser)
			|| (boundary.kind == PersistedHistoryBoundaryKind.provisional_user
				&& !isProvisionalUser)
			|| (boundary.kind == PersistedHistoryBoundaryKind.agent_turn && !isTurn))
			continue;
		validateReplayNativeIdentity(ta.driver,
			probe.uuid.length > 0 ? probe.uuid : probe.item_id, boundary);
		if (ta.driver == AgentDriver.claude)
		{
			if (boundary.kind == PersistedHistoryBoundaryKind.user)
			{
				auto ambiguous = result.claudePromptUuids.ambiguous(boundary.anchor);
				if (job.rethrowHistoryErrors)
					result.lastUserAnchorAmbiguous = ambiguous;
				if (ambiguous)
				{
					auto rawView = parseRawTaskEnvelope(loaded.envelopes[i]);
					auto event = markAmbiguousClaudePrompt(rawView.event, probe);
					loaded.envelopes[i] = toJson(TaskEventEnvelope(tid, rawView.ts, JSONFragment(event.json)));
					continue;
				}
			}
			// Reentered messages span other branches and have no sound suffix cut.
			if (boundary.kind == PersistedHistoryBoundaryKind.agent_turn && boundary.anchor in reentered)
				continue;
			if (boundary.anchor in claudeAnchors)
				throw new ClaudeHistoryError("Claude persisted history boundary anchor must be unique",
					line, claudeBoundaryField(boundary.kind));
			claudeAnchors[boundary.anchor] = true;
		}
		result.persistedBoundaries[i] = boundary;
	}
	result.staged = loaded;
}

private string claudeBoundaryField(PersistedHistoryBoundaryKind kind)
{
	return kind == PersistedHistoryBoundaryKind.agent_turn ? "message.id"
		: kind == PersistedHistoryBoundaryKind.provisional_user ? "operation" : "uuid";
}

void validateReplayNativeIdentity(AgentDriver driver, string identity,
	PersistedHistoryBoundary boundary)
{
	auto anchor = boundary.anchor;
	if (identity.length == 0 || anchor.startsWith("line:") || anchor.startsWith("enqueue-"))
		return;
	if (driver == AgentDriver.claude && identity != anchor)
		throw new ClaudeHistoryError("Replayed native history identity does not match its persisted boundary",
			boundary.sourceLine, claudeBoundaryField(boundary.kind));
}

OwnedJSONFragment markAmbiguousClaudePrompt(string event, const ref HistoryBoundaryEvent probe)
{
	assert(probe.isConversationUser, "An ambiguous Claude prompt must be a conversation user event");
	if (probe.native_uuid_ambiguous && probe.history_boundary.anchor.length == 0)
		return OwnedJSONFragment.init;
	auto fields = jsonParse!(JSONFragment[string])(event);
	fields.remove("history_boundary");
	fields["native_uuid_ambiguous"] = JSONFragment("true");
	return OwnedJSONFragment(toJson(fields));
}

TranslatedEvent[] filterTransientStatusEvents(TranslatedEvent[] events)
{
	if (events.length == 0)
		return events;

	TranslatedEvent[] filtered;
	foreach (ev; events)
	{
		auto type = translatedEventAs!HistoryBoundaryEvent(ev.translated).type;
		if (type != "session/status" && type != "turn/working")
			filtered ~= ev;
	}
	return filtered;
}

version (unittest)
{
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.foundation.testing : TestDir;
	import std.file : mkdir, write;
	import std.path : buildPath;
}

@("File history uses the smaller of the byte limit and the watermark")
unittest
{
	auto scratch = TestDir("file-history");
	auto path = buildPath(scratch.path, "pi.jsonl");
	enum first = `{"type":"session","version":3,"id":"pi","timestamp":"2026-12-05T02:18:22.290Z"}` ~ "\n";
	enum second = `{"type":"session_info","name":"example"}` ~ "\n";
	write(path, first ~ second);

	FileHistoryJob job;
	job.agent = new PiAgent;
	job.path = path;
	job.maxBytes = first.length + second.length;
	job.byteLimit = first.length + 1;
	assert(runFileHistoryJob(job).content == first);

	job.maxBytes = first.length + 1;
	job.byteLimit = first.length + second.length;
	assert(runFileHistoryJob(job).content == first);
}

@("Claude file history observes beyond the watermark and excludes a partial trailing row")
unittest
{
	auto scratch = TestDir("file-history");
	auto path = buildPath(scratch.path, "claude.jsonl");
	enum first = `{"type":"user","uuid":"first","parentUuid":null}` ~ "\n";
	enum second = `{"type":"assistant","uuid":"second","parentUuid":"first"}` ~ "\n";
	enum physical = first ~ second ~ `{"type":"user"`;
	write(path, physical);

	FileHistoryJob job;
	job.agent = new ClaudeCodeAgent;
	job.path = path;
	job.maxBytes = first.length + 1;
	auto result = runFileHistoryJob(job);
	assert(result.readClaudeFile);
	assert(result.claudeObservedBytes == physical.length);
	assert(result.claudeVerdictBytes == first.length + second.length);
	assert(result.content == first);
}

@("A Claude rewind grammar error stops discovery and can be rethrown for snapshots")
unittest
{
	import std.exception : assertThrown;
	import std.string : indexOf;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("file-history");
	auto path = buildPath(scratch.path, "claude.jsonl");
	enum malformed = `{"type":"last-prompt","rewound":true,"cutUuid":"cut"}` ~ "\n";
	write(path, malformed);

	FileHistoryJob job;
	job.agent = new ClaudeCodeAgent;
	job.path = path;
	job.owner = HistoryAccess(job.agent, NativeHistoryProfile.init, "claude", path);
	job.maxBytes = malformed.length;
	job.discover = true;
	auto result = runFileHistoryJob(job);
	assert(result.historyLoadError.indexOf("missing required field [line 1, field leafUuid]") >= 0);
	assert(!result.discovered);
	assert(result.discoveries.length == 0);

	// The snapshot scans the supplied bytes even if the on-disk history is valid.
	write(path, `{"type":"user","uuid":"first","parentUuid":null}` ~ "\n");
	job.rethrowHistoryErrors = true;
	assertThrown!ClaudeHistoryError(runFileHistoryJob(job, malformed));
}

@("Virtual file history reports an absent transcript as missing")
unittest
{
	auto scratch = TestDir("file-history");
	FileHistoryJob job;
	job.agent = new ClaudeCodeAgent;
	job.path = buildPath(scratch.path, "missing.jsonl");
	job.target = HistoryTarget(TaskResourceKind.claude_subagent, "missing");
	job.resource = true;
	assert(runFileHistoryJob(job).missing);
}

@("Virtual file history propagates an error reading a directory")
unittest
{
	import std.exception : assertThrown;

	auto scratch = TestDir("file-history");
	auto path = buildPath(scratch.path, "agent-child.jsonl");
	mkdir(path);

	FileHistoryJob job;
	job.agent = new ClaudeCodeAgent;
	job.path = path;
	job.target = HistoryTarget(TaskResourceKind.claude_subagent, "child");
	job.resource = true;
	assertThrown!FileException(runFileHistoryJob(job));
}

@("Claude subagent file history skips rewind markers")
unittest
{
	import std.array : join;
	import cydo.agent.drivers.claude_branches : attachmentRewindRows;

	auto scratch = TestDir("file-history");
	auto path = buildPath(scratch.path, "agent-child.jsonl");
	auto content = attachmentRewindRows.join("\n") ~ "\n";
	write(path, content);

	FileHistoryJob job;
	job.agent = new ClaudeCodeAgent;
	job.path = path;
	job.resource = true;
	job.target = HistoryTarget(TaskResourceKind.claude_pre_undo, "u2");
	auto preUndo = runFileHistoryJob(job);
	assert(preUndo.markers.length == 1);
	assert(preUndo.markers[0].cutUuid == "u2");

	job.target = HistoryTarget(TaskResourceKind.claude_subagent, "child");
	auto subagent = runFileHistoryJob(job);
	assert(subagent.content == content);
	assert(subagent.markers.length == 0);
}
