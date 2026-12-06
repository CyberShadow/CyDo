module cydo.agent.contract;

import std.typecons : Nullable;

import ae.utils.json : JSONOptional;
import ae.utils.time.types : AbsTime;
import ae.utils.promise : Promise;

import cydo.protocol : TranslatedEvent;
import cydo.domain.policy.permissions : PermissionSettings;
import cydo.agent.session : AgentSession;
import cydo.runtime.config : AgentDriver, ModelSpec;
import cydo.runtime.launch.sandbox_paths : SandboxPaths;
import cydo.runtime.launch.types : NativeHistoryProfile, NativeHistoryRule,
	ProcessLaunch;

/// Per-session configuration passed to createSession.
struct SessionConfig
{
	string model;              /// CLI model alias (e.g., "haiku", "sonnet", "opus"); null = default
	string effort;             /// Reasoning/thinking effort; empty = the driver's default
	string appendSystemPrompt; /// Appended to the default system prompt; null = none
	string[string] toolPlaceholders; /// Pre-formatted text for MCP tool descriptions
	string[] includeTools;     /// MCP tool names visible to this session (only these appear in tools/list)
	bool allowNativeSubagents; /// When true, don't disable Claude's built-in Task tool
	bool allowScheduledWakeups; /// When true, the agent may schedule prompts that start a later turn
	string workspace;          /// Workspace name (Codex also uses the task identity to select its owner)
	string workDir;            /// Working directory for the session
	string tasksDir;           /// The directory of all tasks' directories: the task's own (notes, output) and the ones it reads (children's plans and outputs); exists at launch; empty = none
	string agentName;          /// User-chosen agent name (config key) — populates SessionInitEvent.agent_name
	string mcpSocketPath;      /// Absolute path to the backend's UNIX socket for MCP proxy
	PermissionSettings permissions; /// How the workspace decides on tool calls
}

/// Result from a rewindFiles call.
struct RewindResult
{
	bool success;
	string output; /// stdout from --rewind-files; contains file list on success, error on failure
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

unittest
{
	assert(FileRevertPreview(Nullable!(string[])(["/work/empty.txt"]), 0, 0).changesFiles());
	assert(!FileRevertPreview(Nullable!(string[])([]), 1, 1).changesFiles());
	assert(FileRevertPreview(Nullable!(string[]).init, 0, 1).changesFiles());
	assert(!FileRevertPreview.init.changesFiles());
}

/// Lightweight info from directory scanning — no file reads.
struct DiscoveredSession
{
	string sessionId;   /// Opaque agent-meaningful identifier (UUID, path-based ID, etc.)
	long mtime;         /// Modification time (SysTime.stdTime) — for cache invalidation
	string exactHistoryPath; /// Transient absolute locator from this discovery scan
}

/// Metadata extracted by reading session content.
struct SessionMeta
{
	string title;       /// Driver-resolved display title: native rename, auto title, or first user message.
	string projectPath; /// Starting working directory as recorded in the session content
	bool hasMessages;   /// A user message was found. Implies a non-empty title.
}

enum PersistedHistoryBoundaryKind
{
	user,
	provisional_user,
	agent_turn,
}

/// Persisted history boundary with its public kind and optional checkpoint.
/// An anchor may match consecutive records of one Claude API message. Fork
/// keeps through the last match; undo cuts before the first.
struct PersistedHistoryBoundary {
	string anchor;
	PersistedHistoryBoundaryKind kind;
	string checkpointUuid;
	int sourceLine;
}

/// Pure result of a driver repairing its persisted interrupted-tool-call
/// records. `removedInterruptionUuid` names the exact native user record that
/// was removed; it remains null unless that record was structurally proven.
/// The on-disk helper exposes this identity to callers only after it writes
/// `lines` successfully.
class InterruptedToolCallRepair
{
	string[] lines;
	string removedInterruptionUuid;

	this(string[] lines, string removedInterruptionUuid = null)
	{
		this.lines = lines;
		this.removedInterruptionUuid = removedInterruptionUuid;
	}
}

/// Translation delegates owned by one load of a native transcript.
struct HistoryReplay
{
	TranslatedEvent[] delegate(string line, int lineNum) translateHistoryLine;
	TranslatedEvent[] delegate() finishHistoryReplay;
}

/// Describes an agent type: its sandbox requirements, git identity,
/// and how to create sessions. Separates agent metadata from
/// the runtime AgentSession interface.
interface Agent
{
	/// Add joined sandbox requirements and environment for this agent software.
	/// Drivers cannot write declarations and must never downgrade access.
	void configureSandbox(ref SandboxPaths paths, ref string[string] env);

	/// Opt-in Git identity for commits made by this agent.
	@property string gitName();

	/// ditto
	@property string gitEmail();

	/// The registered driver this Agent implements (claude/codex/copilot).
	/// Used for code paths that switch on driver-specific behavior
	/// (history rollback, Codex app-server teardown, Claude anchors).
	@property AgentDriver driver();

	/// Native-history profile selection declared by this concrete driver.
	@property NativeHistoryRule nativeHistoryRule();

	/// Resolve the executable name/path to launch for this agent using the
	/// effective sandbox environment (including config-provided overrides).
	string executableName(string[string] env);

	/// Create a new session (or resume an existing one).
	/// launch carries the full process launch context, including the command
	/// prefix used to enforce sandbox policy and the effective working directory.
	/// tid identifies the task for MCP tool routing.
	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init);

	/// Extract the canonical result text from an agent output line.
	/// Returns empty string if the line is not a result event.
	string extractResultText(string line);

	/// Extract assistant message text from an agent output line.
	/// Returns empty string if the line is not an assistant message.
	string extractAssistantText(string line);

	/// Set config-driven model alias overrides.
	/// These take precedence over the hardcoded defaults in resolveModelSpec.
	void setModelAliases(ModelSpec[string] aliases);

	/// The configured keyword of CyDo's [<keyword>: …] system framing.
	void setSystemKeyword(string keyword);

	/// Map a model class label to the driver-specific model name and launch
	/// parameters. "small"/"medium"/"large" have per-driver defaults; any other
	/// label resolves to itself unless overridden.
	ModelSpec resolveModelSpec(string modelClass);

	/// Locate the agent's history file for a session in an exact configured
	/// profile. Returns null when the session cannot be found there; callers
	/// own the existence check on the returned path.
	string historyPath(string sessionId, const ref NativeHistoryProfile profile);

	/// Record a session's exact history locator that CyDo learned outside the
	/// driver's own lookup (live session start, fork creation, discovery
	/// import), so subsequent historyPath calls resolve it without rescanning.
	void registerHistoryPath(string sessionId, string path,
		const ref NativeHistoryProfile profile);

	/// Compute the destination for a generic JSONL history fork, next to the
	/// fork's source history file so the agent resolves the forked session the
	/// same way it resolved the source.
	/// Codex native forks obtain their path from the thread RPC instead.
	string createHistoryForkDestination(string sessionId, string sourceHistoryPath,
		const ref NativeHistoryProfile profile);

	/// Create fresh translation state owned by one history loader.
	HistoryReplay createHistoryReplay();

	/// Path to the last-created MCP config temp file, or null if none.
	/// Used for cleanup tracking (the file should be deleted when the
	/// session exits).
	@property string lastMcpConfigPath();

	/// Rewrite session ID references in a JSONL line during fork.
	/// Each agent knows its own session ID field names.
	string rewriteSessionId(string line, string oldId, string newId);

	/// The 1-based lines of a whole history file that are not part of the
	/// conversation the agent continues: turns it rolled back or rewound
	/// in place and the bookkeeping of messages consumed on those turns.
	/// Readers interpreting the file as a conversation skip these lines;
	/// line numbers stay stable.
	bool[int] inactiveHistoryLines(string content, string path = null);

	/// Extract persisted history boundaries with explicit kinds.
	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string content, int lineOffset = 0);

	/// Repair a persisted session file after CyDo deliberately interrupted an
	/// in-flight MCP tool call, which the harness records as a rejection or
	/// abort. `lines` is the whole session file split into lines; `toolName` is
	/// CyDo's canonical MCP tool name; `resultText` is the result CyDo intended
	/// to deliver. Returns repaired lines, or null if the expected shape is not
	/// present. Pure and non-throwing: an unrecognised shape returns null.
	/// A matching repair may omit removedInterruptionUuid when it rewrites only
	/// the tool result and finds no structurally linked interruption record.
	InterruptedToolCallRepair repairInterruptedToolCall(string[] lines, string toolName,
		string resultText);

	/// Check whether a raw JSONL line (at 1-based lineNum) matches a fork ID.
	/// Used by truncation/fork logic to find the cut point.
	bool forkIdMatchesLine(string line, int lineNum, string forkId);

	/// The 1-based lines of every queue record belonging to messages whose
	/// outcome lies on `dropped` lines in the whole history file, including
	/// outcomes recorded as queue operations.
	bool[int] historyLinesDependentOn(string content, scope bool delegate(int line) dropped, string path = null);

	/// Whether the JSONL message editor can rewrite this driver's user records.
	@property bool supportsJsonlMessageEditing() const;

	/// Match the persisted record targeted by a message edit.
	bool historyRecordIdMatchesLine(string line, int lineNum, string recordId);

	/// Whether a JSONL line represents a forkable message (user or assistant).
	/// Used for counting messages in undo preview.
	bool isForkableLine(string line);

	/// Whether a translated event represents a completed turn.
	bool isTurnResult(string translated);

	/// Whether a persisted row represents a user prompt for steering bookkeeping.
	bool isHistoryPrompt(string rawLine);

	/// When `rawLine`, a line of this agent's file-backed transcript, records
	/// conversation work, the time it was recorded. Null for bookkeeping records
	/// (session start/stop, metadata) and for work records that carry no time.
	/// Throws on a line that is not a record of this agent's format.
	Nullable!AbsTime workRecordTime(string rawLine);

	/// Whether this agent requires the Bash MCP tool.
	/// When false, the Bash tool is excluded from the MCP tools/list.
	@property bool needsBash();

	/// Whether this agent supports reverting file changes.
	/// When false, the UI should hide/disable the file revert option.
	@property bool supportsFileRevert();

	@property bool supportsLiveModelChange();

	/// Accepted effort values for a driver with a closed vocabulary.
	/// Null means values are model-defined for drivers that support effort.
	@property const(string)[] effortLevels();

	/// Whether this agent reliably supports task system prompts in the
	/// developer/system channel.
	/// When false, CyDo prepends rendered task system prompts to user input.
	@property bool supportsDeveloperPrompt();

	/// Revert files to the state after a given message UUID.
	/// Only called when supportsFileRevert is true.
	/// The rewind subprocess runs in launch.workDir.
	RewindResult rewindFiles(string sessionId, string afterUuid, ProcessLaunch launch);

	/// Enumerate all persisted sessions for this agent type.
	/// Each session ID appears at most once per profile. Drivers whose storage
	/// can hold multiple files for one ID resolve those duplicates themselves.
	/// Returns lightweight info from directory scanning / DB query only — no content reads.
	/// Must be safe to call from a background thread (no shared mutable state).
	DiscoveredSession[] enumerateAllSessions(const ref NativeHistoryProfile profile);

	/// Return display-truncated names stored outside session content, keyed by session ID.
	/// A missing entry means the harness has no external name for that session.
	/// Must be safe to call from a background thread (no shared mutable state).
	string[string] readSessionNames(const ref NativeHistoryProfile profile);

	/// Extract metadata (driver-resolved title, project path) from persisted session content.
	/// Bound reads where possible, for example to a head window and a tail window.
	/// Must be safe to call from a background thread (pure I/O, no shared mutable state).
	SessionMeta readSessionMeta(const ref DiscoveredSession session);

	/// Run a one-shot LLM completion using the supplied process launch context.
	/// `workspace` is the workspace of the task's sessions. Drivers that host
	/// one-shots on a task's pooled process use it with `launch` to select that process.
	Promise!string completeOneShot(string prompt, string modelClass,
		ProcessLaunch launch, string workspace);
}

/// Build the exception for a failed one-shot, with a bounded agent diagnostic.
Exception oneShotFailure(string summary, string detail)
{
	import std.array : appender, array;
	import std.regex : ctRegex, replaceAll;
	import std.string : strip;
	import std.utf : UTFException, byDchar, decode, replacementDchar, toUTF8;

	enum escapes = ctRegex!(
		r"(?:\x1b\[|\u009b)[^@-~\x1b\x18\x1a\u009c]*(?:[@-~\x18\x1a\u009c]|$)?"
		~ r"|(?:\x1b\]|\u009d)[^\x07\x1b\x18\x1a\u009c]*(?:\x1b\\|[\x07\x18\x1a\u009c])?"
		~ r"|(?:\x1b[PX^_]|[\u0090\u0098\u009e\u009f])[^\x1b\x18\x1a\u009c]*(?:\x1b\\|[\x18\x1a\u009c])?"
		~ r"|\x1b[ -/]*[0-~\x18\x1a\u009c]?"
		~ r"|[\x00-\x08\x0b-\x1f\x7f-\u009f]");

	auto decoded = appender!string;
	for (size_t index; index < detail.length;)
	{
		auto firstByte = cast(ubyte) detail[index];
		if (firstByte >= 0x80 && firstByte <= 0x9f)
		{
			decoded.put(cast(dchar) firstByte);
			++index;
			continue;
		}

		auto start = index;
		try
			decoded.put(decode(detail, index));
		catch (UTFException)
		{
			decoded.put(replacementDchar);
			index = start + 1;
		}
	}
	auto clean = decoded.data.replaceAll(escapes, "").strip();
	auto codePoints = clean.byDchar.array;
	if (codePoints.length > 1000)
		clean = "…" ~ codePoints[$ - 1000 .. $].toUTF8;
	return new Exception(clean.length ? summary ~ ": " ~ clean : summary);
}

unittest
{
	import std.array : array, join;
	import std.range : repeat;
	import std.utf : validate;

	auto detail = "é".repeat(1000).array.join ~ "z";
	foreach (input, expected; [
		"": "failed",
		" \x1b[31mred\x1b[0m\x1b]title\a\x01\n\tline ": "failed: red\n\tline",
		"\u009b31mred\u009b0m": "failed: red",
		"\u009d0;title\u009c\x1b]0;title\u009cdiag\u0085\x7f": "failed: diag",
		"\x1bPterminal data\x1b\\\x1b(Bdiag": "failed: diag",
		"\x9b31mboom\x9b0m": "failed: boom",
		"left\x9dtitle\x9cright": "failed: leftright",
		"\x1b]title\x9cactual cause": "failed: actual cause",
		"\x1b]title\xe2\x9cactual cause": "failed: actual cause",
		"left\x1b$(Cright": "failed: leftright",
		"éœ☃": "failed: éœ☃",
		"\xff": "failed: \ufffd",
		"start\xe2\x82": "failed: start\ufffd",
		detail: "failed: …" ~ detail["é".length .. $],
	])
	{
		auto message = oneShotFailure("failed", input).msg;
		validate(message);
		assert(message == expected, message);
	}
}

struct DriverHistoryLaunch
{
	ProcessLaunch processLaunch;
	SessionConfig sessionConfig;
}

struct DriverHistory
{
	/// Boundaries are embedded in the translated event JSON.
	TranslatedEvent[] events;
	ubyte mode;
}

interface DriverServedHistoryAgent : Agent
{
	/// Reject with the detail to display when history is unavailable.
	/// Use the server of `currentOwner` when a session is attached at launch.
	/// Otherwise `obtainLaunch` provides the launch of the task's own process.
	/// `liveTurnIds` returns the turns delivered live to the history generation,
	/// including turns from sessions that attach or leave during the read.
	/// The driver can consult `currentOwner` again to wait for a pending turn start.
	Promise!DriverHistory loadHistory(string sessionId,
		const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
		const(bool[string]) delegate() liveTurnIds,
		DriverHistoryLaunch delegate() obtainLaunch);
}

@("Translated assistant text comes from the top-level text item")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.agent.resolver : createAgentByDriver;
	import cydo.runtime.config : AgentDriver;

	foreach (driver; [AgentDriver.claude, AgentDriver.codex, AgentDriver.copilot])
	{
		auto agent = createAgentByDriver(driver);
		assertThrown!AssertError(agent.extractAssistantText(
			`{"type":"item/started","item_type":"text","text":"assistant reply"`));
		assert(agent.extractAssistantText(
			`{"item_id":"text-1","item_type":"text","text":"assistant reply","type":"item\/started"}`)
			== "assistant reply");
		assert(agent.extractAssistantText(
			`{"item_id":"tool-1","item_type":"tool_use","text":"observable if misclassified","input":{"type":"item/started","item_type":"text","text":"decoy"},"type":"item/started"}`)
			== "");
		assert(agent.extractAssistantText(
			`{"item_type":"text","text":"observable if misclassified","input":{"type":"item/started"},"type":"item/completed"}`)
			== "");
	}
}

@("Translated result text comes from the top-level turn result")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.agent.resolver : createAgentByDriver;
	import cydo.runtime.config : AgentDriver;

	foreach (driver; [AgentDriver.claude, AgentDriver.codex, AgentDriver.copilot])
	{
		auto agent = createAgentByDriver(driver);
		assertThrown!AssertError(agent.extractResultText(
			`{"type":"turn/result","result":"turn summary"`));
		assert(agent.extractResultText(
			`{"result":"turn summary","type":"turn\/result"}`) == "turn summary");
		assert(agent.extractResultText(
			`{"item_id":"tool-1","item_type":"tool_use","result":"observable if misclassified","input":{"type":"turn/result","result":"decoy"},"type":"item/started"}`)
			== "");
	}
}

@("Only Claude accepts the legacy result type")
unittest
{
	import cydo.agent.resolver : createAgentByDriver;
	import cydo.runtime.config : AgentDriver;

	foreach (driver; [AgentDriver.claude, AgentDriver.codex, AgentDriver.copilot])
	{
		auto agent = createAgentByDriver(driver);
		assert(agent.extractResultText(`{"result":"legacy reply","type":"result"}`)
			== (driver == AgentDriver.claude ? "legacy reply" : ""));
		assert(agent.extractResultText(
			`{"item_type":"tool_use","result":"decoy","input":{"type":"result"},"type":"item/started"}`) == "");
	}
}

@("Only a top-level translated turn result completes the turn")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.agent.resolver : createAgentByDriver;
	import cydo.runtime.config : AgentDriver;

	foreach (driver; [AgentDriver.claude, AgentDriver.codex, AgentDriver.copilot])
	{
		auto agent = createAgentByDriver(driver);
		assertThrown!AssertError(agent.isTurnResult(
			`{"type":"turn/result","result":"turn summary"`));
		assert(!agent.isTurnResult(
			`{"item_id":"tool-1","item_type":"tool_use","input":{"type":"turn/result","result":"decoy"},"type":"item/started"}`));
		assert(agent.isTurnResult(`{"result":"turn summary","type":"turn\/result"}`));
	}
}
