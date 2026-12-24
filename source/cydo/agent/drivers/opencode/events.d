module cydo.agent.drivers.opencode.events;

import core.time : msecs;
import std.algorithm : map, startsWith;
import std.array : array;
import std.conv : to;
import std.datetime.systime : SysTime;
import std.exception : enforce;
import std.math : isFinite;
import std.string : indexOf, join, strip;
import std.typecons : Nullable, nullable;

import ae.utils.time.types : AbsTime;

import cydo.agent.elicitation : ElicitationUnsupported, parseDefault;
import cydo.agent.session : BackgroundWork;
import cydo.foundation.json : OwnedJSONFragment, isOwnedJson, ownJson, JsonParser, JSONFragment, JSONName, JSONOptional, JSONPartial, JSONRequired,
	SerializedObject, jsonParse, toJson;
import cydo.protocol : AgentFormField, AgentFormFieldType, AgentFormOption, AgentNoticeEvent, ContentBlock, ItemCompletedEvent, ItemDeltaEvent,
	HistoryBoundary, HistoryBoundaryKind, ItemResultEvent, ItemStartedEvent, SessionCompactedEvent, SessionStatusEvent,
	TaskDiagnosticSeverity, TranslatedEvent, TurnEndReason, TurnResultEvent, TurnStopEvent,
	TurnWorkingEvent, UsageInfo, UserMessageConsumedEvent, decomposeToolName,
	makeUnrecognizedEvent;

// ── Shared OpenCode v2.5.1 wire DTOs ─────────────────────────────────────────

struct DurableEnvelope
{
	@JSONRequired string aggregateID;
	@JSONRequired long seq;
	@JSONRequired @JSONName("version") int schemaVersion;
}

struct LocationRef
{
	@JSONRequired string directory;
	@JSONOptional string workspaceID;
}

struct ModelRef
{
	@JSONRequired string providerID;
	@JSONRequired string id;
	@JSONOptional string variant;
}

struct TokenCache
{
	@JSONRequired double read;
	@JSONRequired double write;
}

struct TokenUsageInfo
{
	@JSONRequired double input;
	@JSONRequired double output;
	@JSONRequired double reasoning;
	@JSONRequired TokenCache cache;
}

UsageInfo opencodeStepUsage(const ref TokenUsageInfo tokens)
{
	return UsageInfo(cast(int)(tokens.input + tokens.cache.read + tokens.cache.write),
		cast(int)(tokens.output + tokens.reasoning));
}

struct SessionErrorResponse
{
	@JSONRequired string body;
}

struct SessionErrorInfo
{
	@JSONRequired string type;
	@JSONRequired string message;
	@JSONOptional Nullable!int status;
	@JSONOptional Nullable!SessionErrorResponse response;
	@JSONOptional Nullable!long retryAfterMs;
}

struct ToolTextContent
{
	@JSONRequired string type;
	@JSONRequired string text;
}

struct ToolFileContent
{
	@JSONRequired string type;
	@JSONRequired string uri;
	@JSONRequired string mime;
	@JSONOptional string name;
}

struct DecodedToolContent
{
	bool isFile;
	string text;
	string uri;
	string mime;
	string name;
}

struct PromptMention
{
	@JSONRequired double start;
	@JSONRequired double end;
	@JSONRequired string text;
}

struct FileSourceInline
{
	@JSONRequired string type;
}

struct FileSourceUri
{
	@JSONRequired string type;
	@JSONRequired string uri;
}

struct FileAttachmentDto
{
	@JSONRequired string data;
	@JSONRequired string mime;
	@JSONRequired JSONFragment source;
	@JSONOptional string name;
	@JSONOptional string description;
	@JSONOptional Nullable!PromptMention mention;
}

struct MediaFileAttachmentDto
{
	@JSONRequired string uri;
	@JSONRequired string mime;
	@JSONRequired JSONFragment source;
	@JSONOptional string name;
	@JSONOptional string description;
	@JSONOptional Nullable!PromptMention mention;
	@JSONOptional Nullable!long bytes;
	@JSONOptional Nullable!long width;
	@JSONOptional Nullable!long height;
}

struct DecodedFileAttachment
{
	string data;
	string mime;
	string name;
}

struct AgentAttachmentInfo
{
	@JSONRequired string name;
	@JSONOptional Nullable!PromptMention mention;
}

struct SkillAttachmentInfo
{
	@JSONRequired string id;
	@JSONRequired string name;
	@JSONOptional string text;
	@JSONOptional Nullable!PromptMention mention;
}

struct PermissionRule
{
	@JSONRequired string action;
	@JSONRequired string resource;
	@JSONRequired string effect;
}

struct PermissionSource
{
	@JSONRequired string type;
	@JSONRequired string messageID;
	@JSONRequired string id;
}

struct ShellTimeInfo
{
	@JSONRequired double started;
	@JSONOptional Nullable!double completed;
}

struct ShellInfo
{
	@JSONRequired string id;
	@JSONRequired string status;
	@JSONRequired string command;
	@JSONRequired string cwd;
	@JSONRequired string shell;
	@JSONRequired string file;
	@JSONOptional Nullable!long pid;
	@JSONOptional Nullable!double exit;
	@JSONOptional string signal;
	@JSONRequired JSONFragment metadata;
	@JSONRequired ShellTimeInfo time;
}

struct JobTimeInfo
{
	@JSONRequired double started;
	@JSONOptional Nullable!double completed;
}

struct ShellJobInfo
{
	@JSONRequired string kind;
	@JSONRequired string id;
	@JSONRequired string sessionID;
	@JSONRequired string status;
	@JSONOptional string title;
	@JSONRequired JobTimeInfo time;
	@JSONRequired string shellID;
	@JSONRequired string command;
}

struct SubagentJobInfo
{
	@JSONRequired string kind;
	@JSONRequired string id;
	@JSONRequired string sessionID;
	@JSONRequired string status;
	@JSONOptional string title;
	@JSONRequired JobTimeInfo time;
	@JSONRequired string childSessionID;
	@JSONRequired string agent;
	@JSONRequired string description;
}

struct ImageJobInfo
{
	@JSONRequired string kind;
	@JSONRequired string id;
	@JSONRequired string sessionID;
	@JSONRequired string status;
	@JSONOptional string title;
	@JSONRequired JobTimeInfo time;
	@JSONRequired string path;
	@JSONRequired string model;
}

struct VideoJobInfo
{
	@JSONRequired string kind;
	@JSONRequired string id;
	@JSONRequired string sessionID;
	@JSONRequired string status;
	@JSONOptional string title;
	@JSONRequired JobTimeInfo time;
	@JSONRequired string path;
}

struct CodeModeJobInfo
{
	@JSONRequired string kind;
	@JSONRequired string id;
	@JSONRequired string sessionID;
	@JSONRequired string status;
	@JSONOptional string title;
	@JSONRequired JobTimeInfo time;
}

// ── Strict Form DTOs (packages/schema/src/form.ts) ───────────────────────────

struct FormOptionDto
{
	@JSONRequired string value;
	@JSONRequired string label;
	@JSONOptional string description;
}

struct FormWhenDto
{
	@JSONRequired string key;
	@JSONRequired string op;
	@JSONRequired JSONFragment value;
}

struct FormStringFieldDto
{
	@JSONRequired string key;
	@JSONRequired string type;
	@JSONOptional string title;
	@JSONOptional string description;
	@JSONOptional Nullable!bool required;
	@JSONOptional Nullable!bool hidden;
	@JSONOptional FormWhenDto[] when;
	@JSONOptional Nullable!string format;
	@JSONOptional Nullable!double minLength;
	@JSONOptional Nullable!double maxLength;
	@JSONOptional string pattern;
	@JSONOptional string placeholder;
	@JSONName("default") @JSONOptional string defaultValue;
	@JSONOptional Nullable!(FormOptionDto[]) options;
	@JSONOptional Nullable!bool custom;
}

struct FormNumberFieldDto
{
	@JSONRequired string key;
	@JSONRequired string type;
	@JSONOptional string title;
	@JSONOptional string description;
	@JSONOptional Nullable!bool required;
	@JSONOptional Nullable!bool hidden;
	@JSONOptional FormWhenDto[] when;
	@JSONOptional Nullable!double minimum;
	@JSONOptional Nullable!double maximum;
	@JSONName("default") @JSONOptional Nullable!double defaultValue;
}

struct FormIntegerFieldDto
{
	@JSONRequired string key;
	@JSONRequired string type;
	@JSONOptional string title;
	@JSONOptional string description;
	@JSONOptional Nullable!bool required;
	@JSONOptional Nullable!bool hidden;
	@JSONOptional FormWhenDto[] when;
	@JSONOptional Nullable!double minimum;
	@JSONOptional Nullable!double maximum;
	@JSONName("default") @JSONOptional Nullable!double defaultValue;
}

struct FormBooleanFieldDto
{
	@JSONRequired string key;
	@JSONRequired string type;
	@JSONOptional string title;
	@JSONOptional string description;
	@JSONOptional Nullable!bool required;
	@JSONOptional Nullable!bool hidden;
	@JSONOptional FormWhenDto[] when;
	@JSONName("default") @JSONOptional Nullable!bool defaultValue;
}

struct FormMultiselectFieldDto
{
	@JSONRequired string key;
	@JSONRequired string type;
	@JSONOptional string title;
	@JSONOptional string description;
	@JSONOptional Nullable!bool required;
	@JSONOptional Nullable!bool hidden;
	@JSONOptional FormWhenDto[] when;
	@JSONRequired FormOptionDto[] options;
	@JSONOptional Nullable!double minItems;
	@JSONOptional Nullable!double maxItems;
	@JSONOptional Nullable!bool custom;
	@JSONName("default") @JSONOptional string[] defaultValue;
}

struct FormExternalFieldDto
{
	@JSONRequired string key;
	@JSONRequired string type;
	@JSONRequired string url;
	@JSONOptional string title;
	@JSONOptional string description;
}

// ── Event envelopes & per-event Data DTOs ────────────────────────────────────

struct DurableEventEnvelope(Data)
{
	@JSONRequired string id;
	@JSONRequired double created;
	@JSONRequired string type;
	@JSONOptional Nullable!LocationRef location;
	@JSONOptional JSONFragment metadata;
	@JSONRequired DurableEnvelope durable;
	@JSONRequired Data data;
}

struct EphemeralEventEnvelope(Data)
{
	@JSONRequired string id;
	@JSONRequired double created;
	@JSONRequired string type;
	@JSONOptional Nullable!LocationRef location;
	@JSONOptional JSONFragment metadata;
	@JSONRequired Data data;
}

private DurableEventEnvelope!Data parseDurableEvent(Data, int expectedVersion = 1)(const(char)[] rawJson)
{
	auto ev = jsonParse!(DurableEventEnvelope!Data)(rawJson);
	enforce(ev.durable.schemaVersion == expectedVersion,
		"Unexpected OpenCode durable schema version for " ~ ev.type
			~ ": expected " ~ expectedVersion.to!string
			~ ", got " ~ ev.durable.schemaVersion.to!string);
	epochMillisToAbsTime(ev.created);
	return ev;
}

private EphemeralEventEnvelope!Data parseEphemeralEvent(Data)(const(char)[] rawJson)
{
	auto ev = jsonParse!(EphemeralEventEnvelope!Data)(rawJson);
	epochMillisToAbsTime(ev.created);
	return ev;
}

struct SessionCreatedData
{
	@JSONRequired string sessionID;
	@JSONRequired string projectID;
	@JSONRequired LocationRef location;
	@JSONOptional string subpath;
	@JSONOptional string parentID;
	@JSONRequired string slug;
	@JSONOptional string title;
	@JSONOptional string agent;
	@JSONOptional Nullable!ModelRef model;
	@JSONOptional JSONFragment metadata;
	@JSONOptional PermissionRule[] permissions;
	@JSONRequired @JSONName("version") string opencodeVersion;
}

struct InboxUserPayload
{
	@JSONRequired string text;
	@JSONOptional JSONFragment[] files;
	@JSONOptional AgentAttachmentInfo[] agents;
	@JSONOptional SkillAttachmentInfo[] skills;
	@JSONOptional JSONFragment metadata;
}

struct InboxSyntheticPayload
{
	@JSONRequired string text;
	@JSONOptional string description;
	@JSONOptional JSONFragment metadata;
}

struct InboxCompactionPayload
{
}

struct InboxMovePayload
{
	@JSONRequired LocationRef location;
	@JSONRequired string projectID;
	@JSONOptional string subpath;
}

struct InboxItemDto
{
	@JSONRequired string type;
	@JSONRequired string delivery;
	@JSONRequired JSONFragment payload;
}

struct InboxTime
{
	@JSONRequired long created;
}

struct InboxInfo
{
	@JSONRequired string id;
	@JSONRequired string sessionID;
	@JSONRequired InboxTime time;
	@JSONRequired string type;
	@JSONRequired string delivery;
	@JSONRequired JSONFragment payload;
}

struct InboxResponseOf(Fragment)
{
	@JSONRequired Fragment[] data;
}

alias InboxResponse = InboxResponseOf!OwnedJSONFragment;
// Inbox scan rows borrow from the owned HTTP responseBody in the caller.
alias InboxScanResponse = InboxResponseOf!JSONFragment;

static assert(isOwnedJson!InboxResponse);

struct InboxAdmission
{
	@JSONRequired InboxInfo data;
}

// These native requests suspend progress until CyDo responds.
bool requiresNativeReply(string type)
{
	return type == "permission.asked" || type == "form.created";
}

bool inboxLifecycleEvent(string type)
{
	return type.startsWith("session.inbox.") || type.startsWith("session.execution.");
}

private final class InboxProtocolFailure : Exception
{
	this(string message) { super(message); }
}

struct InboxEnqueuedData
{
	@JSONRequired string sessionID;
	@JSONRequired string inboxID;
	@JSONRequired InboxItemDto item;
}

struct InboxRefData
{
	@JSONRequired string sessionID;
	@JSONRequired string inboxID;
}

struct SessionBaseData
{
	@JSONRequired string sessionID;
}

enum SessionForkBoundaryType : string { before = "before", through = "through" }

struct SessionForkBoundary
{
	@JSONRequired SessionForkBoundaryType type;
	@JSONRequired string messageID;
}

struct SessionInstructionEntry
{
	@JSONRequired string key;
	@JSONRequired JSONFragment value;
	@JSONRequired bool removed;
}

struct SessionForkedData
{
	@JSONRequired string sessionID;
	@JSONRequired string parentID;
	@JSONRequired SessionForkBoundary boundary;
	@JSONOptional string[string] instructions;
	@JSONOptional SessionInstructionEntry[] instructionEntries;
}

enum SessionRevertFileStatus : string { added = "added", deleted = "deleted", modified = "modified" }

struct SessionRevertFileDiff
{
	@JSONRequired string file;
	@JSONRequired string patch;
	@JSONRequired ulong additions;
	@JSONRequired ulong deletions;
	@JSONRequired SessionRevertFileStatus status;
	@JSONOptional Nullable!bool more;
}

struct SessionRevertInfo
{
	@JSONRequired string messageID;
	@JSONOptional string partID;
	@JSONOptional string snapshot;
	@JSONOptional SessionRevertFileDiff[] files;
}

struct SessionRevertStagedData
{
	@JSONRequired string sessionID;
	@JSONRequired SessionRevertInfo revert;
}

struct SessionRevertCommittedData
{
	@JSONRequired string sessionID;
	@JSONRequired string to;
}

SessionForkedData decodeSessionForkedEvent(string raw)
{
	return parseDurableEvent!(SessionForkedData, 2)(raw).data;
}

SessionRevertStagedData decodeSessionRevertStagedEvent(string raw)
{
	auto data = parseDurableEvent!SessionRevertStagedData(raw).data;
	foreach (ref file; data.revert.files)
		enforce(file.more.isNull || file.more.get, "Invalid OpenCode file diff more marker");
	return data;
}

struct SyntheticData
{
	@JSONRequired string sessionID;
	@JSONRequired string text;
	@JSONOptional string description;
	@JSONOptional JSONFragment metadata;
}

struct InstructionsUpdatedData
{
	@JSONRequired string sessionID;
	@JSONRequired JSONFragment delta;
	@JSONOptional Nullable!string text;
}

struct SkillActivatedData
{
	@JSONRequired string sessionID;
	@JSONRequired string id;
	@JSONRequired string name;
	@JSONRequired string text;
}

struct ExecutionFailedData
{
	@JSONRequired string sessionID;
	@JSONRequired SessionErrorInfo error;
}

struct ExecutionInterruptedData
{
	@JSONRequired string sessionID;
	@JSONRequired string reason;
}

struct StepStartedData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired string agent;
	@JSONRequired ModelRef model;
	@JSONOptional string snapshot;
	@JSONRequired long started;
}

struct StepEndedData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired string finish;
	@JSONOptional string rawFinish;
	@JSONOptional JSONFragment native;
	@JSONRequired double cost;
	@JSONRequired TokenUsageInfo tokens;
	@JSONOptional string snapshot;
	@JSONOptional string[] files;
}

struct StepFailedData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired SessionErrorInfo error;
	@JSONOptional Nullable!string finish;
	@JSONOptional string rawFinish;
	@JSONOptional JSONFragment native;
	@JSONOptional Nullable!double cost;
	@JSONOptional Nullable!TokenUsageInfo tokens;
	@JSONOptional string snapshot;
	@JSONOptional string[] files;
}

struct TextStartedData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired long ordinal;
}

struct TextDeltaData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired long ordinal;
	@JSONRequired string delta;
}

struct TextEndedData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired long ordinal;
	@JSONRequired string text;
	@JSONOptional JSONFragment native;
}

struct ReasoningStartedData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired long ordinal;
	@JSONOptional JSONFragment native;
}

struct ReasoningDeltaData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired long ordinal;
	@JSONRequired string delta;
}

struct ReasoningEndedData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired long ordinal;
	@JSONRequired string text;
	@JSONOptional JSONFragment native;
}

struct ToolInputStartedData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired string id;
	@JSONRequired string name;
}

struct ToolInputDeltaData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired string id;
	@JSONRequired string delta;
}

struct ToolInputEndedData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired string id;
	@JSONRequired string text;
}

struct ToolCalledData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired string id;
	@JSONRequired JSONFragment input;
	@JSONRequired bool executed;
	@JSONOptional JSONFragment native;
}

struct ToolProgressData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired string id;
	@JSONRequired JSONFragment metadata;
}

struct ToolSuccessData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired string id;
	@JSONRequired JSONFragment[] content;
	@JSONOptional JSONFragment metadata;
	@JSONRequired bool executed;
	@JSONOptional JSONFragment native;
}

struct ToolFailedData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired string id;
	@JSONRequired SessionErrorInfo error;
	@JSONOptional JSONFragment[] content;
	@JSONOptional JSONFragment metadata;
	@JSONRequired bool executed;
	@JSONOptional JSONFragment native;
}

struct RetryScheduledData
{
	@JSONRequired string sessionID;
	@JSONRequired string assistantMessageID;
	@JSONRequired long attempt;
	@JSONRequired long at;
	@JSONRequired SessionErrorInfo error;
}

struct CompactionStartedData
{
	@JSONRequired string sessionID;
	@JSONRequired string reason;
	@JSONOptional string inputID;
}

struct CompactionDeltaData
{
	@JSONRequired string sessionID;
	@JSONRequired string text;
}

struct CompactionEndedData
{
	@JSONRequired string sessionID;
	@JSONRequired string reason;
	@JSONOptional Nullable!ModelRef model;
	@JSONOptional JSONFragment native;
	@JSONRequired string text;
	@JSONOptional Nullable!double cost;
	@JSONOptional Nullable!TokenUsageInfo tokens;
}

struct CompactionFailedData
{
	@JSONRequired string sessionID;
	@JSONRequired string reason;
	@JSONRequired SessionErrorInfo error;
	@JSONOptional string inputID;
	@JSONOptional Nullable!double cost;
	@JSONOptional Nullable!TokenUsageInfo tokens;
}

struct PermissionAskedData
{
	@JSONRequired string id;
	@JSONRequired string sessionID;
	@JSONRequired string action;
	@JSONRequired string[] resources;
	@JSONOptional string[] save;
	@JSONOptional JSONFragment metadata;
	@JSONOptional Nullable!PermissionSource source;
	@JSONOptional string message;
}

struct PermissionRepliedData
{
	@JSONRequired string sessionID;
	@JSONRequired string requestID;
	@JSONRequired string reply;
}

struct FormInfoDto
{
	@JSONRequired string id;
	@JSONRequired string sessionID;
	@JSONRequired string title;
	@JSONOptional JSONFragment metadata;
	@JSONRequired JSONFragment[] fields;
}

struct FormCreatedData
{
	@JSONRequired FormInfoDto form;
}

struct FormRepliedData
{
	@JSONRequired string id;
	@JSONRequired string sessionID;
	@JSONRequired JSONFragment[string] answer;
}

struct FormCancelledData
{
	@JSONRequired string id;
	@JSONRequired string sessionID;
}

struct ShellCreatedData
{
	@JSONRequired ShellInfo info;
}

struct ShellExitedData
{
	@JSONRequired string id;
	@JSONOptional Nullable!double exit;
	@JSONRequired string status;
}

struct ShellDeletedData
{
	@JSONRequired string id;
}

struct JobUpdatedData
{
	@JSONRequired JSONFragment info;
}

// ── Shared helpers (used by both live fold and history translator) ───────────

/// Read a string discriminator field from a JSON object without `@JSONPartial`.
string readJsonDiscriminator(const(char)[] rawJson, string field)
{
	auto obj = jsonParse!(JSONFragment[string])(rawJson);
	auto val = field in obj;
	enforce(val !is null, "Missing JSON discriminator field: " ~ field);
	return jsonParse!string(val.json);
}

/// Validate that `raw` parses as a JSON object (arbitrary values inside).
void validateJsonObject(const(char)[] raw, string label)
{
	auto val = jsonParse!(SerializedObject!())(raw);
	enforce(val.type == SerializedObject!().Type.object,
		"Expected JSON object for " ~ label);
}

/// Validate an optional JSON object fragment (empty/null allowed; otherwise must be an object).
void validateOptionalJsonObject(JSONFragment frag, string label)
{
	if (frag.json.length == 0 || frag.json == "null")
		return;
	validateJsonObject(frag.json, label);
}

/// Strictly decode OpenCode `Tool.Content[]` per discriminated variant (`text` vs `file`).
DecodedToolContent[] decodeToolContentParts(const JSONFragment[] rawParts, bool requireNonEmpty)
{
	if (requireNonEmpty)
		enforce(rawParts.length > 0, "OpenCode tool content must be non-empty");
	DecodedToolContent[] result;
	foreach (ref frag; rawParts)
	{
		auto pType = readJsonDiscriminator(frag.json, "type");
		switch (pType)
		{
		case "text":
			auto t = jsonParse!ToolTextContent(frag.json);
			result ~= DecodedToolContent(isFile: false, text: t.text);
			break;
		case "file":
			auto f = jsonParse!ToolFileContent(frag.json);
			result ~= DecodedToolContent(isFile: true, uri: f.uri, mime: f.mime, name: f.name);
			break;
		default:
			throw new Exception("Unknown OpenCode tool content part type: " ~ pType);
		}
	}
	return result;
}

private void validateFileSource(const(char)[] raw)
{
	auto sType = readJsonDiscriminator(raw, "type");
	switch (sType)
	{
	case "inline":
		jsonParse!FileSourceInline(raw);
		break;
	case "uri":
		jsonParse!FileSourceUri(raw);
		break;
	default:
		throw new Exception("Unknown OpenCode FileSource type: " ~ sType);
	}
}

/// Strictly decode OpenCode `Prompt.Attachment[]` (`FileAttachment` vs `MediaFileAttachment`).
DecodedFileAttachment[] decodeFileAttachments(const JSONFragment[] rawFiles)
{
	DecodedFileAttachment[] result;
	foreach (ref frag; rawFiles)
	{
		auto obj = jsonParse!(JSONFragment[string])(frag.json);
		auto hasData = ("data" in obj) !is null;
		auto hasUri = ("uri" in obj) !is null;
		enforce(hasData != hasUri, "OpenCode FileAttachment must have exactly one of data or uri");
		if (hasData)
		{
			auto f = jsonParse!FileAttachmentDto(frag.json);
			validateFileSource(f.source.json);
			result ~= DecodedFileAttachment(data: f.data, mime: f.mime, name: f.name);
		}
		else
		{
			auto f = jsonParse!MediaFileAttachmentDto(frag.json);
			validateFileSource(f.source.json);
			result ~= DecodedFileAttachment(mime: f.mime, name: f.name);
		}
	}
	return result;
}

void validateJobStatus(string status)
{
	enforce(status == "running" || status == "completed" || status == "error" || status == "cancelled",
		"Unknown OpenCode Job.Status: " ~ status);
}

void validateInboxDelivery(string delivery)
{
	enforce(delivery == "steer" || delivery == "queue",
		"Unknown OpenCode Session.Inbox.Delivery: " ~ delivery);
}

void validatePermissionSource(const ref PermissionSource src)
{
	enforce(src.type == "tool", "Unknown OpenCode Permission.Source type: " ~ src.type);
}

void validatePermissionReply(string reply)
{
	enforce(reply == "once" || reply == "always" || reply == "reject",
		"Unknown OpenCode Permission.Reply: " ~ reply);
}

void validatePermissionEffect(string effect)
{
	enforce(effect == "allow" || effect == "deny" || effect == "ask",
		"Unknown OpenCode Permission.Effect: " ~ effect);
}

void validateExecutionInterruptedReason(string reason)
{
	enforce(reason == "user" || reason == "shutdown" || reason == "superseded" || reason == "inactivity",
		"Unknown OpenCode execution interrupted reason: " ~ reason);
}

void validateFinishReason(string finish)
{
	enforce(finish == "stop" || finish == "length" || finish == "tool-calls"
		|| finish == "content-filter" || finish == "error" || finish == "unknown",
		"Unknown OpenCode FinishReason: " ~ finish);
}

void validateCompactionReason(string reason)
{
	enforce(reason == "auto" || reason == "manual",
		"Unknown OpenCode compaction reason: " ~ reason);
}

void validateShellStatus(string status)
{
	enforce(status == "running" || status == "exited" || status == "timeout" || status == "killed",
		"Unknown OpenCode Shell.Status: " ~ status);
}

private void validateFormWhenList(const FormWhenDto[] conditions)
{
	foreach (ref cond; conditions)
	{
		enforce(cond.op == "eq" || cond.op == "neq", "Invalid Form.When op: " ~ cond.op);
		validateFormPrimitive(cond.value.json);
	}
}

private void validateFormScalar(const ref SerializedObject!() val)
{
	alias T = SerializedObject!().Type;
	enforce(val.type == T.string_ || val.type == T.numeric || val.type == T.boolean,
		"Invalid Form scalar value");
}

private void validateFormPrimitive(const(char)[] raw)
{
	auto val = jsonParse!(SerializedObject!())(raw);
	validateFormScalar(val);
}

private void validateFormFields(const JSONFragment[] fields)
{
	enforce(fields.length > 0, "Form.Info fields must be non-empty");
	foreach (ref frag; fields)
	{
		auto fType = readJsonDiscriminator(frag.json, "type");
		switch (fType)
		{
		case "string":
			auto f = jsonParse!FormStringFieldDto(frag.json);
			if (!f.format.isNull)
				enforce(f.format.get == "email" || f.format.get == "uri"
					|| f.format.get == "date" || f.format.get == "date-time",
					"Invalid Form.StringField format: " ~ f.format.get);
			validateFormWhenList(f.when);
			break;
		case "number":
			auto f = jsonParse!FormNumberFieldDto(frag.json);
			validateFormWhenList(f.when);
			break;
		case "integer":
			auto f = jsonParse!FormIntegerFieldDto(frag.json);
			validateFormWhenList(f.when);
			break;
		case "boolean":
			auto f = jsonParse!FormBooleanFieldDto(frag.json);
			validateFormWhenList(f.when);
			break;
		case "multiselect":
			auto f = jsonParse!FormMultiselectFieldDto(frag.json);
			validateFormWhenList(f.when);
			break;
		case "external":
			jsonParse!FormExternalFieldDto(frag.json);
			break;
		default:
			throw new Exception("Unknown Form.Field type: " ~ fType);
		}
	}
}

AgentFormField mcpFormField(const ref JSONFragment raw)
{
	alias Kind = AgentFormFieldType;

	AgentFormField decode(T)(Kind kind)
	{
		auto source = jsonParse!T(raw.json);
		auto field = AgentFormField(key: source.key, type: kind,
			label: source.title.length ? source.title : source.key,
			description: source.description, required: source.required.get(false));
		FormOptionDto[] options;
		static if (is(T == FormStringFieldDto))
		{
			if (!source.options.isNull)
			{
				field.type = Kind.choice;
				options = source.options.get;
			}
			else
			{
				field.format = source.format.get(null);
				field.min_length = source.minLength;
				field.max_length = source.maxLength;
			}
		}
		static if (is(T == FormNumberFieldDto) || is(T == FormIntegerFieldDto))
		{
			field.minimum = source.minimum;
			field.maximum = source.maximum;
		}
		static if (is(T == FormMultiselectFieldDto))
		{
			field.min_items = source.minItems;
			field.max_items = source.maxItems;
			options = source.options;
		}
		if (field.type == Kind.choice || field.type == Kind.choices)
		{
			enforce!ElicitationUnsupported(options.length, "A choice field has no options: " ~ field.key);
			field.options = options.map!(option => AgentFormOption(option.value, option.label)).array;
		}

		@JSONPartial static struct DefaultValue
		{
			@JSONName("default") @JSONOptional JSONFragment value;
		}
		auto value = jsonParse!DefaultValue(raw.json).value;
		if (value.json.length)
			field.default_ = parseDefault(value, field);
		return field;
	}

	switch (readJsonDiscriminator(raw.json, "type"))
	{
		case "string": return decode!FormStringFieldDto(Kind.text);
		case "number": return decode!FormNumberFieldDto(Kind.number);
		case "integer": return decode!FormIntegerFieldDto(Kind.integer);
		case "boolean": return decode!FormBooleanFieldDto(Kind.boolean);
		case "multiselect": return decode!FormMultiselectFieldDto(Kind.choices);
		default: throw new ElicitationUnsupported("Unsupported OpenCode MCP field");
	}
}

private void validateFormAnswer(const JSONFragment[string] answer)
{
	alias T = SerializedObject!().Type;
	foreach (k, ref frag; answer)
	{
		auto val = jsonParse!(SerializedObject!())(frag.json);
		if (val.type == T.array)
		{
			foreach (ref elem; val.deserializeTo!(SerializedObject!()[]))
				enforce(elem.type == T.string_,
					"Form.Answer array element must be string for key: " ~ k);
		}
		else
		{
			validateFormScalar(val);
		}
	}
}

/// Strictly decode a `session.created` SSE envelope (for Unit D root validation).
DurableEventEnvelope!SessionCreatedData decodeSessionCreatedEvent(string rawJson)
{
	auto ev = parseDurableEvent!(SessionCreatedData, 1)(rawJson);
	enforce(ev.type == "session.created", "Expected session.created, got: " ~ ev.type);
	foreach (ref rule; ev.data.permissions)
		validatePermissionEffect(rule.effect);
	return ev;
}

/// Item ID for an assistant text block (`<assistantMessageID>:text:<ordinal>`).
string textItemId(string assistantMessageId, long ordinal)
{
	return assistantMessageId ~ ":text:" ~ ordinal.to!string;
}

/// Item ID for an assistant reasoning block (`<assistantMessageID>:reasoning:<ordinal>`).
string reasoningItemId(string assistantMessageId, long ordinal)
{
	return assistantMessageId ~ ":reasoning:" ~ ordinal.to!string;
}

/// Convert epoch milliseconds to CyDo `AbsTime`, preserving millisecond precision.
/// Fails fast on non-finite or non-positive timestamps.
AbsTime epochMillisToAbsTime(double millis)
{
	enforce(isFinite(millis) && millis > 0, "Invalid OpenCode epoch millisecond timestamp");
	auto wholeMillis = cast(long) millis;
	return AbsTime(SysTime.fromUnixTime(wholeMillis / 1000) + (wholeMillis % 1000).msecs);
}

/// Convert OpenCode user prompt text + optional file attachments to `ContentBlock[]`.
ContentBlock[] userContentBlocks(string text, const JSONFragment[] rawFiles)
{
	auto files = decodeFileAttachments(rawFiles);
	ContentBlock[] blocks;
	if (text.length > 0 || files.length == 0)
		blocks ~= ContentBlock("text", text);
	foreach (ref f; files)
	{
		if (f.mime.startsWith("image/") && f.data.length > 0)
			blocks ~= ContentBlock("image", data: f.data, media_type: f.mime);
		else if (f.name.length > 0)
			blocks ~= ContentBlock("text", "[attachment: " ~ f.name ~ "]");
	}
	return blocks;
}

/// Convert OpenCode `Tool.Content[]` into the JSON fragment for `ItemResultEvent.content`.
/// Text-only results join text parts into a JSON string; results containing
/// `data:image/...` file URIs emit a JSON array of `ContentBlock`s.
JSONFragment formatToolResultContent(const JSONFragment[] rawParts, bool requireNonEmpty = true)
{
	auto parts = decodeToolContentParts(rawParts, requireNonEmpty);
	bool hasImage;
	foreach (ref p; parts)
	{
		if (p.isFile && p.uri.startsWith("data:image/"))
		{
			hasImage = true;
			break;
		}
	}

	if (!hasImage)
	{
		string[] texts;
		foreach (ref p; parts)
			texts ~= p.isFile ? (p.uri.length > 0 ? p.uri : p.name) : p.text;
		return JSONFragment(toJson(texts.join("\n")));
	}

	ContentBlock[] blocks;
	foreach (ref p; parts)
	{
		if (!p.isFile)
		{
			blocks ~= ContentBlock("text", p.text);
			continue;
		}
		if (p.uri.startsWith("data:image/"))
		{
			auto comma = p.uri.indexOf(',');
			if (comma > 0)
			{
				auto header = p.uri[5 .. comma];
				auto semi = header.indexOf(';');
				auto mediaType = semi > 0 ? header[0 .. semi] : (p.mime.length > 0 ? p.mime : header);
				auto b64 = p.uri[comma + 1 .. $];
				blocks ~= ContentBlock("image", data: b64, media_type: mediaType);
				continue;
			}
		}
		blocks ~= ContentBlock("text", p.uri.length > 0 ? p.uri : p.name);
	}
	return JSONFragment(toJson(blocks));
}

/// Format a failed tool's content for `ItemResultEvent.content`.
JSONFragment formatToolErrorContent(const ref SessionErrorInfo error, const JSONFragment[] rawParts)
{
	if (rawParts.length > 0)
		return formatToolResultContent(rawParts, requireNonEmpty: true);
	return JSONFragment(toJson(error.message));
}

private JSONFragment[string] parseOpaqueObject(JSONFragment metadata)
{
	if (metadata.json.length == 0 || metadata.json == "null")
		return null;
	try
		return jsonParse!(JSONFragment[string])(metadata.json);
	catch (Exception)
		return null;
}

@JSONPartial package struct CydoPromptMetadata
{
	@JSONOptional string correlation_id;
}

package Nullable!CydoPromptMetadata cydoPromptMetadata(JSONFragment metadata)
{
	auto obj = parseOpaqueObject(metadata);
	if (auto marker = "cydo" in obj)
		return Nullable!CydoPromptMetadata(jsonParse!CydoPromptMetadata(marker.json));
	return Nullable!CydoPromptMetadata.init;
}

/// Extract `metadata.source` (string) from an opaque synthetic message metadata object, if present.
string extractMetadataSource(JSONFragment metadata)
{
	return extractMetadataString(metadata, "source");
}

package string extractMetadataString(JSONFragment metadata, string key)
{
	auto obj = parseOpaqueObject(metadata);
	if (auto p = key in obj)
	{
		try
			return jsonParse!string(p.json);
		catch (Exception)
			return null;
	}
	return null;
}

string recordIdFromEvent(string id)
{
	enforce(id.startsWith("evt_"), "Invalid OpenCode record event ID: " ~ id);
	return "msg_" ~ id[4 .. $];
}

TranslatedEvent syntheticRecordRow(string id, string text, JSONFragment metadata, string raw,
	double created, bool replay = false)
{
	auto item = ItemStartedEvent(item_id: id, item_type: "user_message", text: text,
		content: [ContentBlock("text", text)], is_replay: replay, is_synthetic: true, uuid: id,
		native_origin: extractMetadataSource(metadata));
	return TranslatedEvent(toJson(item), raw, epochMillisToAbsTime(created));
}

TranslatedEvent systemRecordRow(string id, string description, string text, string raw, double created)
{
	auto notice = AgentNoticeEvent(uuid: id, severity: TaskDiagnosticSeverity.info,
		subject: description.length ? description : "System update", body: text);
	return TranslatedEvent(toJson(notice), raw, epochMillisToAbsTime(created));
}

TranslatedEvent skillRecordRow(string name, string raw, double created)
{
	return TranslatedEvent(makeUnrecognizedEvent("OpenCode history record: skill (" ~ name ~ ")"),
		raw, epochMillisToAbsTime(created));
}

@JSONPartial package struct ShellToolMetadata
{
	@JSONOptional string status;
	@JSONOptional string shellID;
	@JSONOptional Nullable!double exit;
	@JSONOptional Nullable!string signal;
	@JSONOptional bool timeout;
	@JSONOptional bool killed;

	bool isFailure() const
	{
		return status == "completed" &&
			((!exit.isNull && exit.get != 0) || !signal.isNull || timeout || killed);
	}
}

package ShellToolMetadata extractShellToolMetadata(JSONFragment metadata)
{
	if (metadata.json.length == 0 || metadata.json == "null")
		return ShellToolMetadata.init;
	return jsonParse!ShellToolMetadata(metadata.json);
}

/// Bundle multiple raw JSON strings into a single JSON array string.
string bundleRawJson(const string[] raws)
{
	if (raws.length == 0)
		return "[]";
	if (raws.length == 1)
		return raws[0];
	return "[" ~ raws.join(",") ~ "]";
}

// ── Live per-session event fold ──────────────────────────────────────────────

/// Information about an in-flight tool call, needed by Unit D to resolve
/// `permission.asked` tool name and input from `source.id`.
struct OpenToolState
{
	string id;
	string name;
	string toolServer;
	string toolSource;
	OwnedJSONFragment input;
	string shellId;
	string[] progressRaws;
}

static assert(isOwnedJson!OpenToolState);

@("OpenCode open tools retain detached input")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	auto session = new OpencodeSessionFold("ses_test");
	session.fold(`{"id":"evt_start","created":1797367358438,"type":"session.tool.input.started",`
		~ `"durable":{"aggregateID":"ses_test","seq":1,"version":1},`
		~ `"data":{"sessionID":"ses_test","assistantMessageID":"msg_test","id":"call","name":"shell"}}`);

	enum input = `{"command":"pwd"}`;
	string frame = `{"id":"evt_call","created":1797367358442,"type":"session.tool.called",`
		~ `"durable":{"aggregateID":"ses_test","seq":2,"version":1},`
		~ `"data":{"sessionID":"ses_test","assistantMessageID":"msg_test","id":"call","executed":false,"input":`
		~ input ~ `},"metadata":{"padding":"` ~ 'x'.repeat(1024 * 1024).array.idup ~ `"}}`;
	auto frameBlock = GC.addrOf(frame.ptr);
	assert(frameBlock !is null);
	session.fold(frame);

	auto tool = session.openTool("call");
	assert(tool !is null);
	assert(tool.input.json == input);
	auto retainedBlock = GC.addrOf(tool.input.json.ptr);
	assert(retainedBlock is tool.input.json.ptr && retainedBlock !is frameBlock,
		"Open tool input aliases the ingress frame");
}

/// One live event fold per native OpenCode session.
final class OpencodeSessionFold
{
	/// Hooks for session-level operations wired in Unit D.
	void delegate(const ref PermissionAskedData, string raw) onPermissionAsked;
	void delegate(const ref PermissionRepliedData, string raw) onPermissionReplied;
	void delegate(const ref FormCreatedData, string directory, string raw) onFormCreated;
	void delegate(string id, string raw) onFormSettled;

	private string sessionId_;

	// Execution & turn state
	private bool inExecution_;
	private bool executionHadStep_;
	private bool stepSinceIdle_;
	private bool executionHadOpener_;
	private int stepCount_;
	private string assistantText_;
	private UsageInfo turnUsage_;
	private double turnCost_ = 0.0;
	private Nullable!SessionErrorInfo lastStepError_;
	private string[] turnStepRaws_;
	private ModelRef stepModel_;
	private int completedTurns_;

	// Streaming item state
	private bool[string] openTexts_;
	private bool[string] openReasonings_;
	private OpenToolState[string] openTools_;

	private struct PendingInbox
	{
		string type;
		string correlation;
		bool hasMessage, synthetic;
		TranslatedEvent snapshotEcho;
		bool fromSnapshot;
	}
	static assert(isOwnedJson!PendingInbox);

	private PendingInbox[string] pendingInbox_;
	private string[string] expectedEchoes_;
	private bool[string] forbiddenEchoes_;
	private enum Admission { steer, queue, parked }
	// CyDo admissions remain outstanding until delivery or cancellation.
	private Admission[string] outstandingAdmissions_;
	void delegate(string) onProtocolFailure;

	// Compaction streaming state
	private int compactOutputChars_;

	// Background work tracking: single monotonic per-shell record keyed by shellID
	// merging native shell tool results, shell.created/exited/deleted, and
	// experimental.job.updated (kind:"shell"). The running job identifies a
	// background shell. Shell exit, rather than notification delivery, retires it.
	private struct ShellRecord
	{
		string description;
		bool shellRunning;
		bool shellFinished;
		bool jobRunning;
		bool jobFinished;

		@property bool isActive() const
		{
			return !shellFinished && (jobRunning || shellRunning);
		}
	}
	private ShellRecord[string] shells_;

	private bool child_;

	this(string sessionId, bool child = false)
	{
		this.sessionId_ = sessionId;
		child_ = child;
	}

	@property string sessionId() const { return sessionId_; }
	@property bool inExecution() const { return inExecution_; }
	@property ModelRef stepModel() const { return stepModel_; }
	@property int completedTurns() const { return completedTurns_; }

	void expectEcho(string id, string correlation) { expectedEchoes_[id] = correlation; }
	void forbidEcho(string id) { forbiddenEchoes_[id] = true; }

	void seedStepSinceIdle(bool stepSinceIdle) { stepSinceIdle_ = stepSinceIdle; }

	void seedInbox(const OwnedJSONFragment[] rows)
	{
		foreach (ref raw; rows)
		{
			auto row = jsonParse!InboxInfo(raw.json);
			enforce(row.sessionID == sessionId_ && row.id.length && row.id !in pendingInbox_,
				"Invalid OpenCode session inbox entry");
			string correlation;
			if (child_ && row.type == "user")
			{
				auto marker = cydoPromptMetadata(jsonParse!InboxUserPayload(row.payload.json).metadata);
				if (!marker.isNull)
					correlation = marker.get.correlation_id;
			}
			ItemStartedEvent message;
			auto entry = inboxEntry(row.id, InboxItemDto(row.type, row.delivery, row.payload), message, correlation);
			entry.fromSnapshot = true;
			if (entry.hasMessage)
				entry.snapshotEcho = TranslatedEvent(toJson(message), raw.json,
					epochMillisToAbsTime(row.time.created));
			pendingInbox_[row.id] = entry;
		}
	}

	@property bool awaitingEcho() const { return expectedEchoes_.length != 0; }
	@property bool hasOutstandingAdmissions() const { return awaitingEcho || outstandingAdmissions_.length != 0; }
	@property bool hasRunnableAdmissions() const
	{
		if (awaitingEcho)
			return true;
		foreach (admission; outstandingAdmissions_)
			if (admission != Admission.parked)
				return true;
		return false;
	}
	@property bool hasPendingInbox() const { return pendingInbox_.length != 0; }

	@property string[] pendingInboxIds() const { return pendingInbox_.keys; }

	void dropRevertedInboxEntries(string[] candidates, const JSONFragment[] stillPending)
	{
		bool[string] retained;
		foreach (ref row; stillPending)
			retained[readJsonDiscriminator(row.json, "id")] = true;
		foreach (id; candidates)
			if (id !in retained)
				pendingInbox_.remove(id);
	}

	bool ownsShell(string id) const
	{
		return (id in shells_) !is null;
	}

	/// Look up an open tool call by its call ID (for `permission.asked`).
	const(OpenToolState)* openTool(string callId) const
	{
		return callId in openTools_;
	}

	/// Currently active background shells/jobs for this session.
	BackgroundWork[] backgroundWork() const
	{
		BackgroundWork[] result;
		foreach (id, ref rec; shells_)
		{
			if (rec.isActive)
				result ~= BackgroundWork(id, rec.description.length > 0 ? rec.description : "background shell");
		}
		return result;
	}

	/// Fold one raw SSE event JSON line into zero or more CyDo `TranslatedEvent`s.
	/// Unknown event types (including a post-handshake `server.connected`) or strict-DTO
	/// decode errors emit `agent/unrecognized` carrying the raw JSON.
	TranslatedEvent[] fold(string rawJson)
	{
		string eventType;
		try
			eventType = readJsonDiscriminator(rawJson, "type");
		catch (Exception e)
			return [TranslatedEvent(makeUnrecognizedEvent("Malformed OpenCode event JSON: " ~ e.msg), rawJson)];

		try
		{
			switch (eventType)
			{
			case "session.created":
				auto ev = parseDurableEvent!(SessionCreatedData, 1)(rawJson);
				foreach (ref rule; ev.data.permissions)
					validatePermissionEffect(rule.effect);
				return null;
			case "session.forked":
				decodeSessionForkedEvent(rawJson);
				return null;
			case "session.revert.staged":
				decodeSessionRevertStagedEvent(rawJson);
				return null;
			case "session.revert.cleared":
				parseDurableEvent!SessionBaseData(rawJson);
				return null;
			case "session.revert.committed":
				parseDurableEvent!SessionRevertCommittedData(rawJson);
				return null;
			case "session.inbox.enqueued":
				return handleInboxEnqueued(parseDurableEvent!(InboxEnqueuedData, 1)(rawJson), rawJson);
			case "session.inbox.delivered":
				return handleInboxDelivered(parseDurableEvent!(InboxRefData, 1)(rawJson), rawJson);
			case "session.inbox.cancelled":
				return handleInboxCancelled(parseDurableEvent!(InboxRefData, 1)(rawJson), rawJson);
			case "session.synthetic":
				auto ev = parseDurableEvent!SyntheticData(rawJson);
				return [syntheticRecordRow(recordIdFromEvent(ev.id), ev.data.text, ev.data.metadata, rawJson, ev.created)];
			case "session.instructions.updated":
				auto ev = parseDurableEvent!(InstructionsUpdatedData, 2)(rawJson);
				if (ev.data.text.isNull)
					return null;
				auto delta = JsonParser(ev.data.delta.json, 0);
				delta.skipWhitespace();
				delta.expect('{');
				delta.skipWhitespace();
				string[] sources;
				while (delta.peek() != '}')
				{
					auto start = delta.mark();
					delta.skipValue();
					sources ~= jsonParse!string(delta.slice(start, delta.mark()));
					delta.skipWhitespace();
					delta.expect(':');
					delta.skipWhitespace();
					delta.skipValue();
					delta.skipWhitespace();
					if (delta.peek() == '}')
						break;
					delta.expect(',');
					delta.skipWhitespace();
				}
				return [systemRecordRow(recordIdFromEvent(ev.id), "Instructions updated: " ~ sources.join(", "),
					ev.data.text.get, rawJson, ev.created)];
			case "session.skill.activated":
				auto ev = parseDurableEvent!SkillActivatedData(rawJson);
				return [skillRecordRow(ev.data.name, rawJson, ev.created)];
			case "session.execution.started":
				return handleExecutionStarted(parseDurableEvent!(SessionBaseData, 1)(rawJson), rawJson);
			case "session.execution.succeeded":
				return handleExecutionSucceeded(parseDurableEvent!(SessionBaseData, 1)(rawJson), rawJson);
			case "session.execution.failed":
				return handleExecutionFailed(parseDurableEvent!(ExecutionFailedData, 1)(rawJson), rawJson);
			case "session.execution.interrupted":
				return handleExecutionInterrupted(parseDurableEvent!(ExecutionInterruptedData, 1)(rawJson), rawJson);
			case "session.step.started":
				return handleStepStarted(parseDurableEvent!(StepStartedData, 1)(rawJson), rawJson);
			case "session.step.ended":
				return handleStepEnded(parseDurableEvent!(StepEndedData, 1)(rawJson), rawJson);
			case "session.step.failed":
				return handleStepFailed(parseDurableEvent!(StepFailedData, 1)(rawJson), rawJson);
			case "session.text.started":
				return handleTextStarted(parseDurableEvent!(TextStartedData, 1)(rawJson), rawJson);
			case "session.text.delta":
				return handleTextDelta(parseEphemeralEvent!TextDeltaData(rawJson), rawJson);
			case "session.text.ended":
				return handleTextEnded(parseDurableEvent!(TextEndedData, 1)(rawJson), rawJson);
			case "session.reasoning.started":
				return handleReasoningStarted(parseDurableEvent!(ReasoningStartedData, 1)(rawJson), rawJson);
			case "session.reasoning.delta":
				return handleReasoningDelta(parseEphemeralEvent!ReasoningDeltaData(rawJson), rawJson);
			case "session.reasoning.ended":
				return handleReasoningEnded(parseDurableEvent!(ReasoningEndedData, 1)(rawJson), rawJson);
			case "session.tool.input.started":
				return handleToolInputStarted(parseDurableEvent!(ToolInputStartedData, 1)(rawJson), rawJson);
			case "session.tool.input.delta":
				return handleToolInputDelta(parseEphemeralEvent!ToolInputDeltaData(rawJson), rawJson);
			case "session.tool.input.ended":
				// Strictly validate DTO; final parsed input arrives in session.tool.called.
				parseDurableEvent!(ToolInputEndedData, 1)(rawJson);
				return null;
			case "session.tool.called":
				return handleToolCalled(parseDurableEvent!(ToolCalledData, 1)(rawJson), rawJson);
			case "session.tool.progress":
				return handleToolProgress(parseEphemeralEvent!ToolProgressData(rawJson), rawJson);
			case "session.tool.success":
				return handleToolSuccess(parseDurableEvent!(ToolSuccessData, 2)(rawJson), rawJson);
			case "session.tool.failed":
				return handleToolFailed(parseDurableEvent!(ToolFailedData, 2)(rawJson), rawJson);
			case "session.retry.scheduled":
				return handleRetryScheduled(parseDurableEvent!(RetryScheduledData, 1)(rawJson), rawJson);
			case "session.compaction.started":
				return handleCompactionStarted(parseDurableEvent!(CompactionStartedData, 1)(rawJson), rawJson);
			case "session.compaction.delta":
				return handleCompactionDelta(parseEphemeralEvent!CompactionDeltaData(rawJson), rawJson);
			case "session.compaction.ended":
				return handleCompactionEnded(parseDurableEvent!(CompactionEndedData, 1)(rawJson), rawJson);
			case "session.compaction.failed":
				return handleCompactionFailed(parseDurableEvent!(CompactionFailedData, 1)(rawJson), rawJson);
			case "permission.asked":
				return handlePermissionAsked(parseEphemeralEvent!PermissionAskedData(rawJson), rawJson);
			case "permission.replied":
				return handlePermissionReplied(parseEphemeralEvent!PermissionRepliedData(rawJson), rawJson);
			case "form.created":
				return handleFormCreated(parseEphemeralEvent!FormCreatedData(rawJson), rawJson);
			case "form.replied":
				auto ev = parseEphemeralEvent!FormRepliedData(rawJson);
				validateFormAnswer(ev.data.answer);
				if (onFormSettled)
					onFormSettled(ev.data.id, rawJson);
				return null;
			case "form.cancelled":
				auto ev = parseEphemeralEvent!FormCancelledData(rawJson);
				if (onFormSettled)
					onFormSettled(ev.data.id, rawJson);
				return null;
			case "shell.created":
				return handleShellCreated(parseEphemeralEvent!ShellCreatedData(rawJson), rawJson);
			case "shell.exited":
				return handleShellExited(parseEphemeralEvent!ShellExitedData(rawJson), rawJson);
			case "shell.deleted":
				return handleShellDeleted(parseEphemeralEvent!ShellDeletedData(rawJson), rawJson);
			case "experimental.job.updated":
				return handleJobUpdated(parseEphemeralEvent!JobUpdatedData(rawJson), rawJson);
			default:
				if (inboxLifecycleEvent(eventType))
					throw new InboxProtocolFailure("Unknown OpenCode lifecycle event: " ~ eventType);
				return [TranslatedEvent(
					makeUnrecognizedEvent("Unsubscribed OpenCode event type: " ~ eventType),
					rawJson)];
			}
		}
		catch (Exception e)
		{
			if (onProtocolFailure)
			{
				if (requiresNativeReply(eventType))
					onProtocolFailure("Cannot answer OpenCode " ~ eventType ~ ": " ~ e.msg ~ " — " ~ rawJson);
				else if (cast(InboxProtocolFailure) e || inboxLifecycleEvent(eventType))
					onProtocolFailure(e.msg);
			}
			return [TranslatedEvent(
				makeUnrecognizedEvent("Failed to decode OpenCode " ~ eventType ~ " event: " ~ e.msg),
				rawJson)];
		}
	}

	private PendingInbox inboxEntry(string id, const InboxItemDto item, out ItemStartedEvent message, string correlation)
	{
		validateInboxDelivery(item.delivery);
		switch (item.type)
		{
		case "user":
			auto payload = jsonParse!InboxUserPayload(item.payload.json);
			message = ItemStartedEvent(item_id: id, item_type: "user_message", text: payload.text,
				content: userContentBlocks(payload.text, payload.files), uuid: id, correlation_id: correlation,
				native_origin: child_ && cydoPromptMetadata(payload.metadata).isNull ? "parent_agent" : null);
			break;
		case "synthetic":
			auto payload = jsonParse!InboxSyntheticPayload(item.payload.json);
			message = ItemStartedEvent(item_id: id, item_type: "user_message", text: payload.text,
				content: [ContentBlock("text", payload.text)], is_synthetic: true, uuid: id,
				native_origin: extractMetadataSource(payload.metadata));
			break;
		case "compaction":
			jsonParse!InboxCompactionPayload(item.payload.json);
			break;
		case "move":
			jsonParse!InboxMovePayload(item.payload.json);
			break;
		default:
			throw new InboxProtocolFailure("Unknown OpenCode inbox item type: " ~ item.type);
		}
		return PendingInbox(item.type, message.correlation_id, message.uuid.length != 0, message.is_synthetic);
	}

	private TranslatedEvent[] handleInboxEnqueued(DurableEventEnvelope!InboxEnqueuedData ev, string raw)
	{
		auto id = ev.data.inboxID;
		if (id in forbiddenEchoes_)
			throw new InboxProtocolFailure("OpenCode enqueued a rejected submission: " ~ id);
		auto expected = id in expectedEchoes_;
		if (expected && ev.data.item.type != "user")
			throw new InboxProtocolFailure("OpenCode echoed a user submission as " ~ ev.data.item.type ~ ": " ~ id);

		ItemStartedEvent message;
		auto entry = inboxEntry(id, ev.data.item, message, expected ? *expected : null);
		if (auto existing = id in pendingInbox_)
		{
			if (existing.fromSnapshot && existing.type == entry.type)
				return null;
			throw new InboxProtocolFailure("OpenCode enqueued a duplicate inbox row: " ~ id);
		}
		if (expected)
			outstandingAdmissions_[id] = ev.data.item.delivery == "steer" ? Admission.steer : Admission.queue;
		expectedEchoes_.remove(id);
		pendingInbox_[id] = entry;
		return entry.hasMessage
			? [TranslatedEvent(toJson(message), raw, epochMillisToAbsTime(ev.created))] : null;
	}

	private TranslatedEvent[] handleInboxDelivered(DurableEventEnvelope!InboxRefData ev, string raw)
	{
		auto ts = epochMillisToAbsTime(ev.created);
		auto id = ev.data.inboxID;
		auto pending = id in pendingInbox_;
		if (!pending)
			throw new InboxProtocolFailure("OpenCode session.inbox.delivered for unknown inboxID: " ~ id);
		auto entry = *pending;
		pendingInbox_.remove(id);
		outstandingAdmissions_.remove(id);
		if (!entry.hasMessage)
			return null;

		const opensTurn = inExecution_ && !executionHadStep_ && !executionHadOpener_;
		if (opensTurn)
			executionHadOpener_ = true;
		HistoryBoundary boundary;
		if (!stepSinceIdle_ && !entry.synthetic)
			boundary = HistoryBoundary(id, HistoryBoundaryKind.user);
		TranslatedEvent[] rows;
		if (entry.fromSnapshot)
		{
			if (boundary.anchor.length)
			{
				auto message = jsonParse!ItemStartedEvent(entry.snapshotEcho.translated);
				message.history_boundary = boundary;
				entry.snapshotEcho.translated = toJson(message);
			}
			rows ~= entry.snapshotEcho;
		}
		if (entry.fromSnapshot || !entry.synthetic)
		{
			auto consumed = TranslatedEvent(toJson(UserMessageConsumedEvent(uuid: id,
				consumed_as: opensTurn ? "turn_start" : "steering", correlation_id: entry.correlation)), raw, ts);
			if (!entry.fromSnapshot)
				consumed.userBoundary = boundary;
			rows ~= consumed;
		}
		return rows;
	}

	private TranslatedEvent[] handleInboxCancelled(DurableEventEnvelope!InboxRefData ev, string raw)
	{
		auto id = ev.data.inboxID;
		auto pending = id in pendingInbox_;
		if (!pending)
			throw new InboxProtocolFailure("OpenCode session.inbox.cancelled for unknown inboxID: " ~ id);
		auto entry = *pending;
		pendingInbox_.remove(id);
		outstandingAdmissions_.remove(id);
		if (entry.fromSnapshot || !entry.hasMessage)
			return null;
		return [TranslatedEvent(toJson(UserMessageConsumedEvent(uuid: id, consumed_as: "cancelled",
			correlation_id: entry.correlation)), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleExecutionStarted(DurableEventEnvelope!SessionBaseData ev, string raw)
	{
		inExecution_ = true;
		executionHadStep_ = false;
		executionHadOpener_ = false;
		stepCount_ = 0;
		assistantText_ = null;
		turnUsage_ = UsageInfo.init;
		turnCost_ = 0.0;
		lastStepError_.nullify();
		turnStepRaws_ = null;
		return [TranslatedEvent(toJson(TurnWorkingEvent()), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleExecutionSucceeded(DurableEventEnvelope!SessionBaseData ev, string raw)
	{
		auto result = TurnResultEvent(
			subtype: "success",
			is_error: false,
			result: assistantText_,
			num_turns: stepCount_,
			total_cost_usd: turnCost_,
			usage: turnUsage_,
			end_reason: TurnEndReason.completed,
		);
		if (!lastStepError_.isNull)
		{
			result.errors = [lastStepError_.get.message];
			result.api_error_type = lastStepError_.get.type;
		}
		return finishExecution(result, raw, epochMillisToAbsTime(ev.created), ev.id);
	}

	private TranslatedEvent[] handleExecutionInterrupted(DurableEventEnvelope!ExecutionInterruptedData ev, string raw)
	{
		validateExecutionInterruptedReason(ev.data.reason);
		// Interrupt retires the wake, leaving unconsumed steering in the inbox.
		if (ev.data.reason == "user")
			foreach (ref admission; outstandingAdmissions_)
				if (admission == Admission.steer)
					admission = Admission.parked;
		auto result = TurnResultEvent(
			subtype: "interrupted",
			is_error: false,
			num_turns: stepCount_,
			total_cost_usd: turnCost_,
			usage: turnUsage_,
			stop_reason: ev.data.reason,
			end_reason: TurnEndReason.interrupted,
		);
		if (!lastStepError_.isNull)
		{
			result.errors = [lastStepError_.get.message];
			result.api_error_type = lastStepError_.get.type;
		}
		return finishExecution(result, raw, epochMillisToAbsTime(ev.created), ev.id);
	}

	private TranslatedEvent[] handleExecutionFailed(DurableEventEnvelope!ExecutionFailedData ev, string raw)
	{
		return finishExecution(TurnResultEvent(
			subtype: "error",
			is_error: true,
			num_turns: stepCount_,
			total_cost_usd: turnCost_,
			usage: turnUsage_,
			errors: [ev.data.error.message],
			api_error_type: ev.data.error.type,
		), raw, epochMillisToAbsTime(ev.created), ev.id);
	}

	private TranslatedEvent[] finishExecution(TurnResultEvent result, string terminalRaw, AbsTime ts, string eventId)
	{
		inExecution_ = false;
		stepSinceIdle_ = false;
		++completedTurns_;
		lastStepError_.nullify();
		auto rawBundle = bundleRawJson(turnStepRaws_ ~ terminalRaw);
		turnStepRaws_ = null;
		auto event = TranslatedEvent(toJson(result), rawBundle, ts);
		if (result.stop_reason != "shutdown")
			event.turnBoundary = HistoryBoundary("through:" ~ recordIdFromEvent(eventId), HistoryBoundaryKind.agent_turn);
		return [event];
	}

	private TranslatedEvent[] handleStepStarted(DurableEventEnvelope!StepStartedData ev, string raw)
	{
		executionHadStep_ = true;
		stepSinceIdle_ = true;
		assistantText_ = null;
		++stepCount_;
		stepModel_ = ev.data.model;
		return null;
	}

	private TranslatedEvent[] handleStepEnded(DurableEventEnvelope!StepEndedData ev, string raw)
	{
		validateFinishReason(ev.data.finish);
		const usage = opencodeStepUsage(ev.data.tokens);
		turnUsage_.input_tokens += usage.input_tokens;
		turnUsage_.output_tokens += usage.output_tokens;
		turnCost_ += ev.data.cost;
		turnStepRaws_ ~= raw;

		auto stop = TurnStopEvent(
			model: stepModel_.id.length ? stepModel_.providerID ~ "/" ~ stepModel_.id : null,
			usage: usage,
			uuid: ev.data.assistantMessageID,
		);
		return [TranslatedEvent(toJson(stop), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleStepFailed(DurableEventEnvelope!StepFailedData ev, string raw)
	{
		if (!ev.data.finish.isNull)
			enforce(ev.data.finish.get == "content-filter",
				"Unknown OpenCode step.failed finish: " ~ ev.data.finish.get);
		lastStepError_ = nullable(ev.data.error);
		if (!ev.data.tokens.isNull)
		{
			auto t = ev.data.tokens.get;
			turnUsage_.input_tokens += cast(int)(t.input + t.cache.read + t.cache.write);
			turnUsage_.output_tokens += cast(int)(t.output + t.reasoning);
		}
		if (!ev.data.cost.isNull)
			turnCost_ += ev.data.cost.get;
		turnStepRaws_ ~= raw;
		return null;
	}

	private TranslatedEvent[] handleTextStarted(DurableEventEnvelope!TextStartedData ev, string raw)
	{
		auto id = textItemId(ev.data.assistantMessageID, ev.data.ordinal);
		openTexts_[id] = true;
		auto started = ItemStartedEvent(item_id: id, item_type: "text", text: "");
		return [TranslatedEvent(toJson(started), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleTextDelta(EphemeralEventEnvelope!TextDeltaData ev, string raw)
	{
		auto id = textItemId(ev.data.assistantMessageID, ev.data.ordinal);
		enforce((id in openTexts_) !is null,
			"OpenCode session.text.delta without session.text.started for " ~ id);
		auto delta = ItemDeltaEvent(item_id: id, delta_type: "text_delta", content: ev.data.delta);
		return [TranslatedEvent(toJson(delta), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleTextEnded(DurableEventEnvelope!TextEndedData ev, string raw)
	{
		auto id = textItemId(ev.data.assistantMessageID, ev.data.ordinal);
		enforce((id in openTexts_) !is null,
			"OpenCode session.text.ended without session.text.started for " ~ id);
		openTexts_.remove(id);
		assistantText_ ~= ev.data.text;
		// OpenCode's terminal `ended.text` is authoritative and may replace streamed deltas
		// (see opencode-src packages/ai/src/protocols/open-responses.ts ~1261, ~1337
		// and packages/ai/test/response.test.ts:156).
		auto completed = ItemCompletedEvent(item_id: id, text: ev.data.text);
		return [TranslatedEvent(toJson(completed), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleReasoningStarted(DurableEventEnvelope!ReasoningStartedData ev, string raw)
	{
		auto id = reasoningItemId(ev.data.assistantMessageID, ev.data.ordinal);
		openReasonings_[id] = true;
		auto started = ItemStartedEvent(item_id: id, item_type: "thinking", text: "");
		return [TranslatedEvent(toJson(started), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleReasoningDelta(EphemeralEventEnvelope!ReasoningDeltaData ev, string raw)
	{
		auto id = reasoningItemId(ev.data.assistantMessageID, ev.data.ordinal);
		enforce((id in openReasonings_) !is null,
			"OpenCode session.reasoning.delta without session.reasoning.started for " ~ id);
		auto delta = ItemDeltaEvent(item_id: id, delta_type: "thinking_delta", content: ev.data.delta);
		return [TranslatedEvent(toJson(delta), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleReasoningEnded(DurableEventEnvelope!ReasoningEndedData ev, string raw)
	{
		auto id = reasoningItemId(ev.data.assistantMessageID, ev.data.ordinal);
		enforce((id in openReasonings_) !is null,
			"OpenCode session.reasoning.ended without session.reasoning.started for " ~ id);
		openReasonings_.remove(id);
		// Authoritative terminal text (including start->end with no deltas).
		auto completed = ItemCompletedEvent(item_id: id, text: ev.data.text);
		return [TranslatedEvent(toJson(completed), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleToolInputStarted(DurableEventEnvelope!ToolInputStartedData ev, string raw)
	{
		auto item = ItemStartedEvent(
			item_id: ev.data.id,
			item_type: "tool_use",
		);
		decomposeToolName(ev.data.name, item.name, item.tool_server, item.tool_source);
		openTools_[ev.data.id] = OpenToolState(
			id: ev.data.id,
			name: item.name,
			toolServer: item.tool_server,
			toolSource: item.tool_source,
			input: OwnedJSONFragment("{}"),
		);
		return [TranslatedEvent(toJson(item), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleToolInputDelta(EphemeralEventEnvelope!ToolInputDeltaData ev, string raw)
	{
		auto delta = ItemDeltaEvent(
			item_id: ev.data.id,
			delta_type: "input_json_delta",
			content: ev.data.delta,
		);
		return [TranslatedEvent(toJson(delta), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleToolCalled(DurableEventEnvelope!ToolCalledData ev, string raw)
	{
		validateJsonObject(ev.data.input.json, "session.tool.called.input");
		if (auto p = ev.data.id in openTools_)
			p.input = ownJson(ev.data.input);
		auto completed = ItemCompletedEvent(item_id: ev.data.id, input: ev.data.input);
		return [TranslatedEvent(toJson(completed), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleToolProgress(EphemeralEventEnvelope!ToolProgressData ev, string raw)
	{
		validateJsonObject(ev.data.metadata.json, "session.tool.progress.metadata");
		if (auto p = ev.data.id in openTools_)
		{
			p.progressRaws ~= raw;
			if (p.toolSource.length == 0 && p.name == "shell")
			{
				auto shellMeta = extractShellToolMetadata(ev.data.metadata);
				if (shellMeta.shellID.length > 0)
					p.shellId = shellMeta.shellID;
			}
		}
		return null;
	}

	private TranslatedEvent[] handleToolSuccess(DurableEventEnvelope!ToolSuccessData ev, string raw)
	{
		validateOptionalJsonObject(ev.data.metadata, "session.tool.success.metadata");
		auto content = formatToolResultContent(ev.data.content, requireNonEmpty: true);

		bool isNativeShell;
		string trackedShellId;
		string[] raws;
		if (auto p = ev.data.id in openTools_)
		{
			isNativeShell = p.toolSource.length == 0 && p.name == "shell";
			trackedShellId = p.shellId;
			raws = p.progressRaws;
			openTools_.remove(ev.data.id);
		}
		raws ~= raw;

		bool isError;
		if (isNativeShell)
		{
			auto shellMeta = extractShellToolMetadata(ev.data.metadata);
			isError = shellMeta.isFailure();
			auto shellId = shellMeta.shellID.length > 0 ? shellMeta.shellID : trackedShellId;
			if (shellId.length > 0)
			{
				auto rec = &shells_.require(shellId);
				if (shellMeta.status == "running")
				{
					if (!rec.shellFinished && !rec.jobFinished)
						rec.shellRunning = true;
				}
				else if (shellMeta.status.length > 0)
				{
					rec.shellFinished = true;
					rec.shellRunning = false;
				}
			}
		}

		auto res = ItemResultEvent(
			item_id: ev.data.id,
			content: content,
			is_error: isError,
			tool_result: ev.data.metadata,
		);
		return [TranslatedEvent(toJson(res), bundleRawJson(raws), epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleToolFailed(DurableEventEnvelope!ToolFailedData ev, string raw)
	{
		validateOptionalJsonObject(ev.data.metadata, "session.tool.failed.metadata");
		auto content = formatToolErrorContent(ev.data.error, ev.data.content);

		bool isNativeShell;
		string trackedShellId;
		string[] raws;
		if (auto p = ev.data.id in openTools_)
		{
			isNativeShell = p.toolSource.length == 0 && p.name == "shell";
			trackedShellId = p.shellId;
			raws = p.progressRaws;
			openTools_.remove(ev.data.id);
		}
		raws ~= raw;

		if (isNativeShell)
		{
			auto shellMeta = extractShellToolMetadata(ev.data.metadata);
			auto shellId = shellMeta.shellID.length > 0 ? shellMeta.shellID : trackedShellId;
			if (shellId.length > 0)
			{
				auto rec = &shells_.require(shellId);
				rec.shellFinished = true;
				rec.shellRunning = false;
			}
		}

		auto res = ItemResultEvent(
			item_id: ev.data.id,
			content: content,
			is_error: true,
			tool_result: ev.data.metadata,
		);
		return [TranslatedEvent(toJson(res), bundleRawJson(raws), epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleRetryScheduled(DurableEventEnvelope!RetryScheduledData ev, string raw)
	{
		auto notice = AgentNoticeEvent(
			severity: TaskDiagnosticSeverity.warning,
			subject: "Retrying…",
			body: ev.data.error.message,
		);
		return [TranslatedEvent(toJson(notice), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleCompactionStarted(DurableEventEnvelope!CompactionStartedData ev, string raw)
	{
		validateCompactionReason(ev.data.reason);
		compactOutputChars_ = 0;
		auto status = SessionStatusEvent(status: "Compacting context...");
		return [TranslatedEvent(toJson(status), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleCompactionDelta(EphemeralEventEnvelope!CompactionDeltaData ev, string raw)
	{
		compactOutputChars_ += cast(int) ev.data.text.length;
		auto status = SessionStatusEvent(
			status: "Compacting context...",
			compact_output_chars: nullable(compactOutputChars_),
		);
		return [TranslatedEvent(toJson(status), raw, epochMillisToAbsTime(ev.created))];
	}

	private TranslatedEvent[] handleCompactionEnded(DurableEventEnvelope!CompactionEndedData ev, string raw)
	{
		validateCompactionReason(ev.data.reason);
		compactOutputChars_ = 0;
		auto ts = epochMillisToAbsTime(ev.created);
		return [
			TranslatedEvent(toJson(SessionStatusEvent()), raw, ts),
			TranslatedEvent(toJson(SessionCompactedEvent()), raw, ts),
		];
	}

	private TranslatedEvent[] handleCompactionFailed(DurableEventEnvelope!CompactionFailedData ev, string raw)
	{
		validateCompactionReason(ev.data.reason);
		compactOutputChars_ = 0;
		auto ts = epochMillisToAbsTime(ev.created);
		auto notice = AgentNoticeEvent(
			severity: TaskDiagnosticSeverity.warning,
			subject: "Compaction failed",
			body: ev.data.error.message,
		);
		return [
			TranslatedEvent(toJson(SessionStatusEvent()), raw, ts),
			TranslatedEvent(toJson(notice), raw, ts),
		];
	}

	private TranslatedEvent[] handlePermissionAsked(EphemeralEventEnvelope!PermissionAskedData ev, string raw)
	{
		if (!ev.data.source.isNull)
			validatePermissionSource(ev.data.source.get);
		if (onPermissionAsked)
			onPermissionAsked(ev.data, raw);
		return null;
	}

	private TranslatedEvent[] handlePermissionReplied(EphemeralEventEnvelope!PermissionRepliedData ev, string raw)
	{
		validatePermissionReply(ev.data.reply);
		if (onPermissionReplied)
			onPermissionReplied(ev.data, raw);
		return null;
	}

	private TranslatedEvent[] handleFormCreated(EphemeralEventEnvelope!FormCreatedData ev, string raw)
	{
		validateFormFields(ev.data.form.fields);
		if (onFormCreated)
			onFormCreated(ev.data, ev.location.get(LocationRef.init).directory, raw);
		return null;
	}

	private TranslatedEvent[] handleShellCreated(EphemeralEventEnvelope!ShellCreatedData ev, string raw)
	{
		validateShellStatus(ev.data.info.status);
		@JSONPartial static struct Metadata { @JSONOptional bool background; }
		auto metadata = jsonParse!Metadata(ev.data.info.metadata.json);
		auto rec = &shells_.require(ev.data.info.id);
		rec.description = ev.data.info.command;
		if (ev.data.info.status == "running" && metadata.background)
			rec.shellRunning = true;
		return null;
	}

	private TranslatedEvent[] handleShellExited(EphemeralEventEnvelope!ShellExitedData ev, string raw)
	{
		validateShellStatus(ev.data.status);
		auto rec = &shells_.require(ev.data.id);
		rec.shellFinished = true;
		rec.shellRunning = false;
		return null;
	}

	private TranslatedEvent[] handleShellDeleted(EphemeralEventEnvelope!ShellDeletedData ev, string raw)
	{
		auto rec = &shells_.require(ev.data.id);
		rec.shellFinished = true;
		rec.shellRunning = false;
		return null;
	}

	private TranslatedEvent[] handleJobUpdated(EphemeralEventEnvelope!JobUpdatedData ev, string raw)
	{
		auto kind = readJsonDiscriminator(ev.data.info.json, "kind");
		switch (kind)
		{
		case "shell":
			auto info = jsonParse!ShellJobInfo(ev.data.info.json);
			validateJobStatus(info.status);
			enforce(info.shellID.length > 0, "OpenCode shell job requires non-empty shellID");
			auto rec = &shells_.require(info.shellID);
			if (info.status == "running")
			{
				if (!rec.shellFinished && !rec.jobFinished)
				{
					rec.jobRunning = true;
					if (info.command.length > 0)
						rec.description = info.command;
					else if (rec.description.length == 0 && info.title.length > 0)
						rec.description = info.title;
				}
			}
			else
				rec.jobFinished = true;
			return null;

		case "subagent":
			auto info = jsonParse!SubagentJobInfo(ev.data.info.json);
			validateJobStatus(info.status);
			return null;

		case "image":
			auto info = jsonParse!ImageJobInfo(ev.data.info.json);
			validateJobStatus(info.status);
			return null;

		case "video":
			auto info = jsonParse!VideoJobInfo(ev.data.info.json);
			validateJobStatus(info.status);
			return null;

		case "codemode":
			auto info = jsonParse!CodeModeJobInfo(ev.data.info.json);
			validateJobStatus(info.status);
			return null;

		default:
			throw new Exception("Unknown OpenCode Job.Kind: " ~ kind);
		}
	}
}
