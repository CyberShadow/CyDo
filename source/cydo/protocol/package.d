module cydo.protocol;

import std.typecons : Nullable;
import ae.utils.json : JSONFragment, JSONName, JSONOptional, JSONRequired, JSONExtras, JSONPartial, jsonParse, toJson;
import ae.utils.time.types : AbsTime;

struct TSType
{
	string text;
}

version (unittest) size_t translatedEventParses;

T translatedEventAs(T, C)(C[] translated) if (is(immutable C == immutable char))
{
	version (unittest) translatedEventParses++;
	try
		return jsonParse!T(translated);
	catch (Exception e)
		assert(false, "Invalid translated event: " ~ e.msg);
}

@JSONPartial
struct TranslatedEventHead
{
	string type;
	@JSONOptional string item_type, delta_type, item_id, uuid;
	@JSONOptional JSONFragment meta;
}

TranslatedEventHead translatedEventHead(C)(C[] translated)
{
	return translatedEventAs!TranslatedEventHead(translated);
}

struct TaskOverrides
{
	@JSONOptional Nullable!string model_class;
	@JSONOptional Nullable!string effort;
	@JSONOptional Nullable!bool read_only;
	@JSONOptional Nullable!bool allow_native_subagents;
	@JSONOptional Nullable!string unsandboxed_command_execution;
	@JSONOptional Nullable!bool isolate_filesystem;
	@JSONOptional Nullable!bool isolate_processes;
	@JSONOptional Nullable!bool isolate_environment;
	@JSONOptional Nullable!string prompt_template;
	@JSONOptional Nullable!string system_prompt_template;
}

struct TaskSettingsDefaults
{
	string model_class = "";
	string model = "";
	string effort = "";
	bool supports_effort;
	bool read_only;
	bool allow_native_subagents;
	bool native_subagents_permitted;
	string unsandboxed_command_execution = "";
	bool isolate_filesystem;
	bool isolate_processes;
	bool isolate_environment;
	bool allow_privileged_overrides;
	string prompt_template = "";
	Nullable!string system_prompt_template;
	@JSONOptional string error;
}

struct TaskTypeChangeChoice
{
	string[] options;
	@JSONOptional string refusal;
}

struct EntryPointEntry
{
	string name;         // entry point name (used as display name in UI)
	string task_type;    // resolved type name
	string description;  // from entry point
	string default_agent;
	string[] allowed_agents;
	@JSONOptional string agent_error;
	string model_class;  // rendered for the effective default agent
	@JSONOptional string[string] model_classes; // rendered per allowed agent
	bool read_only;      // from task type
	@JSONOptional string icon;         // from task type
	@JSONOptional TaskSettingsDefaults[string] settings_defaults;
}

struct TypeInfoEntry
{
	string name;
	@JSONOptional string icon;
	string[] allowed_agents;
	@JSONOptional string[] retained_agents;
}

struct TaskSettingsMessage
{
	string type = "task_settings";
	int tid;
	string agent_name;
	string task_type;
	TaskTypeChangeChoice task_types;
	TaskSettingsDefaults defaults;
	TaskOverrides overrides;
}

struct TaskWriteResultMessage
{
	string type = "task_write_result";
	int tid;
	string correlation_id;
	@JSONOptional string error;
	@JSONOptional string error_field;
	@JSONOptional string notice;
}

enum TaskPromptOutcome { none, rendered, refused, diagnostic }

struct TaskPromptNone
{
	@JSONName("outcome") string type = "none";
}

struct TaskPromptRendered
{
	@JSONName("outcome") string type = "rendered";
	string text;
}

struct TaskPromptRefused
{
	@JSONName("outcome") string type = "refused";
}

struct TaskPromptDiagnostic
{
	@JSONName("outcome") string type = "diagnostic";
	string message;
}

struct TaskPromptPreview
{
	import std.meta : AliasSeq;
	alias Variants = AliasSeq!(TaskPromptNone, TaskPromptRendered, TaskPromptRefused, TaskPromptDiagnostic);

	private TaskPromptOutcome outcome_;
	private string payload;

	@property TaskPromptOutcome outcome() const { return outcome_; }
	@property string text() const
	{
		assert(outcome == TaskPromptOutcome.rendered);
		return payload;
	}
	@property string message() const
	{
		assert(outcome == TaskPromptOutcome.diagnostic);
		return payload;
	}

	static TaskPromptPreview rendered(string text)
	{
		return TaskPromptPreview(TaskPromptOutcome.rendered, text);
	}

	static TaskPromptPreview refused()
	{
		return TaskPromptPreview(TaskPromptOutcome.refused);
	}

	static TaskPromptPreview diagnostic(string message)
	{
		return TaskPromptPreview(TaskPromptOutcome.diagnostic, message);
	}

	JSONFragment toJSON() const
	{
		final switch (outcome)
		{
			case TaskPromptOutcome.none: return JSONFragment(toJson(TaskPromptNone()));
			case TaskPromptOutcome.rendered: return JSONFragment(toJson(TaskPromptRendered(text: text)));
			case TaskPromptOutcome.refused: return JSONFragment(toJson(TaskPromptRefused()));
			case TaskPromptOutcome.diagnostic: return JSONFragment(toJson(TaskPromptDiagnostic(message: message)));
		}
	}

	static TaskPromptPreview fromJSON(JSONFragment json)
	{
		import std.conv : to;
		import std.exception : enforce;
		import std.json : parseJSON;

		auto fields = parseJSON(json.json).object;
		auto outcome = "outcome" in fields;
		enforce(outcome !is null, "Prompt preview requires an outcome");

		string readPayload(string field)
		{
			auto value = field in fields;
			enforce(fields.length == 2 && value !is null,
				"Prompt preview requires exactly one '" ~ field ~ "' field");
			return value.str;
		}

		final switch (to!TaskPromptOutcome(outcome.str))
		{
			case TaskPromptOutcome.none:
				enforce(fields.length == 1, "None prompt preview cannot have a payload");
				return TaskPromptPreview.init;
			case TaskPromptOutcome.rendered:
				return rendered(readPayload("text"));
			case TaskPromptOutcome.refused:
				enforce(fields.length == 1, "Refused prompt preview cannot have a payload");
				return refused();
			case TaskPromptOutcome.diagnostic:
				return diagnostic(readPayload("message"));
		}
	}
}

unittest
{
	foreach (preview, json; [
		TaskPromptPreview.init: `{"outcome":"none"}`,
		TaskPromptPreview.rendered("hello"): `{"outcome":"rendered","text":"hello"}`,
		TaskPromptPreview.rendered(""): `{"outcome":"rendered","text":""}`,
		TaskPromptPreview.refused(): `{"outcome":"refused"}`,
		TaskPromptPreview.diagnostic("bad template"): `{"outcome":"diagnostic","message":"bad template"}`,
	])
	{
		assert(toJson(preview) == json);
		assert(jsonParse!TaskPromptPreview(json) == preview);
	}
}

unittest
{
	import std.exception : assertThrown;
	foreach (json; [
		`{}`,
		`{"outcome":null}`,
		`{"outcome":0}`,
		`{"outcome":"unrecognized"}`,
		`{"outcome":"rendered"}`,
		`{"outcome":"rendered","text":null}`,
		`{"outcome":"rendered","text":13}`,
		`{"outcome":"rendered","text":"hello","message":"extra"}`,
		`{"outcome":"diagnostic"}`,
		`{"outcome":"diagnostic","message":null}`,
		`{"outcome":"diagnostic","message":13}`,
		`{"outcome":"diagnostic","message":"bad template","text":"extra"}`,
		`{"outcome":"none","text":"extra"}`,
		`{"outcome":"refused","message":"extra"}`,
	])
		assertThrown(jsonParse!TaskPromptPreview(json), json);
}

struct TaskPromptsMessage
{
	string type = "task_prompts";
	int tid;
	TaskPromptPreview first_message;
	TaskPromptPreview system_prompt;
	string first_message_template = "";
	Nullable!string system_prompt_template;
}

/// Convert a JSONExtras map to a JSONFragment wrapping it as a JSON object.
/// Returns JSONFragment.init (null) if the extras map is empty.
JSONFragment extrasToFragment(JSONExtras extras)
{
	if (extras._data is null || extras._data.length == 0)
		return JSONFragment.init;
	return JSONFragment(toJson(extras._data));
}

// ── Agnostic protocol struct definitions ───────────────────────────────────

/// Bump when existing fields or values change meaning, message ordering or the
/// handshake changes, browser-to-server WsMessage requests change, or fields
/// parsed by hand in web/src/connection.ts or web/src/frameDispatch.ts change.
/// Then run npm run generate.
enum protocolRevision = 50;

enum WorkspaceRouteSegment : string
{
	empty = "",
	syntheticWorkspace = "-",
	server = "_",
	task = "task",
	archive = "archive",
	importSessions = "import",
	currentDirectory = ".",
	parentDirectory = "..",
}

enum serverPathPrefix = "/" ~ WorkspaceRouteSegment.server;

enum PlanUsageStatus : string { allowed = "allowed", warning = "warning", rejected = "rejected" }
enum PlanUsageMeasureKind : string { percent = "percent" }

struct AgentUsageMeasureMessage
{
	PlanUsageMeasureKind kind;
	@JSONOptional Nullable!double utilization;
}

struct AgentUsageRowMessage
{
	string id;
	string label;
	@JSONOptional Nullable!(immutable(string)[]) models;
	AgentUsageMeasureMessage measure;
	@JSONOptional Nullable!long resets_at;
	@JSONOptional Nullable!long period_seconds;
	@JSONOptional Nullable!PlanUsageStatus status;
	/// Unix time of the newest observation of this row's utilization, reset or status.
	long observed_at;
}

struct AgentUsageMessage
{
	string type = "agent_usage";
	string agent;
	long updated_at;
	AgentUsageRowMessage[] rows;
	@JSONOptional string error;
	@JSONOptional string credential_expires_at;
}

enum TaskResourceKind : string
{
	whole_session = "whole_session",
	claude_subagent = "claude_subagent",
	claude_pre_undo = "claude_pre_undo",
	codex_thread = "codex_thread",
	copilot_subagent = "copilot_subagent",
}

struct TaskCapabilities
{
	bool send;
	bool interrupt;
	bool stop;
	bool resume;
	bool fork;
	bool undo;
	bool edit_message;
	bool edit_raw_event;
	bool unsend;
	bool draft;
	bool configure;
	bool respond;
	bool approve_retry;
	bool manage;
	bool promote;
	bool ask_target;
	bool file_revert;
	bool background_tool_call;
	@JSONOptional bool actions_paused;
}

enum UsageColoring : string { pace = "pace", percent = "percent" }

enum SidebarOrder : string { oldest_first = "oldest_first", newest_first = "newest_first" }

enum SidebarSort : string { creation = "creation", activity = "activity" }

struct ServerUsageUi
{
	UsageColoring coloring;
	bool remaining;
}

struct ServerSidebarUi
{
	SidebarOrder order;
	SidebarSort sort;
}

struct ServerHistoryUi
{
	int initial_events;
}

struct ServerRenderedTasksUi
{
	int target;
	double unrender_after_ms;
	double idle_delay_ms;
}

struct ServerPerformanceUi
{
	ServerRenderedTasksUi rendered_tasks;
}

struct ServerUi
{
	ServerUsageUi usage;
	ServerSidebarUi sidebar;
	ServerHistoryUi history;
	ServerPerformanceUi performance;
}

struct HeicConversionStatus
{
	bool available;
	@JSONOptional string reason;
}

enum AuthMethod { password, login_link }

struct SessionInfo
{
	string id;
	Nullable!string user_agent;
	Nullable!string peer_address;
	long created_at;
	long last_seen_at;
	AuthMethod auth_method;
	int persistent;
	int current;
}

@JSONPartial struct RawHistorySource
{
	@JSONOptional JSONFragment cydo_primary;
	@JSONOptional JSONFragment[] cydo_attached;

	static string primary(string raw)
	{
		if (!raw.length)
			return raw;
		try
		{
			auto source = jsonParse!RawHistorySource(raw);
			return source.cydo_primary.json.length ? source.cydo_primary.json : raw;
		}
		catch (Exception)
			return raw;
	}
}

enum DirectoryEntryKind
{
	directory,
	file,
	other,
	broken_symlink,
}

struct DirectoryEntry
{
	string name;
	DirectoryEntryKind kind;
	@JSONOptional string symlink_target;
	@JSONOptional bool name_lossy;
	@JSONOptional Nullable!ulong size;
}

struct DirectoryListing
{
	DirectoryEntry[] entries;
	size_t total;
}

enum GitChangeStatus
{
	added,
	copied,
	deleted,
	modified,
	renamed,
	type_changed,
}

struct GitPerson
{
	string name;
	string email;
	string date;
}

struct GitChangedFile
{
	GitChangeStatus status;
	string path;
	@JSONOptional string old_path;
	string old_mode;
	string new_mode;
	string old_oid;
	string new_oid;
	bool binary;
	uint added;
	uint deleted;
	@JSONOptional bool path_lossy;
}

struct GitMessageReference
{
	string text;
	string hash;
}

struct GitCommitView
{
	string repository;
	string hash;
	string[] parents;
	GitPerson author;
	GitPerson committer;
	string subject;
	string body;
	GitMessageReference[] message_references;
	GitChangedFile[] files;
	size_t total_files;
	ulong total_added;
	ulong total_deleted;
}

enum GitFileDiffKind
{
	text,
	binary,
	too_large,
	no_content_change,
}

struct GitDiffHunk
{
	uint old_start;
	uint old_lines;
	uint new_start;
	uint new_lines;
	string[] lines;
}

struct GitFileTexts
{
	string old_text;
	string new_text;
}

struct GitFileDiff
{
	GitFileDiffKind kind;
	GitDiffHunk[] hunks;
	@JSONOptional Nullable!GitFileTexts texts;
}

struct GitCommitReference
{
	string hash;
	string[] repositories;
}

struct GitCommitSubjectsRequest
{
	GitCommitReference[] references;
}

enum GitReferenceStatus
{
	resolved,
	ambiguous,
	not_a_commit,
	too_large,
	not_found,
}

struct GitCommitSubject
{
	GitReferenceStatus status;
	@JSONOptional string repository;
	@JSONOptional string hash;
	@JSONOptional string subject;
	@JSONOptional string reason;
}

struct GitCommitSubjects
{
	GitCommitSubject[] results;
}


enum TaskReloadReason : string
{
	exit = "exit",
	edit = "edit",
	continuation = "continuation",
	history_lineage = "history_lineage",
	history_unavailable = "history_unavailable",
	undo = "undo",
}

struct TaskReloadMessage
{
	string type = "task_reload";
	int tid;
	TaskReloadReason reason;
	@JSONOptional string undo_anchor;
}

unittest
{
	import ae.utils.json : toJson;
	import std.json : parseJSON;

	auto exit = parseJSON(toJson(TaskReloadMessage(tid: 7, reason: TaskReloadReason.exit)));
	assert(exit["reason"].str == "exit" && "undo_anchor" !in exit.object);
	auto undo = parseJSON(toJson(TaskReloadMessage(tid: 7, reason: TaskReloadReason.undo, undo_anchor: "u2")));
	assert(undo["reason"].str == "undo" && undo["undo_anchor"].str == "u2");
}

struct ServerStatusMessage
{
	string type = "server_status";
	bool auth_enabled;
	bool dev_mode;
	string build_id;
	string protocol_fingerprint;
	ServerUi ui;
	HeicConversionStatus heic_conversion;
	@JSONOptional string custom_css;
}

struct ProjectInfo
{
	string name;      // relative path within workspace
	string path;      // absolute path
	@JSONName("virtual") bool virtual_;    // true = implied by tasks, not discovered
	bool exists;      // false = directory no longer on disk (only meaningful when virtual_)
}

enum WorkspaceDiscoveryState : string
{
	pending = "pending",
	ready = "ready",
	failed = "failed",
}

struct WorkspaceInfo
{
	string name;
	ProjectInfo[] projects;
	string default_agent;   // per-workspace override, empty = use global
	string default_task_type;    // per-workspace override, empty = use global
	WorkspaceDiscoveryState discovery;
}

struct WorkspacesListMessage
{
	string type = "workspaces_list";
	WorkspaceInfo[] workspaces;
}

// ── Content types ──────────────────────────────────────────────

/// Content block in a message (assistant or user).
struct ContentBlock
{
	string type;                     // "text", "tool_use", "thinking", "image"
	@JSONOptional string text;       // text and thinking blocks
	@JSONOptional string id;         // tool_use blocks
	@JSONOptional string name;       // tool_use blocks
	@JSONOptional JSONFragment input; // tool_use blocks (opaque)
	@JSONOptional string data;       // image blocks: base64-encoded image data
	@JSONOptional string media_type; // image blocks: MIME type (e.g., "image/png")
	@JSONOptional JSONFragment extras;
}

/// Extract plain text from a ContentBlock[].
/// Concatenates all text blocks. Used for descriptions, titles, etc.
string extractContentText(const(ContentBlock)[] blocks)
{
	string result;
	foreach (ref block; blocks)
	{
		if (block.type == "text" && block.text.length > 0)
		{
			if (result.length > 0) result ~= "\n";
			result ~= block.text;
		}
	}
	return result;
}

/// Usage info (token counts).
struct UsageInfo
{
	int input_tokens;
	int output_tokens;
}

/// Per-model usage entry (used in the model_usage map).
struct ModelUsageInfo
{
	@JSONOptional int input_tokens;
	@JSONOptional int output_tokens;
	JSONExtras extras;
}

/// Compact metadata.
struct CompactMetadata
{
	@JSONOptional string trigger;
	@JSONOptional int pre_tokens;
}

// ── Event types ────────────────────────────────────────────────

/// session/init
struct SessionInitEvent
{
	string type = "session/init";
	string session_id;
	string model;
	string cwd;
	string[] tools;
	string agent_version;                  // was claude_code_version
	string permission_mode;                // was permissionMode
	@JSONOptional string agent;
	@JSONOptional string agent_name;       // user-chosen agent name (config key)
	@JSONOptional string api_key_source;   // was apiKeySource
	@JSONOptional string fast_mode_state;
	@JSONOptional string[] skills;
	@JSONOptional JSONFragment[] mcp_servers;
	@JSONOptional JSONFragment[] agents;
	@JSONOptional JSONFragment[] plugins;
	@JSONOptional JSONFragment extras;
}

/// session/metadata
struct SessionMetadataEvent
{
	string type = "session/metadata";
	string model;
}

/// session/status
struct SessionStatusEvent
{
	string type = "session/status";
	@JSONOptional string status;
	@JSONOptional Nullable!int compact_output_chars; /// Characters streamed for the compaction summary
	@JSONOptional string permission_mode;
	@JSONOptional JSONFragment extras;
}

/// turn/working
struct TurnWorkingEvent
{
	string type = "turn/working";
}

/// session/compacted
struct SessionCompactedEvent
{
	string type = "session/compacted";
	@JSONOptional string uuid; /// transcript row uuid (Claude)
	@JSONOptional CompactMetadata compact_metadata;
}

/// turn/result
/// Why a turn ended, where the agent says more than success or failure.
enum TurnEndReason : string
{
	unspecified = "unspecified",
	completed = "completed",
	interrupted = "interrupted",             /// stopped by the user
	hook_stopped = "hook_stopped",           /// stopped by a hook
	context_limit = "context_limit",         /// the conversation no longer fits
	max_turns = "max_turns",                 /// the turn limit was reached
	auto_mode_stopped = "auto_mode_stopped", /// auto mode could not judge a tool call
}

/// Tool invocation that remains pending when a turn ends.
struct DeferredToolUse
{
	/// Identifier for the pending invocation.
	string id;
	/// Name of the tool.
	string name;
	/// Arguments supplied for the invocation.
	JSONFragment input;
}

/// Configuration file that prevented an agent from starting.
struct InvalidConfigFile
{
	string path;
	bool is_global;
	bool backup_searched;
	@JSONOptional string backup_path;
}

struct TurnResultEvent
{
	string type = "turn/result";
	string subtype;
	bool is_error;
	@JSONOptional string result;
	int num_turns;
	int duration_ms;
	@JSONOptional int duration_api_ms;
	/// Omitted when the agent does not report a turn cost.
	@JSONOptional double total_cost_usd;
	UsageInfo usage;
	@JSONOptional ModelUsageInfo[string] model_usage;
	@JSONOptional JSONFragment[] permission_denials;
	@JSONOptional string stop_reason;
	@JSONOptional string[] errors;
	@JSONOptional TurnEndReason end_reason;
	/// Typed category of the API error that ended the turn.
	@JSONOptional string api_error;
	/// Error type reported by the API response.
	@JSONOptional string api_error_type;
	/// Detail code reported by the API response.
	@JSONOptional string api_error_code;
	/// Tool invocation on which the turn paused.
	@JSONOptional Nullable!DeferredToolUse deferred_tool_use;
	/// Category of the failure that prevented the agent from starting.
	@JSONOptional string startup_failure_reason;
	/// Invalid configuration file associated with the startup failure.
	@JSONOptional Nullable!InvalidConfigFile invalid_config_file;
	/// When the agent's account login ends for good (ISO 8601), where the
	/// agent reports it.
	@JSONOptional string credential_expires_at;
	@JSONOptional JSONFragment extras;
}

/// session/summary
struct SessionSummaryEvent
{
	string type = "session/summary";
	string summary;
}

/// session/cost — the session's running total cost, as the agent last
/// recorded it.
struct SessionCostEvent
{
	string type = "session/cost";
	@JSONOptional double total_cost_usd;
}

/// Rate limit information.
struct RateLimitInfo
{
	@JSONOptional string status;
	@JSONOptional string rateLimitType;
	@JSONOptional double resetsAt;
	@JSONOptional double utilization;
	@JSONOptional string overageStatus;
	@JSONOptional double overageResetsAt;
	@JSONOptional string overageDisabledReason;
	@JSONOptional bool isUsingOverage;
	@JSONOptional double surpassedThreshold;
	JSONExtras extras;
}

/// session/rate_limit
struct SessionRateLimitEvent
{
	string type = "session/rate_limit";
	RateLimitInfo rate_limit_info;
}

/// task/started
struct TaskStartedEvent
{
	string type = "task/started";
	string task_id;
	@JSONOptional string run_id;
	@JSONOptional string tool_use_id;
	@JSONOptional bool is_backgrounded;
	@JSONOptional string description;
	@JSONOptional string task_type;
	@JSONOptional JSONFragment extras;
}

/// task/updated — a task's state changed (fields absent: unchanged).
struct TaskUpdatedEvent
{
	string type = "task/updated";
	string task_id;
	@JSONOptional string run_id;
	/// pending, running, completed, failed, killed or paused
	@JSONOptional string status;
	@JSONOptional string error;
	/// Set when the CLI moved the task to the background.
	@JSONOptional bool is_backgrounded;
	@JSONOptional JSONFragment extras;
}

/// task/notification
struct TaskNotificationEvent
{
	string type = "task/notification";
	string task_id;
	@JSONOptional string run_id;
	@JSONOptional string tool_use_id;
	string status;
	@JSONOptional string output_file;
	@JSONOptional string summary;
	@JSONOptional JSONFragment extras;
}

/// Payload of a control/response event.
struct ControlResponse
{
	@JSONOptional string subtype;
	@JSONOptional string request_id;
	JSONExtras extras;
}

/// control/response
struct ControlResponseEvent
{
	string type = "control/response";
	ControlResponse response;
}

/// process/stderr
struct ProcessStderrEvent
{
	string type = "process/stderr";
	string text;
}

/// process/exit
struct ProcessExitEvent
{
	string type = "process/exit";
	int code;
	@JSONOptional bool is_continuation;
}

enum TaskDiagnosticSeverity : string
{
	info = "info",
	warning = "warning",
	error = "error",
}

struct TaskDiagnosticEvent
{
	string type = "cydo/task_diagnostic";
	TaskDiagnosticSeverity severity;
	string subject;
	string body;
}

struct AgentNoticeEvent
{
	string type = "agent/notice";
	@JSONOptional string uuid; /// transcript row uuid (Claude informational notice)
	TaskDiagnosticSeverity severity;
	string subject;
	string body;
	@JSONOptional string stdout;
	@JSONOptional string stderr;
	@JSONOptional string output;
	@JSONOptional bool collapsible;
}

/// Encode plain text for a Markdown diagnostic body. Character references
/// preserve the text without letting punctuation or line breaks form markup.
package(cydo) string markdownLiteral(string value)
{
	import std.array : appender;
	import std.ascii : isPunctuation;
	import std.format : formattedWrite;

	auto result = appender!string;
	foreach (i, char c; value)
	{
		if (c.isPunctuation || c == '\n' || c == '\r' || c == '\t' || (i == 0 && c == ' '))
			result.formattedWrite("&#%d;", cast(uint) c);
		else
			result.put(c);
	}
	return result.data;
}

unittest
{
	assert(markdownLiteral("    [path]\n\t café & *") == "&#32;   &#91;path&#93;&#10;&#9; café &#38; &#42;");
}

/// The message or tool call that owns a transcript context record.
enum ContextOwnerKind : string
{
	message = "message",
	tool = "tool",
}

struct ContextOwner
{
	ContextOwnerKind kind;
	string id;
}

enum ContextRecordKind : string
{
	model_context = "model_context",
	bookkeeping = "bookkeeping",
}

/// agent/context — one attachment record from the Claude Code transcript.
struct AgentContextEvent
{
	string type = "agent/context";
	string uuid;
	string category;
	ContextRecordKind kind;
	@JSONOptional string[] model_text; /// rendered[].content in transcript order
	ContextOwner owner;
	@JSONOptional string setup_anchor; /// native id of the message anchoring the setup box
}

struct CommandOutputEvent
{
	string type = "agent/command_output";
	@JSONOptional string uuid; /// transcript row uuid (Claude)
	string text;
}

/// turn/retracted — the agent withdrew messages it had already delivered
/// (the response a model refused, before retrying it on a fallback model),
/// saying why in `notice`. CyDo keeps them on display, marked as retracted.
struct TurnRetractedEvent
{
	string type = "turn/retracted";
	string[] uuids;  /// the withdrawn messages' native uuids
	TaskDiagnosticEvent notice;
}

/// Why a browser-initiated first submission reached a terminal non-accepted
/// outcome. This is a delivery disposition, not a diagnostic subject.
enum BrowserSubmissionRejectionKind : string
{
	validation = "validation",
	invalid_message_nonce = "invalid_message_nonce",
	task_unavailable = "task_unavailable",
	task_archiving = "task_archiving",
	native_undo_refused = "native_undo_refused",
	history_cancelled = "history_cancelled",
	delivery_failed = "delivery_failed",
	attachment_rejected = "attachment_rejected",
	session_ended = "session_ended",
}

/// cydo/submission_rejected — sender-only terminal disposition for a browser
/// submission. `correlation_id` is the create_task correlation or message
/// nonce supplied by the browser. `tid` is absent when create validation
/// or attachment conversion failed before a task was allocated. An admission
/// rejection for an unsubscribed socket is final for the nonce within one
/// server process. After a restart that nonce can still be accepted once.
struct BrowserSubmissionRejectedEvent
{
	string type = "cydo/submission_rejected";
	string correlation_id;
	@JSONOptional int tid = -1;
	BrowserSubmissionRejectionKind kind;
	string reason;
	@JSONOptional int attachment = -1;
	@JSONOptional string error_field;
}

/// Sender-only receipt for a browser submission already accepted.
struct BrowserSubmissionDuplicateEvent
{
	string type = "cydo/submission_duplicate";
	int tid;
	string browser_nonce;
	string correlation_id;
}

/// item/started — a new content item begins streaming.
enum HistoryBoundaryKind
{
	user,
	provisional_user,
	agent_turn,
}

struct HistoryBoundary
{
	string anchor;
	HistoryBoundaryKind kind;
	@JSONOptional string checkpoint_uuid;
}

enum LocalCommandRecoveryRole
{
	invocation,
	output,
}

struct LocalCommandRecovery
{
	LocalCommandRecoveryRole role;
	@JSONOptional string command;
}

@JSONPartial struct HookInfo
{
	@JSONOptional JSONFragment command, durationMs;
}

enum StopHookSummarySubtype { stop_hook_summary }

@JSONPartial struct StopHookSummary
{
	string type = "system";
	StopHookSummarySubtype subtype;
	@TSType("HookInfo[] | string") JSONFragment hookInfos;
	@JSONOptional JSONFragment hookCount, hookErrors, preventedContinuation, hasOutput;
}

enum CydoMetaSeverity { none, info, error }

struct CydoMeta
{
	string label;
	@JSONOptional string[string] vars;
	@JSONOptional string bodyVar;
	@JSONOptional bool bodyMarkdown;
	@JSONOptional CydoMetaSeverity severity;
}

struct ItemStartedEvent
{
	string type = "item/started";
	string item_id;
	string item_type;            // "text", "thinking", "tool_use", "user_message"
	@JSONOptional string name;           // tool name for tool_use (canonical, no prefix)
	@JSONOptional string tool_server;    // MCP server name (e.g. "cydo", "github"); null = built-in
	@JSONOptional string tool_source;    // "mcp" for MCP tools; null = built-in
	@JSONOptional JSONFragment input;    // initial input for tool_use
	@JSONOptional string text;           // initial text for text/thinking or user_message
	@JSONOptional ContentBlock[] content; // structured content blocks (for user messages with images)
	@JSONOptional bool is_replay;
	@JSONOptional bool is_synthetic;
	@JSONOptional LocalCommandRecovery local_command_recovery;
	@JSONOptional bool is_meta;
	@JSONOptional string[] meta_kinds;
	@JSONOptional bool is_steering;
	@JSONOptional bool pending;
	@JSONOptional string uuid;
	/// Replay identity for legacy Claude prompts without an editable row UUID.
	@JSONOptional string native_submission_uuid;
	/// Agent-provided origin kind for a nonhuman user message.
	@JSONOptional string native_origin;
	@JSONOptional HistoryBoundary history_boundary;
	@JSONOptional bool native_uuid_ambiguous;
	@JSONOptional bool isCompactSummary;
	@JSONOptional string parent_tool_use_id;
	@JSONOptional bool is_sidechain;
	@JSONOptional string correlation_id;
	/// Present only for submissions from a browser.
	@JSONOptional string browser_nonce;
	@JSONOptional JSONFragment extras;
	@JSONOptional CydoMeta meta;
}

/// item/delta — incremental content for the active item.
struct ItemDeltaEvent
{
	string type = "item/delta";
	string item_id;
	string delta_type;  // "text_delta", "thinking_delta", "input_json_delta", "output_delta"
	string content;
}

/// item/completed — the active item has finished streaming.
struct ItemCompletedEvent
{
	string type = "item/completed";
	string item_id;
	@JSONOptional string text;
	@JSONOptional JSONFragment input;
	@JSONOptional string output;
	@JSONOptional bool is_error;
	/// A thinking item that is narration: progress prose the agent wrote for
	/// the user between tool calls, as opposed to its own reasoning. Only
	/// known while the agent is live; items loaded from history never set it.
	@JSONOptional bool is_narration;
	@JSONOptional JSONFragment extras;
}

/// item/abandoned — the agent discarded a provisional block in a root streaming row.
/// Claude's abandoned_blocks contract allows removing these blocks even
/// after content_block_stop because no assistant frame will arrive.
struct ItemAbandonedEvent
{
	string type = "item/abandoned";
	string item_id;
}

/// item/result — tool result returned for a previously started tool_use item.
struct ItemResultEvent
{
	string type = "item/result";
	string item_id;
	JSONFragment content;  // string or content block array
	@JSONOptional bool is_error;
	@JSONOptional JSONFragment tool_result;  // opaque payload (toolUseResult/tool_use_result)
	@JSONOptional JSONFragment extras;
}

/// Who refused a tool call without asking anyone.
enum ItemDenier : string
{
	classifier = "classifier",            /// auto mode classifier; a person may overrule it
	settingsRule = "settingsRule",        /// a deny rule in the agent's own settings
	backgroundAgent = "backgroundAgent",  /// a call needing approval where none can be asked for
}

/// item/denied — the agent refused a tool_use item on its own, without a
/// permission prompt.
struct ItemDeniedEvent
{
	string type = "item/denied";
	string item_id;
	ItemDenier by;
	@JSONOptional string reason;  /// the agent's own wording, when it gives one
}

/// Where the permission decision for a tool call stands between the agent
/// and CyDo.
enum ItemPermissionStage : string
{
	asked = "asked",          /// the agent awaits CyDo's decision
	answered = "answered",    /// CyDo sent its decision; the agent has yet to take it
	accepted = "accepted",    /// the agent took the decision
	withdrawn = "withdrawn",  /// the agent stopped awaiting the decision
}

/// item/permission — the permission decision for a tool_use item advanced.
struct ItemPermissionEvent
{
	string type = "item/permission";
	string item_id;
	ItemPermissionStage stage;
}

/// user_message/consumed — the agent's queue confirmed what became of a
/// previously displayed user message. The message itself is emitted from the
/// queue enqueue record (the authoritative "user sent this" fact, shown with
/// the pending presentation); this confirmation upgrades it once the queue
/// records prove the outcome: consumed as a mid-turn steering injection,
/// consumed as an ordinary turn opener, or removed without being consumed.
struct UserMessageConsumedEvent
{
	string type = "user_message/consumed";
	string uuid;          // identity of the user message being upgraded
	/// "steering" | "turn_start" | "removed" (taken off the queue unconsumed
	/// by a pre-2.1.250 CLI; kept, marked not delivered) | "cancelled"
	/// (withdrawn by CyDo before consumption; dropped from the conversation)
	string consumed_as;
	@JSONOptional string correlation_id;  // send nonce, when the backend can link it
	// The consumption echo's own uuid (the CLI's user-line identity). Replay
	// swallows that line; live sessions display the message under this
	// identity, so anchor resolution accepts either name.
	@JSONOptional string native_uuid;
	@JSONOptional string native_origin;
}

/// Typed origin discovered after an in-place steering confirmation.
struct UserMessageOriginEvent
{
	string type = "user_message/origin";
	string uuid;
	string native_uuid;
	string native_origin;
}

/// turn/stop — the assistant turn has finished (replaces stream/turn_stop + message/assistant).
struct TurnStopEvent
{
	string type = "turn/stop";
	@JSONOptional string model;
	@JSONOptional UsageInfo usage;
	@JSONOptional string parent_tool_use_id;
	@JSONOptional bool is_sidechain;
	/// Claude uses the API message id for this stop identity.
	@JSONOptional string uuid;
	/// Claude live stops carry the exclusive upper bound on persisted
	/// indexes, compared with the last index covered by the persisted rows.
	/// For streams, blocks started are capped by abandoned_blocks.from_block_index.
	/// Zero publishes no live boundary.
	@JSONOptional int api_block_count = -1;
	@JSONOptional HistoryBoundary history_boundary;
	@JSONOptional JSONFragment extras;
}

/// turn/delta — turn-level metadata update from assistant events.
struct TurnDeltaEvent
{
	string type = "turn/delta";
	@JSONOptional string model;
	@JSONOptional UsageInfo usage;
	@JSONOptional string parent_tool_use_id;
	@JSONOptional bool is_sidechain;
	@JSONOptional string uuid;
	@JSONOptional JSONFragment extras;
}

/// Command input for Bash tool_use blocks (Codex agent).
struct CommandInput
{
	string command;
	string description;
}

/// agent/unrecognized — data from the agent process that we couldn't translate.
struct AgentUnrecognizedEvent
{
	string type = "agent/unrecognized";
	string reason;      // e.g. "unknown event type: foo", "unknown method: bar/baz", "non-JSON output"
}

string makeUnrecognizedEvent(string reason)
{
	AgentUnrecognizedEvent ev;
	ev.reason = reason;
	return toJson(ev);
}

/// One child task created for a cydo:Task call.
struct ItemEnrichmentSpawnedChild
{
	int spec_index;  /// 0-based index within the call's tasks[] array
	int child_tid;
}

/// A Task batch whose results the waiting task has not received.
struct WaitingBatch
{
	ulong batch_id;  /// tid of the batch's first child
	int[] running;   /// children without a recorded result, in request order
	int finished;    /// children whose result is recorded
}

/// A question the waiting task asked that has no answer yet.
struct WaitingQuestion
{
	int qid;
	int target_tid;
}

/// What a blocked Task, Ask, Answer or Request call is waiting on.
/// Describes the whole task: any blocked call returns any mailbox event.
struct CarrierWait
{
	WaitingBatch[] batches;       /// incomplete batches, oldest first
	WaitingQuestion[] questions;  /// open questions, by qid
	int queued_events;            /// undelivered mailbox events this call does not take
}

/// Latest task-level CyDo wait. An empty value clears the row.
struct CydoTaskWaitingEvent
{
	string type = "cydo/task_waiting";
	CarrierWait waiting;
}

/// cydo/item_enriched — CyDo-side metadata about one agent tool call.
/// item_id is the agent tool-call ID. The event lives in in-memory history.
struct CydoItemEnrichedEvent
{
	string type = "cydo/item_enriched";
	string item_id;
	/// The task addressed by an implicit Ask, Answer, or Request.
	@JSONOptional int target_tid;
	/// A child created by a cydo:Task call.
	@JSONOptional ItemEnrichmentSpawnedChild spawned_child;
	/// Latest snapshot of what this blocked call waits on. Sent again on each change.
	@JSONOptional Nullable!CarrierWait waiting;
}

/// Parse an ISO 8601 timestamp with whole seconds or three fractional digits,
/// followed by Z or a numeric ±hh:mm offset. Offsets are applied to the instant.
/// Throws on malformed input. Callers handle absent timestamps explicitly.
AbsTime parseIso8601Timestamp(string s)
{
	import std.ascii : isDigit;
	import std.datetime : UTC;
	import std.exception : enforce;
	import ae.utils.time.parse : parseTime;

	bool matches(string value, string shape)
	{
		if (value.length != shape.length)
			return false;
		foreach (i, expected; shape)
			if (expected == 'D' ? !isDigit(value[i]) : value[i] != expected)
				return false;
		return true;
	}

	enforce(s.length >= 20 && matches(s[0 .. 19], "DDDD-DD-DDTDD:DD:DD"),
		"Invalid ISO 8601 timestamp: " ~ s);
	bool fractional = s[19] == '.';
	if (fractional)
		enforce(s.length >= 24 && matches(s[19 .. 23], ".DDD"),
			"Invalid ISO 8601 timestamp: " ~ s);

	auto zone = s[fractional ? 23 : 19 .. $];
	bool utc = zone == "Z";
	if (!utc)
		enforce(zone.length == 6 && (zone[0] == '+' || zone[0] == '-')
			&& matches(zone[1 .. $], "DD:DD") && zone[4] <= '5',
			"Invalid ISO 8601 timestamp: " ~ s);

	if (fractional)
		return utc
			? AbsTime(parseTime!(`Y-m-d\TH:i:s.v\Z`)(s, UTC()))
			: AbsTime(parseTime!(`Y-m-d\TH:i:s.vP`)(s, UTC()));
	return utc
		? AbsTime(parseTime!(`Y-m-d\TH:i:s\Z`)(s, UTC()))
		: AbsTime(parseTime!(`Y-m-d\TH:i:sP`)(s, UTC()));
}

/// A translated event paired with its raw agent source.
struct TranslatedEvent
{
	enum TurnActivity { inferred, notification }

	string translated;  // clean agnostic-protocol JSON (no _raw)
	string raw;         // original agent output line (null for synthetic events)
	AbsTime ts;         // AbsTime.init (stdTime == 0) means "not available"
	int sourceLine;     // 1-based physical JSONL line for raw, 0 when not file-backed
	bool isContextBootstrap; // internal submission provenance, never sent on the wire
	TurnActivity turnActivity; // internal work classification, never sent on the wire
	/// On a turn/result whose agent knows it: the boundary at the end of the
	/// turn, which belongs on the turn's last turn/stop. Never sent on the wire.
	HistoryBoundary turnBoundary;

	this(string translated, string raw, AbsTime ts = AbsTime.init,
		int sourceLine = 0, bool isContextBootstrap = false) @safe nothrow
	{
		this.translated = translated;
		this.raw = raw;
		this.ts = ts;
		this.sourceLine = sourceLine;
		this.isContextBootstrap = isContextBootstrap;
	}
}


// ── Envelope structs ───────────────────────────────────────────────────────

/// The workspace is empty for an unscoped task view. A message is judged
/// after the same socket's earlier history request for the task. An atomic
/// create with a first prompt receives the history reply as part of creation.
struct RequestHistory
{
	string type = "request_history";
	int tid = -1;
	@JSONOptional string workspace;
	@JSONOptional int max_events;
	@JSONOptional int start_before;
}

struct DraftImage
{
	string id;
	string name;
	string media_type;
}

struct DraftImageList
{
	DraftImage[] images;
	long seq;
}

struct DraftImageUploadResponse
{
	DraftImage image;
	long seq;
}

enum WsRequestType : string
{
	create_task = "create_task",
	request_history = "request_history",
	message = "message",
	resume = "resume",
	pause = "pause",
	unpause = "unpause",
	interrupt = "interrupt",
	unsend_message = "unsend_message",
	background_tool_call = "background_tool_call",
	compact_task = "compact_task",
	close_stdin = "close_stdin",
	kill = "kill",
	dismiss_attention = "dismiss_attention",
	fork_task = "fork_task",
	undo_task = "undo_task",
	edit_message = "edit_message",
	edit_raw_event = "edit_raw_event",
	set_archived = "set_archived",
	set_task_title = "set_task_title",
	suggestion_feedback = "suggestion_feedback",
	suggestion_outcome = "suggestion_outcome",
	set_task_overrides = "set_task_overrides",
	request_task_settings = "request_task_settings",
	request_task_prompts = "request_task_prompts",
	set_draft = "set_draft",
	remove_draft_images = "remove_draft_images",
	delete_task = "delete_task",
	ask_user_response = "ask_user_response",
	set_ask_user_draft = "set_ask_user_draft",
	set_permission_draft = "set_permission_draft",
	permission_prompt_response = "permission_prompt_response",
	permission_prompt_cancel_timeout = "permission_prompt_cancel_timeout",
	approve_retry = "approve_retry",
	refresh_workspaces = "refresh_workspaces",
	promote_task = "promote_task",
	set_task_type = "set_task_type",
	set_entry_point = "set_entry_point",
	set_agent_name = "set_agent_name",
	set_draft_selection = "set_draft_selection",
	request_task_types = "request_task_types",
}

enum DraftSaveTrigger
{
	mount,
	registration,
	edit,
	blur,
	pagehide,
	unmount,
	submit_clear,
	controlled_edit,
	controlled_task_created,
	controlled_pagehide,
	controlled_teardown,
	controlled_clear,
	recovery,
	recovery_replay,
	submission_flush,
	restore_started_draft,
}

enum SuggestionOutcomeAction : string
{
	click = "click",
	fill = "fill",
	drag = "drag",
	typed = "typed",
}

struct WsMessage
{
	string type;
	string title;
	@JSONOptional TaskOverrides overrides;
	@JSONOptional JSONFragment content;  // string (for legacy fields) or ContentBlock[] (for messages)
	@JSONOptional string[] ids;
	@JSONOptional JSONFragment draft;
	int tid = -1;
	int seq = -1;
	string workspace;
	string project_path;
	string anchor;
	string task_type;
	string entry_point;
	string agent_name;
	bool dry_run;
	bool revert_conversation;
	bool revert_files;
	@JSONOptional string expected_scope;
	@JSONOptional int max_events;
	@JSONOptional int start_before;
	string correlation_id;
	string tool_use_id;
	string trace_id;
	int chip_index = -1;
	@JSONOptional Nullable!SuggestionOutcomeAction action;
	string note;
	@JSONOptional @TSType("DraftSaveTrigger") JSONFragment trigger;
	@JSONOptional Nullable!TaskOverrides selection_overrides;
	@JSONOptional string instructions;
}

@JSONPartial struct DeniedCall
{
	string tool_name;
	@JSONRequired @TSType("RetryCommandInput & Record<string, unknown>") JSONFragment input;
}

// The original tool input can contain any of the tool's arguments.
@JSONPartial struct RetryCommandInput
{
	@JSONOptional string command;
}

struct AskUserQuestionSubmittedAnswer
{
	@JSONRequired string[] selectedOptions;
	@JSONOptional string customText;
}

struct AskUserQuestionResponse
{
	@JSONOptional AskUserQuestionSubmittedAnswer[] answers;
	@JSONOptional string error;
}

enum PermissionPromptBehavior { allow, deny }

struct PermissionPromptResponse
{
	@JSONRequired PermissionPromptBehavior behavior;
	@JSONOptional string message;
}

unittest
{
	import std.exception : assertThrown;

	auto shell = jsonParse!DeniedCall(
		`{"tool_name":"Bash","input":{"command":"pwd","timeout":1000}}`);
	assert(shell.tool_name == "Bash");
	assert(shell.input.json == `{"command":"pwd","timeout":1000}`);
	assert(jsonParse!RetryCommandInput(shell.input.json).command == "pwd");

	auto edit = jsonParse!DeniedCall(`{"tool_name":"Edit","input":{"path":"README.md"}}`);
	assert(jsonParse!RetryCommandInput(edit.input.json).command is null);
	assert(jsonParse!DeniedCall(`{"input":{},"extra":true}`).tool_name is null);
	assertThrown(jsonParse!DeniedCall(`{"tool_name":[],"input":{}}`));
}

unittest
{
	import std.exception : assertThrown;

	auto response = jsonParse!AskUserQuestionResponse(
		`{"answers":[{"selectedOptions":["West"]},{"selectedOptions":[],"customText":"East"}]}`);
	assert(response.answers == [
		AskUserQuestionSubmittedAnswer(["West"]),
		AskUserQuestionSubmittedAnswer([], "East"),
	]);
	assert(response.error is null);
	assert(jsonParse!AskUserQuestionResponse(`{"error":"Refused"}`).error == "Refused");
	assertThrown(jsonParse!AskUserQuestionResponse(`{"answers":[],"extra":true}`));
	assertThrown(jsonParse!AskUserQuestionResponse(`{"answers":[{"selectedOptions":[],"extra":true}]}`));
	assertThrown(jsonParse!AskUserQuestionResponse(`{"answers":[{"customText":"East"}]}`));
}

unittest
{
	import std.exception : assertThrown;

	auto allowed = jsonParse!PermissionPromptResponse(`{"behavior":"allow"}`);
	assert(allowed.behavior == PermissionPromptBehavior.allow && allowed.message is null);
	auto denied = jsonParse!PermissionPromptResponse(`{"behavior":"deny","message":"User declined"}`);
	assert(denied.behavior == PermissionPromptBehavior.deny && denied.message == "User declined");
	assertThrown(jsonParse!PermissionPromptResponse(`{"message":"User declined"}`));
	assertThrown(jsonParse!PermissionPromptResponse(`{"behavior":"ask"}`));
	assertThrown(jsonParse!PermissionPromptResponse(`{"behavior":"allow","extra":true}`));
}

struct SetDraftRequest
{
	string type = "set_draft";
	int tid = -1;
	@JSONOptional string content;
	@JSONOptional string correlation_id;
	@JSONOptional @TSType("DraftSaveTrigger") JSONFragment trigger;
}

struct RemoveDraftImagesRequest
{
	string type = "remove_draft_images";
	int tid = -1;
	string[] ids;
	@JSONOptional string correlation_id;
}

struct DraftImagesUpdatedMessage
{
	string type = "draft_images_updated";
	int tid;
	DraftImageList draft_images;
}

/// One question's in-progress answer.
struct AskUserQuestionDraftAnswer
{
	string[] selectedOptions;
	bool other;
	string customText;
}

struct SetAskUserDraftRequest
{
	string type = "set_ask_user_draft";
	int tid;
	string tool_use_id;
	AskUserQuestionDraftAnswer[] draft;
}

struct AskUserDraftUpdatedMessage
{
	string type = "ask_user_draft_updated";
	int tid;
	string tool_use_id;
	AskUserQuestionDraftAnswer[] old_draft;
	AskUserQuestionDraftAnswer[] new_draft;
}

struct PermissionPromptDraft
{
	bool reasonOpen;
	string reason = "";
}

struct SetPermissionDraftRequest
{
	string type = "set_permission_draft";
	int tid;
	string tool_use_id;
	PermissionPromptDraft draft;
}

struct PermissionDraftUpdatedMessage
{
	string type = "permission_draft_updated";
	int tid;
	string tool_use_id;
	PermissionPromptDraft old_draft;
	PermissionPromptDraft new_draft;
}

struct PermissionPromptTimeoutCancelledMessage
{
	string type = "permission_prompt_timeout_cancelled";
	int tid;
	string tool_use_id;
}

enum TaskStatus : string
{
	pending = "pending",
	active = "active",
	alive = "alive",
	waiting = "waiting",
	completed = "completed",
	failed = "failed",
	importable = "importable",
}

struct TaskHistoryStartMessage
{
	string type = "task_history_start";
	int tid;
	int total;
	int window_start;
	int history_length;
	bool user_before_window;
}

struct TaskHistoryEndMessage
{
	string type = "task_history_end";
	int tid;
}

struct TaskCreatedMessage
{
	string type = "task_created";
	int tid;
	string workspace;
	string project_path;
	int parent_tid;
	string relation_type;
	string correlation_id;
	@JSONOptional string agent_name;
	TaskCapabilities capabilities;
}

struct TasksListMessage
{
	string type = "tasks_list";
	bool complete;
	TaskListEntry[] tasks;
}

struct TaskUpdatedMessage
{
	string type = "task_updated";
	TaskListEntry task;
}

struct FocusHintMessage
{
	string type = "focus_hint";
	int from_tid;
	int to_tid;
}

enum ImportUnavailableReason : string
{
	none = "none",
	uncovered = "uncovered",
	profile_mismatch_only = "profile_mismatch_only",
	owned = "owned",
	other = "other",
}

struct TaskListEntry
{
	int tid;
	bool alive;
	bool resumable;
	bool browse_only;
	bool agent_bound;
	@JSONOptional bool first_submission_accepted;
	bool isProcessing;
	bool ending;
	bool end_requested;
	bool canKill;
	Nullable!string killScope;
	bool paused;
	Nullable!string pause_unavailable;
	bool needsAttention;
	bool hasPendingQuestion;
	string notificationBody;
	string title;
	string workspace;
	string project_path;
	@JSONOptional string effective_cwd;
	int parent_tid;
	@JSONName("child_count") size_t childCount;
	string relation_type;
	int creator_tid;
	TaskStatus status;
	string task_type;
	string entry_point;
	string agent_name;
	Nullable!string driver;
	Nullable!string runtime_driver;
	Nullable!string usage_agent;
	@JSONOptional string usage_model;
	bool archived;
	bool archiving;  // true while an archive/unarchive transition is in progress
	string draft;
	DraftImageList draft_images;
	string error;
	long created_at;
	long last_active;
	TaskOverrides overrides;
	@JSONOptional Nullable!(string[]) import_workspaces;
	@JSONOptional ImportUnavailableReason import_unavailable_reason;
	TaskCapabilities capabilities;
	@JSONOptional TaskResourceKind resource_kind;
	Nullable!string resource_id;
	bool resource_missing;
	Nullable!string tool_use_id;
}

struct TaskTypesListMessage
{
	string type = "task_types_list";
	string workspace;
	string project_path;
	EntryPointEntry[] entry_points;
	TypeInfoEntry[] type_info;
	string default_task_type;
}

struct ProjectTaskTypesListMessage
{
	string type = "project_task_types_list";
	string workspace;
	string project_path;
	EntryPointEntry[] entry_points;
	TypeInfoEntry[] type_info;
}

struct ModelChoice
{
	string name;
	string model;
	string effort;
}

enum AgentAvailability { available, not_installed, unavailable }

struct AgentInfoEntry
{
	string name;           // user-chosen agent name (or driver name when no agents{} block)
	string driver;         // "claude" | "codex" | "copilot"
	string display_name;   // "Claude Code", "Codex", "Copilot"
	AgentAvailability availability;
	@JSONOptional string unavailable_reason;
	bool supports_effort;
	bool supports_live_model_change;
	ModelChoice[] models;
	string[] pool_members;
	@JSONOptional Nullable!PoolStrategy pool_strategy;
}

struct AgentsListMessage
{
	string type = "agents_list";
	AgentInfoEntry[] agents;
	string default_agent;   // global default from config
}

struct ScanStatusMessage
{
	string type = "scan_status";
	bool scanning;
}

enum NoticeLevel { info, warning, alert }

enum NoticePartKind { text, code }

struct NoticePart
{
	NoticePartKind kind;
	string text;
}

struct Notice
{
	NoticeLevel level;
	string description;
	string impact;
	@JSONOptional string action;
	@JSONOptional string action_kind;
	@JSONOptional NoticePart[] action_parts;
}

struct NoticesListMessage
{
	string type = "notices_list";
	Notice[string] notices;
}

struct TitleUpdateMessage
{
	string type = "title_update";
	int tid;
	string title;
}

struct SuggestionsUpdateMessage
{
	string type = "suggestions_update";
	int tid;
	string[] suggestions;
	@JSONOptional string trace_id;
}

struct HistoryOperationsMessage
{
	string type = "history_operations";
	int tid;
	HistoryOperations history_operations;
	@JSONOptional bool undo_history_appended;
}

enum ErrorOperation : string
{
	none = "none",
	undo_preview = "undo_preview",
	undo = "undo",
	request_history = "request_history",
}

struct ErrorMessage
{
	string type = "error";
	string message;
	int tid = -1;
	@JSONOptional ErrorOperation operation;
	@JSONOptional string correlation_id;
}

enum UndoCountUnit : string
{
	codex_turns = "codex_turns",
	history_entries = "history_entries",
}

struct UndoPreviewMessage
{
	string type = "undo_preview";
	int tid;
	string correlation_id;
	int messages_removed;
	UndoCountUnit count_unit;
	bool can_revert_files;
	@JSONName("scope") string scope_;
	@JSONOptional Nullable!FileRevertPreview file_changes;
}

struct UndoResultMessage
{
	string type = "undo_result";
	int tid;
	string output;
	@JSONOptional string correlation_id;
}

struct DraftUpdatedMessage
{
	string type = "draft_updated";
	int tid;
	string old_draft;
	string new_draft;
}

struct TaskDeletedMessage
{
	string type = "task_deleted";
	int tid;
}

struct AskUserQuestionMessage
{
	string type = "ask_user_question";
	int tid;
	string tool_use_id;
	AskQuestion[] questions;
	AskUserQuestionDraftAnswer[] draft;
}

struct PermissionPromptMessage
{
	string type = "permission_prompt";
	int tid;
	string tool_use_id; // empty: the prompt is resolved
	string tool_name;
	string name;
	@JSONOptional string tool_server;
	@JSONOptional string tool_source;
	@TSType("Record<string, unknown>") JSONFragment input;
	@JSONOptional string reason;
	/// When CyDo denies the call unanswered, in Unix milliseconds; absent
	/// when it waits indefinitely.
	@JSONOptional long expires_at;
	PermissionPromptDraft draft;
}

enum HistoryOperationMechanism { none, jsonl, codex_native, claude_native }

struct HistoryOperationKinds
{
	@JSONOptional HistoryOperationMechanism user;
	/// A user boundary on the conversation's first user message.
	@JSONOptional HistoryOperationMechanism first_user;
	@JSONOptional HistoryOperationMechanism provisional_user;
	@JSONOptional HistoryOperationMechanism agent_turn;
}

/// How the task's agent compacts its context on request.
enum CompactionMechanism { claude_command, codex_native, pi_native }

struct CompactOperation
{
	CompactionMechanism mechanism;
	@JSONOptional bool instructions;
	@JSONOptional bool ready;
}

struct HistoryOperations
{
	HistoryOperationKinds fork;
	HistoryOperationKinds undo;
	@JSONOptional bool edit_message;
	@JSONOptional bool edit_raw_event;
	/// The mapped Codex session's open-turn snapshot for Undo invalidation.
	@JSONOptional string codex_undo_state;
	@JSONOptional CompactOperation compact;
}

/// What a file rewind would change, as the agent reports it.
struct FileRevertPreview
{
	@JSONOptional Nullable!(string[]) files_changed; /// Absent when the agent reports counts only.
	uint insertions;
	uint deletions;

	/// Whether the rewind would change anything.
	bool changesFiles() const
	{
		return files_changed.isNull ? insertions + deletions > 0 : files_changed.get.length > 0;
	}
}

/// A single option for an AskUserQuestion question.
struct AskOption
{
	@Description("Short label for this option")
	string label;
	@Description("Longer description of what this option means")
	string description;
}

/// A single question in an AskUserQuestion request.
struct AskQuestion
{
	@Description("Short header/label for the question (max 12 chars)")
	string header;
	@Description("The question text")
	string question;
	@Description("Available options to choose from (user can always type a custom answer)")
	AskOption[] options;
	@Description("Allow selecting multiple options (default: false)")
	bool multiSelect;
}

struct AskUserQuestionAnswer
{
	string question;
	string[] selectedOptions;
	@JSONOptional string customText;
}

struct AskUserQuestionAnswers
{
	string type = "ask_user_question_answers";
	AskUserQuestionAnswer[] answers;
	@JSONOptional string note;
}

/// Attach a description to a tool (method) or parameter.
struct Description
{
	string text;
}

enum PoolStrategy { round_robin, least_recently_used, score }

/// Envelope wrapping a translated event with its task ID.
struct TaskEventEnvelope
{
	int tid;
	long ts;           // AbsTime.stdTime; 0 = not available
	@TSType("AgnosticEvent") JSONFragment event;
}

struct Base
{
    enum int absent = -2, missing = -1;
    int primary = absent;
    int anchor = absent;
    int launcher = absent;

    static JSONFragment wire(int seq)
    {
        import std.conv : to;

        if (seq == absent) return JSONFragment.init;
        if (seq == missing) return JSONFragment("null");
        return JSONFragment(seq.to!string);
    }
}

/// A history reference names the current origin of its target entity in this
/// generation. User rows are tracked by entity id and re-originated by echoes.
/// Item and run origins are immutable for the entity's lifetime. Unused
/// reference fields are absent. Null is reserved for the cases below.
///
/// Event and field                     Target                                      Null
/// item delta/completed/result/denied/abandoned: base  block with item_id            no
/// item permission: base               block with item_id                          before start
/// cydo/item_enriched: base              tool block with item_id                     no
/// task/started: base                  tool block with tool_use_id                 standalone
/// task/notification: launcher_base    tool block carrying task_id/run_id          no launcher
/// task/notification: base             first standalone start for task_id/run_id   no standalone
/// task/updated: base                  launcher, else standalone for task_id/run_id unknown run
/// user echo: base                     user row in the same parent scope           new row
/// receipt with identity: base         root user row                               new row
/// user_message/consumed: base         user row by uuid or correlation nonce       unknown row
/// agent/context: base                 tool or message identified by owner         no
/// agent/context: anchor_base          context message identified by setup_anchor  no
///
/// A block starts at its first item start in a row and ends at abandonment or
/// a start with the same id in another row. Launcher ownership ends at
/// abandonment or reassignment. A standalone run never ends.
/// Receipts and pending/enqueue starts create user rows. Cancellation,
/// replacement of an enqueue row at turn start end them.
/// Context names a message's current origin or its notice origin. A turn
/// stop names its assistant row without creating it.
struct TaskEventSeqEnvelope
{
	int tid;
	int seq;
	long ts;           // AbsTime.stdTime; 0 = not available
	@TSType("AgnosticEvent") JSONFragment event;
	@JSONOptional @TSType("number | null") JSONFragment base;
	@JSONOptional @TSType("number | null") JSONFragment anchor_base;
	@JSONOptional @TSType("number | null") JSONFragment launcher_base;
}

TaskEventSeqEnvelope historyFrame(int tid, size_t seq, long ts, JSONFragment event, Base base)
{
	return TaskEventSeqEnvelope(tid, cast(int) seq, ts, event,
		Base.wire(base.primary), Base.wire(base.anchor), Base.wire(base.launcher));
}

package(cydo) string sequencedUserReceipt(string stored, size_t seq, Base base)
{
	import std.conv : to;

	auto reference = Base.wire(base.primary);
	return stored[0 .. $ - 1] ~ `,"seq":` ~ seq.to!string
		~ (reference.json.length ? `,"base":` ~ reference.json : "") ~ "}";
}

/// History-boundary enrichment of a canonical sequenced event after persistence correlation.
struct TaskHistoryBoundaryReplacedEnvelope
{
	string type = "task_history_boundary_replaced";
	int tid;
	int seq;
	long ts;
	@TSType("AgnosticEvent") JSONFragment event;
}

/// Envelope for an unconfirmed user event broadcast.
/// Browser `message` sends carry their required correlation UUID here.
/// Harness sends have no browser correlation ID.
@JSONPartial struct UnconfirmedUserEventEnvelope
{
	int tid;
	@TSType("AgnosticEvent") JSONFragment unconfirmedUserEvent;
	@JSONOptional string correlation_id;
	/// Present only for submissions from a browser.
	@JSONOptional string browser_nonce;
	@JSONOptional string native_uuid;
	@JSONOptional bool agent_acked;
}

struct SequencedUserReceipt
{
	int tid;
	@TSType("AgnosticEvent") JSONFragment unconfirmedUserEvent;
	@JSONOptional string correlation_id;
	/// Present only for submissions from a browser.
	@JSONOptional string browser_nonce;
	@JSONOptional string native_uuid;
	@JSONOptional bool agent_acked;
	int seq;
	@JSONOptional @TSType("number | null") JSONFragment base;
}

unittest
{
	auto envelope = UnconfirmedUserEventEnvelope(7,
		JSONFragment(`{"type":"item/started","item_type":"user_message"}`),
		"correlation", "browser", "native", true);
	auto stored = toJson(envelope);

	auto withBase = jsonParse!SequencedUserReceipt(sequencedUserReceipt(stored, 4, Base(2)));
	assert(withBase.tid == envelope.tid);
	assert(withBase.unconfirmedUserEvent.json == envelope.unconfirmedUserEvent.json);
	assert(withBase.correlation_id == envelope.correlation_id);
	assert(withBase.browser_nonce == envelope.browser_nonce);
	assert(withBase.native_uuid == envelope.native_uuid);
	assert(withBase.agent_acked);
	assert(withBase.seq == 4);
	assert(withBase.base.json == "2");

	auto withoutBase = jsonParse!SequencedUserReceipt(sequencedUserReceipt(stored, 5, Base.init));
	assert(withoutBase.seq == 5);
	assert(withoutBase.base.json is null);
}

// ── Permission response structs ────────────────────────────────────────────

/// Permission allow response sent to the agent.
struct PermissionAllow
{
	string behavior = "allow";
	JSONFragment updatedInput;
}

/// Permission deny response sent to the agent.
struct PermissionDeny
{
	string behavior = "deny";
	string message;
}

// ── MCP result structs ─────────────────────────────────────────────────────

/// Structured content of a "question" MCP result returned to the parent agent.
struct QuestionResult
{
	string status = "question";
	int tid;
	int qid;
	string title;
	string message;
}

/// Structured content of an "answered"/"delivered" MCP result for Ask/Answer tools.
struct AnswerResult
{
	import ae.utils.json : JSONOptional;

	string status;
	int tid;
	int qid;
	@JSONOptional string title;
	@JSONOptional string message;
	@JSONOptional string note;
}

/// Wrapper for batch task results.
/// Each entry is a discriminated result object.
struct BatchResultEnvelope
{
	JSONFragment[] tasks;
}

struct CallOutcome
{
	@JSONOptional int[] tasks;
	@JSONOptional int qid;
	@JSONOptional int tid;
	string status;
}

struct CarrierResult
{
	@JSONOptional Nullable!CallOutcome result;
	JSONFragment incoming_event;
	@JSONOptional string note;
}

struct FailedQuestionResult
{
	string status;
	@JSONOptional int tid;
	@JSONOptional int qid;
	string error;
}

/// Decompose a raw tool name (e.g. `mcp__server__tool` or `mcp_server_tool`)
/// into structured fields using `delimiter`. On return, `name` holds the
/// canonical display name; `tool_server` and `tool_source` are set for MCP
/// tools and left unchanged (null) for built-in tools.
void decomposeToolName(string rawName, ref string name, ref string tool_server,
	ref string tool_source, string delimiter = "__")
{
	import std.string : indexOf;
	auto prefix = "mcp" ~ delimiter;
	if (rawName.length > prefix.length && rawName[0 .. prefix.length] == prefix)
	{
		auto rest = rawName[prefix.length .. $];
		auto sep = indexOf(rest, delimiter);
		if (sep > 0 && sep + delimiter.length < rest.length)
		{
			tool_server = rest[0 .. sep];
			name = rest[sep + delimiter.length .. $];
			tool_source = "mcp";
			return;
		}
	}
	name = rawName;
}

unittest
{
	string name, server, source;
	decomposeToolName("mcp__cydo__Task", name, server, source);
	assert(name == "Task" && server == "cydo" && source == "mcp");

	name = server = source = null;
	decomposeToolName("mcp_cydo_Task", name, server, source, "_");
	assert(name == "Task" && server == "cydo" && source == "mcp");

	name = server = source = null;
	decomposeToolName("mcp_cydo_Task", name, server, source);
	assert(name == "mcp_cydo_Task" && server is null && source is null);

	name = server = source = null;
	decomposeToolName("read_file", name, server, source, "_");
	assert(name == "read_file" && server is null && source is null);
}

unittest
{
	import std.algorithm : canFind;

	foreach (severity; [TaskDiagnosticSeverity.info, TaskDiagnosticSeverity.warning,
		TaskDiagnosticSeverity.error])
	{
		TaskDiagnosticEvent event;
		event.severity = severity;
		event.subject = "Subject";
		event.body = "Body";
		auto json = toJson(event);
		assert(json == `{"type":"cydo/task_diagnostic","severity":"` ~ severity
			~ `","subject":"Subject","body":"Body"}`);
		assert(!json.canFind(`"item_id"`) && !json.canFind(`"item_type"`)
			&& !json.canFind(`"user_message"`) && !json.canFind(`"is_meta"`)
			&& !json.canFind(`"meta"`));
	}
}

unittest
{
	import ae.utils.json : toJson;
	auto boundary = HistoryBoundary("anchor", HistoryBoundaryKind.user, "checkpoint");
	auto replacement = toJson(TaskHistoryBoundaryReplacedEnvelope("task_history_boundary_replaced", 7, 4, 9,
		JSONFragment(`{"type":"item/started","item_type":"user_message","history_boundary":` ~ toJson(boundary) ~ `}`)));
	auto ordinary = toJson(TaskEventSeqEnvelope(7, 4, 9,
		JSONFragment(`{"type":"item/started","item_type":"user_message"}`)));
	assert(replacement == `{"type":"task_history_boundary_replaced","tid":7,"seq":4,"ts":9,"event":{"type":"item/started","item_type":"user_message","history_boundary":{"anchor":"anchor","kind":"user","checkpoint_uuid":"checkpoint"}}}`);
	assert(ordinary == `{"tid":7,"seq":4,"ts":9,"event":{"type":"item/started","item_type":"user_message"}}`);
}

unittest
{
	import std.datetime.systime : SysTime;

	foreach (pair; [
		["2026-03-30T14:29:14.993Z", "2026-03-30T14:29:14.993Z"],
		["2026-03-30T14:29:14Z", "2026-03-30T14:29:14Z"],
		["2026-03-30T16:29:14.993+02:00", "2026-03-30T14:29:14.993Z"],
		["2026-03-30T09:29:14-05:00", "2026-03-30T14:29:14Z"],
		["2026-03-30T14:29:14+00:00", "2026-03-30T14:29:14Z"],
		["2026-03-31T01:00:00+02:00", "2026-03-30T23:00:00Z"],
	])
		assert(parseIso8601Timestamp(pair[0]).stdTime == SysTime.fromISOExtString(pair[1]).stdTime,
			pair[0]);
}

unittest
{
	import std.exception : assertThrown;

	foreach (timestamp; [
		"", "now",
		"2026-03-30T14:29:14", "2026-03-30T14:29:14.993",
		"2026-03-30T14:29:14.993123Z", "2026-03-30 14:29:14Z",
		"2026-03-30T14:29:14.993+0200", "2026-03-30T14:29:14GMT",
		"2026-03-30T14:29:14.993Zx", "2026-13-30T14:29:14Z",
		"2026-03-30T24:29:14Z", "2026-03-30T14:29:14+24:00",
		"-001-03-30T14:29:14Z", "2026- 3-30T14:29:14Z",
		"2026-03- 1T14:29:14Z", "2026-03-30T14:29:14. 12Z",
		"2026-03-30T14:29:14+00:60", "2026-03-30T14:29:14+00:-1",
		"2026-03-30T14:29:14++1:00", "2026-03-30T14:29:14+00:+1",
	])
		assertThrown(parseIso8601Timestamp(timestamp), "accepted invalid timestamp: " ~ timestamp);
}

unittest
{
	assert(toJson(jsonParse!TaskOverrides("{}")) == "{}");
	auto overrides = jsonParse!TaskOverrides(`{"model_class":"small","read_only":false,"isolate_environment":true,"prompt_template":""}`);
	assert(overrides.model_class.get == "small");
	assert(!overrides.read_only.get);
	assert(overrides.isolate_environment.get);
	assert(overrides.prompt_template.get == "");
	assert(overrides.effort.isNull);
	assert(toJson(overrides) ==
		`{"model_class":"small","read_only":false,"isolate_environment":true,"prompt_template":""}`);
}
