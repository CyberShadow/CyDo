module cydo.agent.drivers.pi.rpc;

import std.algorithm : any;

import cydo.foundation.json : JSONExtras, JSONFragment, JSONName, JSONOptional, JSONPartial, OwnedJSONExtras, OwnedJSONFragment, isOwnedJson, jsonParse;
import std.algorithm.searching : all, canFind;
import std.json : JSONType, parseJSON;
import std.traits : EnumMembers;
import std.typecons : Nullable;

@JSONPartial private struct PackageManifest
{
	@JSONName("version") string packageVersion;
}

immutable string piTestedVersion = jsonParse!PackageManifest(import("pi/package.json")).packageVersion;

enum CommandType : string
{
	prompt = "prompt",
	abort = "abort",
	compact = "compact",
	clear_queue = "clear_queue",
	get_state = "get_state",
	get_session_stats = "get_session_stats",
	get_available_models = "get_available_models",
	set_model = "set_model",
	set_thinking_level = "set_thinking_level",
	get_entries = "get_entries",
}

struct Image
{
	string type = "image";
	string data;
	string mimeType;
}

struct Prompt
{
	CommandType type = CommandType.prompt;
	string id;
	string message;
	@JSONOptional Image[] images;
	string streamingBehavior = "steer";
}

struct Request(CommandType command)
{
	CommandType type = command;
	string id;

	static if (command == CommandType.set_model)
	{
		string provider;
		string modelId;
	}
	else static if (command == CommandType.set_thinking_level)
		string level;
	else static if (command == CommandType.compact)
		@JSONOptional string customInstructions;
	else static if (command == CommandType.get_entries)
		@JSONOptional string since;
}

alias Compact = Request!(CommandType.compact);
alias Abort = Request!(CommandType.abort);
alias ClearQueue = Request!(CommandType.clear_queue);
alias GetState = Request!(CommandType.get_state);
alias GetSessionStats = Request!(CommandType.get_session_stats);
alias GetAvailableModels = Request!(CommandType.get_available_models);
alias SetModel = Request!(CommandType.set_model);
alias SetThinkingLevel = Request!(CommandType.set_thinking_level);
alias GetEntries = Request!(CommandType.get_entries);

@JSONPartial struct ModelOf(Fragment, Extras)
{
	@JSONOptional string type;
	string provider;
	string id;
	string name;
	string api;
	string baseUrl;
	bool reasoning;
	string[] input;
	Fragment cost;
	int contextWindow;
	int maxTokens;
	Fragment compat;
	Fragment headers;
	Fragment inputLimits;
	Fragment thinkingLevelMap;
	Fragment promptCache;
	Fragment samplingParams;
	Fragment samplingParamsByThinkingLevel;
	Extras extras;
}

alias Model = ModelOf!(OwnedJSONFragment, OwnedJSONExtras);
package alias ModelView = ModelOf!(JSONFragment, JSONExtras);
static assert(isOwnedJson!Model);

@JSONPartial struct SessionStateOf(Model, Extras)
{
	@JSONOptional Model model;
	string thinkingLevel;
	bool isStreaming;
	bool isCompacting;
	string steeringMode;
	string followUpMode;
	@JSONOptional string sessionFile;
	string sessionId;
	@JSONOptional string sessionName;
	bool autoCompactionEnabled;
	int messageCount;
	int pendingMessageCount;
	Extras extras;
}

alias SessionState = SessionStateOf!(Model, OwnedJSONExtras);
package alias SessionStateView = SessionStateOf!(ModelView, JSONExtras);
static assert(isOwnedJson!SessionState);

@JSONPartial struct SessionStats
{
	struct Tokens
	{
		long input, output, cacheRead, cacheWrite, total;
	}

	struct ContextUsage
	{
		@JSONOptional Nullable!int tokens;
		int contextWindow;
		@JSONOptional Nullable!double percent;
	}

	@JSONOptional string sessionFile;
	string sessionId;
	int userMessages, assistantMessages, toolCalls, toolResults, totalMessages;
	Tokens tokens;
	double cost;
	@JSONOptional Nullable!ContextUsage contextUsage;
	JSONExtras extras;
}

@JSONPartial struct AvailableModels
{
	Model[] models;
	OwnedJSONExtras extras;
}

static assert(isOwnedJson!AvailableModels);

@JSONPartial struct PromptReply
{
	string disposition;
	JSONExtras extras;
}

@JSONPartial struct ClearQueueReply
{
	string[] steering;
	string[] followUp;
	JSONExtras extras;
}

@JSONPartial struct ThinkingLevelReply
{
	string level;
	JSONExtras extras;
}

@JSONPartial struct MessageContent
{
	string type;
	@JSONOptional string text;
	@JSONOptional string thinking;
	@JSONOptional string textSignature;
	@JSONOptional string thinkingSignature;
	@JSONOptional bool redacted;
	@JSONOptional string data;
	@JSONOptional string mimeType;
	@JSONOptional string id;
	@JSONOptional string name;
	@JSONOptional JSONFragment arguments;
	@JSONOptional string thoughtSignature;
	@JSONOptional string namespace;
	@JSONOptional string argumentsError;
	JSONExtras extras;
}

@JSONPartial struct ToolExecutionResult
{
	MessageContent[] content;
	@JSONOptional JSONFragment details;
	@JSONOptional JSONFragment structuredContent;
	@JSONOptional JSONFragment usage;
	@JSONOptional bool isError;
	@JSONOptional bool terminate;
	JSONExtras extras;
}

@JSONPartial struct AgentMessage
{
	string role;
	@JSONOptional JSONFragment content;
	@JSONOptional long timestamp;
	@JSONOptional string api;
	@JSONOptional string provider;
	@JSONOptional string model;
	@JSONOptional JSONFragment usage;
	@JSONOptional string stopReason;
	@JSONOptional string rawStopReason;
	@JSONOptional string errorMessage;
	@JSONOptional string thinkingLevel;
	@JSONOptional string responseId;
	@JSONOptional long durationMs;
	@JSONOptional string toolCallId;
	@JSONOptional string toolName;
	@JSONOptional bool isError;
	@JSONOptional JSONFragment details;
	@JSONOptional string customType;
	@JSONOptional bool display;
	@JSONOptional JSONFragment sections;
	@JSONOptional JSONFragment toolsAdded;
	@JSONOptional JSONFragment toolsRemoved;
	@JSONOptional string providerThinkingLevel;
	@JSONOptional string responseModel;
	@JSONOptional bool endTurn;
	@JSONOptional JSONFragment diagnostics;
	@JSONOptional JSONFragment deferred;
	@JSONOptional JSONFragment nestedCalls;
	@JSONOptional string command;
	@JSONOptional string output;
	@JSONOptional int exitCode;
	@JSONOptional bool cancelled;
	@JSONOptional bool truncated;
	@JSONOptional string fullOutputPath;
	@JSONOptional string fullOutputError;
	@JSONOptional bool excludeFromContext;
	@JSONOptional string summary;
	@JSONOptional string fromId;
	@JSONOptional int tokensBefore;
	JSONExtras extras;
}

enum AssistantEventType : string
{
	start = "start",
	textStart = "text_start",
	textDelta = "text_delta",
	textEnd = "text_end",
	thinkingStart = "thinking_start",
	thinkingDelta = "thinking_delta",
	thinkingEnd = "thinking_end",
	toolcallStart = "toolcall_start",
	toolcallDelta = "toolcall_delta",
	toolcallEnd = "toolcall_end",
	done = "done",
	error = "error",
}

@JSONPartial struct AssistantEvent
{
	string type;
	@JSONOptional int contentIndex;
	@JSONOptional string delta;
	@JSONOptional string content;
	@JSONOptional string id;
	@JSONOptional string toolName;
	@JSONOptional MessageContent toolCall;
	@JSONOptional string reason;
	@JSONOptional AgentMessage message;
	@JSONOptional AgentMessage error;
	JSONExtras extras;
}

enum RecordType : string
{
	unknown = "",
	response = "response",
	agent_start = "agent_start",
	agent_end = "agent_end",
	agent_settled = "agent_settled",
	turn_start = "turn_start",
	turn_end = "turn_end",
	message_start = "message_start",
	message_update = "message_update",
	message_end = "message_end",
	tool_execution_start = "tool_execution_start",
	tool_execution_update = "tool_execution_update",
	tool_execution_end = "tool_execution_end",
	queue_update = "queue_update",
	entry_appended = "entry_appended",
	thinking_level_changed = "thinking_level_changed",
	auto_retry_start = "auto_retry_start",
	auto_retry_end = "auto_retry_end",
	bash_execution_update = "bash_execution_update",
	compaction_start = "compaction_start",
	compaction_end = "compaction_end",
	extension_error = "extension_error",
	session_info_changed = "session_info_changed",
	summarization_retry_attempt_start = "summarization_retry_attempt_start",
	summarization_retry_finished = "summarization_retry_finished",
	summarization_retry_scheduled = "summarization_retry_scheduled",
	extension_ui_request = "extension_ui_request",
}

@JSONPartial struct Record
{
	RecordType type;
	@JSONOptional string id;
	@JSONOptional string command;
	@JSONOptional bool success;
	@JSONOptional OwnedJSONFragment data;
	@JSONOptional string error;
	@JSONOptional string errorMessage;
	@JSONOptional string finalError;
	@JSONOptional AgentMessage message;
	@JSONOptional AgentMessage[] messages;
	@JSONOptional AgentMessage[] toolResults;
	@JSONOptional AssistantEvent assistantMessageEvent;
	@JSONOptional JSONFragment usage;
	@JSONOptional string toolCallId;
	@JSONOptional string parentToolCallId;
	@JSONOptional string toolName;
	@JSONOptional JSONFragment args;
	@JSONOptional JSONFragment result;
	@JSONOptional JSONFragment partialResult;
	@JSONOptional bool isError;
	@JSONOptional long durationMs;
	@JSONOptional bool aborted;
	@JSONOptional bool willRetry;
	@JSONOptional string[] steering;
	@JSONOptional string[] followUp;
	@JSONOptional SessionEntry entry;
	@JSONOptional string level;
	@JSONOptional int attempt;
	@JSONOptional int maxAttempts;
	@JSONOptional int delayMs;
	@JSONOptional string delta;
	@JSONOptional string reason;
	@JSONOptional string source;
	@JSONOptional string extensionPath;
	@JSONOptional string event;
	@JSONOptional string name;
	JSONExtras extras;
}

@JSONPartial struct ExtensionUiRequest
{
	RecordType type;
	string id;
	string method;
	@JSONOptional string message;
	@JSONOptional string title;
	@JSONOptional string[] options;
	@JSONOptional Nullable!double timeout = Nullable!double(0);
	@JSONOptional string placeholder;
	@JSONOptional string prefill;
	@JSONOptional string notifyType;
	@JSONOptional string statusKey;
	@JSONOptional string statusText;
	@JSONOptional string widgetKey;
	@JSONOptional string[] widgetLines;
	@JSONOptional string widgetPlacement;
	@JSONOptional string text;
	JSONExtras extras;
}

struct ExtensionUiResponse
{
	string type = "extension_ui_response";
	string id;
	@JSONOptional Nullable!bool cancelled;
	@JSONOptional Nullable!bool confirmed;
	@JSONOptional Nullable!string value;
}

@JSONPartial struct CompactionResult
{
	string summary;
	string firstKeptEntryId;
	int tokensBefore;
	int estimatedTokensAfter;
	@JSONOptional JSONFragment usage;
	@JSONOptional JSONFragment details;
	JSONExtras extras;
}

@JSONPartial struct SessionEntry
{
	string type;
	string id;
	@JSONOptional string parentId;
	string timestamp;
	@JSONOptional AgentMessage message;
	@JSONOptional string provider;
	@JSONOptional string modelId;
	@JSONOptional int tokensBefore;
	@JSONOptional string firstKeptEntryId;
	@JSONOptional string summary;
	@JSONOptional JSONFragment details;
	@JSONOptional JSONFragment usage;
	@JSONOptional string targetId;
	@JSONOptional JSONFragment replacement;
	@JSONOptional string kind;
	@JSONOptional string model;
	@JSONOptional string note;
	@JSONOptional bool fromHook;
	@JSONOptional string fromId;
	@JSONOptional AgentMessage systemMessage;
	@JSONOptional string label;
	@JSONOptional string name;
	@JSONOptional string customType;
	@JSONOptional JSONFragment data;
	@JSONOptional JSONFragment content;
	@JSONOptional bool display;
	@JSONOptional string thinkingLevel;
	JSONExtras extras;
}

@JSONPartial struct ContextReplacement
{
	JSONFragment content;
	JSONExtras extras;
}

@JSONPartial struct EntriesReply
{
	SessionEntry[] entries;
	@JSONOptional string leafId;
	JSONExtras extras;
}

struct ClassifiedRecord
{
	Record record;
	ExtensionUiRequest extensionUiRequest;
	string raw;

	bool known() const
	{
		return record.type != RecordType.unknown;
	}
}

@JSONPartial package struct TypeProbe
{
	string type;
}

private bool isThinkingLevel(string level)
{
	return ["off", "minimal", "low", "medium", "high", "xhigh", "max"].canFind(level);
}

private bool isStopReason(string reason)
{
	return ["pending", "stop", "length", "toolUse", "error", "aborted", "deferred"].canFind(reason);
}

private bool isCompactionReason(string reason)
{
	return ["manual", "threshold", "overflow"].canFind(reason);
}

private enum textBlocks = ["text"];
private enum textImageBlocks = ["text", "image"];
private enum assistantBlocks = ["text", "thinking", "toolCall"];
private enum editableBlocks = ["text", "image", "thinking", "toolCall"];

private bool knownBlock(JSONFragment block, const(string)[] types)
{
	return types.canFind(jsonParse!TypeProbe(block.json).type);
}

package MessageContent[] messageBlocks(JSONFragment content)
{
	auto value = parseJSON(content.json);
	if (value.type == JSONType.string)
		return [MessageContent("text", value.str)];
	return jsonParse!(MessageContent[])(content.json);
}

private bool knownContent(JSONFragment content, const(string)[] types)
{
	if (!content)
		return true;
	auto value = parseJSON(content.json);
	return value.type != JSONType.array
		|| jsonParse!(JSONFragment[])(content.json).all!(block => knownBlock(block, types));
}

private bool knownMessage(JSONFragment message)
{
	if (!message)
		return true;
	@JSONPartial static struct RoleProbe { string role; }
	@JSONPartial static struct ContentProbe { @JSONOptional JSONFragment content; }
	auto role = jsonParse!RoleProbe(message.json).role;
	switch (role)
	{
	case "assistant":
		@JSONPartial static struct AssistantProbe
		{
			string stopReason;
			@JSONOptional string thinkingLevel;
		}
		auto assistant = jsonParse!AssistantProbe(message.json);
		if (!isStopReason(assistant.stopReason)
			|| (assistant.thinkingLevel !is null && !isThinkingLevel(assistant.thinkingLevel)))
			return false;
		return knownContent(jsonParse!ContentProbe(message.json).content, assistantBlocks);
	case "user", "toolResult", "custom":
		return knownContent(jsonParse!ContentProbe(message.json).content, textImageBlocks);
	case "system":
		return knownContent(jsonParse!ContentProbe(message.json).content, textBlocks);
	case "bashExecution", "branchSummary", "compactionSummary":
		return true;
	default:
		return false;
	}
}

private bool knownAssistantEvent(JSONFragment assistantEvent)
{
	auto type = jsonParse!TypeProbe(assistantEvent.json).type;
	if (![EnumMembers!AssistantEventType].canFind(type))
		return false;
	@JSONPartial static struct PayloadProbe
	{
		@JSONOptional JSONFragment toolCall;
		@JSONOptional JSONFragment message;
		@JSONOptional JSONFragment error;
		@JSONOptional string reason;
	}
	auto payload = jsonParse!PayloadProbe(assistantEvent.json);
	if (type == AssistantEventType.done && !["stop", "length", "toolUse", "deferred"].canFind(payload.reason))
		return false;
	if (type == AssistantEventType.error && !["aborted", "error"].canFind(payload.reason))
		return false;
	return (!payload.toolCall || knownBlock(payload.toolCall, ["toolCall"]))
		&& knownMessage(payload.message) && knownMessage(payload.error);
}

package bool knownEntry(JSONFragment entry)
{
	auto type = jsonParse!TypeProbe(entry.json).type;
	if (!["message", "thinking_level_change", "model_change", "usage", "compaction",
		"branch_summary", "custom", "label", "session_info", "custom_message",
		"context_edit"].canFind(type))
		return false;
	@JSONPartial static struct PayloadProbe
	{
		@JSONOptional JSONFragment message;
		@JSONOptional JSONFragment systemMessage;
		@JSONOptional JSONFragment content;
		@JSONOptional JSONFragment replacement;
	}
	auto payload = jsonParse!PayloadProbe(entry.json);
	if (!knownMessage(payload.message) || !knownMessage(payload.systemMessage)
		|| !knownContent(payload.content, textImageBlocks))
		return false;
	if (type != "context_edit" || parseJSON(payload.replacement.json).type == JSONType.null_)
		return true;
	return knownContent(jsonParse!ContextReplacement(payload.replacement.json).content, editableBlocks);
}

private bool knownModel(JSONFragment model)
{
	if (!model)
		return true;
	// Chat models may omit their discriminator.
	@JSONPartial static struct ModelProbe { @JSONOptional string type; }
	auto type = jsonParse!ModelProbe(model.json).type;
	if (type !is null && type != "chat")
		return false;
	@JSONPartial static struct InputProbe { string[] input; }
	return jsonParse!InputProbe(model.json).input.all!(input => ["text", "image"].canFind(input));
}

private bool knownReply(string command, JSONFragment data)
{
	switch (command)
	{
	case "get_entries":
		@JSONPartial static struct EntriesProbe { JSONFragment[] entries; }
		return jsonParse!EntriesProbe(data.json).entries.all!knownEntry;
	case "get_state":
		@JSONPartial static struct StateProbe
		{
			@JSONOptional JSONFragment model;
			string thinkingLevel;
			string steeringMode;
			string followUpMode;
		}
		auto state = jsonParse!StateProbe(data.json);
		enum modes = ["all", "one-at-a-time"];
		return isThinkingLevel(state.thinkingLevel) && modes.canFind(state.steeringMode)
			&& modes.canFind(state.followUpMode) && knownModel(state.model);
	case "get_available_models":
		@JSONPartial static struct ModelsProbe { JSONFragment[] models; }
		return jsonParse!ModelsProbe(data.json).models.all!knownModel;
	case "set_model":
		return knownModel(data);
	case "prompt", "steer":
		@JSONPartial static struct DispositionProbe { string disposition; }
		auto disposition = jsonParse!DispositionProbe(data.json).disposition;
		return ["handled", "queued"].canFind(disposition)
			|| (command == "prompt" && disposition == "started");
	case "cycle_thinking_level":
		@JSONPartial static struct LevelProbe { string level; }
		return parseJSON(data.json).type == JSONType.null_
			|| isThinkingLevel(jsonParse!LevelProbe(data.json).level);
	case "clear_queue":
		return jsonParse!ClearQueueReply(data.json).extras.length == 0;
	case "compact", "abort", "set_thinking_level", "get_session_stats":
		return true;
	default:
		return false;
	}
}

private bool knownCommand(string command)
{
	// These two additional replies are present in the verbatim captures.
	return [EnumMembers!CommandType].canFind(command)
		|| ["steer", "cycle_thinking_level"].canFind(command);
}

private bool knownToolResult(JSONFragment result)
{
	@JSONPartial static struct ContentProbe { JSONFragment[] content; }
	return jsonParse!ContentProbe(result.json).content.all!(block => knownBlock(block, textImageBlocks));
}

private bool contentHasExtras(JSONFragment content)
{
	return content && parseJSON(content.json).type == JSONType.array
		&& messageBlocks(content).any!(block => block.extras.length != 0);
}

private bool messageHasExtras(AgentMessage message)
{
	return message.extras.length != 0 || contentHasExtras(message.content);
}

package bool entryHasExtras(SessionEntry entry)
{
	if (entry.extras.length || messageHasExtras(entry.message)
		|| messageHasExtras(entry.systemMessage) || contentHasExtras(entry.content))
		return true;
	if (entry.type != "context_edit" || parseJSON(entry.replacement.json).type == JSONType.null_)
		return false;
	auto replacement = jsonParse!ContextReplacement(entry.replacement.json);
	return replacement.extras.length != 0 || contentHasExtras(replacement.content);
}

private bool toolResultHasExtras(JSONFragment raw)
{
	auto result = jsonParse!ToolExecutionResult(raw.json);
	return result.extras.length != 0 || result.content.any!(block => block.extras.length != 0);
}

package bool recordHasExtras(Record record)
{
	auto stream = record.assistantMessageEvent;
	return record.extras.length != 0 || messageHasExtras(record.message)
		|| record.messages.any!messageHasExtras || record.toolResults.any!messageHasExtras
		|| stream.extras.length != 0 || stream.toolCall.extras.length != 0
		|| messageHasExtras(stream.message) || messageHasExtras(stream.error)
		|| entryHasExtras(record.entry)
		|| (record.type == RecordType.tool_execution_update && toolResultHasExtras(record.partialResult))
		|| (record.type == RecordType.tool_execution_end && toolResultHasExtras(record.result));
}

ClassifiedRecord classify(string line)
{
	auto type = jsonParse!TypeProbe(line).type;
	auto unknown = ClassifiedRecord(Record.init, ExtensionUiRequest.init, line);
	if (type.length == 0 || ![EnumMembers!RecordType].canFind(type))
		return unknown;
	if (type == RecordType.extension_ui_request)
	{
		@JSONPartial static struct MethodProbe { string method; }
		auto method = jsonParse!MethodProbe(line).method;
		if (!["select", "confirm", "input", "editor", "notify", "setStatus",
			"setWidget", "setTitle", "set_editor_text"].canFind(method))
			return unknown;
		@JSONPartial static struct UiProbe
		{
			@JSONOptional string notifyType;
			@JSONOptional string widgetPlacement;
		}
		auto ui = jsonParse!UiProbe(line);
		if ((ui.notifyType !is null && !["info", "warning", "error"].canFind(ui.notifyType))
			|| (ui.widgetPlacement !is null && !["aboveEditor", "belowEditor"].canFind(ui.widgetPlacement)))
			return unknown;
		Record record;
		record.type = RecordType.extension_ui_request;
		return ClassifiedRecord(record, jsonParse!ExtensionUiRequest(line), line);
	}

	@JSONPartial static struct PayloadProbe
	{
		@JSONOptional JSONFragment assistantMessageEvent;
		@JSONOptional JSONFragment message;
		@JSONOptional JSONFragment[] messages;
		@JSONOptional JSONFragment[] toolResults;
		@JSONOptional JSONFragment entry;
		@JSONOptional string command;
		@JSONOptional bool success;
		@JSONOptional JSONFragment data;
		@JSONOptional JSONFragment partialResult;
		@JSONOptional JSONFragment result;
		@JSONOptional string level;
		@JSONOptional string reason;
		@JSONOptional string source;
	}
	auto payload = jsonParse!PayloadProbe(line);
	if ((type == RecordType.message_update && !knownAssistantEvent(payload.assistantMessageEvent))
		|| !knownMessage(payload.message) || !payload.messages.all!knownMessage
		|| !payload.toolResults.all!knownMessage
		|| (type == RecordType.entry_appended && !knownEntry(payload.entry))
		|| (type == RecordType.response && (!knownCommand(payload.command)
			|| (payload.success && !knownReply(payload.command, payload.data))))
		|| (type == RecordType.thinking_level_changed && !isThinkingLevel(payload.level))
		|| (type == RecordType.tool_execution_update && !knownToolResult(payload.partialResult))
		|| (type == RecordType.tool_execution_end && !knownToolResult(payload.result)))
		return unknown;
	if ((type == RecordType.compaction_start || type == RecordType.compaction_end)
		&& !isCompactionReason(payload.reason))
		return unknown;
	if (type == RecordType.summarization_retry_attempt_start
		&& !(payload.source == "branchSummary"
			|| (payload.source == "compaction" && isCompactionReason(payload.reason))))
		return unknown;
	return ClassifiedRecord(jsonParse!Record(line), ExtensionUiRequest.init, line);
}

version (unittest)
{
	private void assertBlockExtras(JSONFragment content)
	{
		if (content)
			foreach (block; messageBlocks(content))
				assert(block.extras.length == 0, content.json);
	}

	private void assertMessageExtras(AgentMessage message)
	{
		assert(message.extras.length == 0, message.role);
		assertBlockExtras(message.content);
	}

	private void assertEntryExtras(SessionEntry entry)
	{
		assert(entry.extras.length == 0, entry.type);
		assertMessageExtras(entry.message);
		assertMessageExtras(entry.systemMessage);
		assertBlockExtras(entry.content);
		if (entry.replacement && parseJSON(entry.replacement.json).type != JSONType.null_)
		{
			auto replacement = jsonParse!ContextReplacement(entry.replacement.json);
			assert(replacement.extras.length == 0, entry.replacement.json);
			assertBlockExtras(replacement.content);
		}
	}
}

@("Pi response data owns its bytes after classification")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	enum payload = `{"disposition":"started"}`;
	string frame = `{"type":"response","command":"prompt","success":true,"data":`
		~ payload ~ `,"padding":"` ~ 'x'.repeat(1024 * 1024).array.idup ~ `"}`;
	auto frameBlock = GC.addrOf(frame.ptr);
	assert(frameBlock !is null);

	auto reply = classify(frame);
	assert(reply.known && reply.record.type == RecordType.response && reply.record.success);
	auto data = reply.record.data.json;
	assert(data == payload);
	auto dataBlock = GC.addrOf(data.ptr);
	// A borrowed field could still point into jsonParse's private frame copy.
	assert(dataBlock !is null && dataBlock !is frameBlock && dataBlock is data.ptr);
}

@("Pi decodes captured RPC records without extras")
unittest
{
	import cydo.foundation.text.jsonl : jsonlRows;

	@JSONPartial static struct FixtureType { string type; }

	foreach (fixture; [import("pi/rpc-main.ndjson"),
		import("pi/rpc-auto-compaction.ndjson"),
		import("pi/rpc-steering.ndjson"),
		import("pi/rpc-image-converted.ndjson"),
		import("pi/rpc-image-converted-queued.ndjson"),
		import("pi/rpc-image-omitted.ndjson"),
		import("pi/rpc-image-omitted-queued.ndjson"),
		import("pi/rpc-image-mixed.ndjson"),
		import("pi/rpc-image-jpg-alias.ndjson"),
		import("pi/rpc-image-autoresize-off.ndjson"),
		import("pi/rpc-image-unpadded.ndjson"),
		import("pi/rpc-image-only.ndjson"),
		import("pi/rpc-tool-late-identity.ndjson"),
		import("pi/rpc-image-ambiguous.ndjson"),
		import("pi/rpc-text-passthrough.ndjson"),
		import("pi/rpc-queue-duplicate.ndjson"),
		import("pi/rpc-queue-duplicate-hinted.ndjson"),
		import("pi/rpc-queue-image-interleaving.ndjson"),
		import("pi/rpc-queue-duplicate-race.ndjson"),
		import("pi/rpc-startup-placeholder.ndjson"),
		import("pi/rpc-retained-redrive.ndjson"),
		import("pi/rpc-retained-redrive-image.ndjson"),
		import("pi/rpc-retained-fresh-abort.ndjson"),
		import("pi/rpc-foreign-run-handled.ndjson"),
		import("pi/rpc-foreign-custom.ndjson"),
		import("pi/rpc-foreign-steer.ndjson"),
		import("pi/rpc-handled-command.ndjson"),
		import("pi/rpc-handled-awaited-run.ndjson"),
		import("pi/rpc-custom-display.ndjson"),
		import("pi/rpc-new-session.ndjson"),
		import("pi/rpc-navigate-tree.ndjson"),
		import("pi/rpc-extension-error.ndjson"),
		import("pi/rpc-custom-opener-fresh.ndjson"),
		import("pi/rpc-foreign-compaction.ndjson"),
		import("pi/rpc-startup-foreign-queued.ndjson")])
		foreach (line; jsonlRows(fixture))
		{
			switch (jsonParse!FixtureType(line).type)
			{
			case "prompt":
				auto prompt = jsonParse!Prompt(line);
				assert(prompt.id.length && prompt.streamingBehavior == "steer", line);
				foreach (image; prompt.images)
					assert(image.type == "image" && image.data.length && image.mimeType.length, line);
				continue;
			case "abort":
				assert(jsonParse!Abort(line).id.length, line);
				continue;
			case "clear_queue":
				assert(jsonParse!ClearQueue(line).id.length, line);
				continue;
			case "get_entries":
				assert(jsonParse!GetEntries(line).id.length, line);
				continue;
			case "get_state":
				assert(jsonParse!GetState(line).id.length, line);
				continue;
			default:
				break;
			}

			auto classified = classify(line);
			assert(classified.known, line);
			assert(classified.extensionUiRequest.extras.length == 0, line);
			auto record = classified.record;
			assert(record.extras.length == 0, line);
			assertMessageExtras(record.message);
			foreach (message; record.messages)
				assertMessageExtras(message);
			foreach (message; record.toolResults)
				assertMessageExtras(message);
			auto assistantEvent = record.assistantMessageEvent;
			assert(assistantEvent.extras.length == 0 && assistantEvent.toolCall.extras.length == 0, line);
			assertMessageExtras(assistantEvent.message);
			assertMessageExtras(assistantEvent.error);
			assertEntryExtras(record.entry);
			if (record.type == RecordType.tool_execution_update || record.type == RecordType.tool_execution_end)
			{
				auto fragment = record.type == RecordType.tool_execution_update ? record.partialResult : record.result;
				auto toolResult = jsonParse!ToolExecutionResult(fragment.json);
				assert(toolResult.extras.length == 0, line);
				foreach (block; toolResult.content)
					assert(block.extras.length == 0, line);
			}

			if (record.type == RecordType.compaction_end && record.result)
				assert(jsonParse!CompactionResult(record.result.json).extras.length == 0, line);

			if (record.type != RecordType.response || !record.success)
				continue;
			switch (record.command)
			{
			case "get_state":
				auto state = jsonParse!SessionState(record.data.json);
				assert(state.extras.length == 0 && state.model.extras.length == 0, line);
				break;
			case "get_available_models":
				auto models = jsonParse!AvailableModels(record.data.json);
				assert(models.extras.length == 0, line);
				foreach (model; models.models)
					assert(model.extras.length == 0, model.id);
				break;
			case "set_model":
				assert(jsonParse!Model(record.data.json).extras.length == 0, line);
				break;
			case "get_entries":
				auto entries = jsonParse!EntriesReply(record.data.json);
				assert(entries.extras.length == 0, line);
				foreach (entry; entries.entries)
					assertEntryExtras(entry);
				break;
			case "clear_queue":
				assert(jsonParse!ClearQueueReply(record.data.json).extras.length == 0, line);
				break;
			case "prompt", "steer":
				assert(jsonParse!PromptReply(record.data.json).extras.length == 0, line);
				break;
			case "cycle_thinking_level":
				if (parseJSON(record.data.json).type != JSONType.null_)
					assert(jsonParse!ThinkingLevelReply(record.data.json).extras.length == 0, line);
				break;
			case "abort", "set_thinking_level":
				assert(!record.data, line);
				break;
			default:
				assert(false, line);
			}
		}
}

@("Pi decodes complete histories without extras")
unittest
{
	import cydo.agent.drivers.pi.tree : parseHeader;
	import cydo.foundation.text.jsonl : jsonlRows;
	import std.array : join;
	import std.range : front, popFront;

	foreach (fixture; [import("pi/branched.jsonl"), import("pi/retries.jsonl"), import("pi/aborted-tool.jsonl"),
		import("pi/rpc-retained-redrive.session.jsonl"), import("pi/rpc-retained-fresh-abort.session.jsonl")])
	{
		auto rows = jsonlRows(fixture);
		assert(parseHeader(rows.front).extras.length == 0);
		rows.popFront();
		auto reply = classify(`{"type":"response","command":"get_entries","success":true,"data":{"leafId":null,"entries":[`
			~ rows.join(",") ~ "]}}");
		assert(reply.known, reply.raw);
		auto entries = jsonParse!EntriesReply(reply.record.data.json);
		assert(entries.extras.length == 0);
		foreach (entry; entries.entries)
			assertEntryExtras(entry);
	}
}

@("Pi preserves raw records when any nested discriminator is unknown")
unittest
{
	foreach (line; [
		`{"type":"brand_new_event","message":42}`,
		`{"type":"message_update","assistantMessageEvent":{"type":"new_event","content":{"text":"x"}}}`,
		`{"type":"message_update","assistantMessageEvent":{"type":"toolcall_end","toolCall":{"type":"new_block","argumentsError":[]}}}`,
		`{"type":"message_end","message":{"role":"new_role","timestamp":{}}}`,
		`{"type":"message_end","message":{"role":"assistant","content":[{"type":"new_block","text":[]}]}}`,
		`{"type":"entry_appended","entry":{"type":"new_entry","tokensBefore":{}}}`,
		`{"type":"entry_appended","entry":{"type":"context_edit","replacement":{"content":[{"type":"new_block","data":{}}]}}}`,
		`{"type":"response","command":"get_entries","success":true,"data":{"entries":[{"type":"new_entry","message":42}]}}`,
		`{"type":"response","command":"get_tree","success":true,"data":{"tree":[{"entry":{"type":"message"},"children":[{"entry":{"type":"new_entry","message":42},"children":{}}]}]}}`,
		`{"type":"response","command":"get_messages","success":true,"data":{"messages":[{"role":"new_role","timestamp":{}}]}}`,
		`{"type":"response","command":"get_state","success":true,"data":{"thinkingLevel":"off","steeringMode":"all","followUpMode":"one-at-a-time","model":{"type":"new_model","id":[]}}}`,
		`{"type":"response","command":"new_command","success":true,"data":[]}`,
		`{"type":"message_end","message":{"role":"assistant","stopReason":"future","content":[{"type":"text","text":[]}]}}`,
		`{"type":"message_end","message":{"role":"assistant","stopReason":"stop","thinkingLevel":"future"}}`,
		`{"type":"message_update","assistantMessageEvent":{"type":"done","reason":"future","message":42}}`,
		`{"type":"message_update","assistantMessageEvent":{"type":"error","reason":"future","error":42}}`,
		`{"type":"response","command":"get_state","success":true,"data":{"thinkingLevel":"future","steeringMode":"all","followUpMode":"all"}}`,
		`{"type":"response","command":"get_state","success":true,"data":{"thinkingLevel":"off","steeringMode":"future","followUpMode":"all"}}`,
		`{"type":"response","command":"get_state","success":true,"data":{"thinkingLevel":"off","steeringMode":"all","followUpMode":"future"}}`,
		`{"type":"response","command":"set_model","success":true,"data":{"type":"chat","input":["future"]}}`,
		`{"type":"response","command":"prompt","success":true,"data":{"disposition":"future"}}`,
		`{"type":"response","command":"steer","success":true,"data":{"disposition":"future"}}`,
		`{"type":"response","command":"cycle_thinking_level","success":true,"data":{"level":"future"}}`,
		`{"type":"tool_execution_update","partialResult":{"content":[{"type":"future","text":[]}]}}`,
		`{"type":"tool_execution_end","result":{"content":[{"type":"future","text":[]}]}}`,
		`{"type":"tool_execution_end","result":{"content":[{"type":"thinking","thinking":"x"}]}}`,
		`{"type":"thinking_level_changed","level":"future"}`,
		`{"type":"compaction_start","reason":"future"}`,
		`{"type":"compaction_end","reason":"future"}`,
		`{"type":"summarization_retry_attempt_start","source":"future"}`,
		`{"type":"summarization_retry_attempt_start","source":"compaction","reason":"future"}`,
		`{"type":"response","command":"get_commands","success":true,"data":{"commands":[{"source":"future"}]}}`,
		`{"type":"extension_ui_request","method":"notify","notifyType":"future"}`,
		`{"type":"extension_ui_request","method":"setWidget","widgetPlacement":"future"}`,
		`{"type":"extension_ui_request","method":"new_method","options":{}}`,
	])
	{
		auto record = classify(line);
		assert(!record.known && record.raw == line, line);
	}
}
