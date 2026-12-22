module cydo.agent.contract;
import std.traits : FieldNameTuple;
import cydo.agent.history_index : HistoryLocatorIndex;

import cydo.foundation.platform.process : EnvironmentEntry;
import std.exception : enforce;
import cydo.foundation.platform.fs : exists = pathExists, isFile = pathIsFile;
import std.path : isAbsolute;
import std.stdio : File;
import std.typecons : Nullable;

import cydo.foundation.json : isOwnedJson, JSONFragment, JSONOptional;
import ae.utils.time.types : AbsTime;
import ae.utils.promise : Promise;

import cydo.protocol : TaskResourceKind, TranslatedEvent, FileRevertPreview, FileRevertSkips;
import cydo.domain.policy.permissions : PermissionSettings;
import cydo.agent.session : AgentSession;


import cydo.runtime.config : AgentDriver, ModelSpec;
import cydo.runtime.launch.sandbox_paths : SandboxPaths;
import cydo.runtime.launch.types : NativeHistoryProfile, NativeHistoryRule,
	ProcessLaunch, ResolvedSandbox;

/// Per-session configuration passed to createSession.
struct SessionConfig
{
	string model;              /// CLI model alias (e.g., "haiku", "sonnet", "opus"); null = default
	string effort;             /// Reasoning/thinking effort; empty = the driver's default
	string appendSystemPrompt; /// Appended to the default system prompt; null = none
	string[string] toolPlaceholders; /// Pre-formatted text for MCP tool descriptions
	string[] includeTools;     /// MCP tool names visible to this session (only these appear in tools/list)
	bool allowNativeSubagents; /// Enable the harness's native subagent tools
	bool allowScheduledWakeups; /// When true, the agent may schedule prompts that start a later turn
	string workspace;          /// Workspace name (Codex also uses the task identity to select its owner)
	string workDir;            /// Working directory for the session
	string tasksDir;           /// The directory of all tasks' directories: the task's own (notes, output) and the ones it reads (children's plans and outputs); exists at launch; empty = none
	string agentName;          /// User-chosen agent name (config key) — populates SessionInitEvent.agent_name
	string mcpSocketPath;      /// Absolute path to the backend's UNIX socket for MCP proxy
	PermissionSettings permissions; /// How the workspace decides on tool calls
	string agenticWaitGuidance; /// Codex: replaces the base prompt's 60-second wait limit in agentic tasks; null = stock base prompt
}

/// Result from a rewindFiles call.
struct RewindResult
{
	bool success;
	string output; /// Merged CLI output, with any recognized skip warning removed on success.
	Nullable!FileRevertSkips skipped;
}

static assert(isOwnedJson!RewindResult);

struct FileRewind
{
	string output;
	Nullable!FileRevertSkips skipped;
}
static assert(isOwnedJson!FileRewind);


unittest
{
	assert(FileRevertPreview(Nullable!(string[])(["/work/empty.txt"]), Nullable!uint(0), Nullable!uint(0)).changesFiles());
	assert(!FileRevertPreview(Nullable!(string[])([]), Nullable!uint(1), Nullable!uint(1)).changesFiles());
	assert(FileRevertPreview(Nullable!(string[]).init, Nullable!uint(0), Nullable!uint(1)).changesFiles());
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
	string ownerSessionId; /// Native parent session ID, empty for a root session.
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
struct HistoryTarget
{
	TaskResourceKind kind;
	string id;

	@property bool isSession() const { return kind == TaskResourceKind.whole_session; }
}

static assert(isOwnedJson!HistoryTarget);

struct HistoryReplay
{
	TranslatedEvent[] delegate(string line, int lineNum) translateHistoryLine;
	TranslatedEvent[] delegate() finishHistoryReplay;
	TranslatedEvent[] delegate() flushHistoryReplay;
}

struct ResourceLiveState
{
	bool ownerAlive;
	Nullable!bool canAcceptDirectInput;
	bool resourceRunning;
	bool routeAttached;
	/// The current route and its live owner both accept input. Gate virtual
	/// send and draft on this bit. Drivers choose whether to gate respond.
	/// Copilot subagents can stop through the owner. Virtual kinds cannot
	/// resume, configure or ask a target.
	bool routeInputOpen;
	bool resourceAcceptsInput;
	bool ownerInputClosed;
	bool sendNowUnavailable;
	bool resourceEndPending;
}

enum ActionState : ubyte
{
	unsupported,
	available,
	ownerStopped,
	routeDetached,
	routeInputClosed,
	notRunning,
	running,
	endPending,
}

struct ActionSupport
{
	ActionState send;
	ActionState interrupt;
	ActionState stop;
	ActionState resume;
	ActionState fork;
	ActionState undo;
	ActionState edit_message;
	ActionState edit_raw_event;
	ActionState unsend;
	ActionState send_now;
	ActionState draft;
	ActionState configure;
	ActionState respond;
	ActionState approve_retry;
	ActionState manage;
	ActionState promote;
	ActionState ask_target;
	ActionState file_revert;
	ActionState background_tool_call;
	ActionState mcp_status, mcp_reconnect, mcp_toggle;
}

enum wholeSessionCapabilities = ActionSupport(
	send: ActionState.available, interrupt: ActionState.available, stop: ActionState.available, resume: ActionState.available, fork: ActionState.available,
	undo: ActionState.available, draft: ActionState.available, configure: ActionState.available, respond: ActionState.available, manage: ActionState.available,
	ask_target: ActionState.available, background_tool_call: ActionState.available);

/// Describes an agent type: its sandbox requirements, git identity,
/// and how to create sessions. Separates agent metadata from
/// the runtime AgentSession interface.

interface Agent
{
	/// Null when historyPath needs no prepared index.
	@property HistoryLocatorIndex historyLocatorIndex();

	/// Add joined sandbox requirements and environment for this agent software.
	/// Drivers cannot write declarations and must never downgrade access.
	void configureSandbox(ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv);

	/// Opt-in Git identity for commits made by this agent.
	@property string gitName();

	/// ditto
	@property string gitEmail();

	/// The registered driver this Agent implements (claude/codex/copilot).
	/// Used for code paths that switch on driver-specific behavior
	/// (history rollback, Codex app-server teardown, Claude anchors).
	@property AgentDriver driver();

	string imageInputRefusal(TaskResourceKind kind) pure;
	ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure;

	/// Native-history profile selection declared by this concrete driver.
	@property NativeHistoryRule nativeHistoryRule();

	/// Resolve the executable name/path to launch for this agent using the
	/// effective sandbox environment (including config-provided overrides).
	string executableName(const string[string] env);
	string unavailableReason(const ref ResolvedSandbox sandbox);

	/// Create a new session (or resume an existing one).
	/// launch carries the full process launch context, including the command
	/// prefix used to enforce sandbox policy and the effective working directory.
	/// tid identifies the task for MCP tool routing. No session callback may
	/// fire before this returns. Synchronous failures throw. Later failures
	/// are reported through onEnding and onExit.
	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init);

	/// Extract the canonical result text from an agent output line.
	/// Returns empty string if the line is not a result event.
	string extractResultText(string line);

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
	/// profile. Requires the profile's index to be prepared when historyLocatorIndex
	/// is non-null. Returns null when the session cannot be found there. Callers
	/// own the existence check on the returned path.
	string historyPath(string sessionId, const ref NativeHistoryProfile profile, HistoryTarget target = HistoryTarget.init);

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
	HistoryReplay createHistoryReplay(HistoryTarget target = HistoryTarget.init);
	ResourceDiscovery[] discoverResources(const ref HistoryAccess owner, string content);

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
	bool[int] inactiveHistoryLines(string content, string path = null, HistoryTarget target = HistoryTarget.init);

	/// Extract persisted history boundaries with explicit kinds.
	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string content, int lineOffset = 0);

	/// Repair a persisted session file after CyDo deliberately interrupted an
	/// in-flight MCP tool call, which the harness records as a rejection or
	/// abort. `lines` is the whole session file split into lines; `toolName` is
	/// CyDo's canonical MCP tool name; `resultText` is the result CyDo intended
	/// to deliver, with optional structured metadata. Returns repaired lines,
	/// or null if the expected shape is not present. Pure and non-throwing:
	/// an unrecognised shape returns null.
	/// A matching repair may omit removedInterruptionUuid when it rewrites only
	/// the tool result and finds no structurally linked interruption record.
	InterruptedToolCallRepair repairInterruptedToolCall(string[] lines, string toolName,
		string resultText, JSONFragment structuredContent);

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

	@property bool supportsLiveModelChange();
	@property bool supportsSteering();

	/// Accepted effort values for a driver with a closed vocabulary.
	/// Null means values are model-defined for drivers that support effort.
	@property const(string)[] effortLevels();

	/// Whether this agent reliably supports task system prompts in the
	/// developer/system channel.
	/// When false, CyDo prepends rendered task system prompts to user input.
	@property bool supportsDeveloperPrompt();

	/// Revert files to the state after a given message UUID.
	/// Only called when the task supports file revert.
	/// The rewind subprocess runs in launch.workDir.
	Promise!RewindResult rewindFiles(string sessionId, string afterUuid, ProcessLaunch launch);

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

/// Driver whose ACP toolCallId is not propagated to MCP.
interface UncorrelatedMcpAgent {}

/// Driver whose sessions implement NativeTitleSource and, in CyDo's launch
/// mode, assign a title to a fresh conversation themselves.
interface NativeTitleAgent {}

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

enum DriverHistoryLockPolicy { wait, failIfBusy }

final class DriverHistoryLaunch
{
	int tid;
	DriverHistoryLockPolicy lockPolicy;
	ProcessLaunch processLaunch;
	SessionConfig sessionConfig;

	@disable this();

	this(int tid, DriverHistoryLockPolicy lockPolicy, ProcessLaunch processLaunch, SessionConfig sessionConfig)
	{
		import std.exception : enforce;
		enforce(tid > 0, "Driver history launch requires a task ID");
		this.tid = tid;
		this.lockPolicy = lockPolicy;
		this.processLaunch = processLaunch;
		this.sessionConfig = sessionConfig;
	}
}

static foreach (field; FieldNameTuple!DriverHistoryLaunch)
	static if (field != "processLaunch")
		static assert(isOwnedJson!(typeof(__traits(getMember, DriverHistoryLaunch, field))));

struct DriverHistory
{
	/// Boundaries are embedded in the translated event JSON.
	TranslatedEvent[] events;
	ubyte mode;
	ResourceDiscovery[] resources;
	/// The current request can consume this prefix, but the next must re-read it.
	bool recheckResource;
	/// Native replay turns, including those without a visible history boundary.
	string[] nativeTurnIds;
	/// Valid only for virtual targets.
	bool missingResource;
}

static assert(isOwnedJson!DriverHistory);

interface NativeSessionMetadataAgent : Agent
{
	/// Resolve native metadata for the profile in a single agent operation.
	Promise!(SessionMeta[string]) listNativeSessionMetadata(ProcessLaunch launch);
}

/// Repair a shutdown rejection for an accepted, parked tool call by native ID.
interface ShutdownToolResultRepair : Agent
{
	InterruptedToolCallRepair repairShutdownToolResult(string[] lines, string toolUseId,
		lazy string resultText);
}

interface DriverServedHistoryAgent : Agent
{
	/// Reject with the detail to display when history is unavailable.
	/// Use the server of `currentOwner` when a session is attached at launch.
	/// Otherwise `obtainLaunch` resolves asynchronously with a launch for the task.
	/// It may be the launch of a session that attached while the read was waiting.
	/// The driver must keep the history pending until the launch promise settles.
	/// `liveTurnIds` returns the turns delivered live to the history generation,
	/// including turns from sessions that attach or leave during the read.
	/// Writable route history ends where the route's live rows begin.
	/// The driver can consult `currentOwner` again to wait for a pending turn start.
	/// A read interrupted by its owner's exit may consult `currentOwner` and
	/// `obtainLaunch` again after the owner's onExit callback has returned.
	Promise!DriverHistory loadHistory(string sessionId,
		const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
		const(bool[string]) delegate() liveTurnIds,
		Promise!DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init);
}

struct TaskResource
{
	TaskResourceKind kind;
	string id;

	bool isVirtual() const pure
	{
		return kind != TaskResourceKind.whole_session;
	}
}

enum ResourceRunState
{
	unknown,
	running,
	finished,
	failed,
	missing,
}

struct ResourceDiscovery
{
	TaskResource resource;
	string parentId;
	string title;
	ResourceRunState runState;
	Nullable!bool directInput;
	string toolUseId;
	string runId;
	string discoverySource;
	Nullable!ulong historyByteLimit;
	/// Native work span in StdTime; 0 when unknown.
	long createdAt;
	long lastActive;
}

enum TaskHistoryResolutionKind
{
	noSession,
	access,
	orphanAgent,
	unavailable,
	missingResource,
}

struct HistoryAccess
{
	Agent agent;
	NativeHistoryProfile profile;
	string sessionId;
	HistoryTarget target;
	Nullable!ulong byteLimit;
	private string path_;
	private DriverServedHistoryAgent historyDriver_;
	Nullable!string previewWorkspace;

	this(Agent agent, NativeHistoryProfile profile, string sessionId, string path,
		HistoryTarget target = HistoryTarget.init)
	{
		this.agent = agent;
		this.profile = profile;
		this.sessionId = sessionId;
		this.target = target;
		assert(driverServingHistory(agent) is null,
			"A driver-served transcript cannot use file history access");
		path_ = path;
	}

	static DriverServedHistoryAgent driverServingHistory(Agent agent)
	{
		return cast(DriverServedHistoryAgent) agent;
	}

	static HistoryAccess driverServed(DriverServedHistoryAgent driver,
		NativeHistoryProfile profile, string sessionId, HistoryTarget target = HistoryTarget.init)
	{
		assert(driver !is null);
		HistoryAccess access;
		access.agent = driver;
		access.profile = profile;
		access.sessionId = sessionId;
		access.target = target;
		access.historyDriver_ = driver;
		return access;
	}

	@property bool isDriverServed() const { return historyDriver_ !is null; }

	@property DriverServedHistoryAgent historyDriver()
	{
		assert(isDriverServed);
		return historyDriver_;
	}

	@property string path() const
	{
		assert(!isDriverServed, "Driver-served history has no file path");
		return path_;
	}
}

static foreach (field; FieldNameTuple!HistoryAccess)
	static if (field != "agent" && field != "historyDriver_")
		static assert(isOwnedJson!(typeof(__traits(getMember, HistoryAccess, field))));

enum UnavailableHistoryKind
{
	context,
	profilePath,
	driverRead,
}

struct UnavailableHistory
{
	UnavailableHistoryKind kind;
	string agentName;
	string sessionId;
	string detail;
	NativeHistoryRule rule;
	NativeHistoryProfile profile;
}

struct TaskHistoryResolution
{
	// The mapped owner distinguishes live access from the same configured path.
	import cydo.agent.session : AgentSession;
	AgentSession resourceOwnerSession;
	Agent resourceOwnerAgent;
	ulong resourceOwnerHistoryLineage;
	NativeHistoryProfile missingResourceProfile;
	string missingResourceSessionId;

	private bool matchesResourceOwner(const ref TaskHistoryResolution other) const
	{
		return resourceOwnerSession is other.resourceOwnerSession
			&& resourceOwnerAgent is other.resourceOwnerAgent
			&& resourceOwnerHistoryLineage == other.resourceOwnerHistoryLineage;
	}

	private bool matchesResourceAccess(const ref TaskHistoryResolution other) const
	{
		return access_.agent is other.access_.agent && access_.profile.sameHistory(other.access_.profile)
			&& access_.sessionId == other.access_.sessionId && access_.target == other.access_.target
			&& access_.path_ == other.access_.path_ && access_.byteLimit == other.access_.byteLimit;
	}

	bool matchesResourceHistory(const ref TaskHistoryResolution other) const
	{
		if (kind_ != other.kind_ || !matchesResourceOwner(other))
			return false;
		final switch (kind_)
		{
		case TaskHistoryResolutionKind.access:
			return matchesResourceAccess(other);
		case TaskHistoryResolutionKind.unavailable:
			return unavailable_ == other.unavailable_;
		case TaskHistoryResolutionKind.noSession:
			return true;
		case TaskHistoryResolutionKind.missingResource:
			return missingResourceProfile.sameHistory(other.missingResourceProfile)
				&& missingResourceSessionId == other.missingResourceSessionId;
		case TaskHistoryResolutionKind.orphanAgent:
			assert(0, "A resource with an orphaned owner resolves as missing");
		}
	}

private:
	TaskHistoryResolutionKind kind_;
	HistoryAccess access_;
	UnavailableHistory unavailable_;
	string orphanAgentName_;
	string orphanSessionId_;

public:
	@property TaskHistoryResolutionKind kind() const { return kind_; }

	static TaskHistoryResolution noSession()
	{
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.noSession;
		return result;
	}

	static TaskHistoryResolution missingResource(
		NativeHistoryProfile profile = NativeHistoryProfile.init, string sessionId = null)
	{
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.missingResource;
		result.missingResourceProfile = profile;
		result.missingResourceSessionId = sessionId;
		return result;
	}

	/// A driver reports absence after access was resolved. Keep that result
	/// until the access identity changes or the pipeline invalidates it.
	void retainMissingDriverResource(const ref TaskHistoryResolution previous)
	{
		if (kind_ != TaskHistoryResolutionKind.access || !access_.isDriverServed
			|| previous.kind_ != TaskHistoryResolutionKind.missingResource
			|| !previous.access_.isDriverServed)
			return;
		if (matchesResourceOwner(previous) && matchesResourceAccess(previous))
			markResourceMissing();
	}

	void markResourceMissing()
	{
		assert(kind_ == TaskHistoryResolutionKind.access && !access_.target.isSession);
		missingResourceProfile = access_.profile;
		missingResourceSessionId = access_.sessionId;
		if (!access_.isDriverServed)
			access_ = HistoryAccess.init;
		kind_ = TaskHistoryResolutionKind.missingResource;
	}

	static TaskHistoryResolution access(HistoryAccess value)
	{
		validateHistoryAccess(value);
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.access;
		result.access_ = value;
		return result;
	}

	static TaskHistoryResolution orphanAgent(string agentName, string sessionId)
	{
		enforce(agentName.length > 0,
			"Orphaned history resolution requires an agent name");
		enforce(sessionId.length > 0,
			"Orphaned history resolution requires a session ID");
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.orphanAgent;
		result.orphanAgentName_ = agentName;
		result.orphanSessionId_ = sessionId;
		return result;
	}

	static TaskHistoryResolution unavailableResourceLookup(string detail)
	{
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.unavailable;
		result.unavailable_ = UnavailableHistory(UnavailableHistoryKind.context, null, null,
			"Resource history lookup failed: " ~ detail);
		return result;
	}

	static TaskHistoryResolution unavailable(UnavailableHistory value)
	{
		enforce(value.agentName.length > 0,
			"Unavailable history resolution requires an agent name");
		enforce(value.sessionId.length > 0,
			"Unavailable history resolution requires a session ID");
		enforce(value.detail.length > 0,
			"Unavailable history resolution requires diagnostic detail");
		if (value.kind == UnavailableHistoryKind.profilePath)
		{
			enforce(value.rule.profileEnvName.length > 0,
				"Profile-path history resolution requires a profile rule");
			enforce(value.profile.root.length > 0 && isAbsolute(value.profile.root),
				"Profile-path history resolution requires an absolute profile root");
			enforce(value.rule.driver == value.profile.driver,
				"Profile-path history rule and profile drivers must match");
		}
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.unavailable;
		result.unavailable_ = value;
		return result;
	}

	HistoryAccess requireAccess() const
	{
		enforce(kind_ == TaskHistoryResolutionKind.access,
			"History resolution does not contain readable history access");
		return cast(HistoryAccess) access_;
	}

	UnavailableHistory requireUnavailable() const
	{
		enforce(kind_ == TaskHistoryResolutionKind.unavailable,
			"History resolution does not contain unavailable-history detail");
		return cast(UnavailableHistory) unavailable_;
	}

	string requireOrphanAgentName() const
	{
		enforce(kind_ == TaskHistoryResolutionKind.orphanAgent,
			"History resolution does not contain an orphaned agent");
		return orphanAgentName_;
	}

	string requireOrphanSessionId() const
	{
		enforce(kind_ == TaskHistoryResolutionKind.orphanAgent,
			"History resolution does not contain an orphaned session ID");
		return orphanSessionId_;
	}
}

struct LiveHistoryContext
{
	Agent agent;
	NativeHistoryProfile profile;
	string sessionId;
	bool resuming;
}

enum LiveHistoryWatchResolutionKind
{
	noLiveBinding,
	awaitingPath,
	target,
}

struct LiveHistoryWatchTarget
{
	LiveHistoryContext context;
	string path;

	package(cydo) bool matchesExactly(
		scope const LiveHistoryWatchTarget other) const
	{
		return context.agent is other.context.agent
			&& context.profile.sameHistory(other.context.profile)
			&& context.sessionId == other.context.sessionId
			&& path == other.path;
	}
}

struct LiveHistoryWatchResolution
{
private:
	LiveHistoryWatchResolutionKind kind_;
	LiveHistoryContext context_;
	LiveHistoryWatchTarget target_;

public:
	@property LiveHistoryWatchResolutionKind kind() const { return kind_; }

	static LiveHistoryWatchResolution noLiveBinding()
	{
		LiveHistoryWatchResolution result;
		result.kind_ = LiveHistoryWatchResolutionKind.noLiveBinding;
		return result;
	}

	static LiveHistoryWatchResolution awaitingPath(LiveHistoryContext context)
	{
		validateLiveHistoryContext(context);
		LiveHistoryWatchResolution result;
		result.kind_ = LiveHistoryWatchResolutionKind.awaitingPath;
		result.context_ = context;
		return result;
	}

	static LiveHistoryWatchResolution target(LiveHistoryWatchTarget value)
	{
		validateLiveHistoryContext(value.context);
		enforce(value.path.length > 0 && isAbsolute(value.path),
			"Live history watch target must be an absolute path");
		LiveHistoryWatchResolution result;
		result.kind_ = LiveHistoryWatchResolutionKind.target;
		result.context_ = value.context;
		result.target_ = value;
		return result;
	}

	LiveHistoryContext requireContext() const
	{
		enforce(kind_ == LiveHistoryWatchResolutionKind.awaitingPath
			|| kind_ == LiveHistoryWatchResolutionKind.target,
			"Live history watch resolution does not contain a context");
		return cast(LiveHistoryContext) context_;
	}

	LiveHistoryWatchTarget requireTarget() const
	{
		enforce(kind_ == LiveHistoryWatchResolutionKind.target,
			"Live history watch resolution does not contain a target");
		return cast(LiveHistoryWatchTarget) target_;
	}
}

private void validateLiveHistoryContext(ref LiveHistoryContext value)
{
	enforce(value.agent !is null,
		"Live history context requires an Agent");
	enforce(value.profile.driver == value.agent.driver,
		"Live history context Agent and profile drivers must match");
	enforce(value.profile.root.length > 0 && isAbsolute(value.profile.root),
		"Live history context requires an absolute profile root");
	enforce(value.sessionId.length > 0,
		"Live history context requires a session ID");
}

private bool isReadableRegularFile(string path)
{
	if (!exists(path) || !isFile(path))
		return false;
	try
	{
		auto file = File(path, "r");
		return true;
	}
	catch (Exception)
		return false;
}

private void validateHistoryAccess(ref HistoryAccess value)
{
	auto context = LiveHistoryContext(value.agent, value.profile, value.sessionId);
	validateLiveHistoryContext(context);
	if (value.isDriverServed)
		return;
	enforce(value.path.length > 0 && isAbsolute(value.path),
		"History access requires an absolute path");
	if (value.target.isSession)
		enforce(isReadableRegularFile(value.path),
			"History access requires an existing readable regular file");
}
