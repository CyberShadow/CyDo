module cydo.agent.drivers.opencode.history;

import std.conv : to;
import std.typecons : Nullable;

import ae.utils.promise : Promise, resolve;

import cydo.agent.contract : ResourceDiscovery, TaskResource;
import cydo.agent.drivers.opencode.events : AgentAttachmentInfo, CydoPromptMetadata,
	LocationRef, ModelRef, SessionErrorInfo, SkillAttachmentInfo, StepEndedData, StepFailedData, TokenUsageInfo,
	opencodeStepUsage,
	cydoPromptMetadata, epochMillisToAbsTime, extractShellToolMetadata, formatToolErrorContent,
	formatToolResultContent, readJsonDiscriminator, reasoningItemId, skillRecordRow, syntheticRecordRow, systemRecordRow, textItemId,
	userContentBlocks, validateCompactionReason, validateFinishReason,
	validateJsonObject, validateOptionalJsonObject, validateShellStatus;
import cydo.agent.drivers.opencode.server : OpencodeHttpClient;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, JSONRequired, OwnedJSONFragment, isOwnedJson, jsonParse, toJson;
import cydo.protocol : AgentNoticeEvent, ContentBlock, ItemCompletedEvent, ItemResultEvent,
	ItemStartedEvent, SessionCompactedEvent, SessionMetadataEvent, SessionStatusEvent,
	TaskDiagnosticSeverity, TaskResourceKind, TranslatedEvent, TurnEndReason, TurnResultEvent, TurnStopEvent, UsageInfo,
	HistoryBoundary, HistoryBoundaryKind, stampTurnBoundary,
	decomposeToolName, makeUnrecognizedEvent;

// ── Projected history DTOs (packages/schema/src/session-message.ts) ──────────

struct MessagePageCursor
{
	@JSONOptional string previous;
	@JSONOptional string next;
}

struct MessagePageOf(Fragment)
{
	@JSONRequired Fragment[] data;
	@JSONRequired MessagePageCursor cursor;
}

alias MessagePage = MessagePageOf!OwnedJSONFragment;
static assert(isOwnedJson!MessagePage);

// Record fragments in an ID scan borrow from the current HTTP response body.
private alias MessageScanPage = MessagePageOf!JSONFragment;

struct RecordTime
{
	@JSONRequired double created;
}

struct AssistantTime
{
	@JSONRequired double created;
	@JSONOptional Nullable!double firstToken;
	@JSONOptional Nullable!double streamed;
	@JSONOptional Nullable!double completed;
}

struct AssistantToolTime
{
	@JSONRequired double created;
	@JSONOptional Nullable!double ran;
	@JSONOptional Nullable!double completed;
}

struct AssistantReasoningTime
{
	@JSONRequired double created;
	@JSONOptional Nullable!double completed;
}

struct ShellRecordTime
{
	@JSONRequired double created;
	@JSONOptional Nullable!double completed;
}

struct ShellRecordOutput
{
	@JSONRequired string output;
	@JSONRequired long cursor;
	@JSONRequired long size;
	@JSONRequired bool truncated;
}

struct AssistantSnapshot
{
	@JSONOptional string start;
	@JSONOptional string end;
	@JSONOptional string[] files;
}

struct AssistantRetryInfo
{
	@JSONRequired long attempt;
	@JSONRequired double at;
	@JSONRequired SessionErrorInfo error;
}

struct UserMessageRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired string text;
	@JSONOptional JSONFragment[] files;
	@JSONOptional AgentAttachmentInfo[] agents;
	@JSONOptional SkillAttachmentInfo[] skills;
}

struct SyntheticMessageRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired string text;
	@JSONOptional string description;
}

struct SystemMessageRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired string text;
	@JSONOptional string description;
}

struct SkillMessageRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired string skill;
	@JSONRequired string name;
	@JSONRequired string text;
}

struct ShellMessageRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired ShellRecordTime time;
	@JSONRequired string shellID;
	@JSONRequired string command;
	@JSONRequired string status;
	@JSONOptional Nullable!double exit;
	@JSONOptional Nullable!ShellRecordOutput output;
}

struct AgentSwitchedRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired string agent;
	@JSONOptional string previous;
}

struct ModelSwitchedRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired ModelRef model;
	@JSONOptional Nullable!ModelRef previous;
}

struct LocationSwitchedPrevious
{
	@JSONRequired LocationRef location;
	@JSONOptional string projectID;
	@JSONOptional string subpath;
}

struct LocationSwitchedRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired LocationRef location;
	@JSONOptional string projectID;
	@JSONOptional string subpath;
	@JSONOptional Nullable!LocationSwitchedPrevious previous;
}

struct ToolStateStreaming
{
	@JSONRequired string status;
	@JSONRequired string input;
}

struct ToolStateRunning
{
	@JSONRequired string status;
	@JSONRequired JSONFragment input;
	@JSONRequired JSONFragment metadata;
	@JSONOptional JSONFragment data;
}

struct ToolStateCompleted
{
	@JSONRequired string status;
	@JSONRequired JSONFragment input;
	@JSONRequired JSONFragment[] content;
	@JSONOptional JSONFragment metadata;
}

struct ToolStateError
{
	@JSONRequired string status;
	@JSONRequired JSONFragment input;
	@JSONRequired SessionErrorInfo error;
	@JSONOptional JSONFragment[] content;
	@JSONOptional JSONFragment metadata;
}

struct AssistantTextPart
{
	@JSONRequired string type;
	@JSONRequired string text;
	@JSONOptional JSONFragment native;
}

struct AssistantReasoningPart
{
	@JSONRequired string type;
	@JSONRequired string text;
	@JSONOptional JSONFragment native;
	@JSONOptional Nullable!AssistantReasoningTime time;
}

struct AssistantToolPart
{
	@JSONRequired string type;
	@JSONRequired string id;
	@JSONRequired string name;
	@JSONOptional Nullable!bool executed;
	@JSONOptional JSONFragment native;
	@JSONRequired JSONFragment state;
	@JSONRequired AssistantToolTime time;
}

struct AssistantMessageRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired AssistantTime time;
	@JSONRequired string agent;
	@JSONRequired ModelRef model;
	@JSONRequired JSONFragment[] content;
	@JSONOptional Nullable!AssistantSnapshot snapshot;
	@JSONOptional Nullable!string finish;
	@JSONOptional string rawFinish;
	@JSONOptional JSONFragment native;
	@JSONOptional Nullable!double cost;
	@JSONOptional Nullable!TokenUsageInfo tokens;
	@JSONOptional Nullable!SessionErrorInfo error;
	@JSONOptional Nullable!AssistantRetryInfo retry;
}

struct CompactionRunningRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired string status;
	@JSONRequired string reason;
	@JSONRequired string summary;
}

struct CompactionCompletedRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired string status;
	@JSONRequired string reason;
	@JSONOptional Nullable!ModelRef model;
	@JSONOptional JSONFragment native;
	@JSONRequired string summary;
	@JSONOptional Nullable!double cost;
	@JSONOptional Nullable!TokenUsageInfo tokens;
}

struct CompactionFailedRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired string status;
	@JSONRequired string reason;
	@JSONRequired SessionErrorInfo error;
	@JSONOptional Nullable!double cost;
	@JSONOptional Nullable!TokenUsageInfo tokens;
}

struct IdleMessageRecord
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONRequired RecordTime time;
	@JSONRequired string outcome;
	@JSONOptional Nullable!SessionErrorInfo error;
}

// ── Failure type ─────────────────────────────────────────────────────────────

/// Raised when an OpenCode history record has an unknown `type` or invalid schema.
/// Carries the verbatim raw JSON for diagnostics.
final class OpencodeHistoryException : Exception
{
	string rawJson;

	this(string msg, string rawJson, string file = __FILE__, size_t line = __LINE__)
	{
		this.rawJson = rawJson;
		super(msg, file, line);
	}
}

// ── Translator ───────────────────────────────────────────────────────────────

/// Translates projected OpenCode `GET /api/session/:id/message` records into
/// CyDo `TranslatedEvent`s using the same item-ID scheme as `OpencodeSessionFold`.
final class OpencodeHistoryTranslator
{
	private bool child_;

	this(bool child = false)
	{
		child_ = child;
	}

	private bool stepSinceIdle_;
	private int turnSteps_;
	private string assistantText_;
	private UsageInfo turnUsage_;
	private double turnCost_ = 0.0;
	private ModelRef lastModel_;
	private string lastModelSource_;

	@property bool stepSinceIdle() const { return stepSinceIdle_; }

	TranslatedEvent[] translateRecords(const OwnedJSONFragment[] records, string modelCut = null)
	{
		TranslatedEvent[] rows;
		bool kept = true;
		foreach (ref record; records)
		{
			// A staged native cut leaves its suffix readable until commit.
			if (kept && modelCut.length && readJsonDiscriminator(record.json, "id") == modelCut)
				kept = false;
			rows ~= translateRecord(record.json, kept);
			stampTurnBoundary(rows);
		}
		foreach (ref row; rows)
			assert(!row.turnBoundary.anchor.length);
		return rows;
	}

	/// Translate a single projected message record JSON into zero or more `TranslatedEvent`s.
	/// Throws `OpencodeHistoryException` (carrying `rawJson`) on an unknown record `type`
	/// or schema mismatch.
	TranslatedEvent[] translateRecord(string rawJson, bool kept = true)
	{
		string recordType;
		try
			recordType = readJsonDiscriminator(rawJson, "type");
		catch (Exception e)
			throw new OpencodeHistoryException("Malformed OpenCode history record: " ~ e.msg, rawJson);

		try
		{
			switch (recordType)
			{
			case "user":
				return translateUser(jsonParse!UserMessageRecord(rawJson), rawJson);
			case "synthetic":
				auto rec = jsonParse!SyntheticMessageRecord(rawJson);
				return [syntheticRecordRow(rec.id, rec.text, rec.metadata, rawJson, rec.time.created, true)];
			case "assistant":
				auto rec = jsonParse!AssistantMessageRecord(rawJson);
				if (kept)
				{
					lastModel_ = rec.model;
					lastModelSource_ = rawJson;
				}
				return translateAssistant(rec, rawJson);
			case "compaction":
				return translateCompaction(rawJson);
			case "idle":
				return translateIdle(jsonParse!IdleMessageRecord(rawJson), rawJson);
			case "model-switched":
				auto rec = jsonParse!ModelSwitchedRecord(rawJson);
				if (kept)
				{
					lastModel_ = rec.model;
					lastModelSource_ = rawJson;
				}
				auto ev = SessionMetadataEvent(model: rec.model.providerID ~ "/" ~ rec.model.id);
				return [TranslatedEvent(toJson(ev), rawJson, epochMillisToAbsTime(rec.time.created))];
			case "system":
				auto rec = jsonParse!SystemMessageRecord(rawJson);
				return [systemRecordRow(rec.id, rec.description, rec.text, rawJson, rec.time.created)];
			case "agent-switched":
				auto rec = jsonParse!AgentSwitchedRecord(rawJson);
				return [TranslatedEvent(
					makeUnrecognizedEvent("OpenCode history record: agent-switched (" ~ rec.agent ~ ")"),
					rawJson, epochMillisToAbsTime(rec.time.created))];
			case "location-switched":
				auto rec = jsonParse!LocationSwitchedRecord(rawJson);
				return [TranslatedEvent(
					makeUnrecognizedEvent("OpenCode history record: location-switched"),
					rawJson, epochMillisToAbsTime(rec.time.created))];
			case "skill":
				auto rec = jsonParse!SkillMessageRecord(rawJson);
				return [skillRecordRow(rec.name, rawJson, rec.time.created)];
			case "shell":
				auto rec = jsonParse!ShellMessageRecord(rawJson);
				validateShellStatus(rec.status);
				return [TranslatedEvent(
					makeUnrecognizedEvent("OpenCode history record: shell (" ~ rec.command ~ ")"),
					rawJson, epochMillisToAbsTime(rec.time.created))];
			default:
				throw new OpencodeHistoryException(
					"Unknown OpenCode history record type: " ~ recordType, rawJson);
			}
		}
		catch (OpencodeHistoryException e)
			throw e;
		catch (Exception e)
			throw new OpencodeHistoryException(
				"Failed to decode OpenCode history record (" ~ recordType ~ "): " ~ e.msg, rawJson);
	}

	private TranslatedEvent[] translateUser(UserMessageRecord rec, string raw)
	{
		auto marker = child_ ? cydoPromptMetadata(rec.metadata) : Nullable!CydoPromptMetadata.init;
		auto item = ItemStartedEvent(
			item_id: rec.id,
			item_type: "user_message",
			text: rec.text,
			content: userContentBlocks(rec.text, rec.files),
			is_replay: true,
			uuid: rec.id,
			native_origin: child_ && marker.isNull ? "parent_agent" : null,
			correlation_id: marker.isNull ? null : marker.get.correlation_id,
		);
		if (!stepSinceIdle_)
			item.history_boundary = HistoryBoundary(rec.id, HistoryBoundaryKind.user);
		return [TranslatedEvent(toJson(item), raw, epochMillisToAbsTime(rec.time.created))];
	}

	private TranslatedEvent[] translateAssistant(AssistantMessageRecord rec, string raw)
	{
		if (!rec.finish.isNull)
			validateFinishReason(rec.finish.get);
		auto ts = epochMillisToAbsTime(rec.time.created);

		TranslatedEvent[] events;
		string assistantText;
		long textOrd = 0;
		long reasoningOrd = 0;

		foreach (ref partFrag; rec.content)
		{
			auto pType = readJsonDiscriminator(partFrag.json, "type");
			switch (pType)
			{
			case "text":
				auto part = jsonParse!AssistantTextPart(partFrag.json);
				assistantText ~= part.text;
				auto id = textItemId(rec.id, textOrd++);
				events ~= TranslatedEvent(toJson(ItemStartedEvent(
					item_id: id, item_type: "text", text: part.text, is_replay: true)), raw, ts);
				events ~= TranslatedEvent(toJson(ItemCompletedEvent(
					item_id: id, text: part.text)), raw, ts);
				break;

			case "reasoning":
				auto part = jsonParse!AssistantReasoningPart(partFrag.json);
				auto id = reasoningItemId(rec.id, reasoningOrd++);
				events ~= TranslatedEvent(toJson(ItemStartedEvent(
					item_id: id, item_type: "thinking", text: part.text, is_replay: true)), raw, ts);
				events ~= TranslatedEvent(toJson(ItemCompletedEvent(
					item_id: id, text: part.text)), raw, ts);
				break;

			case "tool":
				auto part = jsonParse!AssistantToolPart(partFrag.json);
				auto status = readJsonDiscriminator(part.state.json, "status");
				auto started = ItemStartedEvent(
					item_id: part.id,
					item_type: "tool_use",
					is_replay: true,
				);
				decomposeToolName(part.name, started.name, started.tool_server, started.tool_source);

				switch (status)
				{
				case "completed":
					auto st = jsonParse!ToolStateCompleted(part.state.json);
					validateJsonObject(st.input.json, "history.tool.completed.input");
					validateOptionalJsonObject(st.metadata, "history.tool.completed.metadata");
					events ~= TranslatedEvent(toJson(started), raw, ts);
					events ~= TranslatedEvent(toJson(ItemCompletedEvent(
						item_id: part.id, input: st.input)), raw, ts);
					events ~= TranslatedEvent(toJson(ItemResultEvent(
						item_id: part.id,
						content: formatToolResultContent(st.content, requireNonEmpty: true),
						is_error: started.tool_source.length == 0 && started.name == "shell" &&
							extractShellToolMetadata(st.metadata).isFailure(),
						tool_result: st.metadata,
					)), raw, ts);
					break;

				case "error":
					auto st = jsonParse!ToolStateError(part.state.json);
					validateJsonObject(st.input.json, "history.tool.error.input");
					validateOptionalJsonObject(st.metadata, "history.tool.error.metadata");
					events ~= TranslatedEvent(toJson(started), raw, ts);
					events ~= TranslatedEvent(toJson(ItemCompletedEvent(
						item_id: part.id, input: st.input)), raw, ts);
					events ~= TranslatedEvent(toJson(ItemResultEvent(
						item_id: part.id,
						content: formatToolErrorContent(st.error, st.content),
						is_error: true,
						tool_result: st.metadata,
					)), raw, ts);
					break;

				case "running":
					auto st = jsonParse!ToolStateRunning(part.state.json);
					validateJsonObject(st.input.json, "history.tool.running.input");
					validateJsonObject(st.metadata.json, "history.tool.running.metadata");
					events ~= TranslatedEvent(toJson(started), raw, ts);
					events ~= TranslatedEvent(toJson(ItemCompletedEvent(
						item_id: part.id, input: st.input)), raw, ts);
					break;

				case "streaming":
					jsonParse!ToolStateStreaming(part.state.json);
					events ~= TranslatedEvent(toJson(started), raw, ts);
					break;

				default:
					throw new OpencodeHistoryException(
						"Unknown OpenCode tool state status: " ~ status, raw);
				}
				break;

			default:
				throw new OpencodeHistoryException(
					"Unknown OpenCode assistant content part type: " ~ pType, raw);
			}
		}

		// Commit turn accounting only after the entire assistant record has validated.
		stepSinceIdle_ = true;
		++turnSteps_;
		assistantText_ = assistantText;
		const stepUsage = rec.tokens.isNull ? UsageInfo.init : opencodeStepUsage(rec.tokens.get);
		turnUsage_.input_tokens += stepUsage.input_tokens;
		turnUsage_.output_tokens += stepUsage.output_tokens;
		if (!rec.cost.isNull)
			turnCost_ += rec.cost.get;
		if (!rec.time.completed.isNull && rec.error.isNull)
			events ~= TranslatedEvent(toJson(TurnStopEvent(
				model: rec.model.providerID ~ "/" ~ rec.model.id, usage: stepUsage, uuid: rec.id)), raw, ts);

		return events;
	}

	private TranslatedEvent[] translateCompaction(string raw)
	{
		auto status = readJsonDiscriminator(raw, "status");
		switch (status)
		{
		case "completed":
			auto rec = jsonParse!CompactionCompletedRecord(raw);
			validateCompactionReason(rec.reason);
			auto ts = epochMillisToAbsTime(rec.time.created);
			return [TranslatedEvent(toJson(SessionCompactedEvent(uuid: rec.id)), raw, ts)];
		case "running":
			auto rec = jsonParse!CompactionRunningRecord(raw);
			validateCompactionReason(rec.reason);
			auto ts = epochMillisToAbsTime(rec.time.created);
			return [TranslatedEvent(toJson(SessionStatusEvent(status: "Compacting context...")), raw, ts)];
		case "failed":
			auto rec = jsonParse!CompactionFailedRecord(raw);
			validateCompactionReason(rec.reason);
			auto ts = epochMillisToAbsTime(rec.time.created);
			return [TranslatedEvent(toJson(AgentNoticeEvent(
				uuid: rec.id,
				severity: TaskDiagnosticSeverity.warning,
				subject: "Compaction failed",
				body: rec.error.message,
			)), raw, ts)];
		default:
			throw new OpencodeHistoryException(
				"Unknown OpenCode compaction status: " ~ status, raw);
		}
	}

	private TranslatedEvent[] translateIdle(IdleMessageRecord rec, string raw)
	{
		auto ts = epochMillisToAbsTime(rec.time.created);

		TurnResultEvent result;
		result.num_turns = turnSteps_;
		result.usage = turnUsage_;
		result.total_cost_usd = turnCost_;

		switch (rec.outcome)
		{
		case "succeeded":
			result.subtype = "success";
			result.result = assistantText_;
			result.is_error = false;
			result.end_reason = TurnEndReason.completed;
			break;
		case "interrupted":
			result.subtype = "interrupted";
			result.is_error = false;
			result.end_reason = TurnEndReason.interrupted;
			break;
		case "failed":
			result.subtype = "error";
			result.is_error = true;
			if (!rec.error.isNull)
			{
				result.errors = [rec.error.get.message];
				result.api_error_type = rec.error.get.type;
			}
			break;
		default:
			throw new OpencodeHistoryException(
				"Unknown OpenCode idle outcome: " ~ rec.outcome, raw);
		}

		// Clear accumulated totals only after the idle outcome has validated.
		stepSinceIdle_ = false;
		turnSteps_ = 0;
		assistantText_ = null;
		turnUsage_ = UsageInfo.init;
		turnCost_ = 0.0;
		auto event = TranslatedEvent(toJson(result), raw, ts);
		event.turnBoundary = HistoryBoundary("through:" ~ rec.id, HistoryBoundaryKind.agent_turn);
		return [event];
	}
}

/// Translate a full JSON page from `GET /api/session/:id/message`.
TranslatedEvent[] translateHistoryPage(string pageJson)
{
	auto page = jsonParse!MessagePage(pageJson);
	return translateHistoryRecords(page.data);
}

/// Translate a sequence of projected message records from one or more pages.
TranslatedEvent[] translateHistoryRecords(const OwnedJSONFragment[] records)
{
	return new OpencodeHistoryTranslator().translateRecords(records);
}

string[] opencodeStepFiles(const(char)[] raw)
{
	@JSONPartial static struct Step(Data) { @JSONRequired Data data; }
	switch (readJsonDiscriminator(raw, "type"))
	{
	case "session.step.ended":
		return jsonParse!(Step!StepEndedData)(raw).data.files;
	case "session.step.failed":
		return jsonParse!(Step!StepFailedData)(raw).data.files;
	case "assistant":
		return opencodeStepFiles(jsonParse!AssistantMessageRecord(raw));
	default:
		assert(false, "Expected OpenCode step event or assistant record");
	}
}

private string[] opencodeStepFiles(AssistantMessageRecord step)
{
	auto snapshot = step.snapshot;
	return !snapshot.isNull && snapshot.get.start.length ? snapshot.get.files : null;
}

struct OpencodeUndoFiles
{
	string[] paths;
	bool startedSubagents;
}

OpencodeUndoFiles opencodeUndoFiles(const OwnedJSONFragment[] removed)
{
	OpencodeUndoFiles result;
	bool[string] seen;
	foreach (ref record; removed)
	{
		if (readJsonDiscriminator(record.json, "type") != "assistant")
			continue;
		auto step = jsonParse!AssistantMessageRecord(record.json);
		foreach (ref part; step.content)
			if (readJsonDiscriminator(part.json, "type") == "tool"
				&& jsonParse!AssistantToolPart(part.json).name == "subagent")
				return OpencodeUndoFiles(startedSubagents: true);
		foreach (path; opencodeStepFiles(step))
			if (path !in seen)
			{
				seen[path] = true;
				result.paths ~= path;
			}
	}
	return result;
}

string idleMessageId(const(char)[] raw)
{
	if (readJsonDiscriminator(raw, "type") != "idle")
		return null;
	return jsonParse!IdleMessageRecord(raw).id;
}

Promise!string fetchLatestIdleMessage(OpencodeHttpClient client, string sessionId)
{
	import std.uri : encodeComponent;

	Promise!string fetchPage(string query)
	{
		auto path = "/api/session/" ~ sessionId ~ "/message?limit=200&" ~ query;
		return client.request("GET", path).then((response) {
			// The promise holds the owned HTTP responseBody for this scan.
			auto page = jsonParse!MessageScanPage(response.responseBody);
			foreach (ref record; page.data)
				if (auto id = idleMessageId(record.json))
					return resolve(id);
			if (!page.data.length || !page.cursor.next.length)
				return resolve(cast(string) null);
			return fetchPage("cursor=" ~ encodeComponent(page.cursor.next));
		});
	}

	return fetchPage("order=desc");
}

Promise!string fetchLastRecordId(OpencodeHttpClient client, string sessionId)
{
	return client.request("GET", "/api/session/" ~ sessionId ~ "/message?order=desc&limit=1")
		.then((response) {
			// The promise holds the owned HTTP responseBody for this scan.
			auto page = jsonParse!MessageScanPage(response.responseBody);
			return page.data.length ? readJsonDiscriminator(page.data[0].json, "id") : "";
		});
}

Promise!bool fetchStepSinceIdle(OpencodeHttpClient client, string sessionId)
{
	import std.uri : encodeComponent;

	Promise!bool fetchPage(string query)
	{
		auto path = "/api/session/" ~ sessionId ~ "/message?limit=200&" ~ query;
		return client.request("GET", path).then((response) {
			// The promise holds the owned HTTP responseBody for this scan.
			auto page = jsonParse!MessageScanPage(response.responseBody);
			foreach (ref record; page.data)
			{
				auto type = readJsonDiscriminator(record.json, "type");
				if (type == "assistant" || type == "idle")
					return resolve(type == "assistant");
			}
			if (!page.data.length || !page.cursor.next.length)
				return resolve(false);
			return fetchPage("cursor=" ~ encodeComponent(page.cursor.next));
		});
	}

	return fetchPage("order=desc");
}

struct OpencodeUndoCut
{
	string messageId;
	OwnedJSONFragment[] kept;
	OwnedJSONFragment[] removed;
}

static assert(isOwnedJson!OpencodeUndoCut);

enum opencodeUndoScopeChanged =
	"The conversation changed since Undo was opened. Open Undo again to review what will be removed.";

string opencodeCutDigest(const ref OpencodeUndoCut cut)
{
	import std.digest : LetterCase, toHexString;
	import std.digest.sha : SHA256;
	import std.string : representation;

	SHA256 hash;
	hash.start();
	hash.put(cut.messageId.representation);
	hash.put("\n".representation);
	foreach (ref record; cut.removed)
	{
		hash.put(record.json.representation);
		hash.put("\n".representation);
	}
	return toHexString!(LetterCase.lower)(hash.finish()).idup;
}

/// Select the same native suffix for undo scope and the revert request.
OpencodeUndoCut selectOpencodeUndoCut(OwnedJSONFragment[] records, HistoryBoundary boundary)
{
	import std.exception : enforce;

	size_t firstAssistant = records.length;
	foreach (index, record; records)
	{
		auto id = readJsonDiscriminator(record.json, "id");
		auto type = readJsonDiscriminator(record.json, "type");
		if (boundary.kind == HistoryBoundaryKind.user && type == "user" && id == boundary.anchor)
			return OpencodeUndoCut(id, records[0 .. index], records[index .. $]);
		if (type == "idle")
		{
			if (boundary.kind == HistoryBoundaryKind.agent_turn && boundary.anchor == "through:" ~ id)
			{
				enforce(firstAssistant < index, "OpenCode undo execution has no assistant record");
				auto target = readJsonDiscriminator(records[firstAssistant].json, "id");
				return OpencodeUndoCut(target, records[0 .. firstAssistant], records[firstAssistant .. $]);
			}
			firstAssistant = records.length;
		}
		if (type == "assistant" && firstAssistant == records.length)
			firstAssistant = index;
	}
	throw new Exception("OpenCode could not find the undo boundary");
}

/// Fetch the message listing in ascending order, following the native cursor.
Promise!(OwnedJSONFragment[]) fetchSessionRecords(OpencodeHttpClient client, string sessionId, int pageLimit = 200)
{
	import std.uri : encodeComponent;

	auto result = new Promise!(OwnedJSONFragment[]);
	OwnedJSONFragment[] records;

	void fetchPage(string cursor)
	{
		string path = "/api/session/" ~ sessionId ~ "/message?limit=" ~ pageLimit.to!string;
		if (cursor.length > 0)
			path ~= "&cursor=" ~ encodeComponent(cursor);
		else
			path ~= "&order=asc";

		try
		{
			client.requestJsonSync!MessagePage("GET", path, null,
				(MessagePage page) {
					records ~= page.data;
					if (page.data.length && page.cursor.next.length)
						fetchPage(page.cursor.next);
					else
						result.fulfill(records);
				},
				(Exception error) { result.reject(error); });
		}
		catch (Exception error)
			result.reject(error);
	}

	fetchPage(null);
	return result;
}

struct OpencodeReplay
{
	TranslatedEvent[] rows;
	bool stepSinceIdle;
	ModelRef lastModel;
	string lastModelSource;
}

static assert(isOwnedJson!OpencodeReplay);

Promise!OpencodeReplay fetchSessionHistory(OpencodeHttpClient client, string sessionId,
	int pageLimit = 200, bool child = false, string modelCut = null)
{
	return fetchSessionRecords(client, sessionId, pageLimit).then((OwnedJSONFragment[] records) {
		auto translator = new OpencodeHistoryTranslator(child);
		auto rows = translator.translateRecords(records, modelCut);
		return OpencodeReplay(rows, translator.stepSinceIdle, translator.lastModel_, translator.lastModelSource_);
	});
}

package Promise!(ResourceDiscovery[]) fetchChildResources(OpencodeHttpClient client, string ownerId)
{
	import std.uri : encodeComponent;

	@JSONPartial static struct Child
	{
		@JSONRequired string id;
		@JSONRequired string parentID;
		@JSONRequired string title;
	}
	static struct Page
	{
		@JSONRequired Child[] data;
		@JSONRequired MessagePageCursor cursor;
	}
	ResourceDiscovery[] resources;
	Promise!void fetchPage(string parent, string cursor = null)
	{
		Promise!void fetchAfter(Promise!void previous, string childId)
		{
			return previous.then(() => fetchPage(childId));
		}

		auto query = cursor.length ? "cursor=" ~ encodeComponent(cursor) : "parentID=" ~ encodeComponent(parent);
		return client.requestJson!Page("GET", "/api/session?" ~ query).then((Page page) {
			auto next = resolve();
			foreach (child; page.data)
			{
				import std.exception : enforce;
				enforce(child.parentID == parent, "OpenCode returned a child for a different parent");
				resources ~= ResourceDiscovery(TaskResource(TaskResourceKind.opencode_session, child.id),
					parent == ownerId ? null : parent, child.title);
				next = fetchAfter(next, child.id);
			}
			if (page.data.length && page.cursor.next.length)
				next = next.then(() => fetchPage(parent, page.cursor.next));
			return next;
		});
	}
	return fetchPage(ownerId).then(() => resources);
}

// ── Unit tests on verbatim recorded OpenCode v2.5.1 fixtures ─────────────────

version (unittest)
{
	import std.algorithm.searching : canFind, startsWith;
	import std.string : splitLines, strip;
	import cydo.agent.drivers.opencode.events : InboxEnqueuedData, InboxUserPayload, OpencodeSessionFold;
	import cydo.protocol : HistoryBoundary, HistoryBoundaryKind, ItemDeltaEvent,
		translatedEventHead, translatedEventAs, UserMessageConsumedEvent;

	package struct ProjectedItem
	{
		string itemId;
		string uuid;
		string itemType;
		string name;
		string toolServer;
		string toolSource;
		string text;
		string deltaText;
		string userContentJson;
		string finalInput;
		string resultContent;
		string toolResultMeta;
		bool hasResult;
		bool resultIsError;
		bool isSynthetic;
		string nativeOrigin;
		string correlationId;
		TurnEndReason endReason;
		UsageInfo usage;
	}

	package ProjectedItem[] projectAllItems(const TranslatedEvent[] events, bool includeTurnResults = false)
	{
		ProjectedItem[] items;
		size_t[string] byId;

		foreach (ref ev; events)
		{
			auto head = translatedEventHead(ev.translated);
			switch (head.type)
			{
			case "item/started":
				auto s = translatedEventAs!ItemStartedEvent(ev.translated);
				ProjectedItem pi;
				pi.itemId = s.item_id;
				pi.uuid = s.uuid;
				pi.itemType = s.item_type;
				pi.name = s.name;
				pi.toolServer = s.tool_server;
				pi.toolSource = s.tool_source;
				pi.text = s.text;
				if (s.item_type == "user_message")
					pi.userContentJson = toJson(s.content);
				pi.finalInput = s.input.json.idup;
				pi.isSynthetic = s.is_synthetic;
				pi.nativeOrigin = s.native_origin;
				pi.correlationId = s.correlation_id;
				byId[s.item_id] = items.length;
				items ~= pi;
				break;
			case "item/delta":
				auto d = translatedEventAs!ItemDeltaEvent(ev.translated);
				if (auto idx = d.item_id in byId)
				{
					if (d.delta_type == "text_delta" || d.delta_type == "thinking_delta")
					{
						items[*idx].text ~= d.content;
						items[*idx].deltaText ~= d.content;
					}
				}
				break;
			case "item/completed":
				auto c = translatedEventAs!ItemCompletedEvent(ev.translated);
				if (auto idx = c.item_id in byId)
				{
					if (c.text.length > 0)
						items[*idx].text = c.text;
					if (c.input.json.length > 0)
						items[*idx].finalInput = c.input.json.idup;
				}
				break;
			case "item/result":
				auto r = translatedEventAs!ItemResultEvent(ev.translated);
				if (auto idx = r.item_id in byId)
				{
					items[*idx].hasResult = true;
					items[*idx].resultContent = r.content.json.idup;
					items[*idx].toolResultMeta = r.tool_result.json.idup;
					items[*idx].resultIsError = r.is_error;
				}
				break;
			case "turn/result":
				if (includeTurnResults)
				{
					auto result = translatedEventAs!TurnResultEvent(ev.translated);
					items ~= ProjectedItem(itemType: head.type, endReason: result.end_reason, usage: result.usage);
				}
				break;
			default:
				break;
			}
		}
		return items;
	}

	private TranslatedEvent[] applyLiveBoundaries(const TranslatedEvent[] live)
	{
		import cydo.protocol : stampTurnBoundary;

		auto rows = live.dup;
		foreach (i, ref row; rows)
		{
			auto type = translatedEventHead(row.translated).type;
			if (row.userBoundary.anchor.length)
			{
				assert(type == "user_message/consumed");
				auto consumed = translatedEventAs!UserMessageConsumedEvent(row.translated);
				bool found;
				foreach_reverse (ref target; rows[0 .. i])
				{
					if (translatedEventHead(target.translated).type != "item/started")
						continue;
					auto item = translatedEventAs!ItemStartedEvent(target.translated);
					if (item.item_type != "user_message" || item.uuid != consumed.uuid)
						continue;
					assert(!item.history_boundary.anchor.length);
					item.history_boundary = row.userBoundary;
					target.translated = toJson(item);
					found = true;
					break;
				}
				assert(found, consumed.uuid);
				row.userBoundary = HistoryBoundary.init;
			}
			if (row.turnBoundary.anchor.length)
			{
				assert(type == "turn/result");
				auto prefix = rows[0 .. i + 1];
				stampTurnBoundary(prefix);
			}
		}
		return rows;
	}

	// OpenCode echoes admitted prompts immediately and writes history at delivery.
	// Normalize only the prompts whose recorded delivery crosses other rows.
	private TranslatedEvent[] projectAtDelivery(const TranslatedEvent[] live, string[] deferred)
	{
		auto stamped = applyLiveBoundaries(live);
		TranslatedEvent[string] echoes;
		TranslatedEvent[] rows;
		foreach (ref row; stamped)
		{
			auto type = translatedEventHead(row.translated).type;
			if (type == "item/started")
			{
				auto item = translatedEventAs!ItemStartedEvent(row.translated);
				if (item.item_type == "user_message" && deferred.canFind(item.uuid))
				{
					assert(item.uuid !in echoes);
					echoes[item.uuid] = row;
					continue;
				}
			}
			if (type == "user_message/consumed")
			{
				auto consumed = translatedEventAs!UserMessageConsumedEvent(row.translated);
				if (deferred.canFind(consumed.uuid))
				{
					rows ~= echoes[consumed.uuid];
					echoes.remove(consumed.uuid);
				}
			}
			rows ~= row;
		}
		assert(echoes.length == 0);
		return rows;
	}

	private ItemStartedEvent userRow(const TranslatedEvent[] rows, string uuid)
	{
		foreach (ref row; rows)
			if (translatedEventHead(row.translated).type == "item/started")
			{
				auto item = translatedEventAs!ItemStartedEvent(row.translated);
				if (item.item_type == "user_message" && item.uuid == uuid)
					return item;
			}
		assert(false, "Missing user row " ~ uuid);
	}

	private struct ProjectedBoundary
	{
		string type, uuid;
		HistoryBoundary boundary;
		string model;
		UsageInfo usage;
	}

	private ProjectedBoundary[] projectBoundaries(const TranslatedEvent[] rows)
	{
		import cydo.protocol : TurnStopEvent;

		ProjectedBoundary[] result;
		foreach (ref row; rows)
		{
			assert(!row.turnBoundary.anchor.length && !row.userBoundary.anchor.length);
			auto type = translatedEventHead(row.translated).type;
			if (type == "turn/stop")
			{
				auto stop = translatedEventAs!TurnStopEvent(row.translated);
				if (!stop.is_sidechain && !stop.parent_tool_use_id.length)
					result ~= ProjectedBoundary(type, stop.uuid, stop.history_boundary, stop.model, stop.usage);
			}
			else if (type == "item/started")
			{
				auto item = translatedEventAs!ItemStartedEvent(row.translated);
				if (item.is_synthetic)
					assert(!item.history_boundary.anchor.length);
				else if (item.item_type == "user_message" && !item.is_meta && !item.pending
					&& !item.is_sidechain && !item.parent_tool_use_id.length)
					result ~= ProjectedBoundary(type, item.uuid, item.history_boundary);
			}
		}
		return result;
	}

	private void assertReplayStops(const OwnedJSONFragment[] records, const TranslatedEvent[] rows)
	{
		ProjectedBoundary[] expected;
		size_t turnStart;
		foreach (ref raw; records)
		{
			auto fields = jsonParse!(JSONFragment[string])(raw.json);
			auto type = jsonParse!string(fields["type"].json);
			auto id = jsonParse!string(fields["id"].json);
			if (type == "assistant")
			{
				auto assistant = jsonParse!AssistantMessageRecord(raw.json);
				if (!assistant.time.completed.isNull && assistant.error.isNull)
					expected ~= ProjectedBoundary("turn/stop", id);
			}
			else if (type == "idle")
			{
				if (expected.length > turnStart)
					expected[$ - 1].boundary = HistoryBoundary("through:" ~ id, HistoryBoundaryKind.agent_turn);
				turnStart = expected.length;
			}
		}
		ProjectedBoundary[] actual;
		foreach (ref projection; projectBoundaries(rows))
			if (projection.type == "turn/stop")
				actual ~= ProjectedBoundary(projection.type, projection.uuid, projection.boundary);
		assert(actual == expected, toJson(actual) ~ " != " ~ toJson(expected));
	}

	private void assertWindowParity(const TranslatedEvent[] live, const TranslatedEvent[] replay,
		string context, string[] deferred = null)
	{
		foreach (rows; [live, replay])
			foreach (ref row; rows)
				assert(row.raw.length && translatedEventHead(row.translated).type != "agent/unrecognized", row.translated);

		auto stamped = projectAtDelivery(live, deferred);
		auto items = projectAllItems(stamped);
		foreach (ref item; items)
			item.deltaText = null;
		assert(items == projectAllItems(replay), context ~ " items");
		assert(projectBoundaries(stamped) == projectBoundaries(replay), context ~ " boundaries");
	}

	/// Return non-empty lines after consuming the initial `server.connected` handshake frame,
	/// mirroring `OpencodeEventSubscription`.
	private string[] fixtureEventLines(string sseNdjson)
	{
		string[] lines;
		foreach (rawLine; sseNdjson.splitLines)
		{
			auto line = rawLine.strip;
			if (line.length > 0)
				lines ~= line;
		}
		assert(lines.length > 0 && readJsonDiscriminator(lines[0], "type") == "server.connected");
		return lines[1 .. $];
	}

	private TranslatedEvent[] foldFixture(string sseNdjson, out OpencodeSessionFold fold)
	{
		fold = new OpencodeSessionFold("fixture");
		TranslatedEvent[] all;
		foreach (line; fixtureEventLines(sseNdjson))
			all ~= fold.fold(line);
		return all;
	}
}

@("Live fold and history produce identical items, user rows, tool metadata, and boundaries")
unittest
{
	import std.algorithm.searching : find;

	struct FixtureCase
	{
		string name;
		string sse;
		string history;
	}

	static immutable FixtureCase[] fixtures = [
		FixtureCase("text", import("opencode/text.sse.ndjson"), import("opencode/text.history.json")),
		FixtureCase("reasoning", import("opencode/reasoning.sse.ndjson"), import("opencode/reasoning.history.json")),
		FixtureCase("shell", import("opencode/shell.sse.ndjson"), import("opencode/shell.history.json")),
		FixtureCase("shell-exit", import("opencode/shell-exit.sse.ndjson"), import("opencode/shell-exit.history.json")),
		FixtureCase("mcp-ask", import("opencode/mcp-ask.sse.ndjson"), import("opencode/mcp-ask.history.json")),
		FixtureCase("write-edit", import("opencode/write-edit.sse.ndjson"), import("opencode/write-edit.history.json")),
		FixtureCase("failed-tool", import("opencode/failed-tool.sse.ndjson"), import("opencode/failed-tool.history.json")),
		FixtureCase("steer-queue", import("opencode/steer-queue.sse.ndjson"), import("opencode/steer-queue.history.json")),
		FixtureCase("interrupt", import("opencode/interrupt.sse.ndjson"), import("opencode/interrupt.history.json")),
		FixtureCase("background-shell", import("opencode/background-shell.sse.ndjson"), import("opencode/background-shell.history.json")),
		FixtureCase("git-write", import("opencode/git-write.sse.ndjson"), import("opencode/git-write.history.json")),
		FixtureCase("git-failed-step", import("opencode/git-failed-step.sse.ndjson"), import("opencode/git-failed-step.history.json")),
	];

	foreach (ref tc; fixtures)
	{
		OpencodeSessionFold fold;
		auto live = foldFixture(tc.sse, fold);
		auto hist = translateHistoryPage(tc.history);

		// Criterion 9: every UI-affecting TranslatedEvent has non-null raw, and zero unrecognized events.
		foreach (ref ev; live)
		{
			assert(ev.raw.length > 0, "live event missing raw: " ~ ev.translated);
			assert(translatedEventHead(ev.translated).type != "agent/unrecognized",
				"unexpected unrecognized live event: " ~ ev.translated);
		}
		foreach (ref ev; hist)
		{
			assert(ev.raw.length > 0, "history event missing raw: " ~ ev.translated);
			assert(translatedEventHead(ev.translated).type != "agent/unrecognized",
				"unexpected unrecognized history event: " ~ ev.translated);
		}

		// Criterion 3: compare all items including ordinary & synthetic user rows and tool_result metadata.
		auto liveItems = projectAllItems(live);
		auto histItems = projectAllItems(hist);
		assert(liveItems.length > 0);

		// On these recorded fixtures (which contain no terminal replacement), concatenated
		// live deltas must equal the completed text. Clear live-only deltaText before
		// comparing against replay items.
		foreach (ref li; liveItems)
		{
			if (li.itemType == "text" || li.itemType == "thinking")
			{
				assert(li.deltaText == li.text,
					tc.name ~ " live emitted deltas must equal completed text for " ~ li.itemId);
				li.deltaText = null;
			}
		}

		if (tc.name == "steer-queue")
		{
			// Documented ordering difference: live echoes a queued user message at admission
			// (before the steer's assistant reply), while projected history places it at delivery
			// (after the steer's assistant reply).
			assert(liveItems.length == 6 && histItems.length == 6);
			assert(liveItems[3].itemId == "msg_fixture_queue");
			assert(histItems[4].itemId == "msg_fixture_queue");
			auto normalizedLive = liveItems[0 .. 3] ~ liveItems[4] ~ liveItems[3] ~ liveItems[5];
			assert(normalizedLive == histItems, "steer-queue parity mismatch after documented queue reorder");
		}
		else
		{
			assert(liveItems == histItems, "live vs history mismatch on fixture " ~ tc.name);
		}

		if (tc.name == "shell-exit" || tc.name == "shell" || tc.name == "background-shell")
		{
			foreach (items; [liveItems, histItems])
			{
				auto shell = items.find!(item => item.itemType == "tool_use" && item.name == "shell");
				assert(shell.length > 0 && shell[0].hasResult, tc.name);
				assert(shell[0].resultIsError == (tc.name == "shell-exit"), tc.name);
			}
		}

		assertReplayStops(jsonParse!MessagePage(tc.history).data, hist);
		auto stamped = applyLiveBoundaries(live);
		auto liveBoundaries = projectBoundaries(stamped);
		auto replayBoundaries = projectBoundaries(hist);
		if (tc.name == "steer-queue")
		{
			assert(userRow(stamped, "msg_fixture_sq_1").history_boundary ==
				HistoryBoundary("msg_fixture_sq_1", HistoryBoundaryKind.user));
			assert(!userRow(stamped, "msg_fixture_steer").history_boundary.anchor.length);
			assert(!userRow(stamped, "msg_fixture_queue").history_boundary.anchor.length);

			liveBoundaries = projectBoundaries(projectAtDelivery(live, ["msg_fixture_steer", "msg_fixture_queue"]));
		}
		assert(liveBoundaries == replayBoundaries, tc.name ~ " boundaries: "
			~ toJson(liveBoundaries) ~ " != " ~ toJson(replayBoundaries));

		// Verify is_replay is false live and true in history on every item/started.
		foreach (ref ev; live)
		{
			if (translatedEventHead(ev.translated).type == "item/started")
				assert(!translatedEventAs!ItemStartedEvent(ev.translated).is_replay);
		}
		foreach (ref ev; hist)
		{
			if (translatedEventHead(ev.translated).type == "item/started")
				assert(translatedEventAs!ItemStartedEvent(ev.translated).is_replay);
		}
	}
}

@("Shell call commits its input at session.tool.called and emits result")
unittest
{
	auto fold = new OpencodeSessionFold("shell");
	bool sawStart, sawInputEnded, sawCompletedAtCalled, sawProgress, sawResultAtSuccess;
	string callId;

	foreach (line; fixtureEventLines(import("opencode/shell.sse.ndjson")))
	{
		auto evType = readJsonDiscriminator(line, "type");
		auto emitted = fold.fold(line);

		if (evType == "session.tool.input.started")
		{
			assert(emitted.length == 1);
			assert(translatedEventHead(emitted[0].translated).type == "item/started");
			auto s = translatedEventAs!ItemStartedEvent(emitted[0].translated);
			assert(s.item_type == "tool_use");
			assert(s.name == "shell");
			assert(s.tool_server.length == 0);
			assert(!s.input.json.length);
			assert(emitted[0].raw == line);
			callId = s.item_id;
			sawStart = true;
		}
		else if (evType == "session.tool.input.delta")
		{
			assert(emitted.length == 1);
			assert(translatedEventHead(emitted[0].translated).type == "item/delta");
			auto d = translatedEventAs!ItemDeltaEvent(emitted[0].translated);
			assert(d.item_id == callId);
			assert(d.delta_type == "input_json_delta");
			assert(emitted[0].raw == line);
		}
		else if (evType == "session.tool.input.ended")
		{
			assert(emitted.length == 0, "session.tool.input.ended must not emit item/completed");
			sawInputEnded = true;
		}
		else if (evType == "session.tool.called")
		{
			assert(emitted.length == 1);
			assert(translatedEventHead(emitted[0].translated).type == "item/completed");
			auto c = translatedEventAs!ItemCompletedEvent(emitted[0].translated);
			assert(c.item_id == callId);
			auto inputObj = jsonParse!(JSONFragment[string])(c.input.json);
			assert("command" in inputObj);
			assert(jsonParse!string(inputObj["command"].json) == "echo hello-shell");
			assert(emitted[0].raw == line);
			sawCompletedAtCalled = true;
		}
		else if (evType == "session.tool.progress")
		{
			assert(emitted.length == 0);
			sawProgress = true;
		}
		else if (evType == "session.tool.success")
		{
			assert(emitted.length == 1);
			assert(translatedEventHead(emitted[0].translated).type == "item/result");
			auto r = translatedEventAs!ItemResultEvent(emitted[0].translated);
			assert(r.item_id == callId);
			assert(!r.is_error);
			auto contentText = jsonParse!string(r.content.json);
			assert(contentText.canFind("hello-shell"), contentText);
			assert(emitted[0].raw.canFind(line));
			sawResultAtSuccess = true;
		}
		else
		{
			foreach (ref ev; emitted)
			{
				auto t = translatedEventHead(ev.translated).type;
				assert(t != "agent/unrecognized", "unexpected unrecognized on " ~ evType);
				assert(t != "item/result", "unexpected item/result on " ~ evType);
				if (t == "item/completed")
					assert(translatedEventAs!ItemCompletedEvent(ev.translated).item_id != callId,
						"unexpected tool item/completed on " ~ evType);
			}
		}
	}
	assert(sawStart && sawInputEnded && sawCompletedAtCalled && sawProgress && sawResultAtSuccess);
}

@("OpenCode result text matches live and replay for background wakes")
unittest
{
	OpencodeSessionFold fold;
	auto live = foldFixture(import("opencode/background-shell.sse.ndjson"), fold);
	auto replay = translateHistoryPage(import("opencode/background-shell.history.json"));
	string[] results(TranslatedEvent[] rows)
	{
		string[] resultTexts;
		foreach (ref row; rows)
			if (translatedEventHead(row.translated).type == "turn/result")
				resultTexts ~= translatedEventAs!TurnResultEvent(row.translated).result;
		return resultTexts;
	}
	assert(results(live).length == 2);
	assert(results(live) == results(replay));
	assert(results(live)[1] == "Background command finished: bg-done");
}

@("CyDo MCP tool mcp__cydo__Ask decomposes to tool_server=cydo and name=Ask in live and history")
unittest
{
	OpencodeSessionFold fold;
	auto live = foldFixture(import("opencode/mcp-ask.sse.ndjson"), fold);
	auto hist = translateHistoryPage(import("opencode/mcp-ask.history.json"));

	foreach (events; [live, hist])
	{
		bool found;
		foreach (ref ev; events)
		{
			if (translatedEventHead(ev.translated).type == "item/started")
			{
				auto s = translatedEventAs!ItemStartedEvent(ev.translated);
				if (s.item_type == "tool_use")
				{
					assert(s.tool_source == "mcp");
					assert(s.tool_server == "cydo");
					assert(s.name == "Ask");
					assert(!s.input.json.length);
					found = true;
				}
			}
		}
		assert(found);
	}
}

@("Background shell pins turn boundaries, wake opener, and contiguous backgroundWork interval")
unittest
{
	auto fold = new OpencodeSessionFold("bg");
	int succeededTurns = 0;
	int workingOpens = 0;
	bool betweenFirstCloseAndShellExit = false;
	int checkedIntervalFrames = 0;
	bool sawSyntheticWakeAtEnqueue = false;
	bool sawSecondWorkingAfterWake = false;
	bool bgEmptyAfterJobCompleted = false;

	foreach (line; fixtureEventLines(import("opencode/background-shell.sse.ndjson")))
	{
		auto evType = readJsonDiscriminator(line, "type");
		auto emitted = fold.fold(line);

		if (evType == "shell.created" || (evType == "experimental.job.updated" && succeededTurns == 0))
			assert(fold.backgroundWork().length == 1, evType);

		if (evType == "session.execution.started")
		{
			assert(emitted.length == 1 && translatedEventHead(emitted[0].translated).type == "turn/working");
			++workingOpens;
			if (workingOpens == 2)
			{
				assert(sawSyntheticWakeAtEnqueue, "second turn/working must follow synthetic wake enqueue");
				sawSecondWorkingAfterWake = true;
			}
		}
		else if (evType == "session.execution.succeeded")
		{
			assert(emitted.length == 1 && translatedEventHead(emitted[0].translated).type == "turn/result");
			auto tr = translatedEventAs!TurnResultEvent(emitted[0].translated);
			assert(tr.subtype == "success" && tr.end_reason == TurnEndReason.completed);
			assert(tr.result.length, "each execution in the background shell fixture ends with assistant text");
			++succeededTurns;
			if (succeededTurns == 1)
				betweenFirstCloseAndShellExit = true;
		}
		else if (evType == "session.inbox.enqueued" && succeededTurns == 1)
		{
			assert(emitted.length == 1 && translatedEventHead(emitted[0].translated).type == "item/started");
			auto s = translatedEventAs!ItemStartedEvent(emitted[0].translated);
			assert(s.item_type == "user_message" && s.is_synthetic && s.native_origin == "shell");
			sawSyntheticWakeAtEnqueue = true;
		}
		else
		{
			foreach (ref ev; emitted)
			{
				auto t = translatedEventHead(ev.translated).type;
				assert(t != "turn/result" && t != "turn/working",
					"turn boundary emitted on unexpected frame: " ~ evType);
			}
		}

		if (betweenFirstCloseAndShellExit && evType == "shell.exited")
		{
			assert(fold.backgroundWork().length == 0);
			betweenFirstCloseAndShellExit = false;
		}
		if (betweenFirstCloseAndShellExit)
		{
			assert(fold.backgroundWork().length > 0,
				"backgroundWork must stay non-empty on frame: " ~ evType);
			++checkedIntervalFrames;
		}
		if (evType == "experimental.job.updated" && succeededTurns == 1 && sawSyntheticWakeAtEnqueue)
			bgEmptyAfterJobCompleted = fold.backgroundWork().length == 0;
	}

	assert(workingOpens == 2);
	assert(succeededTurns == 2);
	assert(checkedIntervalFrames >= 1);
	assert(sawSyntheticWakeAtEnqueue && sawSecondWorkingAfterWake);
	assert(bgEmptyAfterJobCompleted);
}

@("Steer and queue pin each echo to inbox.enqueued and each consumed event to inbox.delivered")
unittest
{
	auto fold = new OpencodeSessionFold("sq");
	fold.expectEcho("msg_fixture_sq_1", "corr-1");
	fold.expectEcho("msg_fixture_steer", "corr-steer");
	fold.expectEcho("msg_fixture_queue", "corr-queue");

	string[] timeline;
	int turnResults = 0;
	foreach (line; fixtureEventLines(import("opencode/steer-queue.sse.ndjson")))
	{
		auto evType = readJsonDiscriminator(line, "type");
		auto emitted = fold.fold(line);

		if (evType == "session.inbox.enqueued")
		{
			assert(emitted.length == 1 && translatedEventHead(emitted[0].translated).type == "item/started");
			auto s = translatedEventAs!ItemStartedEvent(emitted[0].translated);
			assert(s.item_type == "user_message");
			timeline ~= "enqueued:" ~ s.uuid ~ ":" ~ s.correlation_id;
		}
		else if (evType == "session.inbox.delivered")
		{
			assert(emitted.length == 1 && translatedEventHead(emitted[0].translated).type == "user_message/consumed");
			auto c = translatedEventAs!UserMessageConsumedEvent(emitted[0].translated);
			timeline ~= "delivered:" ~ c.uuid ~ ":" ~ c.consumed_as ~ ":" ~ c.correlation_id;
		}
		else
		{
			foreach (ref ev; emitted)
			{
				auto t = translatedEventHead(ev.translated).type;
				assert(t != "user_message/consumed", "consumed emitted on wrong frame: " ~ evType);
				if (t == "item/started")
					assert(translatedEventAs!ItemStartedEvent(ev.translated).item_type != "user_message",
						"user row emitted on wrong frame: " ~ evType);
				if (t == "turn/result")
					++turnResults;
			}
		}
	}

	assert(turnResults == 1);
	assert(timeline == [
		"enqueued:msg_fixture_sq_1:corr-1",
		"delivered:msg_fixture_sq_1:turn_start:corr-1",
		"enqueued:msg_fixture_steer:corr-steer",
		"enqueued:msg_fixture_queue:corr-queue",
		"delivered:msg_fixture_steer:steering:corr-steer",
		"delivered:msg_fixture_queue:steering:corr-queue",
	], timeline.to!string);
}

@("Step failure records structured error on turn result; orphan end fails fast; ended.text is authoritative")
unittest
{
	// 1. Interrupt fixture: step.failed emits nothing on its own; execution.interrupted emits
	//    the single turn/result carrying ("Step interrupted", type "aborted") and bundling both raws.
	auto intFold = new OpencodeSessionFold("interrupt");
	bool sawStepFailed, sawIntResult;
	string stepFailedRaw;
	foreach (line; fixtureEventLines(import("opencode/interrupt.sse.ndjson")))
	{
		auto evType = readJsonDiscriminator(line, "type");
		auto emitted = intFold.fold(line);
		if (evType == "session.step.failed")
		{
			assert(emitted.length == 0, "session.step.failed must not emit turn/result directly");
			stepFailedRaw = line;
			sawStepFailed = true;
		}
		else if (evType == "session.execution.interrupted")
		{
			assert(emitted.length == 1);
			assert(translatedEventHead(emitted[0].translated).type == "turn/result");
			auto tr = translatedEventAs!TurnResultEvent(emitted[0].translated);
			assert(tr.subtype == "interrupted");
			assert(tr.errors == ["Step interrupted"]);
			assert(tr.api_error_type == "aborted");
			assert(emitted[0].raw.canFind(stepFailedRaw));
			assert(emitted[0].raw.canFind(line));
			sawIntResult = true;
		}
		else
		{
			foreach (ref ev; emitted)
				assert(translatedEventHead(ev.translated).type != "turn/result",
					"unexpected turn/result on " ~ evType);
		}
	}
	assert(sawStepFailed && sawIntResult);

	// 2. Orphan text.ended and reasoning.ended without a tracked start emit unrecognized with raw.
	enum d1 = `"durable":{"aggregateID":"s","seq":1,"version":1}`;
	auto fold = new OpencodeSessionFold("orphan");
	auto orphanText = `{"id":"evt_1","created":1,"type":"session.text.ended",` ~ d1 ~ `,"data":{"sessionID":"s","assistantMessageID":"m1","ordinal":0,"text":"hi"}}`;
	auto r1 = fold.fold(orphanText);
	assert(r1.length == 1 && translatedEventHead(r1[0].translated).type == "agent/unrecognized" && r1[0].raw == orphanText);

	auto orphanReason = `{"id":"evt_2","created":1,"type":"session.reasoning.ended",` ~ d1 ~ `,"data":{"sessionID":"s","assistantMessageID":"m1","ordinal":0,"text":"think"}}`;
	auto r2 = fold.fold(orphanReason);
	assert(r2.length == 1 && translatedEventHead(r2[0].translated).type == "agent/unrecognized" && r2[0].raw == orphanReason);

	// 3. Authoritative terminal text: OpenCode's Responses adapter can emit an ended.text
	//    that differs from streamed deltas, or a reasoning start->end with no deltas
	//    (see opencode-src packages/ai/src/protocols/open-responses.ts ~1261, ~1337
	//    and packages/ai/test/response.test.ts:156).
	auto startText = `{"id":"evt_3","created":1,"type":"session.text.started",` ~ d1 ~ `,"data":{"sessionID":"s","assistantMessageID":"m2","ordinal":0}}`;
	auto deltaText = `{"id":"evt_4","created":1,"type":"session.text.delta","data":{"sessionID":"s","assistantMessageID":"m2","ordinal":0,"delta":"draft"}}`;
	auto finalText = `{"id":"evt_5","created":1,"type":"session.text.ended",` ~ d1 ~ `,"data":{"sessionID":"s","assistantMessageID":"m2","ordinal":0,"text":"authoritative final"}}`;
	auto ts1 = fold.fold(startText);
	assert(ts1.length == 1 && translatedEventHead(ts1[0].translated).type == "item/started");
	auto td1 = fold.fold(deltaText);
	assert(td1.length == 1 && translatedEventAs!ItemDeltaEvent(td1[0].translated).content == "draft");
	auto te1 = fold.fold(finalText);
	assert(te1.length == 1 && translatedEventHead(te1[0].translated).type == "item/completed");
	assert(translatedEventAs!ItemCompletedEvent(te1[0].translated).text == "authoritative final");
	assert(te1[0].raw == finalText);

	auto startReason = `{"id":"evt_6","created":1,"type":"session.reasoning.started",` ~ d1 ~ `,"data":{"sessionID":"s","assistantMessageID":"m2","ordinal":0}}`;
	auto endReasonNoDelta = `{"id":"evt_7","created":1,"type":"session.reasoning.ended",` ~ d1 ~ `,"data":{"sessionID":"s","assistantMessageID":"m2","ordinal":0,"text":"summary without deltas"}}`;
	auto rs1 = fold.fold(startReason);
	assert(rs1.length == 1 && translatedEventHead(rs1[0].translated).type == "item/started");
	auto re1 = fold.fold(endReasonNoDelta);
	assert(re1.length == 1 && translatedEventHead(re1[0].translated).type == "item/completed");
	assert(translatedEventAs!ItemCompletedEvent(re1[0].translated).text == "summary without deltas");
	assert(re1[0].raw == endReasonNoDelta);
}

@("Unknown event field, unsubscribed/late server.connected, nested form/history/tool-state fields fail with raw JSON")
unittest
{
	import std.exception : collectException;

	enum d1 = `"durable":{"aggregateID":"ses_1","seq":1,"version":1}`;
	enum d2 = `"durable":{"aggregateID":"ses_1","seq":1,"version":2}`;
	auto fold = new OpencodeSessionFold("unknown");

	// 1. Unknown field in a known event type
	auto badField = `{"id":"evt_1","created":1,"type":"session.execution.started",` ~ d1 ~ `,"data":{"sessionID":"ses_1","bogus":123}}`;
	auto evs1 = fold.fold(badField);
	assert(evs1.length == 1);
	assert(translatedEventHead(evs1[0].translated).type == "agent/unrecognized");
	assert(evs1[0].raw == badField);

	// 2. Unsubscribed event type
	auto unsub = `{"id":"evt_2","created":1,"type":"session.renamed",` ~ d1 ~ `,"data":{"sessionID":"ses_1","title":"x"}}`;
	auto evs2 = fold.fold(unsub);
	assert(evs2.length == 1);
	assert(translatedEventHead(evs2[0].translated).type == "agent/unrecognized");
	assert(evs2[0].raw == unsub);

	// 3. Post-handshake server.connected is unexpected and must not be silently dropped
	auto lateConn = `{"id":"evt_3","type":"server.connected","data":{"stream":"s-2"}}`;
	auto evs3 = fold.fold(lateConn);
	assert(evs3.length == 1);
	assert(translatedEventHead(evs3[0].translated).type == "agent/unrecognized");
	assert(evs3[0].raw == lateConn);

	// 4. Unknown field in nested form.created field definition
	auto badFormField = `{"id":"evt_4","created":1,"type":"form.created","data":{"form":{"id":"frm_1","sessionID":"ses_1","title":"Q","fields":[{"key":"a","type":"string","bogusField":true}]}}}`;
	auto evs4 = fold.fold(badFormField);
	assert(evs4.length == 1);
	assert(translatedEventHead(evs4[0].translated).type == "agent/unrecognized");
	assert(evs4[0].raw == badFormField);

	// 5. Wrong answer shape in form.replied (nested object instead of scalar/string[])
	auto badFormAnswer = `{"id":"evt_5","created":1,"type":"form.replied","data":{"id":"frm_1","sessionID":"ses_1","answer":{"a":{"nested":1}}}}`;
	auto evs5 = fold.fold(badFormAnswer);
	assert(evs5.length == 1);
	assert(translatedEventHead(evs5[0].translated).type == "agent/unrecognized");
	assert(evs5[0].raw == badFormAnswer);

	// 6. Unknown history record type fails fast carrying raw JSON
	auto badHist = `{"id":"msg_1","type":"future-record-kind","time":{"created":1}}`;
	auto translator = new OpencodeHistoryTranslator;
	auto ex1 = collectException!OpencodeHistoryException(translator.translateRecord(badHist));
	assert(ex1 !is null && ex1.rawJson == badHist);

	// 7. Unknown field in a nested history assistant content part
	auto badPart = `{"id":"msg_2","type":"assistant","time":{"created":1},"agent":"build","model":{"providerID":"anthropic","id":"claude-sonnet-4-6"},"content":[{"type":"text","text":"hi","bogusPart":1}]}`;
	auto ex2 = collectException!OpencodeHistoryException(translator.translateRecord(badPart));
	assert(ex2 !is null && ex2.rawJson == badPart);

	// 8. Unknown field in a nested history tool state
	auto badToolState = `{"id":"msg_3","type":"assistant","time":{"created":1},"agent":"build","model":{"providerID":"anthropic","id":"claude-sonnet-4-6"},"content":[{"type":"tool","id":"t1","name":"shell","time":{"created":1},"state":{"status":"completed","input":{"command":"ls"},"content":[{"type":"text","text":"ok"}],"bogusState":true}}]}`;
	auto ex3 = collectException!OpencodeHistoryException(translator.translateRecord(badToolState));
	assert(ex3 !is null && ex3.rawJson == badToolState);

	// 9. Per-variant union strictness: ToolContent (text with uri, or text missing text)
	auto badToolTextUri = `{"id":"evt_6","created":1,"type":"session.tool.success",` ~ d2 ~ `,"data":{"sessionID":"ses_1","assistantMessageID":"m1","id":"t1","executed":false,"content":[{"type":"text","text":"ok","uri":"file:///x"}]}}`;
	auto evs6 = fold.fold(badToolTextUri);
	assert(evs6.length == 1 && translatedEventHead(evs6[0].translated).type == "agent/unrecognized" && evs6[0].raw == badToolTextUri);

	auto badToolTextMissing = `{"id":"evt_7","created":1,"type":"session.tool.success",` ~ d2 ~ `,"data":{"sessionID":"ses_1","assistantMessageID":"m1","id":"t1","executed":false,"content":[{"type":"text"}]}}`;
	auto evs7 = fold.fold(badToolTextMissing);
	assert(evs7.length == 1 && translatedEventHead(evs7[0].translated).type == "agent/unrecognized" && evs7[0].raw == badToolTextMissing);

	auto badHistToolContent = `{"id":"msg_4","type":"assistant","time":{"created":1},"agent":"build","model":{"providerID":"anthropic","id":"claude-sonnet-4-6"},"content":[{"type":"tool","id":"t1","name":"shell","time":{"created":1},"state":{"status":"completed","input":{"command":"ls"},"content":[{"type":"text","text":"ok","uri":"file:///x"}]}}]}`;
	auto ex4 = collectException!OpencodeHistoryException(translator.translateRecord(badHistToolContent));
	assert(ex4 !is null && ex4.rawJson == badHistToolContent);

	// 10. Per-variant union strictness: Job (codemode with shellID; shell missing shellID)
	auto badCodemodeJob = `{"id":"evt_8","created":1,"type":"experimental.job.updated","data":{"info":{"kind":"codemode","id":"j1","sessionID":"ses_1","status":"running","time":{"started":1},"shellID":"sh_1"}}}`;
	auto evs8 = fold.fold(badCodemodeJob);
	assert(evs8.length == 1 && translatedEventHead(evs8[0].translated).type == "agent/unrecognized" && evs8[0].raw == badCodemodeJob);

	auto badShellJob = `{"id":"evt_9","created":1,"type":"experimental.job.updated","data":{"info":{"kind":"shell","id":"j2","sessionID":"ses_1","status":"running","time":{"started":1},"command":"ls"}}}`;
	auto evs9 = fold.fold(badShellJob);
	assert(evs9.length == 1 && translatedEventHead(evs9[0].translated).type == "agent/unrecognized" && evs9[0].raw == badShellJob);

	// 11. Per-variant union strictness: replay Compaction (running with error; failed missing error)
	auto badCompactRunning = `{"id":"msg_5","type":"compaction","time":{"created":1},"status":"running","reason":"auto","summary":"","error":{"type":"x","message":"y"}}`;
	auto ex5 = collectException!OpencodeHistoryException(translator.translateRecord(badCompactRunning));
	assert(ex5 !is null && ex5.rawJson == badCompactRunning);

	auto badCompactFailed = `{"id":"msg_6","type":"compaction","time":{"created":1},"status":"failed","reason":"auto"}`;
	auto ex6 = collectException!OpencodeHistoryException(translator.translateRecord(badCompactFailed));
	assert(ex6 !is null && ex6.rawJson == badCompactFailed);

	// 12. Schema-valid Form integer field accepts fractional numeric default/bounds (packages/schema/src/form.ts:76)
	auto validFractionalIntForm = `{"id":"evt_10","created":1,"type":"form.created","data":{"form":{"id":"frm_1","sessionID":"ses_1","title":"Q","fields":[{"key":"n","type":"integer","minimum":0.5,"maximum":9.5,"default":1.5}]}}}`;
	auto evs10 = fold.fold(validFractionalIntForm);
	assert(evs10.length == 0);

	// 13. Per-variant union strictness: FileSource inline forbids uri, and rejected admission
	//     leaves no pendingInbox_ or correlation state behind for later delivered/cancelled.
	fold.expectEcho("msg_f1", "corr-f1");
	auto badFileSource = `{"id":"evt_11","created":1,"type":"session.inbox.enqueued",` ~ d1 ~ `,"data":{"sessionID":"ses_1","inboxID":"msg_f1","item":{"type":"user","delivery":"steer","payload":{"text":"hi","files":[{"data":"AAAA","mime":"image/png","source":{"type":"inline","uri":"file:///x"}}]}}}}`;
	auto evs11 = fold.fold(badFileSource);
	assert(evs11.length == 1 && translatedEventHead(evs11[0].translated).type == "agent/unrecognized" && evs11[0].raw == badFileSource);

	auto delivRejected = `{"id":"evt_11b","created":2,"type":"session.inbox.delivered",` ~ d1 ~ `,"data":{"sessionID":"ses_1","inboxID":"msg_f1"}}`;
	auto evs11b = fold.fold(delivRejected);
	assert(evs11b.length == 1 && translatedEventHead(evs11b[0].translated).type == "agent/unrecognized" && evs11b[0].raw == delivRejected);

	auto cancelRejected = `{"id":"evt_11c","created":3,"type":"session.inbox.cancelled",` ~ d1 ~ `,"data":{"sessionID":"ses_1","inboxID":"msg_f1"}}`;
	auto evs11c = fold.fold(cancelRejected);
	assert(evs11c.length == 1 && translatedEventHead(evs11c[0].translated).type == "agent/unrecognized" && evs11c[0].raw == cancelRejected);

	// 14. Tool input outer shape must be a JSON object (live called and replay completed)
	auto badLiveInput = `{"id":"evt_12","created":1,"type":"session.tool.called",` ~ d1 ~ `,"data":{"sessionID":"ses_1","assistantMessageID":"m1","id":"t1","input":["not","object"],"executed":false}}`;
	auto evs12 = fold.fold(badLiveInput);
	assert(evs12.length == 1 && translatedEventHead(evs12[0].translated).type == "agent/unrecognized" && evs12[0].raw == badLiveInput);

	auto badHistInput = `{"id":"msg_7","type":"assistant","time":{"created":1},"agent":"build","model":{"providerID":"anthropic","id":"claude-sonnet-4-6"},"content":[{"type":"tool","id":"t1","name":"shell","time":{"created":1},"state":{"status":"completed","input":"not-object","content":[{"type":"text","text":"ok"}]}}]}`;
	auto ex7 = collectException!OpencodeHistoryException(translator.translateRecord(badHistInput));
	assert(ex7 !is null && ex7.rawJson == badHistInput);

	// 15. Missing required fields rejected via @JSONRequired (with valid envelopes)
	auto noExecData = `{"id":"evt_13","created":1,"type":"session.execution.started",` ~ d1 ~ `}`;
	auto evs13 = fold.fold(noExecData);
	assert(evs13.length == 1 && translatedEventHead(evs13[0].translated).type == "agent/unrecognized" && evs13[0].raw == noExecData);

	auto noOrdinal = `{"id":"evt_14","created":1,"type":"session.text.started",` ~ d1 ~ `,"data":{"sessionID":"ses_1","assistantMessageID":"m1"}}`;
	auto evs14 = fold.fold(noOrdinal);
	assert(evs14.length == 1 && translatedEventHead(evs14[0].translated).type == "agent/unrecognized" && evs14[0].raw == noOrdinal);

	auto moveNoLocation = `{"id":"evt_15","created":1,"type":"session.inbox.enqueued",` ~ d1 ~ `,"data":{"sessionID":"ses_1","inboxID":"msg_mv1","item":{"type":"move","delivery":"steer","payload":{"projectID":"proj_1"}}}}`;
	auto evs15 = fold.fold(moveNoLocation);
	assert(evs15.length == 1 && translatedEventHead(evs15[0].translated).type == "agent/unrecognized" && evs15[0].raw == moveNoLocation);

	auto pageMissingData = `{"cursor":{}}`;
	assert(collectException!Exception(translateHistoryPage(pageMissingData)) !is null);

	auto pageMissingCursor = `{"data":[]}`;
	assert(collectException!Exception(translateHistoryPage(pageMissingCursor)) !is null);

	// 16. Exact schema literal discriminants (inbox delivery, permission source, empty-string optional literals)
	auto badDelivery = `{"id":"evt_16","created":1,"type":"session.inbox.enqueued",` ~ d1 ~ `,"data":{"sessionID":"ses_1","inboxID":"msg_d1","item":{"type":"user","delivery":"urgent","payload":{"text":"hi"}}}}`;
	auto evs16 = fold.fold(badDelivery);
	assert(evs16.length == 1 && translatedEventHead(evs16[0].translated).type == "agent/unrecognized" && evs16[0].raw == badDelivery);

	auto badPermSource = `{"id":"evt_17","created":1,"type":"permission.asked","data":{"id":"per_1","sessionID":"ses_1","action":"shell","resources":["ls"],"source":{"type":"other","messageID":"m1","id":"t1"}}}`;
	auto evs17 = fold.fold(badPermSource);
	assert(evs17.length == 1 && translatedEventHead(evs17[0].translated).type == "agent/unrecognized" && evs17[0].raw == badPermSource);

	auto emptyFormFormat = `{"id":"evt_18","created":1,"type":"form.created","data":{"form":{"id":"frm_1","sessionID":"ses_1","title":"Q","fields":[{"key":"a","type":"string","format":""}]}}}`;
	auto evs18 = fold.fold(emptyFormFormat);
	assert(evs18.length == 1 && translatedEventHead(evs18[0].translated).type == "agent/unrecognized" && evs18[0].raw == emptyFormFormat);

	auto emptyStepFinish = `{"id":"evt_19","created":1,"type":"session.step.failed",` ~ d1 ~ `,"data":{"sessionID":"ses_1","assistantMessageID":"m1","error":{"type":"e","message":"m"},"finish":""}}`;
	auto evs19 = fold.fold(emptyStepFinish);
	assert(evs19.length == 1 && translatedEventHead(evs19[0].translated).type == "agent/unrecognized" && evs19[0].raw == emptyStepFinish);

	auto emptyHistFinish = `{"id":"msg_8","type":"assistant","time":{"created":1},"agent":"build","model":{"providerID":"anthropic","id":"claude-sonnet-4-6"},"content":[],"finish":""}`;
	auto ex8 = collectException!OpencodeHistoryException(translator.translateRecord(emptyHistFinish));
	assert(ex8 !is null && ex8.rawJson == emptyHistFinish);

	// 17. Exact durable/ephemeral envelopes and durable schema versions
	auto missingDurable = `{"id":"evt_20","created":1,"type":"session.execution.started","data":{"sessionID":"ses_1"}}`;
	auto evs20 = fold.fold(missingDurable);
	assert(evs20.length == 1 && translatedEventHead(evs20[0].translated).type == "agent/unrecognized" && evs20[0].raw == missingDurable);

	auto wrongDurableV1 = `{"id":"evt_21","created":1,"type":"session.execution.started",` ~ d2 ~ `,"data":{"sessionID":"ses_1"}}`;
	auto evs21 = fold.fold(wrongDurableV1);
	assert(evs21.length == 1 && translatedEventHead(evs21[0].translated).type == "agent/unrecognized" && evs21[0].raw == wrongDurableV1);

	auto wrongToolV2 = `{"id":"evt_22","created":1,"type":"session.tool.success",` ~ d1 ~ `,"data":{"sessionID":"ses_1","assistantMessageID":"m1","id":"t1","executed":false,"content":[{"type":"text","text":"ok"}]}}`;
	auto evs22 = fold.fold(wrongToolV2);
	assert(evs22.length == 1 && translatedEventHead(evs22[0].translated).type == "agent/unrecognized" && evs22[0].raw == wrongToolV2);

	auto durableOnEphemeral = `{"id":"evt_23","created":1,"type":"session.text.delta",` ~ d1 ~ `,"data":{"sessionID":"ses_1","assistantMessageID":"m1","ordinal":0,"delta":"x"}}`;
	auto evs23 = fold.fold(durableOnEphemeral);
	assert(evs23.length == 1 && translatedEventHead(evs23[0].translated).type == "agent/unrecognized" && evs23[0].raw == durableOnEphemeral);
}

@("Non-shell tool, bare shell.created, and stale shell result after shell.exited do not keep background work")
unittest
{
	enum d1 = `"durable":{"aggregateID":"non-shell","seq":1,"version":1}`;
	enum d2 = `"durable":{"aggregateID":"non-shell","seq":2,"version":2}`;
	auto fold = new OpencodeSessionFold("non-shell");
	fold.fold(`{"id":"evt_1","created":1,"type":"session.tool.input.started",` ~ d1 ~ `,"data":{"sessionID":"non-shell","assistantMessageID":"m1","id":"t_mcp","name":"mcp__user__runner"}}`);
	fold.fold(`{"id":"evt_2","created":2,"type":"session.tool.called",` ~ d1 ~ `,"data":{"sessionID":"non-shell","assistantMessageID":"m1","id":"t_mcp","input":{"task":"x"},"executed":false}}`);
	fold.fold(`{"id":"evt_3","created":3,"type":"session.tool.success",` ~ d2 ~ `,"data":{"sessionID":"non-shell","assistantMessageID":"m1","id":"t_mcp","content":[{"type":"text","text":"started"}],"metadata":{"status":"running","shellID":"sh_fake_1"},"executed":false}}`);
	assert(fold.backgroundWork().length == 0,
		"non-shell tool metadata must not register persistent backgroundWork");

	// A shell.created with no background flag stays foreground.
	fold.fold(`{"id":"evt_4","created":4,"type":"shell.created","data":{"info":{"id":"sh_generic_1","status":"running","command":"sleep 10","cwd":"/tmp","shell":"/bin/sh","file":"/tmp/out","metadata":{},"time":{"started":4}}}}`);
	assert(fold.backgroundWork().length == 0,
		"foreground shell.created must not register persistent backgroundWork");

	// Stale native shell tool.success(status:running) arriving AFTER shell.exited must not resurrect it;
	// backgroundWork() clears on shell.exited even before the terminal job update.
	auto raceFold = new OpencodeSessionFold("shell-race");
	enum rd1 = `"durable":{"aggregateID":"shell-race","seq":1,"version":1}`;
	enum rd2 = `"durable":{"aggregateID":"shell-race","seq":2,"version":2}`;
	raceFold.fold(`{"id":"evt_1","created":1,"type":"session.tool.input.started",` ~ rd1 ~ `,"data":{"sessionID":"shell-race","assistantMessageID":"m1","id":"t_sh","name":"shell"}}`);
	raceFold.fold(`{"id":"evt_2","created":2,"type":"session.tool.called",` ~ rd1 ~ `,"data":{"sessionID":"shell-race","assistantMessageID":"m1","id":"t_sh","input":{"command":"echo fast","background":true},"executed":false}}`);
	raceFold.fold(`{"id":"evt_3","created":3,"type":"experimental.job.updated","data":{"info":{"kind":"shell","id":"job_1","sessionID":"shell-race","status":"running","time":{"started":3},"shellID":"sh_race_1","command":"echo fast"}}}`);
	raceFold.fold(`{"id":"evt_4","created":4,"type":"shell.exited","data":{"id":"sh_race_1","status":"exited","exit":0}}`);
	raceFold.fold(`{"id":"evt_5","created":5,"type":"session.tool.success",` ~ rd2 ~ `,"data":{"sessionID":"shell-race","assistantMessageID":"m1","id":"t_sh","content":[{"type":"text","text":"running"}],"metadata":{"status":"running","shellID":"sh_race_1"},"executed":false}}`);
	assert(raceFold.backgroundWork().length == 0,
		"the exited background shell must stay cleared");
	raceFold.fold(`{"id":"evt_6","created":6,"type":"experimental.job.updated","data":{"info":{"kind":"shell","id":"job_1","sessionID":"shell-race","status":"completed","time":{"started":3,"completed":6},"shellID":"sh_race_1","command":"echo fast"}}}`);
	assert(raceFold.backgroundWork().length == 0,
		"stale shell tool.success after shell.exited must not keep backgroundWork non-empty");

	// Terminal job -> stale running tool result must not revive backgroundWork.
	auto termToolFold = new OpencodeSessionFold("shell-term-tool");
	enum td1 = `"durable":{"aggregateID":"shell-term-tool","seq":1,"version":1}`;
	enum td2 = `"durable":{"aggregateID":"shell-term-tool","seq":2,"version":2}`;
	termToolFold.fold(`{"id":"evt_1","created":1,"type":"session.tool.input.started",` ~ td1 ~ `,"data":{"sessionID":"shell-term-tool","assistantMessageID":"m1","id":"t_sh2","name":"shell"}}`);
	termToolFold.fold(`{"id":"evt_2","created":2,"type":"session.tool.called",` ~ td1 ~ `,"data":{"sessionID":"shell-term-tool","assistantMessageID":"m1","id":"t_sh2","input":{"command":"echo done","background":true},"executed":false}}`);
	termToolFold.fold(`{"id":"evt_3","created":3,"type":"experimental.job.updated","data":{"info":{"kind":"shell","id":"job_2","sessionID":"shell-term-tool","status":"completed","time":{"started":1,"completed":3},"shellID":"sh_term_1","command":"echo done"}}}`);
	termToolFold.fold(`{"id":"evt_4","created":4,"type":"session.tool.success",` ~ td2 ~ `,"data":{"sessionID":"shell-term-tool","assistantMessageID":"m1","id":"t_sh2","content":[{"type":"text","text":"running"}],"metadata":{"status":"running","shellID":"sh_term_1"},"executed":false}}`);
	assert(termToolFold.backgroundWork().length == 0,
		"stale running tool.success after terminal job must not revive backgroundWork");

	// Terminal job -> stale running job update must not revive backgroundWork.
	auto termJobFold = new OpencodeSessionFold("shell-term-job");
	termJobFold.fold(`{"id":"evt_1","created":1,"type":"experimental.job.updated","data":{"info":{"kind":"shell","id":"job_3","sessionID":"shell-term-job","status":"completed","time":{"started":1,"completed":2},"shellID":"sh_term_2","command":"echo done"}}}`);
	termJobFold.fold(`{"id":"evt_2","created":3,"type":"experimental.job.updated","data":{"info":{"kind":"shell","id":"job_3","sessionID":"shell-term-job","status":"running","time":{"started":1},"shellID":"sh_term_2","command":"echo done"}}}`);
	assert(termJobFold.backgroundWork().length == 0,
		"stale running job update after terminal job must not revive backgroundWork");

	// Completed native shell tool result (shellID from progress) -> delayed running job update
	// must not revive backgroundWork.
	auto completedShellFold = new OpencodeSessionFold("shell-completed");
	enum cd1 = `"durable":{"aggregateID":"shell-completed","seq":1,"version":1}`;
	enum cd2 = `"durable":{"aggregateID":"shell-completed","seq":2,"version":2}`;
	completedShellFold.fold(`{"id":"evt_1","created":1,"type":"session.tool.input.started",` ~ cd1 ~ `,"data":{"sessionID":"shell-completed","assistantMessageID":"m1","id":"t_sh3","name":"shell"}}`);
	completedShellFold.fold(`{"id":"evt_2","created":2,"type":"session.tool.called",` ~ cd1 ~ `,"data":{"sessionID":"shell-completed","assistantMessageID":"m1","id":"t_sh3","input":{"command":"echo fg"},"executed":false}}`);
	completedShellFold.fold(`{"id":"evt_3","created":3,"type":"session.tool.progress","data":{"sessionID":"shell-completed","assistantMessageID":"m1","id":"t_sh3","metadata":{"shellID":"sh_comp_1"}}}`);
	completedShellFold.fold(`{"id":"evt_4","created":4,"type":"session.tool.success",` ~ cd2 ~ `,"data":{"sessionID":"shell-completed","assistantMessageID":"m1","id":"t_sh3","content":[{"type":"text","text":"fg\n"}],"metadata":{"status":"completed","truncated":false,"exit":0},"executed":false}}`);
	assert(completedShellFold.backgroundWork().length == 0);
	completedShellFold.fold(`{"id":"evt_5","created":5,"type":"experimental.job.updated","data":{"info":{"kind":"shell","id":"job_4","sessionID":"shell-completed","status":"running","time":{"started":3},"shellID":"sh_comp_1","command":"echo fg"}}}`);
	assert(completedShellFold.backgroundWork().length == 0,
		"delayed running job update after completed shell tool result must not revive backgroundWork");
}

@("History translator validates records atomically before mutating or clearing turn totals")
unittest
{
	import std.exception : collectException;

	// 1. A rejected assistant record's cost/usage/step must not reach the next valid idle.
	{
		auto tr = new OpencodeHistoryTranslator;
		auto badAssistant = `{"id":"msg_bad","type":"assistant","time":{"created":1000},"agent":"build","model":{"providerID":"anthropic","id":"claude-sonnet-4-6"},"cost":0.42,"tokens":{"input":100,"output":50,"reasoning":0,"cache":{"read":0,"write":0}},"content":[{"type":"unknown-part"}]}`;
		assert(collectException!OpencodeHistoryException(tr.translateRecord(badAssistant)) !is null);

		auto idleEvs = tr.translateRecord(`{"id":"msg_idle1","type":"idle","time":{"created":1001},"outcome":"succeeded"}`);
		assert(idleEvs.length == 1);
		auto res = translatedEventAs!TurnResultEvent(idleEvs[0].translated);
		assert(res.num_turns == 0);
		assert(res.total_cost_usd == 0.0);
		assert(res.usage.input_tokens == 0 && res.usage.output_tokens == 0);
	}

	// 2. An invalid idle outcome must not clear accumulated totals from prior valid assistant records.
	{
		auto tr = new OpencodeHistoryTranslator;
		tr.translateRecord(`{"id":"msg_ok","type":"assistant","time":{"created":1000},"agent":"build","model":{"providerID":"anthropic","id":"claude-sonnet-4-6"},"cost":0.25,"tokens":{"input":10,"output":5,"reasoning":2,"cache":{"read":3,"write":4}},"content":[{"type":"text","text":"hi"}]}`);

		auto badIdle = `{"id":"msg_bad_idle","type":"idle","time":{"created":1001},"outcome":"bogus"}`;
		assert(collectException!OpencodeHistoryException(tr.translateRecord(badIdle)) !is null);

		auto idleEvs = tr.translateRecord(`{"id":"msg_ok_idle","type":"idle","time":{"created":1002},"outcome":"succeeded"}`);
		assert(idleEvs.length == 1);
		auto res = translatedEventAs!TurnResultEvent(idleEvs[0].translated);
		assert(res.num_turns == 1);
		assert(res.total_cost_usd == 0.25);
		assert(res.usage.input_tokens == 17 && res.usage.output_tokens == 7);
	}
}

@("Live and history timestamps preserve millisecond precision on reasoning fixture 1 ms interval")
unittest
{
	import core.time : msecs;
	import ae.utils.time.types : AbsTime;

	assert(epochMillisToAbsTime(1797367358226) - epochMillisToAbsTime(1797367358225) == 1.msecs);

	OpencodeSessionFold fold;
	auto live = foldFixture(import("opencode/reasoning.sse.ndjson"), fold);
	AbsTime textStartTs, textEndTs;
	bool sawStart, sawEnd;
	foreach (ref ev; live)
	{
		auto t = translatedEventHead(ev.translated).type;
		if (t == "item/started" && translatedEventAs!ItemStartedEvent(ev.translated).item_type == "text")
		{
			textStartTs = ev.ts;
			sawStart = true;
		}
		else if (t == "item/completed" && sawStart && !sawEnd)
		{
			textEndTs = ev.ts;
			sawEnd = true;
		}
	}
	assert(sawStart && sawEnd);
	assert(textEndTs - textStartTs == 1.msecs,
		"reasoning fixture 1 ms text interval must preserve millisecond precision");

	auto hist = translateHistoryPage(import("opencode/reasoning.history.json"));
	bool sawNonZeroMillis;
	foreach (ref ev; hist)
	{
		if (ev.ts != AbsTime.init && (ev.ts.stdTime % 10_000_000) != 0)
			sawNonZeroMillis = true;
	}
	assert(sawNonZeroMillis, "history timestamps must preserve sub-second millisecond precision");

	// Fractional millisecond timestamps (Schema.Finite) are accepted on live frames and history records.
	enum fd1 = `"durable":{"aggregateID":"frac","seq":1,"version":1}`;
	auto fracFold = new OpencodeSessionFold("frac");
	auto startedEvs = fracFold.fold(`{"id":"evt_f1","created":1797367359970.5,"type":"session.execution.started",` ~ fd1 ~ `,"data":{"sessionID":"frac"}}`);
	assert(startedEvs.length == 1 && translatedEventHead(startedEvs[0].translated).type == "turn/working");
	auto doneEvs = fracFold.fold(`{"id":"evt_f2","created":1797367359971.5,"type":"session.execution.succeeded",` ~ fd1 ~ `,"data":{"sessionID":"frac"}}`);
	assert(doneEvs.length == 1 && translatedEventHead(doneEvs[0].translated).type == "turn/result");
	assert(!fracFold.inExecution && fracFold.completedTurns == 1);
	assert(doneEvs[0].ts - startedEvs[0].ts == 1.msecs);

	auto fracTr = new OpencodeHistoryTranslator;
	auto histFrac = fracTr.translateRecord(`{"id":"msg_f1","type":"user","time":{"created":1797367359971.5},"text":"hi"}`);
	assert(histFrac.length == 1 && translatedEventHead(histFrac[0].translated).type == "item/started");
	assert(histFrac[0].ts == epochMillisToAbsTime(1797367359971.5));

	// Non-positive or non-finite timestamps fail fast with raw JSON on both live and history.
	import std.exception : collectException;
	auto zeroLive = `{"id":"evt_z1","created":0,"type":"session.execution.started",` ~ fd1 ~ `,"data":{"sessionID":"frac"}}`;
	auto zEvs = fracFold.fold(zeroLive);
	assert(zEvs.length == 1 && translatedEventHead(zEvs[0].translated).type == "agent/unrecognized" && zEvs[0].raw == zeroLive);
	assert(!fracFold.inExecution, "rejected zero-timestamp start must not open execution");

	auto nanLive = `{"id":"evt_n1","created":"nan","type":"session.execution.started",` ~ fd1 ~ `,"data":{"sessionID":"frac"}}`;
	auto nEvs = fracFold.fold(nanLive);
	assert(nEvs.length == 1 && translatedEventHead(nEvs[0].translated).type == "agent/unrecognized" && nEvs[0].raw == nanLive);

	auto negHist = `{"id":"msg_neg","type":"user","time":{"created":-5},"text":"hi"}`;
	auto exNeg = collectException!OpencodeHistoryException(fracTr.translateRecord(negHist));
	assert(exNeg !is null && exNeg.rawJson == negHist);
}

@("History pagination uses order=asc on page 1 and omits order with cursor.next on page 2")
unittest
{
	import core.time : seconds;
	import ae.net.asockets : socketManager;
	import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.sys.data : Data;
	import ae.sys.dataset : DataVec;
	import ae.utils.array : asBytes;
	import std.format : format;
	import cydo.foundation.testing : HangGuard;

	string[] requestedPaths;
	auto server = new HttpServer(5.seconds);
	server.handleRequest = (HttpRequest req, HttpServerConnection conn) {
		requestedPaths ~= req.resource;
		auto resp = new HttpResponse;
		resp.status = HttpStatusCode.OK;
		resp.headers["Content-Type"] = "application/json";
		if (requestedPaths.length == 1)
		{
			resp.data = DataVec(Data(`{"data":[{"id":"msg_1","type":"user","time":{"created":1000},"text":"hi"}],"cursor":{"next":"cur_2"}}`.asBytes));
		}
		else
		{
			resp.data = DataVec(Data(`{"data":[{"id":"msg_2","type":"idle","time":{"created":2000},"outcome":"succeeded"}],"cursor":{}}`.asBytes));
		}
		conn.sendResponse(resp);
	};
	auto port = server.listen(0, "127.0.0.1");
	scope (exit) server.close();

	auto client = new OpencodeHttpClient(format!"http://127.0.0.1:%d"(port), "pw");
	auto guard = HangGuard("OpenCode history pagination", { client.close(); server.close(); });
	TranslatedEvent[] got;
	Exception gotErr;

	fetchSessionHistory(client, "ses_page", 200).then(
		(OpencodeReplay replay) {
			assert(!replay.stepSinceIdle);
			got = replay.rows;
			guard.cancel();
			client.close();
			server.close();
		},
		(Exception e) {
			gotErr = e;
			guard.cancel();
			client.close();
			server.close();
		},
	);

	socketManager.loop();
	guard.assertNotFired();
	assert(gotErr is null, gotErr.msg);
	assert(requestedPaths == [
		"/api/session/ses_page/message?limit=200&order=asc",
		"/api/session/ses_page/message?limit=200&cursor=cur_2",
	], requestedPaths.to!string);
	assert(got.length == 2);
	assert(translatedEventHead(got[0].translated).type == "item/started");
	assert(translatedEventHead(got[1].translated).type == "turn/result");
}

@("fetchSessionHistory rejects if client closes mid-pagination before final page")
unittest
{
	import core.time : seconds;
	import ae.net.asockets : onNextTick, socketManager;
	import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.sys.data : Data;
	import ae.sys.dataset : DataVec;
	import ae.utils.array : asBytes;
	import std.format : format;
	import cydo.foundation.testing : HangGuard;

	OpencodeHttpClient client;
	int hits;
	auto server = new HttpServer(5.seconds);
	server.handleRequest = (HttpRequest req, HttpServerConnection conn) {
		++hits;
		if (hits == 1)
		{
			auto resp = new HttpResponse;
			resp.status = HttpStatusCode.OK;
			resp.headers["Content-Type"] = "application/json";
			resp.data = DataVec(Data(`{"data":[{"id":"msg_1","type":"user","time":{"created":1000},"text":"hi"}],"cursor":{"next":"cur_2"}}`.asBytes));
			conn.sendResponse(resp);
		}
		else
		{
			// Hold page 2 open while client closes.
			onNextTick(socketManager, { client.close(); });
		}
	};
	auto port = server.listen(0, "127.0.0.1");
	scope (exit) server.close();

	client = new OpencodeHttpClient(format!"http://127.0.0.1:%d"(port), "pw");
	auto guard = HangGuard("OpenCode history close barrier", { client.close(); server.close(); });
	bool fulfilled, rejected;

	fetchSessionHistory(client, "ses_close", 200).then(
		(OpencodeReplay) { fulfilled = true; guard.cancel(); server.close(); },
		(Exception) { rejected = true; guard.cancel(); server.close(); },
	);

	socketManager.loop();
	guard.assertNotFired();
	assert(hits == 2, format!"expected 2 page requests before close, got %d"(hits));
	assert(!fulfilled, "fetchSessionHistory must not fulfill after client.close()");
	assert(rejected, "fetchSessionHistory must reject when closed mid-pagination");
}

@("Inbox cancellation emits user_message/consumed cancelled with correlation_id")
unittest
{
	enum d1 = `"durable":{"aggregateID":"ses_cancel","seq":1,"version":1}`;
	auto fold = new OpencodeSessionFold("ses_cancel");
	fold.expectEcho("msg_c1", "corr-c1");
	auto enq = `{"id":"evt_1","created":1000,"type":"session.inbox.enqueued",` ~ d1 ~ `,"data":{"sessionID":"ses_cancel","inboxID":"msg_c1","item":{"type":"user","delivery":"steer","payload":{"text":"do work"}}}}`;
	auto evs1 = fold.fold(enq);
	assert(evs1.length == 1);
	auto u1 = translatedEventAs!ItemStartedEvent(evs1[0].translated);
	assert(u1.uuid == "msg_c1" && u1.correlation_id == "corr-c1");

	auto cancelEv = `{"id":"evt_2","created":1001,"type":"session.inbox.cancelled",` ~ d1 ~ `,"data":{"sessionID":"ses_cancel","inboxID":"msg_c1"}}`;
	auto evs2 = fold.fold(cancelEv);
	assert(evs2.length == 1);
	auto c1 = translatedEventAs!UserMessageConsumedEvent(evs2[0].translated);
	assert(c1.uuid == "msg_c1");
	assert(c1.consumed_as == "cancelled");
	assert(c1.correlation_id == "corr-c1");
}

@("Every recorded OpenCode resource preserves its live transcript in history")
unittest
{
	import cydo.agent.drivers.opencode.events : decodeSessionCreatedEvent;

	@JSONPartial static struct Scope
	{
		@JSONOptional string sessionID;
		@JSONOptional string id;
		@JSONOptional string inboxID;
		@JSONOptional string to;
		@JSONOptional JSONFragment info;
	}
	@JSONPartial static struct Shell
	{
		@JSONRequired string id;
		@JSONRequired Scope metadata;
	}
	@JSONPartial static struct Envelope
	{
		@JSONRequired string type;
		@JSONRequired Scope data;
	}

	@JSONPartial static struct EchoEnvelope { InboxEnqueuedData data; }

	static foreach (name; ["child-approve", "child-deny", "child-follow-up", "child-interrupt",
		"child-nested", "child-owner-interrupt", "child-provider-failure", "child-instructions", "child-revert", "child-restart"])
	{{
		string root;
		string[] ids;
		OpencodeSessionFold[string] folds;
		TranslatedEvent[][string] live;
		string[string] shells;
		string[string] delivered;
		string revertTarget;
		bool staged;
		static if (name == "child-approve")
			bool heldChecked;
		void foldFrame(string raw)
		{
			auto frame = jsonParse!Envelope(raw);
			auto id = frame.data.sessionID;
			switch (frame.type)
			{
			case "session.created":
				auto data = decodeSessionCreatedEvent(raw).data;
				if (!data.parentID.length)
					root = id;
				ids ~= id;
				folds[id] = new OpencodeSessionFold(id, id != root);
				break;
			case "experimental.job.updated":
				id = readJsonDiscriminator(frame.data.info.json, "sessionID");
				break;
			case "shell.created":
				auto shell = jsonParse!Shell(frame.data.info.json);
				id = shells[shell.id] = shell.metadata.sessionID;
				break;
			case "shell.exited", "shell.deleted":
				id = shells[frame.data.id];
				break;
			case "session.inbox.enqueued":
				auto echo = jsonParse!EchoEnvelope(raw).data;
				if (id != root && echo.item.type == "user")
				{
					auto marker = cydoPromptMetadata(jsonParse!InboxUserPayload(echo.item.payload.json).metadata);
					if (!marker.isNull && marker.get.correlation_id.length)
						folds[id].expectEcho(echo.inboxID, marker.get.correlation_id);
				}
				break;
			case "session.inbox.delivered":
				delivered[frame.data.inboxID] = raw;
				break;
			default:
				break;
			}
			auto rows = folds[id].fold(raw);
			static if (name == "child-revert")
				if (frame.type.startsWith("session.revert."))
				{
					assert(id != root && rows.length == 0, raw);
					if (frame.type == "session.revert.staged")
						staged = true;
					if (frame.type == "session.revert.committed")
					{
						assert(staged && !revertTarget.length, raw);
						revertTarget = frame.data.to;
					}
				}
			live[id] ~= rows;
			static if (name == "child-approve")
				if (id != root && frame.type == "permission.asked" && !heldChecked)
				{
					auto held = jsonParse!MessagePage(import("opencode/child-approve.child-0.held.history.json")).data;
					auto translator = new OpencodeHistoryTranslator(true);
					auto replay = translator.translateRecords(held);
					assert(recordType(held[$ - 1]) == "assistant");
					auto assistant = jsonParse!AssistantMessageRecord(held[$ - 1].json);
					assert(assistant.time.completed.isNull && assistant.error.isNull && translator.stepSinceIdle);
					assert(!opencodeStepFiles(held[$ - 1].json).length);
					assertReplayStops(held, replay);
					assertWindowParity(live[id], replay, "child-approve held at shell permission");
					heldChecked = true;
				}
		}

		foreach (raw; fixtureEventLines(import("opencode/" ~ name ~ ".sse.ndjson")))
			foldFrame(raw);
		static if (name == "child-approve")
			assert(heldChecked);

		string[] pages = [import("opencode/" ~ name ~ ".history.json"),
			import("opencode/" ~ name ~ ".child-0.history.json")];
		static if (name == "child-nested")
			pages ~= import("opencode/child-nested.child-0.child-0.history.json");
		assert(ids.length == pages.length, name);
		static if (name == "child-revert")
		{
			auto rootBefore = jsonParse!MessagePage(import("opencode/child-revert.pre-revert.history.json")).data;
			assert(rawRecords(jsonParse!MessagePage(pages[0]).data) == rawRecords(rootBefore));
			auto childBefore = jsonParse!MessagePage(import("opencode/child-revert.child-0.pre-revert.history.json")).data;
			assert(childBefore.length && recordType(childBefore[0]) == "user");
			assert(revertTarget == recordId(childBefore[0]));
			auto childAfter = jsonParse!MessagePage(pages[1]).data;
			assert(childAfter.length == 0);
			assert(new OpencodeHistoryTranslator(true).translateRecords(childAfter).length == 0);
			auto listing = jsonParse!MessagePage(import("opencode/child-revert.children.json")).data;
			assert(listing.length == 1 && recordId(listing[0]) == ids[1]);
			assert(readJsonDiscriminator(listing[0].json, "parentID") == root);
			pages[1] = import("opencode/child-revert.child-0.pre-revert.history.json");
		}

		static if (name == "child-restart")
		{
			string rootBoundary;
			foreach_reverse (ref row; live[root])
				if (row.turnBoundary.anchor.length)
				{
					rootBoundary = row.turnBoundary.anchor;
					break;
				}
			assert(rootBoundary.startsWith("through:"));
			auto childOpening = jsonParse!MessagePage(import("opencode/child-restart.child-0.opening.history.json")).data;
			TranslatedEvent[][string] suffixes;
			foreach (i, id; ids)
			{
				auto records = jsonParse!MessagePage(pages[i]).data;
				size_t count = childOpening.length;
				if (id == root)
				{
					count = 0;
					foreach (j, ref record; records)
						if (recordType(record) == "idle" && recordId(record) == rootBoundary["through:".length .. $])
						{
							count = j + 1;
							break;
						}
				}
				assert(count && count < records.length);
				auto prefix = records[0 .. count];
				if (id != root)
					assert(rawRecords(prefix) == rawRecords(childOpening));

				auto openingTranslator = new OpencodeHistoryTranslator(id != root);
				auto opening = openingTranslator.translateRecords(prefix);
				assertReplayStops(prefix, opening);
				assertWindowParity(live[id], opening, "child-restart before restarting " ~ id);
				auto finalRows = new OpencodeHistoryTranslator(id != root).translateRecords(records);
				assertReplayStops(records, finalRows);
				suffixes[id] = replaySuffix(finalRows, prefix, opening);

				folds[id] = new OpencodeSessionFold(id, id != root);
				folds[id].seedStepSinceIdle(openingTranslator.stepSinceIdle);
				live[id] = null;
			}
			foreach (raw; fixtureEventLines(import("opencode/child-restart.restarted.sse.ndjson")))
				foldFrame(raw);
			foreach (id; ids)
				assertWindowParity(live[id], suffixes[id], "child-restart after restarting " ~ id);
		}
		else
		{
			bool parentFollowup, userSteer;
			foreach (i, id; ids)
			{
				auto translator = new OpencodeHistoryTranslator(id != root);
				auto records = jsonParse!MessagePage(pages[i]).data;
				auto replay = translator.translateRecords(records);
				assertReplayStops(records, replay);
				string[] deferred;
				static if (name == "child-approve")
					if (id != root)
						deferred = ["msg_fixture_child_steer"];
				static if (name == "child-follow-up")
					if (id != root)
					{
						// The parent steers while the child's shell permission is pending.
						// The live enqueue precedes the stop, but delivery and replay follow it.
						foreach (record; records)
							if (readJsonDiscriminator(record.json, "type") == "user")
							{
								auto user = jsonParse!UserMessageRecord(record.json);
								if (user.text == `reply with "child steer arrived"`)
									deferred ~= user.id;
							}
						assert(deferred.length == 1);
					}
				auto liveBoundaries = projectBoundaries(projectAtDelivery(live[id], deferred));
				auto replayBoundaries = projectBoundaries(replay);
				assert(liveBoundaries == replayBoundaries, name ~ ": " ~ id ~ " boundaries: "
					~ toJson(liveBoundaries) ~ " != " ~ toJson(replayBoundaries));

				foreach (events; [live[id], replay])
					foreach (row; events)
						assert(row.raw.length && translatedEventHead(row.translated).type != "agent/unrecognized", row.translated);

				auto items = projectAllItems(live[id]);
				foreach (ref item; items)
				{
					item.deltaText = null;
					if (id == root)
						item.correlationId = null;
				}
				auto replayItems = projectAllItems(replay);
				assert(items.length && items == replayItems, name ~ ": " ~ id);
				foreach (item; replayItems)
					if (id != root && item.itemType == "user_message" && item.uuid.startsWith("msg_fixture_child_"))
						assert(item.correlationId == "correlation_" ~ item.uuid, name);

				static if (name == "child-approve")
				if (id != root)
					foreach (row; live[id])
						if (translatedEventHead(row.translated).type == "user_message/consumed")
						{
							auto message = translatedEventAs!UserMessageConsumedEvent(row.translated);
							if (message.uuid == "msg_fixture_child_steer")
							{
								assert(row.raw == delivered[message.uuid] && message.consumed_as == "steering");
								userSteer = true;
							}
						}

				static if (name == "child-follow-up")
				if (id != root)
				{
					string[] parentIds;
					foreach (row; live[id])
					{
						auto type = translatedEventHead(row.translated).type;
						if (type == "item/started")
						{
							auto item = translatedEventAs!ItemStartedEvent(row.translated);
							if (item.native_origin == "parent_agent")
								parentIds ~= item.uuid;
						}
						if (type == "user_message/consumed")
						{
							auto message = translatedEventAs!UserMessageConsumedEvent(row.translated);
							if (parentIds.length == 2 && message.uuid == parentIds[1])
							{
								assert(row.raw == delivered[message.uuid] && message.consumed_as == "steering");
								parentFollowup = true;
							}
						}
					}
				}
			}
			static if (name == "child-follow-up")
				assert(parentFollowup);
			static if (name == "child-approve")
				assert(userSteer);
		}
	}}
}

version (unittest)
{
	private string recordId(Fragment)(Fragment record) { return readJsonDiscriminator(record.json, "id"); }
	private string recordType(Fragment)(Fragment record) { return readJsonDiscriminator(record.json, "type"); }

	private string[] rawRecords(const OwnedJSONFragment[] records)
	{
		string[] raw;
		foreach (ref record; records)
			raw ~= record.json.idup;
		return raw;
	}

	private TranslatedEvent[] replaySuffix(const TranslatedEvent[] rows, const OwnedJSONFragment[] prefix,
		const TranslatedEvent[] opening)
	{
		auto prefixRaw = rawRecords(prefix);
		size_t cut;
		while (cut < rows.length && prefixRaw.canFind(rows[cut].raw))
			++cut;
		assert(projectAllItems(rows[0 .. cut]) == projectAllItems(opening));
		assert(projectBoundaries(rows[0 .. cut]) == projectBoundaries(opening));
		return rows[cut .. $].dup;
	}

	@JSONPartial private struct FixtureFrame
	{
		string type;
		JSONFragment data;
	}
}

@("OpenCode keeps root history boundaries across an in-place revert")
unittest
{
	import cydo.agent.drivers.opencode.events : decodeSessionCreatedEvent;

	auto frames = fixtureEventLines(import("opencode/fork-revert.sse.ndjson"));
	auto root = decodeSessionCreatedEvent(frames[0]).data.sessionID;
	auto fold = new OpencodeSessionFold(root);
	TranslatedEvent[] before, after;
	bool staged;
	string target;
	foreach (raw; frames)
	{
		auto frame = jsonParse!FixtureFrame(raw);
		if (readJsonDiscriminator(frame.data.json, "sessionID") != root)
			continue;
		auto rows = fold.fold(raw);
		switch (frame.type)
		{
		case "session.revert.staged":
			assert(!staged && rows.length == 0, raw);
			staged = true;
			break;
		case "session.revert.committed":
			assert(staged && !target.length && rows.length == 0, raw);
			target = readJsonDiscriminator(frame.data.json, "to");
			break;
		default:
			if (!staged)
				before ~= rows;
			else if (target.length)
				after ~= rows;
			else
				assert(rows.length == 0, raw);
			break;
		}
	}

	auto pre = jsonParse!MessagePage(import("opencode/fork-revert.pre-revert.history.json")).data;
	auto fin = jsonParse!MessagePage(import("opencode/fork-revert.history.json")).data;
	assert(target == "msg_fixture_fr_2");
	size_t cut;
	while (cut < pre.length && recordId(pre[cut]) != target)
		++cut;
	assert(cut > 0 && cut < pre.length && fin.length > cut);
	assert(rawRecords(pre[0 .. cut]) == rawRecords(fin[0 .. cut]));
	assert(recordId(fin[cut]) == "msg_fixture_fr_3");

	auto translator = new OpencodeHistoryTranslator;
	auto preRows = translator.translateRecords(pre);
	assertReplayStops(pre, preRows);
	assertWindowParity(before, preRows, "root before revert");

	auto finRows = new OpencodeHistoryTranslator().translateRecords(fin);
	assertReplayStops(fin, finRows);
	auto prefix = new OpencodeHistoryTranslator().translateRecords(pre[0 .. cut]);
	auto suffix = replaySuffix(finRows, fin[0 .. cut], prefix);
	assertWindowParity(after, suffix, "root after revert");
	assert(userRow(suffix, "msg_fixture_fr_3").history_boundary ==
		HistoryBoundary("msg_fixture_fr_3", HistoryBoundaryKind.user));
	assert(recordType(fin[$ - 1]) == "idle");
	assert(projectBoundaries(suffix)[$ - 1].boundary ==
		HistoryBoundary("through:" ~ recordId(fin[$ - 1]), HistoryBoundaryKind.agent_turn));
}

@("OpenCode forks replay their copied prefix and deliver a synthetic notice before the first prompt")
unittest
{
	import cydo.agent.drivers.opencode.events : InboxResponse, decodeSessionCreatedEvent;

	auto frames = fixtureEventLines(import("opencode/fork-revert.sse.ndjson"));
	auto root = decodeSessionCreatedEvent(frames[0]).data.sessionID;
	auto source = jsonParse!MessagePage(import("opencode/fork-revert.pre-revert.history.json")).data;
	size_t firstTurn;
	foreach (i, ref record; source)
		if (recordType(record) == "idle")
		{
			firstTurn = i + 1;
			break;
		}
	assert(firstTurn && firstTurn < source.length);
	static foreach (label; ["first-user", "turn", "full"])
	{{
		enum path = "opencode/fork-revert.fork-" ~ label;
		enum prompt = "msg_fixture_fr_fork_" ~ label;
		auto id = recordId(jsonParse!FixtureFrame(import(path ~ ".json")).data);
		size_t forks;
		foreach (raw; frames)
		{
			auto frame = jsonParse!FixtureFrame(raw);
			if (frame.type == "session.forked" && readJsonDiscriminator(frame.data.json, "sessionID") == id)
			{
				assert(readJsonDiscriminator(frame.data.json, "parentID") == root, raw);
				++forks;
			}
		}
		assert(forks == 1, label);

		auto pre = jsonParse!MessagePage(import(path ~ ".opening.history.json")).data;
		static if (label == "first-user")
			assert(pre.length == 0);
		else
		{
			const length = label == "turn" ? firstTurn : source.length;
			assert(pre.length == length);
			foreach (i, ref record; pre)
			{
				auto copied = jsonParse!(JSONFragment[string])(record.json);
				auto original = jsonParse!(JSONFragment[string])(source[i].json);
				// OpenCode assigns new record IDs to the copied prefix.
				copied.remove("id");
				original.remove("id");
				assert(copied == original, label ~ ": fork prefix differs from source record " ~ i.to!string);
			}
		}
		auto translator = new OpencodeHistoryTranslator;
		auto opening = translator.translateRecords(pre);
		auto inbox = jsonParse!InboxResponse(import(path ~ ".opening.inbox.json")).data;
		assert(inbox.length == 1 && recordType(inbox[0]) == "synthetic");
		auto notice = recordId(inbox[0]);
		auto fold = new OpencodeSessionFold(id);
		fold.seedStepSinceIdle(translator.stepSinceIdle);
		fold.seedInbox(inbox);
		TranslatedEvent[] live;
		foreach (raw; fixtureEventLines(import(path ~ ".sse.ndjson")))
		{
			auto frame = jsonParse!FixtureFrame(raw);
			if (readJsonDiscriminator(frame.data.json, "sessionID") == id)
				live ~= fold.fold(raw);
		}

		auto fin = jsonParse!MessagePage(import(path ~ ".history.json")).data;
		assert(fin.length >= pre.length + 2 && rawRecords(fin[0 .. pre.length]) == rawRecords(pre));
		auto replay = new OpencodeHistoryTranslator().translateRecords(fin);
		assertReplayStops(fin, replay);
		auto suffix = replaySuffix(replay, pre, opening);
		assertWindowParity(live, suffix, label, [prompt]);
		assert(recordId(fin[pre.length]) == notice && recordId(fin[pre.length + 1]) == prompt);
		foreach (rows; [applyLiveBoundaries(live), suffix])
		{
			auto synthetic = userRow(rows, notice);
			assert(synthetic.is_synthetic && !synthetic.history_boundary.anchor.length);
			assert(userRow(rows, prompt).history_boundary == HistoryBoundary(prompt, HistoryBoundaryKind.user));
		}
		size_t consumed;
		foreach (ref row; live)
			if (translatedEventHead(row.translated).type == "user_message/consumed")
			{
				auto event = translatedEventAs!UserMessageConsumedEvent(row.translated);
				if (event.uuid == prompt)
				{
					assert(event.consumed_as == "steering");
					++consumed;
				}
			}
		assert(consumed == 1);
		static if (label == "first-user")
			assert(pre.length == 0);
		else
		{
			assert(pre.length && recordType(pre[$ - 1]) == "idle");
			assert(projectBoundaries(opening)[$ - 1].boundary ==
				HistoryBoundary("through:" ~ recordId(pre[$ - 1]), HistoryBoundaryKind.agent_turn));
		}
	}}
}

@("OpenCode extracts the written path from live steps and replay snapshots")
unittest
{
	auto history = jsonParse!MessagePage(import("opencode/git-write.history.json")).data;
	string writeStep;
	foreach (ref record; history)
	{
		if (recordType(record) != "assistant")
			continue;
		auto fields = jsonParse!(JSONFragment[string])(record.json);
		foreach (part; jsonParse!(JSONFragment[])(fields["content"].json))
			if (recordType(part) == "tool" && readJsonDiscriminator(part.json, "name") == "write")
			{
				assert(!writeStep.length);
				writeStep = recordId(record);
				assert(opencodeStepFiles(record.json.idup) == ["written.txt"]);
			}
	}
	assert(writeStep.length);

	size_t matched;
	foreach (raw; fixtureEventLines(import("opencode/git-write.sse.ndjson")))
	{
		auto frame = jsonParse!FixtureFrame(raw);
		if (frame.type == "session.step.ended" &&
			readJsonDiscriminator(frame.data.json, "assistantMessageID") == writeStep)
		{
			assert(opencodeStepFiles(raw) == ["written.txt"]);
			++matched;
		}
	}
	assert(matched == 1);

	auto noGit = jsonParse!MessagePage(import("opencode/text.history.json")).data;
	assert(recordType(noGit[1]) == "assistant");
	assert(opencodeStepFiles(noGit[1].json.idup).length == 0);
}

@("OpenCode retains file snapshots for an interrupted Git step")
unittest
{
	auto history = jsonParse!MessagePage(import("opencode/git-failed-step.history.json")).data;
	string assistantId;
	foreach (ref record; history)
		if (recordType(record) == "assistant")
		{
			assert(!assistantId.length);
			auto assistant = jsonParse!AssistantMessageRecord(record.json);
			assert(!assistant.error.isNull);
			assistantId = assistant.id;
			assert(opencodeStepFiles(record.json) == ["written.txt"]);
		}
	assert(assistantId.length);

	size_t failedSteps;
	foreach (raw; fixtureEventLines(import("opencode/git-failed-step.sse.ndjson")))
	{
		auto frame = jsonParse!FixtureFrame(raw);
		if (frame.type == "session.step.failed")
		{
			assert(readJsonDiscriminator(frame.data.json, "assistantMessageID") == assistantId);
			assert(opencodeStepFiles(raw) == ["written.txt"]);
			++failedSteps;
		}
	}
	assert(failedSteps == 1);
}

@("OpenCode shutdown interruption leaves its last completed step without a turn boundary")
unittest
{
	auto lines = fixtureEventLines(import("opencode/text.sse.ndjson"));
	auto fold = new OpencodeSessionFold("fixture");
	TranslatedEvent[] live;
	foreach (raw; lines[0 .. $ - 1])
		live ~= fold.fold(raw);
	auto terminal = jsonParse!FixtureFrame(lines[$ - 1]);
	assert(terminal.type == "session.execution.succeeded");
	auto id = readJsonDiscriminator(terminal.data.json, "sessionID");
	auto raw = `{"id":"evt_shutdown","created":1797367359000,"type":"session.execution.interrupted",`
		~ `"durable":{"aggregateID":` ~ toJson(id) ~ `,"seq":99,"version":1},"data":{"sessionID":`
		~ toJson(id) ~ `,"reason":"shutdown"}}`;
	auto ended = fold.fold(raw);
	assert(ended.length == 1 && translatedEventHead(ended[0].translated).type == "turn/result");
	assert(!ended[0].turnBoundary.anchor.length);

	auto records = jsonParse!MessagePage(import("opencode/text.history.json")).data;
	assert(recordType(records[$ - 1]) == "idle");
	auto translator = new OpencodeHistoryTranslator;
	auto replay = translator.translateRecords(records[0 .. $ - 1]);
	assert(translator.stepSinceIdle);
	assertReplayStops(records[0 .. $ - 1], replay);
	assertWindowParity(live ~ ended, replay, "shutdown");

	auto reopen = new OpencodeSessionFold("fixture");
	reopen.seedStepSinceIdle(translator.stepSinceIdle);
	// Reuse the recorded opening inbox frames as a new sequence on the resumed fold.
	foreach (line; lines)
	{
		auto type = readJsonDiscriminator(line, "type");
		if (type == "session.inbox.enqueued" || type == "session.execution.started")
			reopen.fold(line);
		else if (type == "session.inbox.delivered")
		{
			auto consumed = reopen.fold(line);
			assert(consumed.length == 1 &&
				translatedEventHead(consumed[0].translated).type == "user_message/consumed");
			assert(!consumed[0].userBoundary.anchor.length);
			return;
		}
	}
	assert(false, "Fixture must deliver its recorded user prompt");
}
