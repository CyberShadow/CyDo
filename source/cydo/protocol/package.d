module cydo.protocol;

import std.typecons : Nullable;
import cydo.foundation.json : JSONFragment, JSONName, JSONOptional, JSONRequired, JSONExtras, JSONPartial, OwnedJSONFragment, isOwnedJson, jsonParse, toJson;
import cydo.foundation.json : SerializedObject;
import ae.utils.time.types : AbsTime;

struct TSType
{
	string text;
}

struct WireSemantics
{
	string text;
}

enum protocolHandshakeRule = "WebSocket upgrade accepts an optional single feed=attention query parameter, an optional single positive integer focus query parameter, and an optional single attempt query parameter of 1–64 ASCII letters, digits, underscores, or hyphens; a single focus_history=1 is allowed with focus. Application sockets may offer catalog_epoch (the 32 lowercase hexadecimal digits of the server epoch) and catalog_rev (a nonnegative decimal integer) together, at most once each. With that offer they may add one catalog_key (the 16 lowercase hexadecimal digits of a catalog_key key_id). Malformed, duplicate or partial catalog offers and any catalog offer on the attention feed are rejected with HTTP 400, as are malformed or duplicate feed, focus, focus_history, or attempt values. After authentication, supplied attempt IDs are recorded for /_/api/websocket-attempt. Application sockets receive server_status first. Application clients using the frame gate open it only if protocol_fingerprint matches their own; on mismatch they block frame processing. Attention sockets start with attention_snapshot and disconnect on any inbound data. The browser app uses the server's build_id, when available, to decide whether to reload.";

@WireSemantics(protocolHandshakeRule)
@WireSemantics("On the application feed, server_status is followed by catalog_key, workspaces_list, unscoped task_types_list, agents_list, and either tasks_resume for an accepted catalog offer or the first tasks_list packet otherwise. The server invokes any announced focus replay before sending initial notices; replay frames follow ordinary history readiness and may arrive before or after the notices. The server then sends notices_list, scan_status if a scan is running, and agent_usage snapshots, before any deferred tasks_list packets. Broadcasts can interleave with these initial snapshots, and task_updated can introduce a tid before its catalog row arrives.")
@WireSemantics("A frame without type is a task envelope carrying event or unconfirmedUserEvent, with seq when sequenced.")
@WireSemantics("Browser requests are WsMessage objects whose type is a WsRequestType. If decoding the request frame or its nested payloads fails, the connection closes without a reply. Handlers validate user-entered content, such as JSON in the raw-event editor, and return the existing error reply on the same connection. A request targeting an importable task can receive an import-first error.")
@WireSemantics("After a config or task-type reload returns from installing its snapshots and publishing their load notices, the server reconciles each running task's saved model and effort. A live_model-only change uses task_catalog_updated. Status or stored details changes use task_updated. Identical catalog state sends no delta.")
@WireSemantics("A field typed string is never null. An unset required string is sent as an empty string. Raw agent JSON keeps its nulls.")
struct ProtocolRules {}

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
	@WireSemantics("Editable only while the task is not running; applies when the session next starts or resumes.")
	@JSONOptional Nullable!bool status_file;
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
	@WireSemantics("A missing task type inherits the native model and effort defaults.")
	string model_class = "";
	string model = "";
	string effort = "";
	bool supports_effort;
	bool read_only;
	bool status_file;
	@WireSemantics("When present, the task has no system prompt and cannot change its status file override.")
	@JSONOptional string status_file_refusal;
	bool allow_native_subagents;
	bool native_subagents_permitted;
	string unsandboxed_command_execution = "";
	bool isolate_filesystem;
	bool isolate_processes;
	bool isolate_environment;
	bool allow_privileged_overrides;
	string prompt_template = "";
	Nullable!string system_prompt_template;
	@WireSemantics("A task_settings reply can include the inherited model resolution error. The other defaults and explicit overrides remain usable.")
	@JSONOptional string error;
}

struct TaskTypeChangeChoice
{
	string[] options;
	@JSONOptional string refusal;
}

struct EntryPointEntry
{
	@WireSemantics(`Entry point name used as the UI display name. Workspace-scoped lists omit entries unavailable in that workspace.`)
	string name;
	@WireSemantics(`resolved type name`)
	string task_type;
	@WireSemantics(`from entry point`)
	string description;
	string default_agent;
	string[] allowed_agents;
	@JSONOptional string agent_error;
	@WireSemantics(`rendered for the effective default agent, or empty when the default is a pool`)
	string model_class;
	@WireSemantics(`Rendered model classes keyed by concrete agent name only. allowed_agents determines eligibility.`)
	@JSONOptional string[string] model_classes;
	@WireSemantics(`from task type`)
	bool read_only;
	@WireSemantics(`from task type`)
	@JSONOptional string icon;
	@WireSemantics("Settings defaults keyed by concrete agent name only.")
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
	@WireSemantics("A failed correlated create reports tid -1 (no task created), error and optional error_field. Draft writes can fail with draft_conflict, validation or already_returned. Seal refused by admission carries the action_refusals.send text. already_sent is reserved for an item with an outstanding or accepted write that has not been returned. A prompt answer can report Question is no longer active, Permission prompt is no longer active, Task does not exist, or the task's admission refusal. A resume reports no error if the user stopped it or if a task diagnostic or catalog error records the failed launch or privileged override refusal.")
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
	@WireSemantics(`For the system prompt, none means the task's type is absent from the catalog and no role override is set. A catalogued type without a role template still renders the master, with system_prompt_template set to null.`)
	TaskPromptPreview system_prompt;
	string first_message_template = "";
	Nullable!string system_prompt_template;
}

/// Convert a JSONExtras map to a JSONFragment wrapping it as a JSON object.
/// Returns JSONFragment.init (null) if the extras map is empty.
Fragment extrasToFragment(Fragment = JSONFragment, Extras = JSONExtras)(Extras extras)
{
	if (extras._data is null || extras._data.length == 0)
		return Fragment.init;
	return Fragment(toJson(extras._data));
}

// ── Agnostic protocol struct definitions ───────────────────────────────────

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
	@WireSemantics(`Unix time of the newest observation of this row's utilization, reset or status.`)
	long observed_at;
}

@WireSemantics("Plan-usage polling skips frozen agent sessions as polling sources.")
struct AgentUsageMessage
{
	string type = "agent_usage";
	string agent;
	@WireSemantics("The provider account label used to record this agent’s usage history. Defaults to its configured agent name. Multiple agents can share a label. On configuration reload, the server rebroadcasts the latest usage snapshot for an agent whose effective label changed.")
	string provider_account_label;
	long updated_at;
	AgentUsageRowMessage[] rows;
	@JSONOptional string error;
	@JSONOptional string credential_expires_at;
}

struct UsageHistoryRun
{
	long first;
	long last;
	@JSONOptional Nullable!double utilization;
	@JSONOptional Nullable!long resetsAt;
	@WireSemantics("A run is connected to its predecessor when the intervening silence is at most 3600 seconds. A gap stays disconnected through downsampling.")
	bool connectedToPrevious;
}

struct UsageHistoryPacePoint
{
	long t;
	@WireSemantics("Pace samples only timestamps in [from, to), at grid points from + i * step, run endpoints, and gap markers. Runs outside the range can determine holds and gaps. Pre-range episode observations can also establish the start of a shortened reset window. Between connected runs, hold the earlier run until the next run starts. For rows with a run or connected hold intersecting [from, to), and for consecutive disconnected runs with endpoints a = earlier.last and b = later.first, a null-value point lies in [max(a + 1, from), min(b - 1, to - 1)] when that interval contains an integer timestamp. If no grid point or run endpoint already lies there, add the null point at its lower bound. Pace is the held run's utilization divided by the elapsed fraction, (t - start) / (resetsAt - start), using the held run's stored reset. The start is resetsAt - periodSeconds except after a detected early reset that keeps the same reset time, when it is the last observation before the drop. The row's periodSeconds reports its latest metadata. Pace is null when elapsed is at most 0.05, t is at or after resetsAt, or any input is unknown.")
	@JSONOptional Nullable!double value;
}

struct UsageHistoryRow
{
	string id;
	string label;
	@JSONOptional Nullable!(string[]) models;
	@JSONOptional Nullable!long periodSeconds;
	@WireSemantics("Every known plan row for the requested account is returned. Its runs and pace are empty when neither a run nor a connected hold intersects [from, to). Runs overlapping the requested interval are clipped to its bounds. A connected pair may include the nearest predecessor or successor outside the interval with both original endpoints intact. Hold the predecessor until the successor starts and render only within the requested interval. A downsampled run uses the maximum utilization of its merged runs and holds that maximum until the next connected run starts. Held utilization is therefore approximate after downsampling. Pace always uses the unmerged runs.")
	UsageHistoryRun[] runs;
	UsageHistoryPacePoint[] pace;
}

enum UsageTokenKind : string
{
	input = "input",
	cacheRead = "cacheRead",
	cacheWrite = "cacheWrite",
	output = "output",
	reasoning = "reasoning",
}

struct UsageTokenSeries
{
	string model;
	UsageTokenKind kind;
	@WireSemantics("Values[i] sums live and imported stored five-minute buckets whose starts lie in [from + i * step, min(from + (i + 1) * step, to)).")
	long[] values;
}

struct UsageHistoryResponse
{
	@WireSemantics("Lists all provider account labels with stored plan or token history, regardless of origin and requested range. An unknown requested account has empty rows and tokens.")
	string[] accounts;
	string account;
	long from;
	long to;
	long step;
	UsageHistoryRow[] rows;
	UsageTokenSeries[] tokens;
}

enum UsageOrigin : string
{
	live = "live",
	imported = "imported",
	mixed = "mixed",
}

struct UsageCapacityTokens
{
	@WireSemantics("The model's usage key on the row's provider: the family for Claude, the model slug for Codex. A model without a key keeps its recorded name. Reasoning is part of output.")
	string model;
	long input, cacheRead, cacheWrite, output;
}

struct UsageCapacityBlock
{
	@WireSemantics("A block is the part of one span inside one local block of time. Blocks cut each span at local midnights and every 3 hours after each midnight, so two spans can give two blocks for the same hours. Rise is the reading held at the block's end minus the one held at its start, in percentage points. A span begins with its first reading, and every other cut holds the last reading at or before it, so a reading taken at a block's end counts for that block. Tokens counted at that instant belong to the next one. A block with neither rise nor tokens is omitted.")
	double rise;
	@WireSemantics("Recorded tokens whose five-minute bucket midpoint plus 450 seconds lies in the block, because plan readings trail tokens. A model-specific row counts only its own models. Sorted by model. Models with no tokens are omitted.")
	UsageCapacityTokens[] tokens;
}

struct UsageCapacityDay
{
	@WireSemantics("The local day in Unix seconds, from the first instant of its date to the first instant of the next, by the request's utcOffsets. The last day can end after to.")
	long start, end;
	@WireSemantics("The number of spans with time before to in this day, including those whose blocks here are all omitted. It drives the rounding error of the day's rise.")
	int pieces;
	@WireSemantics("For each increase between consecutive readings of a span that one of the day's blocks carries, the tokens per point since the earlier reading are compared with the row's median, weighted by points. Under a tenth of it is dry. A day is suspect when its dry increases are at least 2 points and over 25 percent of its increases. An increase belongs to the day of the block that carries it, so one whose later reading falls exactly at local midnight belongs to the day that ends there, and one at the first second of a span to the day of that second. A suspect day of an unscoped row, one without a model restriction, applies to every unscoped row of the account. A model-specific row has only its own suspect days: it neither receives another row's nor passes its own to other rows.")
	bool suspect;
	@WireSemantics("Origin of the plan runs and token buckets behind the day. Mixed means both live and imported data contribute.")
	UsageOrigin origin;
	UsageCapacityBlock[] blocks;
}

struct UsageCapacityRow
{
	string account, id, label;
	@WireSemantics("All recorded history up to to, oldest first, without a range limit. A span is a stretch of one reset episode whose readings are at most 3600 seconds apart, below 100 percent and not below the episode's earlier readings. A reset episode is skipped unless a matching token lies inside one of its spans before to. A token in a gap does not count. Days without a block are omitted.")
	UsageCapacityDay[] days;
}

@WireSemantics("The response to GET /_/api/usage-capacity?account=&row=&utcOffsets=, with each parameter exactly once. utcOffsets is a comma-separated list of unix:seconds entries with strictly increasing times. Each gives the offset from UTC, of magnitude below 86400 seconds, from that time on, and the first one also covers everything earlier. A missing or repeated account, row or utcOffsets, or a malformed utcOffsets, gives status 400. Other query keys are ignored. An account without that row gives 404. Stored readings carry rounding noise, so differences of up to 1e-6 percentage points count as equal: a reading that much below an earlier one of its episode is not a dip, one that close to 100 is at the cap, an increase that small is not counted by the suspect screen, a block without tokens whose rise is that small is omitted, a rise is never below zero, and the suspect thresholds of 2 points and 25 percent allow the same difference.")
struct UsageCapacityResponse
{
	@WireSemantics("The end of the last completed block. Readings after it and tokens at or after it are excluded, but later readings decide whether the span before it continues and how its last readings are classified, by the 30-minute confirmation of a drop. The evidence just before to can therefore still change until next.")
	long to;
	@WireSemantics("When the next block closes.")
	long next;
	UsageCapacityRow row;
	@WireSemantics("Every other row of the same provider, across all accounts, ordered by account and row ID. The row ID gives the provider: five_hour, seven_day* and model_scoped: rows are Claude, model: rows are Antigravity, and rows ending in :primary or :secondary are Codex. A row without evidence has no days.")
	UsageCapacityRow[] siblings;
}

enum TaskResourceKind : string
{
	whole_session = "whole_session",
	claude_subagent = "claude_subagent",
	claude_pre_undo = "claude_pre_undo",
	codex_thread = "codex_thread",
	@WireSemantics("A Copilot native subagent. The resource ID is its runtime agent ID; the tool-use ID is the invoking task call.")
	copilot_subagent = "copilot_subagent",
	agy_subagent = "agy_subagent",
	@WireSemantics("A native OpenCode child session. The resource ID is its OpenCode session ID.")
	opencode_session = "opencode_session",
}

@WireSemantics("Null means the action is currently available; otherwise the user-facing reason it is unavailable. Browser actions rejected by the shared admission gate receive the same text, except for Resume when the launch refusal is recorded in task history. MCP ask_target and command-specific configuration checks have their own refusals.")
@WireSemantics("A missing member and a null member both mean the action is admitted. Non-null members give the current task-wide refusal.")
struct TaskActionRefusals
{
	@JSONOptional Nullable!string send;
	@JSONOptional Nullable!string interrupt;
	@JSONOptional Nullable!string stop;
	@JSONOptional Nullable!string resume;
	@JSONOptional Nullable!string fork;
	@JSONOptional Nullable!string undo;
	@JSONOptional Nullable!string edit_message;
	@JSONOptional Nullable!string edit_raw_event;
	@JSONOptional Nullable!string unsend;
	@WireSemantics("Available for queued messages in a writable live Claude session that advertised Send now.")
	@JSONOptional Nullable!string send_now;
	@JSONOptional Nullable!string draft;
	@JSONOptional Nullable!string configure;
	@JSONOptional Nullable!string respond;
	@JSONOptional Nullable!string approve_retry;
	@JSONOptional Nullable!string manage;
	@JSONOptional Nullable!string promote;
	@JSONOptional Nullable!string ask_target;
	@WireSemantics("The file part of undo.")
	@JSONOptional Nullable!string file_revert;
	@JSONOptional Nullable!string background_tool_call;
	@WireSemantics("Archive is refused when the task or a descendant included in the archive plan has running work or an undelivered batch result.")
	@JSONOptional Nullable!string archive;
	@JSONOptional Nullable!string overrides;
	@WireSemantics("The current reason Pause is unavailable, or null when there is no refusal reason. Virtual resources direct Pause to their owner. A live agent requires a freezable scope.")
	@WireSemantics("A new Copilot session remains unavailable for Pause until its native ID is persisted.")
	@WireSemantics("A fresh Claude session remains unavailable for Pause until both control initialization and native init complete; a resumed Claude session becomes available after control initialization.")
	@WireSemantics("Queued pause availability updates publish after the queue or registry update completes unless a task snapshot already carried the new state.")
	@JSONOptional Nullable!string pause;
	@WireSemantics("MCP actions require a writable live session. An ending session can retain its last MCP snapshot.")
	@JSONOptional Nullable!string mcp_status, mcp_reconnect, mcp_toggle;
	@JSONOptional Nullable!string disk_cleanup;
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

@WireSemantics("The configuration path is sent even when disabled. Workspace, project path and files are populated only when enabled.")
struct ServerConfigEditorUi
{
	bool enabled;
	string config_path;
	string workspace;
	string project_path;
	string[] files;
}

struct ServerUi
{
	ServerUsageUi usage;
	ServerSidebarUi sidebar;
	ServerHistoryUi history;
	ServerPerformanceUi performance;
	@WireSemantics("Reports the resolved workspace and file names available to the configuration editor in Settings. Re-emitted after a successful reload.")
	ServerConfigEditorUi config_editor;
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
			return source.cydo_primary.json.length ? source.cydo_primary.json.idup : raw;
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
	@WireSemantics("A completed resource recheck reloads passive viewers. A queued history reply either establishes the replacement cut or sends its error before the reload.")
	history_lineage = "history_lineage",
	history_unavailable = "history_unavailable",
	undo = "undo",
}

@WireSemantics("A task reload invalidates the displayed history and prompts the client to request it again.")
struct TaskReloadMessage
{
	string type = "task_reload";
	int tid;
	TaskReloadReason reason;
	@JSONOptional string undo_anchor;
}

unittest
{
	import cydo.foundation.json : toJson;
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
	@WireSemantics(`Project display name.`)
	string name;
	@WireSemantics(`absolute path`)
	string path;
	@WireSemantics(`true = implied by tasks, not discovered`)
	@JSONName("virtual") bool virtual_;
	@WireSemantics(`false = directory no longer on disk (only meaningful when virtual_)`)
	bool exists;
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
	@WireSemantics(`per-workspace override, empty = use global`)
	string default_agent;
	@WireSemantics(`per-workspace override, empty = use global`)
	string default_task_type;
	WorkspaceDiscoveryState discovery;
}

struct WorkspacesListMessage
{
	string type = "workspaces_list";
	WorkspaceInfo[] workspaces;
}

// ── Content types ──────────────────────────────────────────────

@WireSemantics(`Content block in a message (assistant or user).`)
struct ContentBlock
{
	@WireSemantics(`Content blocks include "text", "tool_use", "thinking", and "image".`)
	string type;
	@WireSemantics(`text and thinking blocks`)
	@JSONOptional string text;
	@WireSemantics("A tool call ID.")
	@JSONOptional string id;
	@WireSemantics(`tool_use blocks`)
	@JSONOptional string name;
	@WireSemantics(`tool_use blocks (opaque)`)
	@JSONOptional JSONFragment input;
	@WireSemantics(`image blocks: base64-encoded image data`)
	@JSONOptional string data;
	@WireSemantics(`image blocks: MIME type (e.g., "image/png")`)
	@JSONOptional string media_type;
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

struct UsageInfo
{
	@WireSemantics("Number of input tokens.")
	int input_tokens;
	@WireSemantics("Number of output tokens.")
	int output_tokens;
}

@WireSemantics(`Per-model usage entry (used in the model_usage map).`)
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

enum McpServerState : string { connected = "connected", pending = "pending", failed = "failed",
	needs_auth = "needs_auth", disabled = "disabled", stopped = "stopped", unknown = "unknown" }

struct McpServerStatus
{
	string name;
	@WireSemantics("Normalized state. unknown when the agent reported no runtime state or a status CyDo does not recognize.")
	McpServerState state;
	@WireSemantics("The agent’s original status value. Absent when the agent reported no runtime status.")
	@JSONOptional string native_status;
	@JSONOptional string error;
	@WireSemantics("CyDo's own task-tool server. The backend refuses mcp_reconnect and mcp_toggle for it.")
	@JSONOptional bool reserved;
	@WireSemantics("Agent-reported origin of the registration, such as Claude's project, user or dynamic scope.")
	@JSONName("scope") @JSONOptional string scope_;
}

struct McpStatusSnapshot
{
	@WireSemantics("True for a live observation. When the producing session is released, the retained snapshot is pushed with live=false and all other fields preserved. The snapshot can remain live while End is in progress.")
	bool live;
	@WireSemantics("Milliseconds since the epoch of the last successful query, or zero when no query succeeded.")
	long observed_at;
	McpServerStatus[] servers;
	@WireSemantics("The latest published refresh failed with this text. Servers keep the previous rows. A query that settles after its session begins ending does not update this field.")
	@JSONOptional string error;
	@WireSemantics("Where Enable/Disable persists, in words. Absent when it lasts only for the agent session.")
	@JSONOptional string toggle_persistence;
	@WireSemantics("The verbatim native reply (or pages) that produced servers.")
	@TSType("unknown") JSONFragment source = JSONFragment("null");
}

@WireSemantics("Sent to task history subscribers when a current MCP query settles before its session begins ending, or when session release marks a retained live snapshot live=false without adding an error.")
struct TaskMcpStatusMessage
{
	string type = "task_mcp_status";
	int tid;
	McpStatusSnapshot snapshot;
}

struct DiskNixClosureView
{
	string store_path;
	long bytes;
	size_t link_count;
}

@WireSemantics("Apparent bytes as the disk cleanup gate counts them: inside a task-owned fork worktree, current size minus fork-base blob size; elsewhere full size. Signed: deleted tracked files count negatively. Paths are host paths.")
struct DiskUsageView
{
	long total_bytes;
	long task_bytes;
	long temporary_bytes;
	@WireSemantics("Null when the task has no live session: shared-temp entries are attributed to a run, so they are measured only while one runs.")
	Nullable!long shared_temporary_bytes;
	string task_dir;
	string temporary_dir;
	Nullable!string shared_tmp_dir;
	@WireSemantics("Categories whose root directory does not exist; they count as zero.")
	string[] absent;
	bool has_fork_worktree;
	size_t candidate_count;
	long candidate_bytes;
	size_t unmeasured_count;
	size_t closure_count;
	Nullable!DiskNixClosureView largest_closure;
	@WireSemantics("Unix milliseconds when the scan started.")
	long measured_at;
}

@WireSemantics("Sent only to the socket that sent request_disk_usage with this correlation_id. Exactly one of usage and error is non-null. This is a CyDo-side panel reading outside the task event stream; it never enters the conversation or reaches the model.")
struct TaskDiskUsageMessage
{
	string type = "task_disk_usage";
	int tid;
	string correlation_id;
	Nullable!DiskUsageView usage;
	Nullable!string error;
}

/// session/init
@WireSemantics("Published before session/metadata in a new conversation. Codex publishes its initial session/init and session/metadata pair before applying any live model change. When a resumed OpenCode session keeps a model omitted from its session response, the source includes the native history record. A model change during OpenCode resume uses the native switch record or the acknowledged request and status.")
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
	@WireSemantics(`The effective session agent's config key.`)
	@JSONOptional string agent_name;
	@JSONOptional string api_key_source;   // was apiKeySource
	@JSONOptional string fast_mode_state;
	@JSONOptional string[] skills;
	@JSONOptional McpServerStatus[] mcp_servers;
	@JSONOptional JSONFragment[] agents;
	@JSONOptional JSONFragment[] plugins;
	@JSONOptional JSONFragment extras;
}

/// session/metadata
@WireSemantics("In a new conversation, the driver publishes session/init before any session/metadata. A silent resume may publish metadata without a new init. Claude model-switch metadata uses the native control reply as its source and is deferred until after native init in a new conversation. A Claude default resume publishes the established model before accepting prompts. It cites the native settings reply for an already-matching model and the model switch reply for success. When the switch is refused, the source contains both the settings reply that identifies the kept model and the switch denial. Claude overload fallbacks are turn-scoped diagnostics and do not change the session model. Codex publishes live model metadata separately from its initial metadata. A model reported at turn admission cites the native reply, correlated user echo or turn start notification that admitted the turn. An attachment-default reset cites the attachment reply. An immediate explicit selection cites the requested selection because no native message establishes it at that point. Pi model-switch metadata and extension-originated selection metadata use the native state reply as source.")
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
	@WireSemantics(`Characters streamed for the compaction summary`)
	@JSONOptional Nullable!int compact_output_chars;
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
	@WireSemantics(`The agent-native identifier of the compaction record, when available.`)
	@JSONOptional string uuid;
	@JSONOptional CompactMetadata compact_metadata;
}

/// turn/result
@WireSemantics(`Why a turn ended, where the agent says more than success or failure.`)
enum TurnEndReason : string
{
	unspecified = "unspecified",
	completed = "completed",
	@WireSemantics("The turn was interrupted.")
	interrupted = "interrupted",
	@WireSemantics("stopped by a hook.")
	hook_stopped = "hook_stopped",
	@WireSemantics("A token limit was reached.")
	context_limit = "context_limit",
	@WireSemantics("the turn limit was reached.")
	max_turns = "max_turns",
	@WireSemantics("A permission check stopped the turn in auto mode.")
	auto_mode_stopped = "auto_mode_stopped",
}

@WireSemantics(`Tool invocation that remains pending when a turn ends.`)
struct DeferredToolUse
{
	@WireSemantics(`Identifier for the pending invocation.`)
	string id;
	@WireSemantics(`Name of the tool.`)
	string name;
	@WireSemantics(`Arguments supplied for the invocation.`)
	JSONFragment input;
}

@WireSemantics(`Configuration file that prevented an agent from starting.`)
struct InvalidConfigFile
{
	string path;
	bool is_global;
	bool backup_searched;
	@JSONOptional string backup_path;
}

@WireSemantics("Copilot history replay emits one turn result per completed run.")
struct TurnResultEvent
{
	string type = "turn/result";
	string subtype;
	bool is_error;
	@WireSemantics("The turn's output. Codex and Claude API errors report their failure reason in errors.")
	@JSONOptional string result;
	int num_turns;
	int duration_ms;
	@JSONOptional int duration_api_ms;
	@WireSemantics(`Agent-reported cost in US dollars, when included.`)
	@JSONOptional double total_cost_usd;
	UsageInfo usage;
	@JSONOptional ModelUsageInfo[string] model_usage;
	@JSONOptional JSONFragment[] permission_denials;
	@JSONOptional string stop_reason;
	@JSONOptional string[] errors;
	@JSONOptional TurnEndReason end_reason;
	@WireSemantics(`Typed category of the API error that ended the turn.`)
	@JSONOptional string api_error;
	@WireSemantics(`Error type reported by the API response.`)
	@JSONOptional string api_error_type;
	@WireSemantics(`Detail code reported by the API response.`)
	@JSONOptional string api_error_code;
	@WireSemantics(`Tool invocation on which the turn paused.`)
	@JSONOptional Nullable!DeferredToolUse deferred_tool_use;
	@WireSemantics(`Category of the failure that prevented the agent from starting.`)
	@JSONOptional string startup_failure_reason;
	@WireSemantics(`Invalid configuration file associated with the startup failure.`)
	@JSONOptional Nullable!InvalidConfigFile invalid_config_file;
	@WireSemantics(`Credential expiry reported by the agent, when available.`)
	@JSONOptional string credential_expires_at;
	@JSONOptional JSONFragment extras;
}

/// session/summary
struct SessionSummaryEvent
{
	string type = "session/summary";
	string summary;
}

@WireSemantics(`session/context_usage — the agent's native measurement of how much
of the model's context window the conversation occupies. Each event replaces the
previous one. An event without used_tokens or context_window means the occupancy is
currently unknown. Live only: history replayed from session files never contains it.`)
struct SessionContextUsageEvent
{
	string type = "session/context_usage";
	@JSONOptional Nullable!int used_tokens;
	@WireSemantics(`Positive when present.`)
	@JSONOptional Nullable!int context_window;
	@WireSemantics(`Token count at which the agent compacts automatically, present only when the agent reports it and automatic compaction is enabled.`)
	@JSONOptional Nullable!int auto_compact_tokens;
}

@WireSemantics(`agent/dialog_source — the agent asked for a form or url dialog (open true)
or confirmed its end (open false). It renders nothing and attaches to no
message. The raw source of the open event is the native request, offered in dev
mode as View source on the dialog while it is pending.`)
struct AgentDialogSourceEvent
{
	string type = "agent/dialog_source";
	string dialog_id;
	bool open;
}

@WireSemantics(`session/cost — the session's running total cost, as the agent last
recorded it.`)
struct SessionCostEvent
{
	string type = "session/cost";
	@JSONOptional double total_cost_usd;
}

@WireSemantics(`Rate limit information.`)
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
@WireSemantics("A Copilot native spawn records the executing agent on the invoking tool row. Background spawns are marked as already backgrounded.")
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

@WireSemantics(`A patch to the task's state. Omitted patch fields leave the previous values unchanged.`)
struct TaskUpdatedEvent
{
	string type = "task/updated";
	string task_id;
	@JSONOptional string run_id;
	@WireSemantics(`Status values include pending, running, completed, failed, killed, and paused.`)
	@JSONOptional string status;
	@JSONOptional string error;
	@WireSemantics(`Set when the CLI moved the task to the background. Copilot projects explicit promotion from the durable invoking tool result before the result rows.`)
	@JSONOptional bool is_backgrounded;
	@JSONOptional JSONFragment extras;
}

/// task/notification
@WireSemantics("Copilot native subagent completion, failure and cancellation settle the invoking tool card in live and replayed history.")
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

@WireSemantics(`Payload of a control/response event.`)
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

@WireSemantics("Task diagnostic from CyDo or a driver. A diagnostic that native history cannot reproduce is replayed after a history reload only while no later prompt or agent output follows it. Pi emits an error diagnostic before ending the session when a user extension rewrites a CyDo message, queues a user message during a run, replaces the session, or navigates the session tree.")
struct TaskDiagnosticEvent
{
	string type = "cydo/task_diagnostic";
	TaskDiagnosticSeverity severity;
	string subject;
	@WireSemantics("A returned message has no detail here when a launch diagnostic, catalog error, or image_input_unavailable explains the failure.")
	string body;
}

struct AgentNoticeEvent
{
	string type = "agent/notice";
	@WireSemantics(`transcript row uuid (Claude informational notice)`)
	@JSONOptional string uuid;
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

@WireSemantics(`The message or tool call that owns a transcript context record.`)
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

@WireSemantics(`A transcript context record.`)
struct AgentContextEvent
{
	string type = "agent/context";
	string uuid;
	string category;
	ContextRecordKind kind;
	@WireSemantics(`rendered[].content strings and text-block texts in transcript order`)
	@JSONOptional string[] model_text;
	ContextOwner owner;
	@WireSemantics(`native id of the message anchoring the setup box`)
	@JSONOptional string setup_anchor;
}

struct CommandOutputEvent
{
	string type = "agent/command_output";
	@WireSemantics(`transcript row uuid (Claude)`)
	@JSONOptional string uuid;
	string text;
}

@WireSemantics(`The agent withdrew earlier messages. The notice describes the reason.`)
struct TurnRetractedEvent
{
	string type = "turn/retracted";
	@WireSemantics(`the withdrawn messages' native uuids`)
	string[] uuids;
	TaskDiagnosticEvent notice;
}

enum HistoryBoundaryKind
{
	user,
	provisional_user,
	agent_turn,
}

struct HistoryBoundary
{
	@WireSemantics("Copilot history boundaries identify events in the persisted SDK stream. Antigravity uses before:<step> for user messages and through:<step> for terminal assistant rows.")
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

enum QuestionEvent : string
{
	@WireSemantics("The Ask or Request tool call in the asking task.")
	question_sent = "question_sent",
	@WireSemantics("The question message, reminder, or incoming carrier event in the answering task.")
	question_received = "question_received",
	@WireSemantics("The Answer tool call in the answering task.")
	answer_sent = "answer_sent",
	@WireSemantics("The answer message or incoming carrier event in the asking task.")
	answer_received = "answer_received",
}

struct QuestionEventRef
{
	@JSONRequired int qid;
	@JSONRequired QuestionEvent event;
}

@WireSemantics("A user row with a non-empty metadata list is a CyDo-framed delivery.")
struct CydoMeta
{
	string label;
	@JSONOptional string[string] vars;
	@JSONOptional string bodyVar;
	@WireSemantics("Conversation undo restores only a captured body variable from a framed row with exactly one metadata entry and a plain-text body (bodyMarkdown false). Bundled deliveries and other framed rows restore nothing.")
	@JSONOptional bool bodyMarkdown;
	@JSONOptional CydoMetaSeverity severity;
	@WireSemantics("Framed text of this system message. Present only when the user message carries more than one.")
	@JSONOptional string text;
	@WireSemantics("The task the message comes from: the asker of a question, the parent asking a follow-up, the answerer of an answer, or the sub-task waiting for an answer. Rendered immediately after label.")
	@JSONOptional int tid;
	@WireSemantics("The event in tid that this question, follow-up, reminder, or answer message comes from.")
	@JSONOptional Nullable!QuestionEventRef source_event;
}

static assert(isOwnedJson!CydoMeta);

@WireSemantics("Introduces a content item.")
@WireSemantics("Copilot MCP tool starts identify the server from mcpServerName and the tool from mcpToolName when supplied.")
@WireSemantics("Antigravity unwraps valid call_mcp_tool calls into the target MCP tool's name, tool_server, tool_source, and Arguments input; malformed calls remain raw call_mcp_tool.")
@WireSemantics("Antigravity can emit a mid-turn user_message item without correlation_id for user text CyDo did not send.")
struct ItemStartedEvent
{
	string type = "item/started";
	string item_id;
	@WireSemantics(`Common kinds include "text", "thinking", "tool_use", and "user_message".`)
	string item_type;
	@WireSemantics(`Tool name for a tool_use item.`)
	@JSONOptional string name;
	@WireSemantics(`MCP server name (e.g. "cydo", "github"). Omitted for built-in tools.`)
	@JSONOptional string tool_server;
	@WireSemantics(`"mcp" for MCP tools. Omitted for built-in tools.`)
	@JSONOptional string tool_source;
	@WireSemantics(`initial input for tool_use`)
	@JSONOptional JSONFragment input;
	@WireSemantics(`initial text for text/thinking or user_message`)
	@JSONOptional string text;
	@WireSemantics(`Structured user-message blocks, including text and images.`)
	@JSONOptional ContentBlock[] content;
	@JSONOptional bool is_replay;
	@JSONOptional bool is_synthetic;
	@JSONOptional LocalCommandRecovery local_command_recovery;
	@WireSemantics("Copilot correction messages arrive as meta user items. Pi custom messages with display: true arrive as meta user_message items labelled with meta_kinds set to [customType]; Pi extension-originated user messages arrive as uncorrelated user_message items without correlation_id or native_submission_uuid.")
	@JSONOptional bool is_meta;
	@JSONOptional string[] meta_kinds;
	@JSONOptional bool is_steering;
	@JSONOptional bool pending;
	@WireSemantics(`On a root assistant item start, uuid is the native message identity of the row it opens. That row's turn/stop carries the same uuid. Claude history replay sets it only on the first visible item of a reentered message's segment.`)
	@JSONOptional string uuid;
	@WireSemantics(`Native submission identity for matching a user echo to an earlier submission or receipt.`)
	@JSONOptional string native_submission_uuid;
	@WireSemantics(`Agent-provided nonhuman origin kind for a user message. OpenCode emits "parent_agent" for a user row written by the parent agent into a native child session.`)
	@JSONOptional string native_origin;
	@JSONOptional HistoryBoundary history_boundary;
	@JSONOptional bool native_uuid_ambiguous;
	@JSONOptional bool isCompactSummary;
	@JSONOptional string parent_tool_use_id;
	@JSONOptional bool is_sidechain;
	@JSONOptional string correlation_id;
	@WireSemantics(`The outbox item ID that produced this user row. Older history can carry a legacy browser submission ID.`)
	@JSONOptional string browser_nonce;
	@JSONOptional JSONFragment extras;
	@WireSemantics("CyDo system-message metadata: one entry per CyDo system message in the user message, in text order. Several entries occur only when CyDo delivers queued task events together; each entry then carries text.")
	@JSONOptional CydoMeta[] meta;
}

@WireSemantics(`Incremental content for the item identified by item_id.`)
@WireSemantics(`Stored streaming fragments coalesce for replay only when consecutive deltas have the same item_id and delta_type.`)
struct ItemDeltaEvent
{
	string type = "item/delta";
	string item_id;
	@WireSemantics(`Common kinds include "text_delta", "thinking_delta", "input_json_delta", "output_delta", and "stdin_delta".`)
	string delta_type;
	string content;
}

@WireSemantics(`Marks a content item as completed.`)
@WireSemantics("Copilot tool completion can follow its assistant row stop and still addresses the original tool. A tool left unfinished at run or session end emits an error completion followed by an error result with empty content.")
@WireSemantics("Antigravity background tool completion can arrive after the originating turn ended, including while the session is idle, and still addresses the original tool.")
struct ItemCompletedEvent
{
	string type = "item/completed";
	string item_id;
	@JSONOptional string text;
	@JSONOptional JSONFragment input;
	@JSONOptional string output;
	@WireSemantics("Antigravity run_command marks non-zero exit codes as errors.")
	@JSONOptional bool is_error;
	@WireSemantics(`Marks a thinking item as progress prose for the user.`)
	@JSONOptional bool is_narration;
	@JSONOptional JSONFragment extras;
}

@WireSemantics(`Discards a provisional block from a root streaming row. An abandonment can follow item/completed.`)
struct ItemAbandonedEvent
{
	string type = "item/abandoned";
	string item_id;
}

@WireSemantics(`Result of a tool call.`)
@WireSemantics("A tool_use item settles only with its item/result. Its item/completed marks the input final and can precede execution.")
@WireSemantics("Antigravity background tool results can arrive after the originating turn ended, including while the session is idle.")
struct ItemResultEvent
{
	string type = "item/result";
	string item_id;
	@WireSemantics(`Tool-result JSON, which can include a string, a content-block array, or an object. Antigravity run_command strips its exit-code, duration, and legacy timestamp wrapper and normalizes CRLF to LF.`)
	JSONFragment content;
	@WireSemantics("Antigravity run_command sets is_error when exitCode is non-zero.")
	@WireSemantics(`OpenCode native shell results with metadata status "completed" set is_error on non-zero exit, signal, timeout, or kill.`)
	@JSONOptional bool is_error;
	@WireSemantics(`Opaque tool result metadata. Antigravity run_command reports structured {"exitCode": N} only when the native result or recognized text wrapper yields an exit code. Claude WaitUntil history repair preserves structured armed acknowledgement metadata.`)
	@JSONOptional JSONFragment tool_result;
	@JSONOptional JSONFragment extras;
}

@WireSemantics(`Who refused a tool call without asking anyone.`)
enum ItemDenier : string
{
	@WireSemantics(`The auto mode classifier denied the call.`)
	classifier = "classifier",
	@WireSemantics(`a deny rule in the agent's own settings`)
	settingsRule = "settingsRule",
	@WireSemantics(`a call needing approval where none can be asked for`)
	backgroundAgent = "backgroundAgent",
}

@WireSemantics(`item/denied — the agent refused a tool_use item on its own, without a
permission prompt.`)
struct ItemDeniedEvent
{
	string type = "item/denied";
	string item_id;
	ItemDenier by;
	@WireSemantics(`the agent's own wording, when it gives one`)
	@JSONOptional string reason;
}

@WireSemantics(`Where the permission decision for a tool call stands between the agent
and CyDo.`)
enum ItemPermissionStage : string
{
	@WireSemantics(`the agent awaits CyDo's decision`)
	asked = "asked",
	@WireSemantics(`CyDo has determined its response to the permission request.`)
	answered = "answered",
	@WireSemantics(`The permission response was sent.`)
	accepted = "accepted",
	@WireSemantics(`the agent stopped awaiting the decision`)
	withdrawn = "withdrawn",
}

@WireSemantics(`item/permission — the permission decision for a tool_use item advanced.`)
struct ItemPermissionEvent
{
	string type = "item/permission";
	string item_id;
	ItemPermissionStage stage;
}

@WireSemantics("Updates the disposition of a user message previously shown as pending.")
@WireSemantics("A durable Copilot child cancellation or failure cancels its accepted submissions that never echoed.")
@WireSemantics("Claude: cancelled also when the CLI completes a browser submission it never admitted (no echo or transcript row). The backend then returns the text to the composer with draft_updated op return.")
struct UserMessageConsumedEvent
{
	string type = "user_message/consumed";
	@WireSemantics(`identity of the user message being upgraded`)
	string uuid;
	@WireSemantics(`"steering" is a mid-turn injection, "turn_start" is a turn opener, "removed" stays visible as undelivered, and "cancelled" removes the pending row.`)
	string consumed_as;
	@WireSemantics(`Correlation ID of the send, when the backend can link it.`)
	@JSONOptional string correlation_id;
	@WireSemantics("The native identity of the consumption echo, when available. History can match the row by its original UUID or by this alias.")
	@JSONOptional string native_uuid;
	@WireSemantics(`Agent-provided nonhuman origin kind for the consumed user message, with the same values as ItemStartedEvent.native_origin.`)
	@JSONOptional string native_origin;
}

@WireSemantics(`Typed origin discovered after an in-place steering confirmation.`)
struct UserMessageOriginEvent
{
	string type = "user_message/origin";
	string uuid;
	string native_uuid;
	@WireSemantics(`Agent-provided nonhuman origin kind for the confirmed user message, with the same values as ItemStartedEvent.native_origin.`)
	string native_origin;
}

@WireSemantics(`Ends an assistant output segment. turn/result reports the turn outcome.`)
struct TurnStopEvent
{
	string type = "turn/stop";
	@JSONOptional string model;
	@JSONOptional UsageInfo usage;
	@JSONOptional string parent_tool_use_id;
	@JSONOptional bool is_sidechain;
	@WireSemantics(`Claude uses the API message id for this stop identity.`)
	@JSONOptional string uuid;
	@WireSemantics(`Claude live stops carry the exclusive upper bound on persisted
indexes, compared with the last index covered by the persisted rows.
For streams, blocks started are capped by abandoned_blocks.from_block_index.
Zero publishes no live boundary.`)
	@JSONOptional int api_block_count = -1;
	@JSONOptional HistoryBoundary history_boundary;
	@WireSemantics("Marks the stop that ends an Antigravity root turn, whether or not a fork boundary is offered. Undo previews count this stop.")
	@JSONOptional bool ends_root_turn;
	@JSONOptional JSONFragment extras;
}

@WireSemantics(`Turn-level metadata update from assistant events.`)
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

/// Shell command input translated from Codex items.
@WireSemantics("Codex command items and approval prompts carry the command text only.")
struct CommandInput
{
	string command;
}

struct CollabAgentInput
{
	@JSONOptional string prompt;
	string[] receiverThreadIds;
	@JSONOptional string model;
	@JSONOptional string reasoningEffort;
}

struct SubAgentActivityInput
{
	string kind;
	string agentThreadId;
	string agentPath;
}

@WireSemantics("The agent emitted data CyDo could not translate.")
struct AgentUnrecognizedEvent
{
	string type = "agent/unrecognized";
	@WireSemantics(`e.g. "unknown event type: foo", "unknown method: bar/baz", "non-JSON output"`)
	string reason;
}

string makeUnrecognizedEvent(string reason)
{
	AgentUnrecognizedEvent ev;
	ev.reason = reason;
	return toJson(ev);
}

@WireSemantics(`One child task created for a cydo:Task call.`)
struct ItemEnrichmentSpawnedChild
{
	@WireSemantics(`0-based index within the call's tasks[] array`)
	int spec_index;
	int child_tid;
}

@WireSemantics(`A Task batch whose results the waiting task has not received.`)
struct WaitingBatch
{
	@WireSemantics(`Task ID of the first child originally launched in the batch.`)
	ulong batch_id;
	@WireSemantics(`children without a recorded result, in request order`)
	int[] running;
	@WireSemantics(`children whose result is recorded`)
	int finished;
}

@WireSemantics(`A question the waiting task asked that has no answer yet.`)
struct WaitingQuestion
{
	int qid;
	int target_tid;
}

@WireSemantics(`A snapshot of what the task is waiting on, shared by its blocked calls.`)
struct CarrierWait
{
	@WireSemantics("Incomplete batches in creation order.")
	WaitingBatch[] batches;
	@WireSemantics(`open questions, by qid`)
	WaitingQuestion[] questions;
}

enum ConditionCheckOutcome : string
{
	met = "met",
	unmet = "unmet",
	error = "error",
}

@WireSemantics(`The latest finished WaitUntil check.`)
struct ConditionCheck
{
	ConditionCheckOutcome outcome;
	long finished_at;
	@WireSemantics(`Exit code, or -1 when the probe was killed by a signal, timed out or failed to launch.`)
	int exit_code;
	@JSONOptional string signal;
	@JSONOptional bool timed_out;
	@WireSemantics(`Launch failure message; empty when the probe ran.`)
	@JSONOptional string launch_error;
	@WireSemantics(`The last wait_until.max_output_bytes of combined stdout and stderr, made valid UTF-8.`)
	string output;
	@JSONOptional bool truncated;
}

static assert(isOwnedJson!ConditionCheck);


@WireSemantics(`A sleeping task's condition wait. Present only while status is sleeping.`)
struct ConditionWaitView
{
	string description;
	string command;
	long interval_seconds;
	long started_at;
	@JSONOptional Nullable!long deadline_at;
	@JSONOptional Nullable!long last_check_at;
	@WireSemantics(`When the next scheduled check starts; null while paused, checking, or waking. A blocking command starts at once, and after a check after interval_seconds.`)
	@JSONOptional Nullable!long next_check_at;
	@WireSemantics(`The command waits by itself. It has no per-check timeout and Check now restarts it.`)
	bool blocking;
	@WireSemantics(`When the running check or blocking command started; null when none runs.`)
	@JSONOptional Nullable!long checking_since;
	long check_count;
	long consecutive_errors;
	@JSONOptional Nullable!ConditionCheck last_check;
}

@WireSemantics("Latest task-level CyDo wait. An empty wait clears the displayed row.")
struct CydoTaskWaitingEvent
{
	string type = "cydo/task_waiting";
	CarrierWait waiting;
}

@WireSemantics(`CyDo metadata for an agent tool call, identified by its tool-call ID.`)
struct CydoItemEnrichedEvent
{
	string type = "cydo/item_enriched";
	string item_id;
	@WireSemantics(`The task addressed by an implicit Ask, Answer, or Request.`)
	@JSONOptional int target_tid;
	@WireSemantics(`A child created by a cydo:Task call.`)
	@JSONOptional ItemEnrichmentSpawnedChild spawned_child;
	@WireSemantics(`Current wait snapshot for the task.`)
	@JSONOptional Nullable!CarrierWait waiting;
	@WireSemantics("The question an Ask or Request call created.")
	@JSONOptional int qid;
}

/// Parse an ISO 8601 timestamp with whole seconds or one to nine fractional digits,
/// followed by Z or a numeric ±hh:mm offset. Offsets are applied to the instant.
/// Fractions are truncated to 100 ns. Throws on malformed input.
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
	size_t zoneStart = 19;
	long fraction;
	if (s[zoneStart] == '.')
	{
		auto digitsStart = ++zoneStart;
		while (zoneStart < s.length && isDigit(s[zoneStart]))
		{
			if (zoneStart - digitsStart < 7)
				fraction = fraction * 10 + (s[zoneStart] - '0');
			++zoneStart;
		}
		auto digits = zoneStart - digitsStart;
		enforce(digits >= 1 && digits <= 9, "Invalid ISO 8601 timestamp: " ~ s);
		for (; digits < 7; ++digits)
			fraction *= 10;
	}

	auto zone = s[zoneStart .. $];
	bool utc = zone == "Z";
	if (!utc)
		enforce(zone.length == 6 && (zone[0] == '+' || zone[0] == '-')
			&& matches(zone[1 .. $], "DD:DD") && zone[4] <= '5',
			"Invalid ISO 8601 timestamp: " ~ s);

	auto whole = zoneStart == 19 ? s : s[0 .. 19] ~ zone;
	auto instant = utc
		? parseTime!(`Y-m-d\TH:i:s\Z`)(whole, UTC())
		: parseTime!(`Y-m-d\TH:i:sP`)(whole, UTC());
	return AbsTime(instant.stdTime + fraction);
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
	string turnUsageModel; // internal usage attribution, never sent on the wire
	/// No native history reproduces this event, so the task keeps it across history
	/// reloads until the conversation moves past it. Never sent on the wire.
	bool retainAcrossReload;
	bool toolStartRequiresAdmission; // internal observation, never sent on the wire
	/// On a turn/result whose agent knows it: the boundary at the end of the
	/// turn, which belongs on the turn's last turn/stop. Never sent on the wire.
	HistoryBoundary turnBoundary;
	/// On user_message/consumed: the boundary for the earlier confirmed user row.
	/// Never sent on the wire.
	HistoryBoundary userBoundary;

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


static assert(isOwnedJson!TranslatedEvent);

/// Replay counterpart of the pipeline's attachTurnBoundary: moves a turn/result's
/// turnBoundary onto the turn's last main-chain turn/stop, or drops it when the
/// turn has none.
void stampTurnBoundary(ref TranslatedEvent[] rows)
{
	if (!rows.length || !rows[$ - 1].turnBoundary.anchor.length)
		return;
	auto boundary = rows[$ - 1].turnBoundary;
	rows[$ - 1].turnBoundary = HistoryBoundary.init;
	foreach_reverse (ref row; rows[0 .. $ - 1])
	{
		auto head = translatedEventHead(row.translated);
		if (head.type == "turn/result")
			return;
		if (head.type != "turn/stop")
			continue;
		auto stop = translatedEventAs!TurnStopEvent(row.translated);
		if (stop.is_sidechain || stop.parent_tool_use_id.length)
			continue;
		assert(stop.uuid.length);
		stop.history_boundary = boundary;
		row.translated = toJson(stop);
		return;
	}
}


// ── Envelope structs ───────────────────────────────────────────────────────

@WireSemantics(`The process epoch, generation, applied row count, and last applied delta cursor identify the client checkpoint. A mismatch falls back to a full replay. A history request cannot combine a checkpoint and start_before.`)
struct ResumePoint
{
	string epoch;
	ulong generation;
	int length;
	@JSONOptional Nullable!ulong cursor;
	@WireSemantics("Start of the retained history window. Requests with a start outside [0, length] are rejected.")
	int window_start;
}

@WireSemantics(`Request the history of an existing task. The workspace is empty for an unscoped task view.`)
struct RequestHistory
{
	string type = "request_history";
	int tid = -1;
	@JSONOptional string workspace;
	@JSONOptional int max_events;
	@JSONOptional int start_before;
	@JSONOptional Nullable!ResumePoint resume;
}

struct UnsubscribeHistory
{
	string type = "unsubscribe_history";
	int tid;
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

@WireSemantics("seen is true when an application WebSocket upgrade carrying this attempt passed authentication on this server process recently (the server keeps a short bounded record).")
struct WebSocketAttemptStatus
{
	bool seen;
}

enum WsRequestType : string
{
	@WireSemantics("Missing required fields (correlation_id) close the connection. A well-formed request returns one task_disk_usage to the sender, including on refusal. Scans coalesce per task; the reply reflects a scan started at or after the request. Refused with an error reply for virtual resource tasks and unaccepted drafts.")
	request_disk_usage = "request_disk_usage",
	@WireSemantics("Missing required fields (correlation_id) close the connection. A well-formed request returns one task_write_result after the session accepts the message, or with the refusal or failure. An admission refusal matches action_refusals.disk_cleanup. Scans the task, then sends a system message on a turn that preserves the task’s result, waking the task if needed. Does not mark the automatic gate as nagged.")
	@WireSemantics("The cleanup turn can wait for another writer to release the worktree. Its correlated result follows admission and submission, or reports cancellation.")
	request_disk_cleanup = "request_disk_cleanup",
	@WireSemantics("Missing required fields (correlation_id) close the connection. A well-formed request returns one task_write_result, including on refusal. A settled query publishes task_mcp_status only if its reply is current and its session has not begun ending. A query that settles during or after End still returns its correlated result to the requester.")
	request_mcp_status = "request_mcp_status",
	@WireSemantics("Missing required fields (correlation_id and mcp_server) close the connection. A well-formed request returns one task_write_result, including on refusal. Refuses CyDo's reserved server. A settled driver action triggers a refresh if its session is still current and has not begun ending. The refresh can publish task_mcp_status under the same conditions as request_mcp_status. After End begins, the action settlement only acknowledges the requester.")
	mcp_reconnect = "mcp_reconnect",
	@WireSemantics("Missing required fields (correlation_id, mcp_server and enabled) close the connection. A well-formed request returns one task_write_result, including on refusal. Refuses CyDo's reserved server. A settled driver action triggers a refresh if its session is still current and has not begun ending. The refresh can publish task_mcp_status under the same conditions as request_mcp_status. After End begins, the action settlement only acknowledges the requester.")
	mcp_toggle = "mcp_toggle",
	@WireSemantics("The requested entry point must be available in the requested workspace.")
	create_task = "create_task",

	@WireSemantics("For a well-formed request targeting an existing task, task_details precedes task_history_start or task_history_resume, or the request_history error.")
	request_history = "request_history",
	locate_question_event = "locate_question_event",
	@WireSemantics(`Ends this socket's live delivery for the task after its earlier
 request_history replies for that task. Frames already sent still arrive.
 It is ignored if the socket holds no active subscription. A later
 request_history on the same socket can resume from the client's checkpoint.`)
	unsubscribe_history = "unsubscribe_history",
	@WireSemantics("A resume request with correlation_id receives one task_write_result. Success follows startup readiness of the joined or newly launched session and the task_updated or row-only task_catalog_updated frame publishing the started state when it changes. A requested End, Kill or Undo that cancelled startup returns no error and the task snapshot shows the resulting state. Other refusals and startup failures return an error unless a task diagnostic or catalog error records the failed launch.")
	@WireSemantics("While a workflow task is waiting to send its first prompt, this request is refused with This task hasn't started yet.")
	resume = "resume",
	@WireSemantics("Runs the sleeping task's WaitUntil check now. Refused with error when the task is not sleeping, is paused, is already waking, or a check of a non-blocking wait is already running. A running blocking command is killed and started again. Exit 0 wakes the task.")
	check_condition_wait = "check_condition_wait",
	@WireSemantics("Pauses the task and holds live agent output and the transport ending and exit callbacks. Cancels scheduled and running WaitUntil checks and blocking commands. Reaping a paused worker can still publish an informational cydo/task_diagnostic immediately.")
	@WireSemantics("A queued admission for a paused task with no mapped session keeps its place. A task whose End checks are queued still refuses Pause with Task is ending.")
	pause = "pause",
	@WireSemantics("Clears pause, reschedules sleeping WaitUntil checks, resumes interrupted recovery when applicable, and releases held output before the held ending and exit callbacks.")
	@WireSemantics("For pause and unpause, an unchanged state is silent and a refusal sends error. A state change publishes task_updated or row-only task_catalog_updated for the task and its virtual resources and schedules history_operations updates for their active subscribers.")
	@WireSemantics("Unpause makes the task eligible for its queued admission in its original position.")
	unpause = "unpause",
	@WireSemantics("Interrupt of a running Copilot subagent cancels that subagent permanently.")
	@WireSemantics("Interrupt denies pending and late-arriving covered native permissions from the interrupted turn until that turn or its session ends. A tool already allowed can settle normally.")
	interrupt = "interrupt",
	@WireSemantics("A successful withdrawal sends user_message/consumed with consumed_as cancelled and the submission correlation_id. A refusal sends a directed error with operation unsend_message and the same correlation_id. Task reload or deletion cancels a withdrawal tied to the previous history.")
	unsend_message = "unsend_message",
	@WireSemantics("A missing correlation_id closes the connection. Requires item_id (a native-queued submission's outbox item ID). Replies with one task_write_result: success when the agent accepted it, success with notice when nothing was waiting, error otherwise. Success is an acknowledgment only; delivery and turn end arrive through the task's events.")
	@WireSemantics("While a workflow task is waiting to send its first prompt, this request is refused with This task hasn't started yet.")
	send_now = "send_now",
	@WireSemantics("Uses tool_use_id to target a blocked correlated CyDo call or a native foreground tool call. A matching live CyDo call takes precedence. For a Copilot task call, the running sync subagent moves to the background and the owner can continue.")
	background_tool_call = "background_tool_call",
	@WireSemantics("For Codex, Compact leaves any task-mode reminder pending for steering into the next turn started by another submission.")
	@WireSemantics("A Copilot owner cannot compact while a native subagent may be running.")
	compact_task = "compact_task",
	@WireSemantics("An admitted End cancels queued user wakes from Resume and returns items sealed before the first return claim for that session, after any outstanding write settles. Later stop requests do not move the cutoff. Plain End allows a claimed turn to reach its result before closing.")
	@WireSemantics("End on an idle Copilot subagent cancels that subagent permanently without closing the owner session.")
	@WireSemantics("End requests graceful completion. Repeating End before closing starts escalates to End now. Once the session is ending, another request returns the published stop refusal without returning queued messages.")
	@WireSemantics("End can wait for another writer before checking outputs. A new user message can start while those checks are queued. End stays requested and checks again after the new turn. Once the scan starts, a later message waits for confirmed exit and starts a user turn in a successor session. End now skips queued checks.")
	close_stdin = "close_stdin",
	@WireSemantics("Kill remains available on a task with its own pause flag set. If a scope signal is required, it precedes clearing pause and claiming the outbox return. A refused signal sends error and leaves the session and its queued input available.")
	@WireSemantics("Task-scope Kill can cancel a pending user wake from the current subtree-Kill generation when there is no process to signal. Cancelling only a wake preserves the task status and prior session exit classification.")
	@WireSemantics("On an unmapped native task, task-scope Kill returns pending seals even if no process is available and the command replies with an error.")
	@WireSemantics("Kill is available for tasks with queued work and cancels that work. Killing a finished task with queued mail fails the questions it still owes.")
	kill = "kill",
	dismiss_attention = "dismiss_attention",
	@WireSemantics("A Copilot owner cannot fork while a native subagent may be running.")
	fork_task = "fork_task",
	@WireSemantics(`Set dry_run to preview. A scope-checked confirmation must echo a nonempty preview scope as expected_scope.`)
	@WireSemantics("Files-only Undo uses file_revert admission. Undoing the conversation and files checks undo first, then file_revert. Each refusal returns its action_refusals text. With correlation_id, the error echoes it and the operation is undo_preview or undo, respectively.")
	@WireSemantics("Copilot conversation undo requires a bound preview and a matching expected_scope. A successful undo on a stopped Copilot task publishes the reload before waking the task. Kill of the private undo owner preserves a confirmed reload and suppresses the wake.")
	@WireSemantics("A Copilot owner refuses Undo preview and confirmation while a native subagent may be running.")
	@WireSemantics("A successful Copilot owner Undo invalidates the history of every Copilot subagent resource of that owner.")
	undo_task = "undo_task",
	edit_message = "edit_message",
	edit_raw_event = "edit_raw_event",
	@WireSemantics("Content must be the string true or false.")
	@WireSemantics("Archiving cancels work queued for the task.")
	set_archived = "set_archived",
	@WireSemantics(`A missing correlation_id closes the connection. The settings write reports its result with task_write_result.`)
	set_task_title = "set_task_title",
	@WireSemantics(`A missing correlation_id closes the connection. The settings write reports its result with task_write_result.`)
	@WireSemantics("While the first sealed prompt is starting the task, the write reports task_write_result with error The task is starting.")
	@WireSemantics("A task-wide refusal matches action_refusals.overrides. Otherwise validates and saves the overrides exactly as sent. On a running task, a catalog row with the saved overrides marks an available live model as applying before task_write_result. The server reconciles after acknowledgement. A live_model-only outcome uses task_catalog_updated, status or stored details changes use task_updated, and identical catalog state sends no delta.")
	@WireSemantics("While a workflow task is waiting to send its first prompt, this request is refused with This task hasn't started yet.")
	set_task_overrides = "set_task_overrides",
	request_task_settings = "request_task_settings",
	request_task_prompts = "request_task_prompts",
	set_draft = "set_draft",
	@WireSemantics("A live Copilot subagent accepts text only. Its owner can queue a send until the child reaches its next turn boundary.")
	@WireSemantics("Copilot subagent delivery is blocked while its owner has an unsettled history operation. A queued send refused by this gate is returned to the draft.")
	@WireSemantics("While a workflow task is waiting to send its first prompt, this request is refused with This task hasn't started yet.")
	@WireSemantics("A message can start in the mapped session while End checks are queued. Once the scan starts, the message waits for confirmed exit and starts a user turn in a successor session.")
	seal_draft = "seal_draft",
	recall_outbox_item = "recall_outbox_item",
	remove_draft_images = "remove_draft_images",
	@WireSemantics("Deleting the task cancels its queued work.")
	delete_task = "delete_task",
	@WireSemantics("content is a JSON string containing an AskUserQuestionSubmission or an object containing only a non-empty error string.")
	@WireSemantics("A missing correlation_id closes the connection. The sender alone receives one task_write_result: success when the answer settles the open question, error Question is no longer active when it does not, or the task's admission refusal.")
	ask_user_response = "ask_user_response",
	agent_dialog_response = "agent_dialog_response",
	agent_dialog_cancel_timeout = "agent_dialog_cancel_timeout",
	set_ask_user_draft = "set_ask_user_draft",
	set_permission_draft = "set_permission_draft",
	set_agent_dialog_draft = "set_agent_dialog_draft",
	@WireSemantics("A missing correlation_id closes the connection. The sender alone receives one task_write_result: success when the answer settles the head permission prompt, error Permission prompt is no longer active when it does not, or the task's admission refusal.")
	@WireSemantics("An approved native tool can wait for another writer before it runs.")
	permission_prompt_response = "permission_prompt_response",
	permission_prompt_cancel_timeout = "permission_prompt_cancel_timeout",
	@WireSemantics("A delivery failure is reported only to the requesting socket.")
	@WireSemantics("While a workflow task is waiting to send its first prompt, this request is refused with This task hasn't started yet.")
	approve_retry = "approve_retry",
	@WireSemantics("Workspace discovery stays pending until the discovered project paths have been admitted. Discovered projects are published after admission.")
	refresh_workspaces = "refresh_workspaces",
	promote_task = "promote_task",
	@WireSemantics(`A missing correlation_id closes the connection. The settings write reports its result with task_write_result.`)
	@WireSemantics("Destination eligibility uses entry points available in the task's workspace.")
	@WireSemantics("While a workflow task is waiting to send its first prompt, this request is refused with This task hasn't started yet.")
	set_task_type = "set_task_type",
	@WireSemantics(`A missing correlation_id closes the connection. The settings write reports its result with task_write_result.`)
	@WireSemantics("While the first sealed prompt is starting the task, the write reports task_write_result with error The task is starting.")
	@WireSemantics("The requested entry point must be available in the task's workspace.")
	@WireSemantics("While a workflow task is waiting to send its first prompt, this request is refused with This task hasn't started yet.")
	set_entry_point = "set_entry_point",
	@WireSemantics(`A missing correlation_id closes the connection. The settings write reports its result with task_write_result.`)
	@WireSemantics("While the first sealed prompt is starting the task, the write reports task_write_result with error The task is starting.")
	@WireSemantics("A pool may be selected only on an unstarted draft. An accepted task may only select a concrete agent. A history-free task whose agent is missing or is an unallocated pool may select a concrete agent of any driver.")
	@WireSemantics("While a workflow task is waiting to send its first prompt, this request is refused with This task hasn't started yet.")
	set_agent_name = "set_agent_name",
	@WireSemantics(`A missing correlation_id closes the connection. The settings write reports its result with task_write_result.`)
	@WireSemantics("While the first sealed prompt is starting the task, the write reports task_write_result with error The task is starting.")
	@WireSemantics("If set, the requested entry point must be available in the task's workspace.")
	@WireSemantics("While a workflow task is waiting to send its first prompt, this request is refused with This task hasn't started yet.")
	set_draft_selection = "set_draft_selection",
	request_task_types = "request_task_types",
}

enum DraftSaveTrigger
{
	edit,
	blur,
	pagehide,
	unmount,
	controlled_edit,
	controlled_pagehide,
	controlled_teardown,
	controlled_clear,
	recovery,
}

enum KillScope : string
{
	task = "task",
	subtree = "subtree",
}

@WireSemantics("For actions gated by effective pause, import, unsupported and agent availability refusals take precedence. Commands gated by effective pause are refused with Task is paused, or The owning task is paused for a virtual task whose owner is paused. The pause and unpause commands are not gated by pause: pausing a paused task and unpausing an unpaused one succeed silently. A refused pause replies with the action_refusals.pause text, for example Pause the owning task on a virtual task. Browser actions rejected by shared admission receive the matching action_refusals text. MCP ask_target and command-specific configuration checks have their own refusals. Seal, correlated Resume, Send now, correlated settings writes and Undo use their command-specific reply shapes. End still settles a sleeping task or closes a session with an armed WaitUntil.")
@WireSemantics("When parsing or decoding a request fails, including for an unknown type or an undecodable nested payload, the connection closes without a reply.")
struct WsMessage
{
	@WireSemantics("Kill without a scope closes the connection. Task scope applies Kill admission to the requested task. Subtree scope applies the Stop capability gate to the root and kills eligible descendants, including through finished and virtual tasks.")
	@JSONName("scope") @JSONOptional Nullable!KillScope scope_;
	@JSONRequired WsRequestType type;
	@JSONOptional string title;
	@JSONOptional TaskOverrides overrides;
	@WireSemantics("Content is request-specific. Composer writes and requests with JSON-in-string payloads carry a string.")
	@JSONOptional JSONFragment content;
	@JSONOptional string[] ids;
	@JSONOptional JSONFragment draft;
	@JSONOptional Nullable!long base_rev;
	@JSONOptional string mcp_server;
	@JSONOptional Nullable!bool enabled;
	string item_id;
	string text;
	string[] image_ids;
	string composer;
	int tid = -1;
	int seq = -1;
	string workspace;
	@JSONOptional string project_path;
	string anchor;
	string task_type;
	@JSONOptional string entry_point;
	@JSONOptional string agent_name;
	bool dry_run;
	bool revert_conversation;
	bool revert_files;
	@JSONOptional string expected_scope;
	@JSONOptional int max_events;
	@JSONOptional @TSType("number") JSONFragment start_before;
	@JSONOptional Nullable!ResumePoint resume;
	@JSONOptional string correlation_id;
	string tool_use_id;
	@JSONOptional @TSType("DraftSaveTrigger") JSONFragment trigger;
	@JSONOptional Nullable!TaskOverrides selection_overrides;
	@JSONOptional string instructions;
	@JSONOptional string dialog_id;
	@JSONOptional Nullable!AgentDialogResult outcome;
	@JSONOptional string value;
	@JSONOptional @TSType("QuestionEventRef") JSONFragment event;
}

@JSONPartial struct DeniedCall
{
	string tool_name;
	@JSONRequired @TSType("RetryCommandInput & Record<string, unknown>") JSONFragment input;
}

@WireSemantics(`The original tool input can contain any of the tool's arguments.`)
@JSONPartial struct RetryCommandInput
{
	@JSONOptional string command;
}

struct AskUserQuestionSubmittedAnswer
{
	@JSONRequired string[] selectedOptions;
	@JSONOptional string customText;
}

struct AskUserQuestionSubmission
{
	@JSONRequired AskUserQuestionSubmittedAnswer[] answers;
	@WireSemantics("The user's verbatim comment. When present it must be non-empty.")
	@JSONOptional string comment;
}

struct AskUserQuestionResponse
{
	@JSONOptional AskUserQuestionSubmittedAnswer[] answers;
	@JSONOptional string error;
}

enum PermissionPromptBehavior
{
	allow,
	deny,
	@WireSemantics("Allows this call and grants matching later calls while Codex keeps the thread loaded. Resuming after End or a backend restart can prompt again. Rejected unless the head prompt offers it.")
	allow_for_session,
}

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
	auto session = jsonParse!PermissionPromptResponse(`{"behavior":"allow_for_session"}`);
	assert(session.behavior == PermissionPromptBehavior.allow_for_session);
	auto denied = jsonParse!PermissionPromptResponse(`{"behavior":"deny","message":"User declined"}`);
	assert(denied.behavior == PermissionPromptBehavior.deny && denied.message == "User declined");
	assertThrown(jsonParse!PermissionPromptResponse(`{"message":"User declined"}`));
	assertThrown(jsonParse!PermissionPromptResponse(`{"behavior":"ask"}`));
	assertThrown(jsonParse!PermissionPromptResponse(`{"behavior":"allow","extra":true}`));
}

@WireSemantics("A missing entry point or an undecodable draft closes the connection without a reply. For a well-formed request, success seeds the composer draft before publication and sends task_created. A refused correlated create sends task_write_result with tid -1, the request correlation_id, error, and optional error_field. A refused uncorrelated create sends error.")
@WireSemantics("Creation may wait for project repository admission while the socket continues serving other requests, so their replies can precede task publication and the correlated create reply. Once admission finishes, creation uses the current workspace configuration and sends task_write_result with tid -1 if the workspace was removed during the wait.")
@JSONPartial struct CreateTaskRequest
{
	@JSONRequired string type = "create_task";
	@JSONRequired string workspace;
	@JSONOptional string project_path;
	@JSONOptional string entry_point;
	@JSONOptional string agent_name;
	@JSONOptional string title;
	@JSONOptional TaskOverrides overrides;
	@JSONOptional string correlation_id;
	@WireSemantics("Nonempty draft text seeds the composer at revision 1.")
	@JSONOptional string draft;
}

@WireSemantics("Replace the composer text at base_rev and increment the revision. A missing base_rev or invalid trigger closes the connection without changing state. A stale base_rev returns draft_conflict.")
@JSONPartial struct SetDraftRequest
{
	@JSONRequired string type = "set_draft";
	@JSONRequired int tid = -1;
	@WireSemantics("Required composer revision from the latest task entry or draft_updated frame.")
	@JSONRequired long base_rev;
	@WireSemantics("Omitting content clears the composer.")
	@JSONOptional string content;
	@JSONOptional string correlation_id;
	@JSONOptional @TSType("DraftSaveTrigger") JSONFragment trigger;
}

@WireSemantics("Uses send admission without requiring a history subscription. An admission refusal returns a task_write_result whose error matches action_refusals.send. If pause, archive or archiving is the deciding reason, this is Task is paused (or The owning task is paused for inherited pause), Task is archived, or Task is being archived, respectively. On success, atomically queues the item, moves the listed images, replaces the composer and increments its revision. Empty text without images returns validation. Text is queued and delivered verbatim, including whitespace-only content.")
@WireSemantics("On the first launch from a pool draft, the outbox binds a concrete member and broadcasts its agent_name in task_updated before launch preflight and before the first alive update. If binding fails, the sealed item returns to the composer with the error and the task retains the pool name.")
@JSONPartial struct SealDraftRequest
{
	@JSONRequired string type = "seal_draft";
	@JSONRequired int tid;
	@WireSemantics("A missing revision closes the connection before seal admission. A stale revision returns draft_conflict.")
	@JSONRequired long base_rev;
	@WireSemantics("A canonical client-generated non-nil UUID. A nil or invalid UUID or an id already present in any task's outbox returns draft_conflict.")
	@JSONRequired string item_id;
	@JSONRequired string text;
	@WireSemantics("Every listed id must be a composer image or the seal returns draft_conflict.")
	@JSONRequired string[] image_ids;
	@WireSemantics("Composer text remaining after the seal.")
	@JSONRequired string composer;
	@JSONRequired string correlation_id;
}

@WireSemantics("Remove a queued item, prepend its text, move its images back in upload order and increment the composer revision. Recall does not require agent capability. An item with an outstanding or accepted write that has not been returned gives already_sent. A rejected write is recallable while queued. An absent or already returned item gives already_returned.")
@JSONPartial struct RecallOutboxItemRequest
{
	@JSONRequired string type = "recall_outbox_item";
	@JSONRequired int tid;
	@JSONRequired string item_id;
	@JSONRequired string correlation_id;
}

@JSONPartial struct SendNowRequest
{
	@JSONRequired string type = "send_now";
	@JSONRequired int tid;
	@JSONRequired string item_id;
	@JSONRequired string correlation_id;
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

@WireSemantics(`One question's in-progress answer.`)
struct AskUserQuestionDraftAnswer
{
	string[] selectedOptions;
	bool other;
	string customText;
}

/// The in-progress answers and comment for one AskUserQuestion prompt.
struct AskUserQuestionDraft
{
	AskUserQuestionDraftAnswer[] answers;
	string comment = "";
}

@WireSemantics(`A correlated task_write_result acknowledges this draft edit to its
sender. Other subscribers receive an old/new draft update as before.`)
struct SetAskUserDraftRequest
{
	string type = "set_ask_user_draft";
	int tid;
	string tool_use_id;
	AskUserQuestionDraft draft;
	string correlation_id;
}

struct AskUserDraftUpdatedMessage
{
	string type = "ask_user_draft_updated";
	int tid;
	string tool_use_id;
	AskUserQuestionDraft old_draft;
	AskUserQuestionDraft new_draft;
}

struct PermissionPromptDraft
{
	bool reasonOpen;
	string reason = "";
}

@WireSemantics(`A correlated task_write_result acknowledges this draft edit to its
sender. Other subscribers receive an old/new draft update as before.`)
struct SetPermissionDraftRequest
{
	string type = "set_permission_draft";
	int tid;
	string tool_use_id;
	PermissionPromptDraft draft;
	string correlation_id;
}

struct PermissionDraftUpdatedMessage
{
	string type = "permission_draft_updated";
	int tid;
	string tool_use_id;
	PermissionPromptDraft old_draft;
	PermissionPromptDraft new_draft;
}

@WireSemantics(`Replaces the draft of the current head form dialog; stale IDs are
ignored. A draft write is an edit, so it stops the countdown. A correlated
task_write_result acknowledges it to its sender. Other subscribers receive an
old/new draft update.`)
struct SetAgentDialogDraftRequest
{
	string type = "set_agent_dialog_draft";
	int tid;
	string dialog_id;
	@TSType("Record<string, string | boolean | string[] | null>") JSONFragment draft;
	string correlation_id;
}

struct AgentDialogDraftUpdatedMessage
{
	string type = "agent_dialog_draft_updated";
	int tid;
	string dialog_id;
	@TSType("Record<string, string | boolean | string[] | null>") JSONFragment old_draft;
	@TSType("Record<string, string | boolean | string[] | null>") JSONFragment new_draft;
}

struct PermissionPromptTimeoutCancelledMessage
{
	string type = "permission_prompt_timeout_cancelled";
	int tid;
	string tool_use_id;
}

enum TaskStatus : string
{
	@WireSemantics("A draft stays pending during startup until its first message is written. A workflow task can also stay pending while it waits for admission to send its first prompt.")
	pending = "pending",
	active = "active",
	alive = "alive",
	waiting = "waiting",
	@WireSemantics("CyDo is polling the task's WaitUntil condition or running its blocking command. A provisional wake reports alive: true while the status stays sleeping. Agent confirmation, an undeliverable condition wake, End or Kill leaves this status.")
	sleeping = "sleeping",
	completed = "completed",
	failed = "failed",
	importable = "importable",
}

enum HistoryOutlineKind { user, agent, question, answer }

struct HistoryOutlineEntry
{
	int origin;
	HistoryOutlineKind kind;
	string text;
	@JSONOptional string label;
	bool label_is_preview;
	@WireSemantics("Whether to project the raw text as Markdown. Agent text and questions use Markdown. Answers and fallback labels use literal text. Framed user bodies follow their body format, and unframed user bodies use Markdown only when synthetic.")
	bool markdown;
	bool steering;
	bool synthetic;
	@JSONOptional int question_count;
	@JSONOptional Nullable!int row;
	@WireSemantics(`Agent-provided nonhuman origin of an unloaded user entry. The browser does not inherit it from an unloaded predecessor when projecting a loaded echo.`)
	@JSONOptional string native_origin;
}

@WireSemantics(`A full request_history reply sends task_details before task_history_start, then sends any sequenced replay frames, one task_state snapshot, and task_history_end. Buffered frames omitted from the replay can follow before subscription. A well-formed request whose replay fails receives one error with operation "request_history", preceded by task_details when the task exists. Replies follow request order on the same socket for the task.`)
struct TaskHistoryStartMessage
{
	string type = "task_history_start";
	int tid;
	int total;
	int window_start;
	int history_length;
	bool user_before_window;
	@WireSemantics(`Entries for the unloaded prefix, folded through the replay snapshot. Empty when window_start is zero. Text is a raw prefix of at most 512 Unicode code points. Entry identity is kind and origin. Agent text, questions, and answers carry their owning assistant row for sidechain removal.`)
	HistoryOutlineEntry[] outline;
	string epoch;
	ulong generation;
}

@WireSemantics(`A valid request_history checkpoint opens a task_history_resume bundle. The
bundle sends a missing tail delta if needed, subsequent rows, task_state, and task_history_end.`)
struct TaskHistoryResumeMessage
{
	string type = "task_history_resume";
	int tid;
	string epoch;
	ulong generation;
	int from_length;
	int history_length;
	@WireSemantics("Entries for the unloaded prefix before the retained window start, folded through the replay snapshot, as in task_history_start.outline.")
	HistoryOutlineEntry[] outline;
}

struct TaskHistoryEndMessage
{
	string type = "task_history_end";
	int tid;
}

@WireSemantics("A new task's acknowledgement and any accompanying focus_hint precede its first catalog row.")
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
	TaskActionRefusals action_refusals;
}

struct AttentionProject
{
	string workspace;
	string name;
}

struct AttentionEntry
{
	int tid;
	string title;
	string notificationBody;
	Nullable!AttentionProject project;
}

@WireSemantics("The attention-only WebSocket feed (feed=attention) starts with this snapshot. Only task_attention updates follow, and any inbound data disconnects the socket.")
struct AttentionSnapshotMessage
{
	string type = "attention_snapshot";
	string protocol_fingerprint;
	AttentionEntry[] tasks;
}

struct TaskAttentionMessage
{
	string type = "task_attention";
	int tid;
	bool needsAttention;
	@WireSemantics("Empty when attention is cleared or the title is unavailable.")
	string title;
	@WireSemantics("Empty when attention is cleared or the notification text is unavailable.")
	string notificationBody;
	Nullable!AttentionProject project;
}

@WireSemantics(`The first packet contains unarchived non-importable roots plus the focus task's closure (the focused task, its ancestor chain, and its direct children) when focus names an existing task. Subsequent packets include remaining unarchived descendants of alive roots, other unarchived tasks, then all remaining tasks. Only the last packet has complete=true. Each tid appears once. Catalog rows omit details, which are sent with history or a full task update.`)
@WireSemantics("Only complete carries catalog_rev and catalog_epoch. The revision is the store revision for that turn and may equal the last delta on the socket. The epoch is the server process identity also used by history.")
@WireSemantics("On the first packet, history_tid announces a requested focus_history replay queued immediately after this packet. Treat it as a pending request_history with the initial_events budget, empty workspace and no checkpoint.")
struct TasksListMessage
{
	string type = "tasks_list";
	bool complete;
	long draft_images_seq;
	TaskCatalogRow[] tasks;
	@JSONOptional Nullable!long catalog_rev;
	@JSONOptional string catalog_epoch;
	@JSONOptional int history_tid;
}

struct CatalogBase
{
	string epoch;
	long rev;
}

static assert(isOwnedJson!CatalogBase);

/// The key of one sign-in session's browser catalog cache.
struct CatalogKey
{
	string keyId;
	string key;
}

/// What an accepted socket brings to its catalog bootstrap.
struct CatalogConnect
{
	Nullable!CatalogBase base;
	/// The catalog_key query parameter; empty when the base is not cached.
	string offeredKeyId;
	CatalogKey key;
}

@WireSemantics("Sent on every application socket immediately after server_status, before the socket joins the broadcast list, so it precedes every catalog frame on that socket, deltas included. key is the base64 AES-256 key for this session's browser catalog cache. The same session gets the same key until the server restarts. Clients keep it in memory only. key_id is public and is offered as the catalog_key query parameter with a base that came from the cache; a mismatch refuses the resume.")
struct CatalogKeyMessage
{
	string type = "catalog_key";
	string key_id;
	string key;
}

@WireSemantics("Replaces the tasks_list sequence when the server accepts the offered catalog_epoch and catalog_rev. Carries the current row of every task changed after base_rev and every tid deleted after it, plus the focus closure whether or not it changed. Applying it to the catalog at base_rev gives the catalog at catalog_rev. Updates pending before server_status are published before the new socket joins and reach it through its bootstrap. Deltas with revisions up to catalog_rev can precede the resume after the socket joins; later ones follow it. A refused offer gets the ordinary tasks_list sequence, which is authoritative for membership.")
@WireSemantics("child_count is 0. draft_images_seq applies to every task's draft image list, including tasks without a row here. history_tid has the meaning documented on tasks_list. Import availability is observed after this frame, and changes follow as task_updated.")
struct TasksResumeMessage
{
	string type = "tasks_resume";
	string catalog_epoch;
	long base_rev;
	long catalog_rev;
	long draft_images_seq;
	TaskCatalogRow[] tasks;
	int[] deleted;
	@JSONOptional int history_tid;
}

@WireSemantics("Full task row and details upsert. During a full-list bootstrap, task_updated can introduce a tid before its tasks_list row arrives; the later row carries the same or newer state. When a change also produces title_update, draft_updated, or draft_images_updated, its catalog update is sent first.")
@WireSemantics("Every catalog delta has a strictly increasing catalog_rev per socket. Row or stored details changes and deletions advance the revision.")
struct TaskUpdatedMessage
{
	string type = "task_updated";
	long catalog_rev;
	long draft_images_seq;
	TaskCatalogRow task;
	TaskDetails details;
}

@WireSemantics("Row-only upsert preserves previously received details. Status changes use task_updated. Catalog revisions follow the delta order documented on TaskUpdatedMessage.")
struct TaskCatalogUpdatedMessage
{
	string type = "task_catalog_updated";
	long catalog_rev;
	long draft_images_seq;
	TaskCatalogRow task;
}

struct TaskDetailsMessage
{
	string type = "task_details";
	int tid;
	TaskDetails details;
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

enum TaskInputState : string
{
	@WireSemantics("The task has no mapped session.")
	stopped = "stopped",
	@WireSemantics("A mapped session is starting.")
	starting = "starting",
	@WireSemantics("The mapped session's dispatch path can accept input now.")
	ready = "ready",
	@WireSemantics("The mapped session cannot currently accept input, including while ending or when Dead is queued.")
	busy = "busy",
}

enum LiveModelStatus
{
	synced,
	@WireSemantics("A saved selection is due for reconciliation or a native model change is in flight.")
	applying,
	waiting,
	refused,
}

struct TaskLiveModel
{
	@WireSemantics("Driver model the live session runs; empty means the agent default.")
	string model;
	@WireSemantics("Effort the live session runs; empty means the agent default.")
	string effort;
	@WireSemantics("Synced means the session runs the saved overrides resolved under the config from the last completed reload. Project load notices sent before the reload call returns can still carry the previous evaluation. Waiting means the change applies between turns. Refused means the saved selection cannot resolve or the agent cannot apply it live.")
	LiveModelStatus status;
	@WireSemantics("Refused only.")
	@JSONOptional string reason;
	@WireSemantics("Refused because the new model does not offer the saved effort.")
	@JSONOptional bool effort_unsupported;
	@WireSemantics("Refused only. Overrides that resolve to the running pair, if available.")
	@JSONOptional Nullable!TaskOverrides revert;
}

@WireSemantics("Omitted fields take their defaults. Draft launch settings are available from the row before history is requested.")
struct TaskCatalogRow
{
	int tid;
	@WireSemantics("The driver's native session or thread identifier used to resume the native session, such as a Claude session UUID. Omitted until assigned by the agent.")
	@JSONOptional string agent_session_id;
	TaskStatus status;
	@WireSemantics("Loading hint meaningful only in tasks_list packets.")
	@JSONName("child_count") size_t childCount;
	@JSONOptional int parent_tid;
	@JSONOptional string relation_type;
	@JSONOptional string workspace;
	@JSONOptional string project_path;
	@WireSemantics("When omitted, the launch directory equals project_path. An empty value means unavailable.")
	@JSONOptional Nullable!string effective_cwd;
	@JSONOptional string title;
	@JSONOptional string task_type;
	@JSONOptional bool agent_bound;
	@WireSemantics("Why the task failed. Set while status is failed, or on an unaccepted draft whose last launch failed. Otherwise omitted. Persisted, so it survives reconnects and server restarts. Cleared when the task leaves failed or a new session starts. Tasks that failed before this field was persisted, and virtual resource tasks, have none.")
	@JSONOptional string error;
	@JSONOptional string entry_point;
	@JSONOptional string agent_name;
	@WireSemantics("Omitted while the task names a pool.")
	@JSONOptional string driver;
	@WireSemantics("Why the task currently refuses image attachments. A known live answer takes precedence, including Copilot's current model. While stopped or while the live answer is unknown, the task reports the agent's refusal or the last recorded refusal for the selected agent. A model-dependent refusal applies only when its originating model matches the resolved launch model. An accepting exit clears the record, an unknown exit preserves it, and server restart discards it. The server re-checks at dispatch.")
	@JSONOptional string image_input_unavailable;
	@JSONOptional TaskOverrides overrides;
	@WireSemantics("The running model and effort become available after the driver reports opening, or at launch for Copilot. The row carries the phase for its saved overrides. Identical catalog rows are coalesced.")
	@JSONOptional Nullable!TaskLiveModel live_model;
	@JSONOptional bool archived;
	@WireSemantics(`true while an archive/unarchive transition is in progress`)
	@JSONOptional bool archiving;
	@JSONOptional bool alive;
	@JSONOptional bool resumable;
	@JSONOptional bool first_submission_accepted;
	@JSONOptional bool isProcessing;
	@JSONOptional bool ending;
	@WireSemantics("The user requested End. This stays true while final checks wait for the worktree or a new turn settles.")
	@JSONOptional bool end_requested;
	@JSONOptional bool needsAttention;
	@JSONOptional bool hasPendingQuestion;
	@JSONOptional bool browse_only;
	@WireSemantics("For resource-backed tasks, advances and broadcasts task_updated on: an accepted live mirror batch (sent before that batch's events), a live run settling, or—for Codex child routes—each live event (sent after the event and before its boundary patch). Applies whether or not the task's history is open; cold history loads, replays and diagnostics never advance it.")
	@JSONOptional long last_active;
	@WireSemantics("Composer text only. An omitted draft is empty.")
	@JSONOptional string draft;
	@WireSemantics("Persisted composer text revision. It never decreases.")
	@JSONOptional long draft_rev;
	@WireSemantics("Full list of immutable sealed items, oldest first.")
	@JSONOptional OutboxEntry[] outbox;
	@WireSemantics("Composer images only. Sealed items carry their own images.")
	@JSONOptional DraftImage[] draft_images;
	@WireSemantics("The task's own persisted pause flag. Already paused tasks stay paused across restart. With --no-resume-tasks, eligible interrupted nonvirtual tasks start paused.")
	@JSONOptional bool paused;
	@WireSemantics("Current Kill admission. A task with queued work can be killable without a mapped session.")
	@JSONOptional bool canKill;
	@JSONOptional string usage_agent;
	@JSONOptional string usage_model;
	@WireSemantics("The row carries action admission before task details arrive. An omitted object leaves admission unavailable.")
	@JSONOptional Nullable!TaskActionRefusals action_refusals;
	@JSONOptional TaskResourceKind resource_kind;
	@JSONOptional string resource_id;
	@JSONOptional bool resource_missing;
	@JSONOptional string tool_use_id;
}

@WireSemantics("Task details replace the previous details for the task. Omitted fields take their defaults, except that an omitted creator_tid keeps the previous creator. A row-only update leaves the details in place.")
struct TaskDetails
{
	@JSONOptional TaskInputState input_state;
	@JSONOptional Nullable!ConditionWaitView condition_wait;
	@JSONOptional string runtime_driver;
	@JSONOptional string killScope;
	@JSONOptional int creator_tid;
	@JSONOptional long created_at;
	@JSONOptional Nullable!(string[]) import_workspaces;
	@JSONOptional ImportUnavailableReason import_unavailable_reason;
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
	@WireSemantics(`user-chosen agent name (or driver name when no agents{} block)`)
	string name;
	@WireSemantics(`"claude", "codex", "copilot", "pi", "agy", or "opencode", or empty for a pool.`)
	string driver;
	@WireSemantics("The configured display name, the driver display name for an individual agent, or the pool name for a pool.")
	string display_name;
	AgentAvailability availability;
	@JSONOptional string unavailable_reason;
	@WireSemantics("False for a pool. The selected agent’s value applies once a task is bound.")
	bool supports_effort;
	@WireSemantics("False for a pool. The selected agent’s value applies once a task is bound.")
	bool supports_live_model_change;
	@WireSemantics("False for a pool. The selected agent’s value applies once a task is bound.")
	bool supports_steering;
	@WireSemantics("Empty for a pool. The selected agent’s models apply once a task is bound.")
	ModelChoice[] models;
	@WireSemantics("Direct members in order; a member may itself be a pool.")
	string[] pool_members;
	@JSONOptional Nullable!PoolStrategy pool_strategy;
	@WireSemantics("Excluded from agent pickers. A hidden agent or pool remains valid as a task's current agent, a pool member, a task type's agent and in allowed_agents.")
	bool hidden;
}

struct AgentsListMessage
{
	string type = "agents_list";
	AgentInfoEntry[] agents;
	@WireSemantics(`global default from config`)
	string default_agent;
}

@WireSemantics("A native session scan stays active during project repository admission. Importable tasks are reconciled after admission.")
struct ScanStatusMessage
{
	string type = "scan_status";
	bool scanning;
}

enum NoticeLevel { info, warning, alert }

enum NoticePartKind { text, code, code_block, line_break }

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
	unsend_message = "unsend_message",
	undo_preview = "undo_preview",
	undo = "undo",
	request_history = "request_history",
	locate_question_event = "locate_question_event",
}

struct LocateQuestionEventRequest
{
	string type = "locate_question_event";
	int tid;
	QuestionEventRef event;
	@WireSemantics("Nonempty. Echoed by the question_event_location reply.")
	@JSONRequired string correlation_id;
}

struct QuestionEventLocationMessage
{
	string type = "question_event_location";
	int tid;
	QuestionEventRef event;
	@WireSemantics("Origin of the first matching occurrence, using the history outline identity for a user row or the start sequence for a tool call. Null if absent from the current history. Valid only for the given epoch, generation and length.")
	Nullable!int origin;
	string epoch;
	ulong generation;
	@WireSemantics("The correlation_id of the request this reply answers.")
	string correlation_id;
	@WireSemantics("History length the origin was computed over. The task's rows before length reach a subscribed requesting socket before this reply, so a client checkpoint in the same epoch and generation with a greater length has applied rows that may have retired the located identity.")
	int length;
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
	@WireSemantics(`Echo a nonempty scope as expected_scope for a scope-checked confirmation. An empty scope cannot authorize the operation.`)
	@JSONName("scope") string scope_;
	@JSONOptional Nullable!FileRevertPreview file_changes;
	@WireSemantics("When true, files can only be reverted together with the conversation.")
	@JSONOptional bool files_require_conversation;
}

struct UndoResultMessage
{
	string type = "undo_result";
	int tid;
	string output;
	@JSONOptional string correlation_id;
	@WireSemantics(`Present when the file revert completed but left files untouched. The undo still succeeded. Show it as a warning, not as success.`)
	@JSONOptional Nullable!FileRevertSkips files_skipped;
}

enum OutboxItemState : string
{
	@WireSemantics("Sealed and eligible to be recalled.")
	queued = "queued",
	@WireSemantics("Reserved for an item written to the agent whose receipt is pending.")
	sending = "sending",
}

struct OutboxEntry
{
	string id;
	string text;
	DraftImage[] images;
	OutboxItemState state;
}

enum DraftOperation : string
{
	set = "set",
	seal = "seal",
	recall = "recall",
	@WireSemantics("A session end returns its undelivered outbox items together after any outstanding write settles. During server shutdown undelivered items stay in the outbox and are restored on restart, with a history diagnostic instead of a live draft_updated return.")
	returned = "return",
	drain = "drain",
	sent = "sent",
}

@WireSemantics("Broadcast to every socket including the sender after the mutation commits.")
struct DraftUpdatedMessage
{
	string type = "draft_updated";
	int tid;
	long rev;
	@WireSemantics("Drain and sent are reserved for delivery and leave the composer text and revision unchanged.")
	@TSType("DraftOperation")
	JSONFragment op = JSONFragment('"' ~ cast(string) DraftOperation.set ~ '"');
	@WireSemantics("Composer text after the operation.")
	string text;
	@WireSemantics("The exact text prepended on recall or return, which can be whitespace-only. An image-only operation uses an empty string.")
	@JSONOptional string prefix;
	@WireSemantics("The cause on return. A return can follow an agent's refusal of an already sent message. Omitted when a launch diagnostic, catalog error, or image_input_unavailable already explains the failure.")
	@JSONOptional string reason;
	@WireSemantics("The full list whenever the operation changes the outbox.")
	@JSONOptional Nullable!(OutboxEntry[]) outbox;
	@WireSemantics("The composer image list and upload sequence whenever the operation moves images.")
	@JSONOptional Nullable!DraftImageList draft_images;
	@WireSemantics("Identifies the originating request when the operation has one.")
	@JSONOptional string correlation_id;
}

struct TaskDeletedMessage
{
	string type = "task_deleted";
	int tid;
	long catalog_rev;
}

enum AgentDialogKind : string
{
	select = "select",
	confirm = "confirm",
	input = "input",
	@WireSemantics(`An MCP server asks the user to fill in fields. Answered submitted with content, declined, or cancelled.`)
	form = "form",
	@WireSemantics(`An MCP server asks the user to open url. Answered confirmed (continue, without content), declined, or cancelled. The server may also answer it confirmed by itself once it learns that the link was completed.`)
	url = "url",
}

enum AgentDialogResult : string
{
	value = "value",
	confirmed = "confirmed",
	declined = "declined",
	cancelled = "cancelled",
	submitted = "submitted",
}

enum AgentFormFieldType : string
{
	text = "text",
	number = "number",
	integer = "integer",
	boolean = "boolean",
	choice = "choice",
	choices = "choices",
}

struct AgentFormOption
{
	string value;
	string label;
}

struct AgentFormField
{
	string key;
	AgentFormFieldType type;
	string label;
	@JSONOptional string description;
	@JSONOptional bool required;
	@WireSemantics(`Present for choice and choices.`)
	@JSONOptional AgentFormOption[] options;
	@WireSemantics(`email, uri, date or date-time. Present only on text fields that restrict the format.`)
	@JSONOptional string format;
	@JSONOptional Nullable!double min_length;
	@JSONOptional Nullable!double max_length;
	@JSONOptional Nullable!double minimum;
	@JSONOptional Nullable!double maximum;
	@JSONOptional Nullable!double min_items;
	@JSONOptional Nullable!double max_items;
	@WireSemantics(`The value to prefill, of the field's answer type.`)
	@JSONName("default") @JSONOptional @TSType("string | number | boolean | string[]") JSONFragment default_;
}

private mixin template AgentDialogFields()
{
	string dialog_id;
	AgentDialogKind kind;
	string title;
	@JSONOptional string message;
	@JSONOptional string[] options;
	@JSONOptional string placeholder;
	@WireSemantics(`Absolute Unix deadline in milliseconds. Absent for an untimed dialog.
For form and url dialogs CyDo owns it: it is set when the dialog becomes visible (head of the queue with no permission prompt or question pending), from permissions.prompt_timeout, and removed by agent_dialog_cancel_timeout. On expiry the dialog is cancelled.`)
	@JSONOptional long deadline_ms;
	@WireSemantics(`MCP server name, for form and url dialogs.`)
	@JSONOptional string server;
	@WireSemantics(`The fields of a form dialog, in display order. A form can have none.`)
	@JSONOptional AgentFormField[] fields;
	@WireSemantics(`The http or https link of a url dialog.`)
	@JSONOptional string url;
	@WireSemantics(`Whether a form or url dialog offers declining as distinct from cancelling.`)
	@JSONOptional bool can_decline;
	@WireSemantics(`Why the agent refused the last submission.`)
	@JSONOptional string error;
	@WireSemantics(`Sequence of the agent/dialog_source event that opened a form or url dialog, in the current history generation.`)
	@JSONOptional Nullable!int source_seq;
	@WireSemantics(`What the user has typed into a form dialog so far, by field key, kept
in backend memory while the dialog is queued. Only edited fields are present, as
their controls hold them, whether or not the value may be sent. A single choice
left unselected is null, and input the browser cannot read is an empty string.
Absent while nothing has been typed.`)
	@JSONOptional @TSType("Record<string, string | boolean | string[] | null>") JSONFragment draft;
}

struct AgentDialogPayload
{
	mixin AgentDialogFields;
}

@WireSemantics(`A standalone agent_dialog frame changes the live queue head for a
task. An empty dialog_id clears the form. History bundles carry the head in
task_state.agent_dialog. After sending a response, the sender keeps the form
disabled until the next agent_dialog frame or snapshot replaces it. A frame
with the same dialog_id either changes deadline_ms, which leaves a sent answer
pending, or reports a refusal in error.`)
struct AgentDialogMessage
{
	string type = "agent_dialog";
	int tid;
	mixin AgentDialogFields;
}

@WireSemantics(`Responds to the current head of the dialog queue. Stale IDs and
outcomes incompatible with the dialog kind are ignored. A value is required
for input and select, and may be empty for input. Content is required with
submitted, which answers a form, and is absent otherwise.`)
struct AgentDialogResponseRequest
{
	string type = "agent_dialog_response";
	int tid;
	string dialog_id;
	@JSONRequired AgentDialogResult outcome;
	@JSONOptional string value;
	@WireSemantics(`Answers by field key. Unanswered optional fields are omitted and null is never sent.`)
	@JSONOptional @TSType("Record<string, string | number | boolean | string[]>") JSONFragment content;
}

@WireSemantics(`Stops the automatic cancellation of the current head form or url dialog. Stale IDs are ignored.`)
struct AgentDialogCancelTimeoutRequest
{
	string type = "agent_dialog_cancel_timeout";
	int tid;
	string dialog_id;
}

private mixin template AskUserQuestionFields()
{
	string tool_use_id;
	AskQuestion[] questions;
	AskUserQuestionDraft draft;
}

struct AskUserQuestionPayload
{
	mixin AskUserQuestionFields;
}

struct AskUserQuestionMessage
{
	string type = "ask_user_question";
	int tid;
	mixin AskUserQuestionFields;
}

private mixin template PermissionPromptFields()
{
	@WireSemantics("Whether this prompt accepts the allow_for_session response.")
	bool allow_for_session;
	@WireSemantics("Whether the agent receives a user-supplied denial reason.")
	bool deny_reason;
	string tool_use_id;
	string tool_name;
	string name;
	@JSONOptional string tool_server;
	@JSONOptional string tool_source;
	@TSType("Record<string, unknown>") JSONFragment input;
	@JSONOptional string reason;
	@WireSemantics(`When CyDo denies the call unanswered, in Unix milliseconds; absent
when it waits indefinitely.`)
	@JSONOptional long expires_at;
	PermissionPromptDraft draft;
}

@WireSemantics("Antigravity unwraps valid call_mcp_tool permission requests into the target MCP tool's identity and Arguments input.")
struct PermissionPromptPayload
{
	mixin PermissionPromptFields;
}

@WireSemantics("Antigravity unwraps valid call_mcp_tool permission requests into the target MCP tool's identity and Arguments input.")
struct PermissionPromptMessage
{
	string type = "permission_prompt";
	int tid;
	mixin PermissionPromptFields;
}

@WireSemantics(`A cleared Ask User prompt has a null tool_use_id.`)
struct AskUserQuestionClearedMessage
{
	string type = "ask_user_question";
	int tid;
	@TSType("null") JSONFragment tool_use_id = JSONFragment("null");
}

@WireSemantics(`A cleared permission prompt has a null tool_use_id.`)
struct PermissionPromptClearedMessage
{
	string type = "permission_prompt";
	int tid;
	@TSType("null") JSONFragment tool_use_id = JSONFragment("null");
}

@WireSemantics("The task directory's STATUS.md as CyDo last read it. Exactly one of text and problem is set. problem explains why an existing file is not shown: a symbolic link, not a regular file, larger than the size limit, unreadable, or not UTF-8.")
struct TaskStatusFile
{
	@WireSemantics("Absolute host path of the file.")
	string path;
	Nullable!string text;
	Nullable!string problem;
}

static assert(isOwnedJson!TaskStatusFile);

@WireSemantics("Sent to the task's active history subscribers whenever its STATUS.md appears, changes, or disappears. Values replace the one from the preceding task_state or task_status_file. Virtual tasks never receive it.")
struct TaskStatusFileMessage
{
	string type = "task_status_file";
	int tid;
	Nullable!TaskStatusFile status_file;
}

@WireSemantics(`After the sequenced history rows and before task_history_end, task_state
sets the current prompts, session status, working status, history operations and the status file.
Each field is present. Null clears the corresponding state.`)
struct TaskStateMessage
{
	string type = "task_state";
	int tid;
	@TSType("SessionStatusEvent | null") JSONFragment session_status = JSONFragment("null");
	@WireSemantics(`In 100 ns units. JavaScript rounds the value to a multiple of 128 units (12.8 µs).`)
	Nullable!long session_status_ts;
	Nullable!McpStatusSnapshot mcp_status;
	@WireSemantics(`The latest live permission mode for the session, independent
of transient session status. Null uses the permission mode from session/init.`)
	Nullable!string permission_mode;
	@WireSemantics(`In 100 ns units. JavaScript rounds the value to a multiple of 128 units (12.8 µs).`)
	Nullable!long turn_working_ts;
	Nullable!AskUserQuestionPayload ask_user_question;
	Nullable!PermissionPromptPayload permission_prompt;
	@WireSemantics(`The current extension dialog queue head, or null when the queue
is empty. Standalone agent_dialog frames carry subsequent live changes.`)
	Nullable!AgentDialogPayload agent_dialog;
	Nullable!HistoryOperations history_operations;
	@WireSemantics("null when there is no STATUS.md, the task is virtual, or its task directory cannot be resolved")
	Nullable!TaskStatusFile status_file;
}

enum HistoryOperationMechanism
{
	none, jsonl, codex_native, claude_native,
	@WireSemantics("Uses Copilot's persisted SDK history for fork and conversation undo. Undo previews count history entries.")
	copilot_native,
	@WireSemantics("Forks and undoes through OpenCode's native fork and revert. Undo previews count history entries.")
	opencode_native,
	@WireSemantics("Antigravity forks on a separate worker. Undo moves the task to the fork and gives the original session to the pre-undo task. Undo previews count history entries.")
	agy_native,
}

struct HistoryOperationKinds
{
	@JSONOptional HistoryOperationMechanism user;
	@WireSemantics(`A user boundary on the conversation's first user message.`)
	@JSONOptional HistoryOperationMechanism first_user;
	@JSONOptional HistoryOperationMechanism provisional_user;
	@JSONOptional HistoryOperationMechanism agent_turn;
}

@WireSemantics(`How the task's agent compacts its context on request.`)
enum CompactionMechanism
{
	claude_command,
	codex_native,
	@WireSemantics("A live idle Pi session can compact with optional focus instructions.")
	pi_native,
	@WireSemantics("A live idle Copilot session can compact with optional focus instructions.")
	copilot_native,
}

struct CompactOperation
{
	CompactionMechanism mechanism;
	@JSONOptional bool instructions;
	@JSONOptional bool ready;
}

@WireSemantics("Effective pause makes compaction unready.")
struct HistoryOperations
{
	@WireSemantics("Which boundaries the current fork mechanism can target. Task-level availability is in action_refusals.")
	HistoryOperationKinds fork;
	@WireSemantics("Which boundaries the current undo mechanism can target. Task-level availability is in action_refusals.")
	HistoryOperationKinds undo;
	@WireSemantics(`The mapped Codex session's open-turn snapshot for Undo invalidation.`)
	@JSONOptional string codex_undo_state;
	@JSONOptional CompactOperation compact;
}

@WireSemantics(`Files a completed file rewind left as they were, as the agent reports them. Each file is counted once.`)
struct FileRevertSkips
{
	@WireSemantics(`Every file the rewind left untouched. At least 1.`)
	uint total;
	@WireSemantics(`How many of total were left because a backup failed. Absent when the agent reports only total. total minus this counts files refused for link safety or an unreadable backup.`)
	@JSONOptional Nullable!uint failed_backup;
}

@WireSemantics(`What a file rewind would change, as the agent reports it.`)
struct FileRevertPreview
{
	@WireSemantics(`Absent when the agent reports counts only.`)
	@JSONOptional Nullable!(string[]) files_changed;
	@WireSemantics("Absent when the agent reports paths only.")
	@JSONOptional Nullable!uint insertions;
	@WireSemantics("Absent when the agent reports paths only.")
	@JSONOptional Nullable!uint deletions;

	@WireSemantics(`Files the rewind would leave as they are because a backup failed. They are not in files_changed. Absent when there are none.`)
	@JSONOptional uint failed_backup_files;

	/// Whether the rewind would change anything.
	bool changesFiles() const
	{
		return files_changed.isNull ? insertions.get(0) > 0 || deletions.get(0) > 0 : files_changed.get.length > 0;
	}
}

static assert(isOwnedJson!FileRevertPreview);


@WireSemantics(`A single option for an AskUserQuestion question.`)
struct AskOption
{
	@Description("Short label for this option")
	string label;
	@Description("Longer description of what this option means")
	string description;
}

@WireSemantics(`A single question in an AskUserQuestion request.`)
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
	@JSONOptional string comment;
	@JSONOptional string systemGuidance;
}

/// Attach a description to a tool (method) or parameter.
struct Description
{
	string text;
}

enum PoolStrategy { round_robin, least_recently_used, score }

@WireSemantics(`Envelope wrapping a translated event with its task ID.`)
struct TaskEventEnvelope
{
	int tid;
	@WireSemantics(`In 100 ns units. JavaScript rounds the value to a multiple of 128 units (12.8 µs).`)
	@WireSemantics(`AbsTime.stdTime; 0 = not available`)
	long ts;
	@TSType("AgnosticEvent") JSONFragment event;
}

alias AskExtraFields = SerializedObject!(immutable(char));

struct AskOptionData
{
	string label;
	@JSONOptional Nullable!string description;
	@JSONOptional AskExtraFields extra;
}

struct AskQuestionData
{
	string question;
	@JSONOptional Nullable!string header;
	AskOptionData[] options;
	@JSONOptional Nullable!bool multiSelect;
	@JSONOptional AskExtraFields extra;
}

struct AskAnswerData
{
	@JSONOptional Nullable!string joined;
	@JSONOptional Nullable!string question;
	@JSONOptional Nullable!(string[]) selectedOptions;
	@JSONOptional Nullable!string customText;
	@JSONOptional AskExtraFields extra;
}

struct AskData
{
	@JSONOptional Nullable!(AskQuestionData[]) questions;
	@JSONOptional Nullable!(Nullable!AskAnswerData[]) answers;
	@WireSemantics("A string comment from a valid structured CyDo answer result. Absent for legacy and native results or when the structured result has no comment.")
	@JSONOptional Nullable!string comment;
}

struct Base
{
    enum int absent = -2, missing = -1;
    int primary = absent;
    int anchor = absent;
    int launcher = absent;
    int row = absent;
    OwnedJSONFragment ask;

    static JSONFragment wire(int seq)
    {
        import std.conv : to;

        if (seq == absent) return JSONFragment.init;
        if (seq == missing) return JSONFragment("null");
        return JSONFragment(seq.to!string);
    }
}

static assert(isOwnedJson!Base);

@WireSemantics(`A history reference names the current origin of its target entity in this
generation. User rows are tracked by entity id and re-originated by echoes.
Item and run origins are immutable for the entity's lifetime. Unused
reference fields are absent. Null is reserved for the cases below.

Event and field                     Target                                      Null
item delta/completed/result/denied/abandoned: base  block with item_id            no
item permission: base               block with item_id                          before start
cydo/item_enriched: base              tool block with item_id                     no
task/started: base                  tool block with tool_use_id                 standalone
task/notification: launcher_base    tool block carrying task_id/run_id          no launcher
task/notification: base             first standalone start for task_id/run_id   no standalone
task/updated: base                  launcher, else standalone for task_id/run_id unknown run
non-user item/started: base          original block for a repeated start      no
non-user item/started: row_base      assistant row, own seq when opening      no
non-meta user start: row_base       assistant row to insert before            no (absent on append)
turn/delta, turn/stop: row_base      streaming assistant row in event scope   no streaming row
turn/result: row_base                streaming root assistant row to close    no streaming row
agent/notice, turn/retracted, agent/unrecognized, cydo/task_diagnostic: row_base
                                    streaming root assistant row to embed in standalone
user echo: base                     user row in the same parent scope           new row
receipt with identity: base         root user row                               new row
user_message/consumed: base         user row by uuid or correlation nonce       unknown row
user_message/origin: base           stored user row by uuid and native submission uuid unknown row
ask item start/completion: ask      decoded questions                           no
ask item result: ask                decoded answers and optional comment        no
agent/context: base                 tool or message identified by owner         no
agent/context: anchor_base          context message identified by setup_anchor  no
cydo/event_patch: base           exact patched event sequence                 no

A block starts at its first item start in a row and ends at abandonment or
a start with the same id in another row. Launcher ownership ends at
abandonment or reassignment. A standalone run never ends.
Receipts and pending/enqueue starts create user rows. Cancellation
and replacement of an enqueue row at turn start end them.
Context names a message's current origin or its notice origin. A turn
stop names its assistant row without creating it.`)
struct TaskEventSeqEnvelope
{
	int tid;
	int seq;
	@WireSemantics(`In 100 ns units. JavaScript rounds the value to a multiple of 128 units (12.8 µs).`)
	@WireSemantics(`AbsTime.stdTime; 0 = not available`)
	long ts;
	@TSType("AgnosticEvent") JSONFragment event;
	@JSONOptional @TSType("number | null") JSONFragment base;
	@JSONOptional @TSType("number | null") JSONFragment anchor_base;
	@JSONOptional @TSType("number | null") JSONFragment launcher_base;
	@JSONOptional @TSType("number | null") JSONFragment row_base;
	@JSONOptional @TSType("AskData") JSONFragment ask;
	@WireSemantics("Decoded byte count through this item/delta frame, including zero. Absent for other events.")
	@JSONOptional Nullable!ulong cursor;
}

TaskEventSeqEnvelope historyFrame(int tid, size_t seq, long ts, JSONFragment event, Base base,
	Nullable!ulong cursor = Nullable!ulong.init)
{
	return TaskEventSeqEnvelope(tid, cast(int) seq, ts, event,
		Base.wire(base.primary), Base.wire(base.anchor), Base.wire(base.launcher),
		Base.wire(base.row), JSONFragment(base.ask.json), cursor);
}

package(cydo) string sequencedUserReceipt(string stored, size_t seq, Base base)
{
	import std.conv : to;

	auto reference = Base.wire(base.primary);
	auto row = Base.wire(base.row);
	return (stored[0 .. $ - 1] ~ `,"seq":` ~ seq.to!string
		~ (reference.json.length ? `,"base":` ~ reference.json : "")
		~ (row.json.length ? `,"row_base":` ~ row.json : "") ~ "}").idup;
}

@WireSemantics("An event patch assigns history boundary and native UUID ambiguity to the earlier event named by base. Null boundary clears it. isCompactSummary can only set the flag, on a root user_message target classified by the transcript. An absent or false value leaves the target flag unchanged.")
struct EventPatchEvent
{
	string type = "cydo/event_patch";
	Nullable!HistoryBoundary boundary;
	bool native_uuid_ambiguous;
	@JSONOptional bool isCompactSummary;
}

@WireSemantics("For Codex, a submission admitted into an active turn receives its receipt before that turn's live turn/result. If Codex opens a new turn for input sent during an active turn, the carrier's complete output and live turn/result precede the new submission's receipt and turn output.")
@WireSemantics("Pi's started reply accepts the opening submission; if the opener's echo is rewritten, CyDo retains that acceptance and records the rewrite as a cydo/task_diagnostic. Pi's handled reply accepts the submission, publishes its correlated user_message row live, and emits turn/result only when idle.")
@WireSemantics("OpenCode offers the receipt only on HTTP 200 with a matching admission. The canonical echo follows receipt settlement and carries correlation only when accepted. Inbox delivery confirms consumption. Parked native inbox rows appear when OpenCode delivers them after resume. End waits for the current execution and leaves the native inbox intact.")
@WireSemantics("For virtual routes, an accepted submission's matching canonical user echo can settle the outbox receipt before the send promise continuation runs. The receipt is appended before that echo in the receiving history generation. A superseding replay can publish a durable echo before a retained receipt.")
@WireSemantics("For Antigravity, pause holds the provisional user history row and the agent echo while the prompt write can proceed. The provisional row is published before the echo. A fresh request_history replay while paused omits the buffered prompt.")
@WireSemantics(`Envelope for an unconfirmed user event broadcast.
Outbox submissions carry their item ID as correlation_id.
Harness sends can carry a correlation ID; a Codex post-compaction reminder's receipt and matching live native user echo share that ID.
Stored receipts gain seq. base is absent when there is neither a browser_nonce field nor a native UUID. With either identity, base names the existing root user row by sequence number or is null for a new row.
For Claude, a receipt with agent_acked, native_uuid and no browser_nonce follows the stdin receipt when the CLI reports command_lifecycle queued. Its base names the existing row, and its unconfirmedUserEvent carries no content.`)
@JSONPartial struct UnconfirmedUserEventEnvelope
{
	int tid;
	@TSType("AgnosticEvent") JSONFragment unconfirmedUserEvent;
	@JSONOptional string correlation_id;
	@WireSemantics(`The outbox item ID that produced this user row. Older history can carry a legacy browser submission ID.`)
	@JSONOptional string browser_nonce;
	@JSONOptional string native_uuid;
	@WireSemantics("The harness acknowledged the message, and it is not in the LLM's context yet.")
	@JSONOptional bool agent_acked;
}

struct SequencedUserReceipt
{
	int tid;
	@TSType("AgnosticEvent") JSONFragment unconfirmedUserEvent;
	@JSONOptional string correlation_id;
	@WireSemantics(`The outbox item ID that produced this user row. Older history can carry a legacy browser submission ID.`)
	@JSONOptional string browser_nonce;
	@JSONOptional string native_uuid;
	@WireSemantics("The harness acknowledged the message, and it is not in the LLM's context yet.")
	@JSONOptional bool agent_acked;
	int seq;
	@JSONOptional @TSType("number | null") JSONFragment base;
	@JSONOptional @TSType("number | null") JSONFragment row_base;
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
	@JSONOptional bool forSession;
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
	Nullable!string title;  // null when the asking task no longer exists
	string message;
}

/// Structured content of an "answered"/"delivered" MCP result for Ask/Answer tools.
struct AnswerResult
{
	import cydo.foundation.json : JSONOptional;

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
	@WireSemantics("The call's own work is in_progress or complete. Complete means an Answer was sent or a backgrounded call has an outcome ready for delivery.")
	string status;
	@WireSemantics("Describes what the call did and how pending results will arrive.")
	string note;
}

struct CarrierResult
{
	@WireSemantics("Why the call returned without events. Present when manually backgrounded or a parallel call received the events.")
	@JSONOptional string interruption;
	@WireSemantics("The call's own outstanding work or the work completed by a waiting Answer, with its delivery note. On Antigravity, Task, Ask, Request and an Answer that would wait return immediately. Pending events arrive in a later turn.")
	@JSONOptional Nullable!CallOutcome result;
	@WireSemantics("Inbox entries routed to this call. One delivery returns all waiting calls together. A batch or reply goes to its matching waiting call when present. Other entries go to the oldest waiting call.")
	JSONFragment[] events;
	@WireSemantics("How other outstanding results will arrive when interruption is present and result is absent.")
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
	import std.datetime.systime : SysTime;

	foreach (pair; [
		["2026-03-30T14:29:14.993Z", "2026-03-30T14:29:14.993Z"],
		["2026-12-17T05:46:10.360537871Z", "2026-12-17T05:46:10.3605378Z"],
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
		"2026-03-30T14:29:14.9931234567Z", "2026-03-30T14:29:14.Z", "2026-03-30 14:29:14Z",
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

unittest
{
	assert(toJson(QuestionResult("question", 1, 2, Nullable!string.init, "text"))
		== `{"status":"question","tid":1,"qid":2,"title":null,"message":"text"}`);
}
