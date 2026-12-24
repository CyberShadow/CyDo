module cydo.domain.tasks.model;


version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;

import core.lifetime : move;

import core.atomic : atomicOp;

import std.datetime.systime : SysTime;

import ae.sys.data : Data;
import ae.sys.dataset : DataVec;
import cydo.foundation.json : JSONFragment, JSONName, JSONOptional, JSONPartial, OwnedJSONFragment, isOwnedJson, jsonParse;
import ae.utils.vec : Vec;
import ae.utils.promise : Promise, PromiseQueue, reject, resolve;
import ae.utils.statequeue : LockingStateQueue;

import cydo.agent.contract : HistoryAccess, HistoryReplay, TaskResource, ResourceDiscovery, ResourceRunState;
import cydo.agent.session : NativeRunView, BackgroundWork, AgentSession, ReturnCause, AgentSubmissionReceipt, EndMode, SessionStartSuperseded, SessionSubmissionCancelled, SubmissionOutcome, TaskWakeFailed;
import cydo.domain.policy.permissions : PermissionPrompt;
import cydo.domain.task_types.definition : TaskTypeDef;
import cydo.protocol : HistoryBoundary, HistoryBoundaryKind, PermissionPromptPayload;
import cydo.protocol : AskUserQuestionDraftAnswer, Base, ConditionCheck, ContentBlock, DraftImage, DraftImageList, OutboxEntry, OutboxItemState, ItemStartedEvent, PermissionPromptDraft, McpStatusSnapshot, McpServerStatus, TaskOverrides, TaskResourceKind, TaskSettingsDefaults, decomposeToolName, FileRevertPreview, PermissionPromptMessage, TaskStatus, UndoPreviewMessage, UndoCountUnit, WsMessage;
import cydo.runtime.launch.types : ProcessLaunch, LaunchLease;
version (unittest) import cydo.runtime.config : AgentDriver;
version (unittest) import cydo.runtime.launch.types : NativeHistoryProfile, testLaunch;
import cydo.protocol.context_order : ContextOrder;
import cydo.protocol.references : UserConsumption, EventFacts, EventKind, ReferenceIndex;
import cydo.protocol.user_event : UserEventInput, replayedMeta;
import cydo.domain.tasks.outline_text : OutlineUserBody, selectOutlineUser;
import cydo.runtime.config : UnsandboxedCommandExecution;
import cydo.domain.storage.persistence : LoadedHistory, OutboxItem, Persistence, logDraftWrite, noSourceLine;
import cydo.domain.tasks.yield_gate : NaggedGates;

import cydo.mcp : McpResult;
import cydo.domain.task_types.definition : PromptTemplate, parsePromptTemplateText, renderPromptTemplate;
import cydo.foundation.text.template_functions : PromptConfigException;
import std.algorithm : any;
import std.exception : enforce;
import std.format : format;
import std.path : buildPath, isAbsolute;
import cydo.foundation.platform.path : expandTilde;
import std.typecons : Nullable, Tuple, nullable;

enum defaultTaskDirTemplate = "{{ data_dir }}/tasks/{{ workspace }}/{{ tid }}";

TaskStatus parseTaskStatus(string value)
{
	switch (value)
	{
	case "pending": return TaskStatus.pending;
	case "active": return TaskStatus.active;
	case "alive": return TaskStatus.alive;
	case "waiting": return TaskStatus.waiting;
	case "sleeping": return TaskStatus.sleeping;
	case "completed": return TaskStatus.completed;
	case "failed": return TaskStatus.failed;
	case "importable": return TaskStatus.importable;
	default: enforce(false, "Unknown persisted task status: " ~ value);
	}
	assert(0);
}

string resolveTaskDir(int tid, string workspace, string workspaceRoot, string dataDir,
	string projectPath, string repoPath, const PromptTemplate taskDirTemplate)
{
	import std.algorithm : endsWith, startsWith;
	import std.path : buildNormalizedPath, dirName, dirSeparator;

	enforce(tid > 0, "Task id must be positive");
	enforce!PromptConfigException(workspace.length > 0, "workspace must not be empty");
	enforce!PromptConfigException(dataDir.isAbsolute, "data_dir must be an absolute path");
	enforce(workspaceRoot.length > 0, "workspace_root must not be empty");
	enforce(taskDirTemplate.text.length > 0, "task_dir template must not be empty");
	string[string] vars = [
		"tid": format!"%d"(tid),
		"workspace": workspace,
		"workspace_root": workspaceRoot,
		"data_dir": dataDir,
		"project_path": projectPath,
		"repo_path": repoPath,
	];

	auto path = expandTilde(renderPromptTemplate(taskDirTemplate, vars));
	enforce!PromptConfigException(path.isAbsolute,
		format!"task_dir must render an absolute path; got '%s' from template '%s'"(path, taskDirTemplate.text));
	auto taskRoot = dirName(buildNormalizedPath(path));
	auto normalizedDataDir = buildNormalizedPath(dataDir);
	auto rootPrefix = taskRoot.endsWith(dirSeparator) ? taskRoot : taskRoot ~ dirSeparator;
	enforce!PromptConfigException(normalizedDataDir != taskRoot && !normalizedDataDir.startsWith(rootPrefix),
		format!"task_dir task root '%s' must not contain data_dir '%s'"(taskRoot, normalizedDataDir));
	return path;
}

@("Task directory templates can render paths under the data directory")
unittest
{
	auto scratch = TestDir("td");
	auto home = ScopedEnv(["HOME": scratch.path]);
	auto dataDir = buildPath(scratch.path, "data");

	string render(string template_)
	{
		return resolveTaskDir(7, "local", scratch.path, dataDir, "", "",
			parsePromptTemplateText(template_));
	}

	assert(render(defaultTaskDirTemplate) == buildPath(dataDir, "tasks", "local", "7"));
	assert(render("{{ data_dir }}/x/{{ tid }}") == buildPath(dataDir, "x", "7"));
	assert(render("{{ data_dir }}/tasks/{{ tid }}") == buildPath(dataDir, "tasks", "7"));
	assert(render("~/t/{{ tid }}") == buildPath(scratch.path, "t", "7"));
}

@("Task directory output must be absolute, failure rows 11–12")
unittest
{
	import std.exception : assertThrown;

	auto scratch = TestDir("td");
	auto home = ScopedEnv(["HOME": scratch.path]);
	auto dataDir = buildPath(scratch.path, "data");
	foreach (template_; ["{% if false %}x{% endif %}", "tasks/{{ tid }}", "~cydo-no-such-user/{{ tid }}"])
		assertThrown!PromptConfigException(resolveTaskDir(7, "local", scratch.path, dataDir, "", "",
			parsePromptTemplateText(template_)));
}

@("Task directory resolution requires a workspace and an absolute data directory")
unittest
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	auto scratch = TestDir("td");
	auto home = ScopedEnv(["HOME": scratch.path]);
	auto template_ = parsePromptTemplateText(defaultTaskDirTemplate);
	foreach (dataDir; ["", "relative"])
	{
		auto error = collectException!PromptConfigException(
			resolveTaskDir(7, "local", scratch.path, dataDir, "", "", template_));
		assert(error !is null);
		assert(error.msg.canFind("data_dir"), error.msg);
	}

	auto error = collectException!PromptConfigException(
		resolveTaskDir(7, "", scratch.path, buildPath(scratch.path, "data"), "", "", template_));
	assert(error !is null);
	assert(error.msg.canFind("workspace"), error.msg);
}

@("Task directory parents must not contain the data directory")
unittest
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	auto scratch = TestDir("td");
	auto home = ScopedEnv(["HOME": scratch.path]);
	auto dataDir = buildPath(scratch.path, "data");
	foreach (template_; ["{{ data_dir }}/{{ tid }}", "{{ data_dir }}/../{{ tid }}",
		"{{ data_dir }}/tasks/../{{ tid }}"])
	{
		auto error = collectException!PromptConfigException(
			resolveTaskDir(7, "local", scratch.path, dataDir, "", "", parsePromptTemplateText(template_)));
		assert(error !is null, template_);
		assert(error.msg.canFind("data_dir"), error.msg);
	}
}

string outputPathForTaskDir(string taskDir)
{
	enforce(taskDir.length > 0, "taskDir must not be empty");
	return buildPath(taskDir, "output.md");
}

enum statusFileName = "STATUS.md";

string statusFilePathForTaskDir(string taskDir)
{
	enforce(taskDir.length > 0, "taskDir must not be empty");
	return buildPath(taskDir, statusFileName);
}

string statusFilePromptVar(ref const TaskTypeDef def, bool interactive, bool singleton, string outputFile)
{
	import cydo.domain.task_types.status_file : evaluateStatusFile;
	import std.path : dirName;

	return evaluateStatusFile(def.status_file, "task type '" ~ def.name ~ "'", def.name, interactive, singleton)
		? statusFilePathForTaskDir(dirName(outputFile)) : "";
}

string worktreePathForTaskDir(string taskDir)
{
	enforce(taskDir.length > 0, "taskDir must not be empty");
	return buildPath(taskDir, "worktree");
}

unittest
{
	import std.exception : assertThrown;
	import std.traits : EnumMembers;

	static foreach (status; EnumMembers!TaskStatus)
		assert(parseTaskStatus(cast(string) status) == status);
	assert(cast(string) TaskStatus.pending == "pending");
	assert(cast(string) TaskStatus.active == "active");
	assert(cast(string) TaskStatus.alive == "alive");
	assert(cast(string) TaskStatus.waiting == "waiting");
	assert(cast(string) TaskStatus.sleeping == "sleeping");
	assert(cast(string) TaskStatus.completed == "completed");
	assert(cast(string) TaskStatus.failed == "failed");
	assert(cast(string) TaskStatus.importable == "importable");
	assert(parseTaskStatus("sleeping") == TaskStatus.sleeping);
	assertThrown!Exception(parseTaskStatus("unknown"));
}

/// The in-memory task for a persisted row, before history and runtime wiring.
TaskData loadedTask(const ref Persistence.TaskRow row, DraftImage[] draftImages)
{
	auto td = TaskData(row.tid, row.workspace, row.projectPath);
	td.agentSessionId = row.agentSessionId;
	td.description = row.description;
	td.firstSubmissionAccepted = row.firstSubmissionAccepted;
	td.paused = row.paused;
	td.entryPoint = row.entryPoint;
	td.taskType = row.taskType;
	td.agentName = row.agentName;
	td.parentTid = row.parentTid;
	if (row.resourceKind.length)
	{
		import std.conv : to;
		td.resource = TaskResource(row.resourceKind.to!TaskResourceKind, row.resourceId);
		td.resourceToolUseId = row.resourceToolUseId;
	}
	td.relationType = row.relationType;
	td.creatorTid = row.creatorTid;
	td.worktreeTid = row.worktreeTid;
	td.taskStartHead = row.taskStartHead;
	td.title = row.title;
	td.overrides = jsonParse!TaskOverrides(row.overrides);
	td.status = parseTaskStatus(row.status);
	td.archived = row.archived;
	td.draft = row.draft;
	td.draftRev = row.draftRev;
	td.draftImages = draftImages;
	td.resultText = row.resultText;
	td.failureText_ = row.failureText.length ? row.failureText : null;
	td.createdAt = row.createdAt;
	td.lastActive = row.lastActive;
	td.naggedYieldGates = NaggedGates(row.naggedYieldGates.ids.dup);
	if (row.yielded)
		td.yieldTurn();
	td.needsAttention = row.needsAttention;
	td.titleGenDone = td.resource.isVirtual || row.title.length > 0;
	return td;
}

string checkoutCwdForProject(string projectPath, string repoPath, string worktreePath)
{
	enforce(worktreePath.length > 0, "worktreePath must not be empty for worktree task");
	if (projectPath.length == 0)
		return worktreePath;
	if (repoPath.length == 0 || repoPath == projectPath)
		return worktreePath;

	import std.path : relativePath;
	auto relProjectPath = relativePath(projectPath, repoPath);
	if (relProjectPath.length == 0 || relProjectPath == ".")
		return worktreePath;
	return buildPath(worktreePath, relProjectPath);
}

/// Snapshot of the on-disk JSONL state at HistoryStore.reset() time.
///
/// Pass to reset() one of:
///   - Watermark.none() — there is no on-disk JSONL to load. The store goes
///     straight to loaded state and accepts live events immediately. Use for
///     brand-new tasks (createTask), tasks without an agent session, and
///     post-truncation paths whose JSONL no longer exists.
///   - Watermark.atBytes(N) — the JSONL holds N bytes at snapshot time. The
///     store enters deferred state; live events are buffered in pendingEvents_
///     and the load() delegate receives N as its maxBytes parameter.
///   - Watermark.unreadable() — the JSONL is expected but cannot be read
///     (orphan agent, missing path). The store enters deferred state so the
///     load() codepath still runs (e.g. to synthesize error events), but the
///     load delegate is invoked with maxBytes==0 and must return
///     LoadedHistory.init.
struct Watermark
{
private:
    ulong bytes_;
    bool deferred_;
    bool driverServed_;

    this(ulong bytes, bool deferred, bool driverServed = false) pure nothrow @safe @nogc
    {
        bytes_ = bytes;
        deferred_ = deferred;
        driverServed_ = driverServed;
    }

public:
    static Watermark none() pure nothrow @safe @nogc { return Watermark(0, false); }
    static Watermark atBytes(ulong bytes) pure nothrow @safe @nogc { return Watermark(bytes, true); }
    static Watermark unreadable() pure nothrow @safe @nogc { return Watermark(0, true); }

    static Watermark driverServed() pure nothrow @safe @nogc { return Watermark(0, true, true); }

    @property bool isDriverServed() const pure nothrow @safe @nogc { return driverServed_; }

    /// Bytes the load() delegate is allowed to read. 0 for none() and unreadable().
    @property ulong maxBytes() const pure nothrow @safe @nogc { return bytes_; }
    /// True when reset() will transition into the deferred state.
    @property bool isDeferred() const pure nothrow @safe @nogc { return deferred_; }
}

Watermark historyWatermark(HistoryAccess access)
{
	return access.isDriverServed ? Watermark.driverServed() : watermarkFromPath(access.path);
}

/// Convenience: snapshot an optional on-disk JSONL into a Watermark.
/// Returns atBytes(getSize(path)) when path is present, none() otherwise.
/// Use in truncation/rollback paths where a missing file means "nothing to
/// load" (loaded state). Orphan handling should call Watermark.unreadable()
/// directly instead — the semantic there is "force deferred even though
/// nothing is readable".
Watermark watermarkFromPath(string path)
{
    import cydo.foundation.platform.fs : exists = pathExists, getSize = pathSize;
    return (path.length > 0 && exists(path))
        ? Watermark.atBytes(getSize(path))
        : Watermark.none();
}

/// Encapsulates per-task history with a watermark/buffer state machine.
///
/// The states:
///   - uninitialized: initial default; every public op (except reset and isLoaded)
///     asserts. Callers must call reset() before any other operation.
///   - loaded: history_ holds the canonical event sequence; pendingEvents_ is empty.
///     All query and mutation operations are available.
///   - deferred: the on-disk JSONL has not been read yet. Live events are buffered
///     in pendingEvents_ until load() is called. Read operations (length, opIndex,
///     opApply, ...) assert isLoaded — callers must call ensureHistoryLoaded first.
///
///   - loading: a driver read is in flight. Live events remain buffered.
///
/// Design rationale:
///   - appendLive routes new events between history_ (loaded) and pendingEvents_
///     (deferred) based on state, so callers cannot append to history without
///     having first loaded it. Read accessors assert loaded state.
///   - The watermark makes the durable-vs-live boundary unambiguous: no event
///     is ever discarded; no content-aware dedup is needed; the two streams meet
///     at a known byte offset.
struct HistoryReplayDelivery
{
	ulong generation;
	size_t length;
}

version (unittest) package(cydo) size_t historyStoreFullTraversals;
version (unittest) package(cydo) size_t historyStoreRawReads;

class ResourceHistoryReplay
{
	HistoryReplay replay;
	int lineNum;
	bool[string] seenUuids;

	this(HistoryReplay replay)
	{
		assert(replay.flushHistoryReplay !is null, "Resource history requires a continuing flush");
		this.replay = replay;
	}

	bool recordRow(string row)
	{
		import cydo.foundation.json : jsonParse;
		@JSONPartial static struct RowIdentity { @JSONOptional string uuid; }
		auto uuid = jsonParse!RowIdentity(row).uuid;
		if (uuid.length == 0)
			return true;
		if (uuid in seenUuids)
			return false;
		seenUuids[uuid] = true;
		return true;
	}
}

static foreach (field; FieldNameTuple!ResourceHistoryReplay)
	static if (field != "replay")
		static assert(isOwnedJson!(typeof(__traits(getMember, ResourceHistoryReplay, field))));

struct ResourceRunTail
{
	private enum Phase { settled, open, ended }
	private string runId_;
	private Phase phase_;
	private ResourceRunState state_;
	// Shared by value projections without mutating the installed tail.
	private struct PriorRun
	{
		string id;
		const(PriorRun)* previous;
	}
	private const(PriorRun)* previousRuns_;

	@property ResourceRunState state() const pure { return state_; }

	void observeWithoutRun(ResourceRunState state)
	{
		assert(state != ResourceRunState.running, "Running resource requires a native run ID");
		if (runId_ is null && state != ResourceRunState.unknown)
			state_ = state;
	}

	struct Transition
	{
		bool invalidate;
	}

	bool holds() const { return phase_ != Phase.settled; }

	Transition observe(string runId, ResourceRunState state)
	{
		assert(runId.length > 0);
		assert(state == ResourceRunState.running || state == ResourceRunState.finished
			|| state == ResourceRunState.failed);
		Transition transition;
		if (runId_ != runId)
		{
			for (auto prior = previousRuns_; prior !is null; prior = prior.previous)
				if (prior.id == runId)
					return transition;
			if (runId_ !is null)
				previousRuns_ = new PriorRun(runId_, previousRuns_);
			transition.invalidate = phase_ == Phase.settled;
			runId_ = runId;
			phase_ = Phase.open;
			state_ = ResourceRunState.running;
		}
		if (phase_ == Phase.open && state != ResourceRunState.running)
		{
			phase_ = Phase.ended;
			state_ = state;
		}
		return transition;
	}

	bool deliver()
	{
		if (phase_ != Phase.ended)
			return false;
		phase_ = Phase.settled;
		return true;
	}

	bool release()
	{
		auto flush = holds;
		runId_ = null;
		previousRuns_ = null;
		phase_ = Phase.settled;
		if (state_ == ResourceRunState.running)
			state_ = ResourceRunState.unknown;
		return flush;
	}
}

@("Resource run tail transitions for every phase")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	alias Phase = ResourceRunTail.Phase;
	foreach (phase; [Phase.settled, Phase.open, Phase.ended])
	{
		auto initial = ResourceRunTail("run", phase, phase == Phase.open
			? ResourceRunState.running : ResourceRunState.finished);
		assert(initial.holds == (phase != Phase.settled));

		foreach (state; [ResourceRunState.running, ResourceRunState.finished, ResourceRunState.failed])
		{
			auto same = initial;
			assert(same.observe("run", state) == ResourceRunTail.Transition.init);
			auto expected = phase == Phase.open && state != ResourceRunState.running ? Phase.ended : phase;
			assert(same.phase_ == expected && same.runId_ == "run");
			assert(same.state == (phase == Phase.open ? state : initial.state));

			auto next = initial;
			auto transition = next.observe("next", state);
			assert(transition.invalidate == (phase == Phase.settled));
			assert(next.observe("run", ResourceRunState.finished) == ResourceRunTail.Transition.init);
			assert(next.runId_ == "next" && next.state == state);
			assert(next.phase_ == (state == ResourceRunState.running ? Phase.open : Phase.ended));
		}

		auto delivered = initial;
		assert(delivered.deliver() == (phase == Phase.ended));
		assert(delivered.phase_ == (phase == Phase.ended ? Phase.settled : phase));
		assert(delivered.runId_ == "run");

		auto released = initial;
		assert(released.release() == (phase != Phase.settled));
		assert(!released.holds && released.runId_ is null);
		assert(released.state == (phase == Phase.open ? ResourceRunState.unknown : initial.state));
	}
	ResourceRunTail fresh;
	assert(!fresh.holds);
	assertThrown!AssertError(fresh.observe("run", ResourceRunState.unknown));
}

private shared ulong nextHistoryGeneration;

struct HistoryStore
{
	@disable void opAssign(HistoryStore);

	import cydo.agent.contract : TaskHistoryResolution, TaskHistoryResolutionKind;
	// Store generation guards async loads and lineage work. Reload can
	// invalidate delivery without replacing the underlying store.
	private ulong generation_;
	private ulong deliveryGeneration_;
	private bool delivered_;
	package(cydo) ContextOrder contextOrder;
	/// A generation identifies a replay. After it changes, replay from scratch.
	/// The replayed content may differ even within the same conversation lineage.
	@property ulong generation() const { return generation_; }
	@property ulong deliveryGeneration() const { return deliveryGeneration_; }
	private ulong lineage_;
	/// The identity of the conversation, independent of any particular replay.
	@property ulong lineage() const { return lineage_; }
	@property Watermark watermark() const { return watermark_; }
private:
    DataVec  history_;
    string[] rawSource_;
    int[]    sourceLine_;
    ReferenceIndex references_;
    int[] base_;
    int[] rowBases_;
    EventFacts[] facts_;
    Nullable!string[size_t] nativeUserOrigins_;
    OutlineUserBody*[] outlineUsers_;
    bool hasSessionInit_;
    int[size_t] anchorBases_;
    int[size_t] launcherBases_;
    OwnedJSONFragment[size_t] ask_;
    static assert(isOwnedJson!(typeof(ask_[size_t.init])));
    UserConsumption[size_t] userConsumption_;
    ulong[size_t] deltaLength_;
    /// dialog_id → sequence of the event that opened the dialog.
    size_t[string] dialogSources_;
    ulong[][size_t] issued_;

    DataVec  pendingEvents_;
    size_t[] bufferedReceiptIndices_;
    size_t[] retainedIndices_;
    string[] pendingRaw_;
    HistoryBoundary deferredTurnBoundary_;
    bool[string] liveNativeTurnIds_;
    string[] nativeTurnIds_;
    enum State : ubyte { uninitialized, loaded, resourceLoaded, resourceProvisional, deferred, resourceDeferred, loading }
    State     state_ = State.uninitialized;
    Watermark watermark_;
    ubyte historyMode_;
    TaskHistoryResolution resourceResolution_;
    ResourceHistoryReplay resourceReplay_;
    bool resourceReloadPending_;
    // The run tail survives replay invalidation and replacement.
    ResourceRunTail resourceTail_;
    Object resourceDiagnosticScope_;
    LoadedHistory resourceDiagnostics_;

    void assertInitialized() const
    {
        assert(state_ != State.uninitialized,
            "HistoryStore operation on uninitialized store: call reset() first");
    }

public:
    Base baseAt(size_t seq) const
    {
        return Base(base_[seq], anchorBases_.get(seq, Base.absent),
            launcherBases_.get(seq, Base.absent), rowBases_[seq],
            ask_.get(seq, OwnedJSONFragment.init));
    }

    package(cydo) UserConsumption userConsumptionAt(size_t seq) const
    {
        return userConsumption_.get(seq, UserConsumption.confirm);
    }

    // History replies must fold before sending any frames, within the
    // request's error handler. A template failure leaves this entry uncached.
    package(cydo) ref const(OutlineUserBody) memoizedOutlineUser(size_t seq,
        scope string delegate(ref const UserEventInput) replayUserMeta)
    {
        assert(facts_[seq].kind == EventKind.userStart);
        if (outlineUsers_[seq] is null)
        {
            OutlineUserBody body;
            this[seq].enter((scope const(ubyte)[] bytes) {
                auto input = readReplayUser(cast(const(char)[]) bytes);
                body = selectOutlineUser(input, replayedMeta(input, replayUserMeta(input)));
            });
            auto selection = new OutlineUserBody;
            *selection = body;
            outlineUsers_[seq] = selection;
        }
        return *outlineUsers_[seq];
    }

    private static UserEventInput readReplayUser(scope const(char)[] bytes)
    {
        @JSONPartial static struct Envelope { UserEventInput event; }
        return jsonParse!Envelope(bytes).event;
    }

    package(cydo) const(EventFacts)[] eventFacts() const
    {
        return facts_;
    }

    package(cydo) Nullable!string nativeUserOriginAt(size_t seq) const
    {
        return nativeUserOrigins_.get(seq, Nullable!string.init);
    }

    package(cydo) int primaryBaseAt(size_t seq) const
    {
        return base_[seq];
    }

    package(cydo) int rowBaseAt(size_t seq) const
    {
        return rowBases_[seq];
    }

    EventFacts factsAt(size_t seq) const
    {
        return facts_[seq];
    }

    bool hasSessionInit() const
    {
        if (isLoaded)
            return hasSessionInit_;
        return anyEvent(envelope => ReferenceIndex.classify(envelope).kind == EventKind.sessionInit);
    }

private:
    Base indexReference(ref const Data event)
    {
        Base base;
        auto seq = history_.length;
        event.enter((scope const(ubyte)[] bytes) {
            auto indexed = references_.commit(seq, cast(const(char)[]) bytes);
            base = indexed.base;
            facts_ ~= indexed.facts;
            if (!indexed.nativeOrigin.isNull)
                nativeUserOrigins_[seq] = indexed.nativeOrigin;
            outlineUsers_ ~= null;
            if (indexed.consumption != UserConsumption.confirm)
                userConsumption_[seq] = indexed.consumption;
            hasSessionInit_ |= indexed.facts.kind == EventKind.sessionInit;
            auto envelope = cast(const(char)[]) bytes;
            if (envelope.length && envelope[0] == '{')
            {
                @JSONPartial static struct Delta { @JSONOptional string type; @JSONOptional JSONFragment content; @JSONOptional string dialog_id; }
                @JSONPartial static struct Envelope { Nullable!Delta event; }
                auto event = jsonParse!Envelope(envelope).event;
                if (!event.isNull && event.get.type == "item/delta")
                    deltaLength_[seq] = jsonParse!string(event.get.content.json).length;
                // The closing event carries the same ID and comes later.
                else if (!event.isNull && event.get.type == "agent/dialog_source")
                    dialogSources_.require(event.get.dialog_id, seq);
            }
        });
        base_ ~= base.primary;
        rowBases_ ~= base.row;
        if (base.anchor != Base.absent) anchorBases_[seq] = base.anchor;
        if (base.launcher != Base.absent) launcherBases_[seq] = base.launcher;
        if (base.ask.json.length) ask_[seq] = base.ask;
        return base;
    }

public:
    @property bool hasResourceResolution() const
    {
        return state_ == State.resourceDeferred || isLoadedResource;
    }

    @property ref const(TaskHistoryResolution) resourceResolution() const
    {
        assert(hasResourceResolution);
        return resourceResolution_;
    }

    @property ResourceHistoryReplay resourceReplay() { return resourceReplay_; }
    package(cydo) @property ref const(ResourceRunTail) resourceTail() const return { return resourceTail_; }
    @property ResourceRunState resourceRunState() const pure { return resourceTail_.state; }

    // Mirror diagnostics belong to the resource, independently of replay generations.
    package(cydo) bool retainResourceDiagnostic(Object scopeToken, Data event, string raw, out size_t seq)
    {
        assert(scopeToken !is null && hasResourceResolution);
        if (resourceDiagnosticScope_ is scopeToken)
            return false;
        resourceDiagnostics_.history ~= event;
        resourceDiagnostics_.rawSource ~= raw;
        resourceDiagnostics_.sourceLine ~= noSourceLine;
        resourceDiagnosticScope_ = scopeToken;
        seq = isLoaded ? appendLive(event, raw) : cast(size_t) -1;
        return true;
    }

    // -------- queries (any initialized state) --------

    private @property bool isLoadedResource() const
    {
        return state_ == State.resourceLoaded || state_ == State.resourceProvisional;
    }

    package(cydo) @property bool needsResourceRecheck() const { return state_ == State.resourceProvisional; }
    @property bool isLoaded() const { return state_ == State.loaded || isLoadedResource; }
    @property bool isLoading() const { return state_ == State.loading; }
    @property bool isDriverServed() const { return watermark_.isDriverServed; }

    @property ubyte historyMode() const
    {
        assert(isLoaded && isDriverServed);
        return historyMode_;
    }

    /// Contents of the most recently appended event (pending if deferred, history
    /// if loaded). Returns empty slice if nothing has been appended yet.
    /// Used by mergeStreamingDelta to peek at the last event regardless of state.
    const(char)[] lastEventContents() const
    {
        assertInitialized();
        if (!isLoaded)
            return pendingEvents_.length > 0
                ? cast(const(char)[]) pendingEvents_[$ - 1].unsafeContents
                : null;
        return history_.length > 0
            ? cast(const(char)[]) history_[$ - 1].unsafeContents
            : null;
    }

    /// Record a native turn whose events reach this generation live.
    void noteLiveNativeTurn(string id)
    {
        assertInitialized();
        if (id !in liveNativeTurnIds_)
        {
            liveNativeTurnIds_[id] = true;
            nativeTurnIds_ ~= id;
        }
    }

    const(string)[] nativeTurnIds() const
    {
        assert(isLoaded);
        return nativeTurnIds_;
    }

    const(bool[string]) liveNativeTurnIds() const
    {
        assertInitialized();
        return liveNativeTurnIds_;
    }

    /// Search the events already held by the current generation.
    bool anyEvent(scope bool delegate(const(char)[] envelope) predicate) const
    {
        assertInitialized();
        foreach (ref event; isLoaded ? history_ : pendingEvents_)
            if (predicate(cast(const(char)[]) event.unsafeContents))
                return true;
        return false;
    }

    /// Timestamp parsed from the envelope of the most recent event, or 0.
    long lastEventTs() const
    {
        assertInitialized();
        auto contents = lastEventContents();
        if (contents.length == 0)
            return 0;
        auto view = parseTaskEnvelope!TaskEnvelopeObject(contents);
        return view.isUnconfirmed ? 0 : view.ts;
    }

    // -------- queries (loaded state only — asserted) --------

    @property size_t length() const
    {
        assert(isLoaded, "HistoryStore.length requires loaded state");
        return history_.length;
    }

    ref const(Data) replayFrameAt(size_t i) const
    {
        assert(isLoaded, "HistoryStore.replayFrameAt requires loaded state");
        return history_[i];
    }

    ref const(Data) opIndex(size_t i) const
    {
        assert(isLoaded, "HistoryStore.opIndex requires loaded state");
        version (unittest) ++historyStoreFullTraversals;
        return history_[i];
    }

    /// Returns the raw JSONL source line at index i, or null for synthetic events.
    string rawAt(size_t i) const
    {
        assert(isLoaded, "HistoryStore.rawAt requires loaded state");
        version (unittest) ++historyStoreRawReads;
        if (i >= rawSource_.length)
            return null;
        return rawSource_[i];
    }

    /// Returns the 1-based physical JSONL source line at index i, or 0 for synthetic events.
    int sourceLineAt(size_t i) const
    {
        assert(isLoaded, "HistoryStore.sourceLineAt requires loaded state");
        if (i >= sourceLine_.length)
            return noSourceLine;
        return sourceLine_[i];
    }

    int opApply(scope int delegate(size_t, ref const(Data)) dg) const
    {
        assert(isLoaded, "HistoryStore.opApply requires loaded state");
        version (unittest) ++historyStoreFullTraversals;
        foreach (i, ref d; history_)
            if (auto r = dg(i, d)) return r;
        return 0;
    }

    int opApply(scope int delegate(ref const(Data)) dg) const
    {
        assert(isLoaded, "HistoryStore.opApply requires loaded state");
        version (unittest) ++historyStoreFullTraversals;
        foreach (ref d; history_)
            if (auto r = dg(d)) return r;
        return 0;
    }

    int opApplyReverse(scope int delegate(ref const(Data)) dg) const
    {
        assert(isLoaded, "HistoryStore.opApplyReverse requires loaded state");
        version (unittest) ++historyStoreFullTraversals;
        foreach_reverse (ref d; history_)
            if (auto r = dg(d)) return r;
        return 0;
    }

    // -------- mutations --------

    /// Append a live event. Routes to pendingEvents_ if deferred, history_ if loaded.
    /// Returns the new seq index if loaded; cast(size_t)-1 if deferred (callers
    /// use this to skip subscriber-side broadcast/anchor work that is meaningless
    /// in the deferred state).
    ///
    /// history is the durable replay source; live broadcasts must not be treated as
    /// the only delivery path for persisted events.
    /// Retained events have no durable source and belong to the task across
    /// generations, until a live event advances the conversation past them.
    size_t appendLive(Data event, string raw, bool acceptedReceipt = false,
        bool retained = false)
    {
        Base base;
        return appendLive(event, raw, base, acceptedReceipt, retained);
    }

    size_t appendLive(Data event, string raw, out Base base, bool acceptedReceipt = false,
        bool retained = false)
    {
        assertInitialized();
        if (retainedIndices_.length || retained)
        {
            const advances = classify(event).advancesConversation;
            assert(!(retained && advances), "A retained event cannot be conversation content");
            if (advances)
                retainedIndices_ = null;
        }
        if (retained)
            retainedIndices_ ~= isLoaded ? history_.length : pendingEvents_.length;
        if (!isLoaded)
        {
            if (acceptedReceipt)
                bufferedReceiptIndices_ ~= pendingEvents_.length;
            pendingEvents_ ~= event;
            pendingRaw_ ~= raw;
            return cast(size_t) -1;
        }
        base = indexReference(event);
        history_ ~= event;
        rawSource_ ~= raw;
        sourceLine_ ~= noSourceLine;
        return history_.length - 1;
    }

    private static EventFacts classify(ref const Data event)
    {
        EventFacts facts;
        event.enter((scope const(ubyte)[] bytes) {
            facts = ReferenceIndex.classify(cast(const(char)[]) bytes);
        });
        return facts;
    }

    /// The installed sequences whose accepted receipts still need publication.
    size_t[] takeBufferedReceipts()
    {
        assert(isLoaded);
        auto result = bufferedReceiptIndices_;
        bufferedReceiptIndices_ = null;
        return result;
    }

    /// Replace the most recently appended event (pending if deferred, history if loaded).
    /// Used by mergeStreamingDelta to merge streaming item/delta chunks in-place.
    void replaceLastEvent(Data event, Nullable!ulong deltaLength = Nullable!ulong.init)
    {
        assertInitialized();
        if (!isLoaded)
        {
            assert(pendingEvents_.length > 0, "replaceLastEvent: no pending events");
            pendingEvents_[$ - 1] = event;
            return;
        }
        assert(history_.length > 0, "replaceLastEvent: no history events");
        auto seq = history_.length - 1;
        replaceAt(seq, event);
        if (!deltaLength.isNull)
            deltaLength_[seq] = deltaLength.get;
    }

    Nullable!ulong deltaLengthAt(size_t seq) const
    {
        if (auto length = seq in deltaLength_)
            return Nullable!ulong(*length);
        return Nullable!ulong.init;
    }

    Nullable!int dialogSourceSeq(string id) const
    {
        if (auto seq = id in dialogSources_)
            return Nullable!int(cast(int) *seq);
        return Nullable!int.init;
    }

    void issueCursor(size_t seq, ulong cursor)
    {
        import std.array : insertInPlace;
        import std.range : assumeSorted;

        assert(cursor <= deltaLengthAt(seq).get);
        ref cursors = issued_.require(seq);
        auto index = assumeSorted(cursors).lowerBound(cursor).length;
        if (index == cursors.length || cursors[index] != cursor)
            cursors.insertInPlace(index, cursor);
    }

    bool isIssued(size_t seq, ulong cursor) const
    {
        import std.range : assumeSorted;
        return assumeSorted(issued_.get(seq, null)).contains(cursor);
    }

    size_t appendEventPatch(Data patch, size_t target)
    {
        assert(isLoaded && target < length);
        auto seq = appendLive(patch, null);
        base_[seq] = cast(int) target;
        return seq;
    }

    void noteDelivered()
    {
        assert(isLoaded);
        delivered_ = true;
    }

    void foldBoundaryBeforeDelivery(size_t i, Data event)
    {
        assert(!delivered_);
        foldBoundary(i, event);
    }

    void foldBoundary(size_t i, Data event)
    {
        replaceAt(i, event);
    }

    package(cydo) void enrichUserAt(size_t i, Data event, string raw)
    {
        assert(isLoaded && facts_[i].kind == EventKind.userStart);
        assert(sourceLineAt(i) == noSourceLine);
        assert(rawSource_[i].length);
        auto previous = readReplayUser(cast(const(char)[]) history_[i].unsafeContents);
        assert(!previous.isCompactSummary);
        previous.isCompactSummary = true;
        EventFacts facts;
        event.enter((scope const(ubyte)[] bytes) {
            auto envelope = cast(const(char)[]) bytes;
            facts = ReferenceIndex.classify(envelope);
            assert(facts.isCompactSummaryEnrichmentOf(facts_[i]));
            assert(readReplayUser(envelope) == previous);
        });
        history_[i] = event;
        facts_[i] = facts;
        rawSource_[i] = raw;
        outlineUsers_[i] = null;
    }

    /// Replace a loaded row while preserving indexed event facts.
    void replaceAt(size_t i, Data event)
    {
        assert(isLoaded, "HistoryStore.replaceAt requires loaded state");
        enforce((facts_[i].kind != EventKind.userConsumed && facts_[i].kind != EventKind.userOrigin) ||
            event.unsafeContents == history_[i].unsafeContents,
            "History replacement must preserve user updates");
        event.enter((scope const(ubyte)[] bytes) {
            auto envelope = cast(const(char)[]) bytes;
            enforce(ReferenceIndex.classify(envelope) == facts_[i],
                "History replacement must preserve event facts");
            if (facts_[i].kind == EventKind.userStart)
                enforce(readReplayUser(cast(const(char)[]) history_[i].unsafeContents) == readReplayUser(envelope),
                    "History replacement must preserve user outline input");
        });
        history_[i] = event;
    }

    // The pipeline attaches this only while history continuations are queued.
    package(cydo) void delegate() onReset;
    package(cydo) void delegate() onHistoryReset;

    // -------- state transitions --------

    package(cydo) void configureDriver(string driver)
    {
        references_.configureDriver(driver);
    }

    /// Initialize or re-initialize the store from an on-disk JSONL state. Clears
    /// replayed history and supersedes pending events except accepted receipts.
    ///
    /// See Watermark for the three reset shapes (none/atBytes/unreadable).
    ///
    /// Re-resetting an already-initialized store is legal and used by truncation
    /// paths (performUndoExecution, handleEditMessage, etc.) to
    /// discard in-memory state and re-snapshot the post-truncation JSONL size.
	void reset(Watermark wm)
	{
		lineage_++;
		retainedIndices_ = null;
		reload(wm);
	}

	// A published reload invalidates resume points even when the store and
	// any in-progress driver load are preserved.
	void invalidateCheckpoints()
	{
		deliveryGeneration_ = atomicOp!"+="(nextHistoryGeneration, 1UL);
		issued_ = null;
	}

	/// Start a new replay generation within the current lineage. For replay
	/// guarantees, releasing idle history is equivalent to restarting the
	/// backend for this task. Anything a restart could change or drop may
	/// change or disappear on the next replay.
	void reload(Watermark wm)
	{
		auto retained = takeRetainedReceipts();
		foreach (index; retainedIndices_)
			retained ~= RetainedEvent(index, false,
				isLoaded ? history_[index] : pendingEvents_[index],
				isLoaded ? rawSource_[index] : pendingRaw_[index]);
		import std.algorithm : sort;
		retained.sort!((a, b) => a.index < b.index);
		assert(!hasResourceResolution);
		resetState(wm, wm.isDeferred ? State.deferred : State.loaded, retained);
	}

	/// Return whether the reset can be announced immediately.
	package(cydo) bool resetResource(TaskHistoryResolution resolution, bool recheck = false)
	{
		assert(state_ == State.uninitialized || hasResourceResolution);
		assert(resolution.kind == TaskHistoryResolutionKind.access ||
			resolution.kind == TaskHistoryResolutionKind.missingResource ||
			resolution.kind == TaskHistoryResolutionKind.unavailable);
		assert(!recheck || needsResourceRecheck);
		// Pending reloads survive superseded reads and further provisional installs.
		resourceReloadPending_ |= recheck;
		const announce = isLoaded && !resourceReloadPending_;
		resourceResolution_ = resolution;
		lineage_++;
		resetState(resolution.kind == TaskHistoryResolutionKind.access && resolution.requireAccess().isDriverServed
			? Watermark.driverServed() : Watermark.unreadable(), State.resourceDeferred,
			takeRetainedReceipts());
		return announce;
	}

	package(cydo) bool hasPendingResourceReload() const { return resourceReloadPending_; }

	package(cydo) bool takeResourceReload()
	{
		assert(isLoadedResource);
		if (needsResourceRecheck)
			return false;
		const announce = resourceReloadPending_;
		resourceReloadPending_ = false;
		return announce;
	}

	private struct RetainedEvent { size_t index; bool receipt; Data data; string raw; }

	package(cydo) bool holdsAcceptedReceipt(string nonce)
	{
		import cydo.protocol : UnconfirmedUserEventEnvelope;
		if (isLoaded)
			return references_.hasPendingUserNonce(nonce);
		foreach (index; bufferedReceiptIndices_)
		{
			auto receipt = jsonParse!UnconfirmedUserEventEnvelope(
				cast(const(char)[]) pendingEvents_[index].unsafeContents);
			if (receipt.browser_nonce == nonce)
				return true;
		}
		return false;
	}

	private RetainedEvent[] takeRetainedReceipts()
	{
		RetainedEvent[] retained;
		foreach (index; bufferedReceiptIndices_)
			retained ~= RetainedEvent(index, true,
				isLoaded ? history_[index] : pendingEvents_[index], null);
		bufferedReceiptIndices_ = null;
		return retained;
	}

	private void resetState(Watermark wm, State state, RetainedEvent[] retained = null)
	{
		retainedIndices_ = null;
		generation_ = atomicOp!"+="(nextHistoryGeneration, 1UL);
		deliveryGeneration_ = generation_;
		delivered_ = false;
		contextOrder = ContextOrder.init;
        history_ = DataVec();
        rawSource_ = null;
        sourceLine_ = null;
        references_.reset();
        base_ = null;
        rowBases_ = null;
        facts_ = null;
        nativeUserOrigins_ = null;
        outlineUsers_ = null;
        hasSessionInit_ = false;
        anchorBases_ = null;
        launcherBases_ = null;
        ask_ = null;
        userConsumption_ = null;
        deltaLength_ = null;
        dialogSources_ = null;
        issued_ = null;
        pendingEvents_ = DataVec();
        pendingRaw_ = null;
        deferredTurnBoundary_ = HistoryBoundary.init;
        liveNativeTurnIds_ = null;
        nativeTurnIds_ = null;
        historyMode_ = 0;
        resourceReplay_ = null;
        watermark_ = wm;
        state_ = state;
        foreach (ref event; retained)
        {
            if (event.receipt && isLoaded)
                bufferedReceiptIndices_ ~= history_.length;
            appendLive(event.data, event.raw, event.receipt, !event.receipt);
        }
        if (onHistoryReset)
            onHistoryReset();
        if (onReset)
            onReset();
    }

    /// Load a deferred file-backed history synchronously, preempting an async load.
    /// The delegate receives the watermark
    /// snapshotted at reset() time and returns the parsed loaded portion.
    /// HistoryStore splices the loaded portion with the pending buffer atomically
    /// and flips to loaded state.
    bool load(scope LoadedHistory delegate(ulong maxBytes) loader)
    {
        assert(state_ == State.deferred || state_ == State.loading,
            "HistoryStore.load requires deferred or loading state");
        assert(!isDriverServed);
        auto generation = generation_;
        auto loaded = loader(watermark_.maxBytes);
        return installCurrent(generation, loaded);
    }

    /// A diagnostic prefix keeps the generation's buffered live rows.
    /// A missing resource discards them except for retained receipts.
    package(cydo) bool installResource(ulong generation, ref LoadedHistory loaded,
        ResourceHistoryReplay replay, ubyte mode,
        ref LoadedHistory feeds, bool missing = false, bool recheck = false)
    {
        if (generation != generation_)
            return false;
        assert(state_ == State.resourceDeferred);
        if (missing)
        {
            auto receipts = takeRetainedReceipts();
            pendingEvents_ = DataVec();
            pendingRaw_ = null;
            retainedIndices_ = null;
            foreach (ref receipt; receipts)
                appendLive(receipt.data, receipt.raw, true);
        }
        install(loaded, mode);
        appendLoaded(feeds);
        appendLoaded(resourceDiagnostics_);
        resourceReplay_ = replay;
        if (missing)
            resourceResolution_.markResourceMissing();
        state_ = recheck ? State.resourceProvisional : State.resourceLoaded;
        return true;
    }

    /// Before a load: visit the buffered live events, newest first, until
    /// `visit` returns true. It may replace the event it is given.
    void amendPending(scope bool delegate(ref Data event) visit)
    {
        assert(state_ == State.deferred || state_ == State.loading || state_ == State.resourceDeferred,
            "amendPending requires an unloaded store");
        foreach_reverse (i; 0 .. pendingEvents_.length)
        {
            auto event = pendingEvents_[i];
            auto done = visit(event);
            pendingEvents_[i] = event;
            if (done)
                return;
        }
    }

    package(cydo) void deferTurnBoundary(HistoryBoundary boundary)
    {
        assert(!isLoaded && isDriverServed);
        assert(boundary.anchor.length && boundary.kind == HistoryBoundaryKind.agent_turn);
        assert(!deferredTurnBoundary_.anchor.length, "A deferred turn boundary is already awaiting its prefix");
        deferredTurnBoundary_ = boundary;
    }

    package(cydo) HistoryBoundary takeDeferredTurnBoundary()
    {
        assert(!isLoaded);
        auto boundary = deferredTurnBoundary_;
        deferredTurnBoundary_ = HistoryBoundary.init;
        return boundary;
    }

    Tuple!(ulong, "generation", ulong, "maxBytes") beginFileLoad()
    {
        assert(state_ == State.deferred && !isDriverServed);
        state_ = State.loading;
        return typeof(return)(generation_, watermark_.maxBytes);
    }

    bool completeFileLoad(ulong generation, ref LoadedHistory loaded)
    {
        assert(generation != generation_ || (state_ == State.loading && !isDriverServed));
        return installCurrent(generation, loaded);
    }

    void abandonFileLoad(ulong generation)
    {
        assert(generation == generation_ && state_ == State.loading && !isDriverServed);
        state_ = State.deferred;
    }

    ulong beginDriverLoad()
    {
        assert(state_ == State.deferred && isDriverServed);
        state_ = State.loading;
        return generation_;
    }

    void completeDriverLoad(ulong generation, LoadedHistory loaded, ubyte mode,
        scope bool delegate(const(char)[] envelope) skipPending = null, string[] replayNativeTurns = null)
    {
        assert(generation == generation_, "Driver load completed for a reset store");
        assert(state_ == State.loading && isDriverServed);
        nativeTurnIds_ = replayNativeTurns ~ nativeTurnIds_;
        installCurrent(generation, loaded, mode, skipPending);
    }

private:
    bool installCurrent(ulong generation, ref LoadedHistory loaded, ubyte mode = 0,
        scope bool delegate(const(char)[] envelope) skipPending = null)
    {
        if (generation != generation_)
            return false;
        assert(state_ == State.deferred || state_ == State.loading);
        install(loaded, mode, skipPending);
        state_ = State.loaded;
        return true;
    }

    void install(ref LoadedHistory loaded, ubyte mode,
        scope bool delegate(const(char)[] envelope) skipPending = null)
    {
        appendLoaded(loaded);
        size_t nextReceipt, nextRetained;
        foreach (i, ref ev; pendingEvents_)
        {
            if (skipPending !is null && skipPending(cast(const(char)[]) ev.unsafeContents))
                continue;
            if (nextReceipt < bufferedReceiptIndices_.length && bufferedReceiptIndices_[nextReceipt] == i)
                bufferedReceiptIndices_[nextReceipt++] = history_.length;
            if (nextRetained < retainedIndices_.length && retainedIndices_[nextRetained] == i)
                retainedIndices_[nextRetained++] = history_.length;
            auto raw = (i < pendingRaw_.length ? pendingRaw_[i] : null);
            indexReference(ev);
            history_ ~= ev;
            rawSource_ ~= raw;
            sourceLine_ ~= noSourceLine;
        }
        assert(nextReceipt == bufferedReceiptIndices_.length);
        assert(nextRetained == retainedIndices_.length);
        pendingEvents_ = DataVec();
        pendingRaw_ = null;
        historyMode_ = mode;
    }

    void appendLoaded(ref LoadedHistory loaded)
    {
        foreach (i, ref ev; loaded.history)
        {
            auto raw = (i < loaded.rawSource.length ? loaded.rawSource[i] : null);
            indexReference(ev);
            history_ ~= ev;
            rawSource_ ~= raw;
            sourceLine_ ~= (i < loaded.sourceLine.length ? loaded.sourceLine[i] : noSourceLine);
        }
    }

    // -------- invariants --------

    invariant
    {
        assert(history_.length == rawSource_.length,
               "history/rawSource length mismatch");
        assert(history_.length == sourceLine_.length,
               "history/sourceLine length mismatch");
        assert(base_.length == history_.length, "history/base length mismatch");
        assert(rowBases_.length == history_.length, "history/row base length mismatch");
        assert(facts_.length == history_.length, "history/facts length mismatch");
        assert(outlineUsers_.length == history_.length, "history/outline user length mismatch");
        assert(pendingEvents_.length == pendingRaw_.length,
               "pending events/raw length mismatch");
        if (state_ == State.resourceDeferred || isLoadedResource)
            assert(resourceResolution_.kind == TaskHistoryResolutionKind.access ||
                resourceResolution_.kind == TaskHistoryResolutionKind.missingResource ||
                resourceResolution_.kind == TaskHistoryResolutionKind.unavailable);
        final switch (state_)
        {
            case State.uninitialized:
                assert(history_.length == 0 && pendingEvents_.length == 0
                       && !watermark_.isDeferred && watermark_.maxBytes == 0,
                       "uninitialized state must be fully empty");
                break;
            case State.loaded:
            case State.resourceLoaded:
            case State.resourceProvisional:
                assert(pendingEvents_.length == 0,
                       "loaded state must have empty pending buffer");
                break;
            case State.loading:
            case State.deferred:
            case State.resourceDeferred:
                break;
        }
    }
}

struct VisibleTurnAnchor
{
	size_t seq;
	bool isUser;
	bool isSteering;
	bool pending;
	string anchor;
	string checkpointUuid;
}

static assert(isOwnedJson!VisibleTurnAnchor);

struct VisibleTurnAnchors
{
	private VisibleTurnAnchor[] records;
	private size_t[size_t] indexBySeq;
	private size_t[string] checkpointIndexByAnchor;

	@disable this(this);

	size_t length() const
	{
		return records.length;
	}

	void reset()
	{
		records = null;
		indexBySeq = null;
		checkpointIndexByAnchor = null;
	}

	void registerVisibleTurnAnchor(size_t seq, bool isUser, bool isSteering,
		string anchor, string checkpointUuid, bool pending)
	{
		auto record = VisibleTurnAnchor(seq, isUser, isSteering, pending, anchor, checkpointUuid);
		if (auto index = seq in indexBySeq)
		{
			update(*index, record);
			return;
		}
		auto index = records.length;
		records ~= record;
		indexBySeq[seq] = index;
		indexCheckpoint(index, checkpointAnchor(record));
	}

	bool resolveVisibleTurnAnchor(size_t seq, string anchor)
	{
		auto index = seq in indexBySeq;
		if (index is null)
			return false;
		auto record = records[*index];
		if (record.anchor == anchor && !record.pending)
			return false;
		record.anchor = anchor;
		record.pending = false;
		update(*index, record);
		return true;
	}

	private static string checkpointAnchor(const ref VisibleTurnAnchor record)
	{
		return record.pending || record.checkpointUuid.length == 0 ? null : record.anchor;
	}

	private void indexCheckpoint(size_t index, string anchor)
	{
		if (anchor.length == 0)
			return;
		auto first = anchor in checkpointIndexByAnchor;
		if (first is null || index < *first)
			checkpointIndexByAnchor[anchor] = index;
	}

	private void update(size_t index, VisibleTurnAnchor record)
	{
		auto previous = checkpointAnchor(records[index]);
		auto current = checkpointAnchor(record);
		records[index] = record;
		if (previous == current)
			return;
		if (auto first = previous in checkpointIndexByAnchor)
		{
			if (*first == index)
			{
				checkpointIndexByAnchor.remove(previous);
				// Only a displaced first match can expose a later duplicate.
				foreach (next; index + 1 .. records.length)
					if (checkpointAnchor(records[next]) == previous)
					{
						checkpointIndexByAnchor[previous] = next;
						break;
					}
			}
		}
		indexCheckpoint(index, current);
	}

	size_t[] pendingVisibleTurnSeqs() const
	{
		size_t[] seqs;
		foreach (rec; records)
			if (rec.pending)
				seqs ~= rec.seq;
		return seqs;
	}

	string[] resolvedVisibleAnchors() const
	{
		string[] anchors;
		bool[string] seen;
		foreach (rec; records)
		{
			if (rec.pending || rec.anchor.length == 0)
				continue;
			if (rec.anchor in seen)
				continue;
			seen[rec.anchor] = true;
			anchors ~= rec.anchor;
		}
		return anchors;
	}

	string[] resolvedEnqueueAnchors() const
	{
		string[] anchors;
		foreach (rec; records)
		{
			if (rec.pending || rec.anchor.length <= "enqueue-".length)
				continue;
			if (rec.anchor[0 .. "enqueue-".length] == "enqueue-")
				anchors ~= rec.anchor;
		}
		return anchors;
	}

	string checkpointUuidForAnchor(string anchor) const
	{
		auto index = anchor in checkpointIndexByAnchor;
		return index is null ? null : records[*index].checkpointUuid;
	}
}

enum ProcessState : bool { Dead = false, Alive = true }

@("Reload advances the history generation without changing lineage")
unittest
{
	HistoryStore history;
	auto generation = history.generation;
	auto lineage = history.lineage;
	history.reload(Watermark.none());
	assert(history.generation > generation && history.lineage == lineage);
	auto reloaded = history.generation;
	history.reset(Watermark.none());
	assert(history.generation > reloaded && history.lineage == lineage + 1);
}

alias TaskWakeWrite = Promise!void delegate(AgentSession target);

/// Submit through the session granted by the wake. Expected wake failures
/// become submission outcomes; unexpected exceptions stay rejected.
Promise!SubmissionOutcome submitThroughWake(
	Promise!void delegate(int, TaskWakeWrite) wake, int tid,
	Promise!SubmissionOutcome delegate(AgentSession target) send)
{
	SubmissionOutcome outcome;
	bool startedSend;
	return wake(tid, (AgentSession target) {
			startedSend = true;
			return send(target).then((SubmissionOutcome sent) { outcome = sent; });
		})
		.then(() => outcome, delegate SubmissionOutcome(Exception error) {
			if (!startedSend && (cast(SessionSubmissionCancelled) error || cast(TaskWakeFailed) error))
				return SubmissionOutcome(error);
			throw error;
		});
}

/// At Alive a session is mapped unless a pending Dead request will end it.
final class TaskProcessQueue
{
	private alias Queue = LockingStateQueue!(ProcessState, true);
	private Queue queue_;
	private bool[DeadRequest] pendingDead_;
	private void delegate() afterDead_;

	struct DeadIntent
	{
		EndMode mode;
		bool userEnd;
		bool unexpected; /// The session ended without a request.
	}

	private final class DeadRequest
	{
		DeadIntent intent;
		ulong incarnation;
	}
	private bool taskDeleted_;
	private bool closed_;
	private ulong wakeGeneration_;

	@property ulong wakeGeneration() const { return wakeGeneration_; }

	void markTaskDeleted() { taskDeleted_ = true; }
	@property bool taskDeleted() const { return taskDeleted_; }

	private final class Wake
	{
		Promise!void delegate() granted;
		Promise!void result;
		size_t ticket;
		bool refusedOnShutdown, sessionBound;
		/// What to reject the wake with once cancelled; null while it is live.
		SessionSubmissionCancelled cancellation;
		Nullable!ulong reopenGeneration;
		void delegate(Exception) onRejected;

		@property bool superseded() const { return cancellation !is null; }

		/// The first cancellation wins.
		void supersede(SessionSubmissionCancelled reason)
		{
			if (!superseded)
				cancellation = reason;
		}

		bool isLiveUserWake(Nullable!ulong generation) const
		{
			return !superseded && !reopenGeneration.isNull
				&& (generation.isNull || reopenGeneration == generation);
		}

		void reject(Exception error)
		{
			result.reject(error);
			if (onRejected !is null)
				onRejected(error);
		}
	}
	private Vec!Wake wakes_;
	private void delegate() onPendingChanged_;

	private TaskData* catalogTask_;

	private void mutatePending(scope void delegate() mutation)
	{
		auto task = catalogTask_;
		if (task is null)
		{
			mutation();
			return;
		}

		const wasDeadPending = deadPending, wasAlivePending = alivePending;
		const hadUserWake = task.currentUserWakePending;
		mutation();
		if (wasDeadPending != deadPending || wasAlivePending != alivePending
			|| hadUserWake != task.currentUserWakePending)
			task.catalogChanged();
	}


	void observePendingChanges(void delegate() callback)
	{
		assert(callback !is null);
		if (onPendingChanged_ is null)
			onPendingChanged_ = callback;
	}

	this(Promise!ProcessState delegate(ProcessState) stateFunc, ProcessState initial = ProcessState.Dead)
	{
		queue_ = Queue(stateFunc, initial);
	}

	// Keep queue template attribute inference in core when workflow tests hold a lock.
	version (unittest) package(cydo) Promise!(void delegate()) holdLockForTest(ProcessState state)
	{
		return queue_.addGoal(state).then((Queue.Lock lock) => () { queue_.release(lock); });
	}

	@property bool deadPending() const { return pendingDead_.length > 0; }
	version (unittest) @property size_t pendingDeadCountForTest() const { return pendingDead_.length; }
	@property bool alivePending() const
	{
		return wakes_[].any!(wake => !wake.superseded);
	}

	bool userWakePending(Nullable!ulong generation = Nullable!ulong.init) const
	{
		return wakes_[].any!(wake => wake.isLiveUserWake(generation));
	}

	/// Closed input can be observed before the owner enqueues Dead.
	void repumpAfterDead(void delegate() callback)
	{
		assert(callback !is null);
		if (afterDead_ is null)
			afterDead_ = callback;
	}

	/// Hold the lock while binding the session and issuing the write, then
	/// release it before waiting for the returned promise to settle.
	Promise!void requestAlive(Promise!void delegate() granted,
		void delegate(Exception) onRejected = null, bool sessionBound = false,
		Nullable!ulong reopenGeneration = Nullable!ulong.init)
	{
		auto wake = new Wake;
		wake.result = new Promise!void;
		wake.onRejected = onRejected;
		wake.sessionBound = sessionBound;
		wake.reopenGeneration = reopenGeneration;
		if (closed_)
			wake.reject(new TaskWakeFailed(new Exception("Shutting down")));
		else
		{
			++wakeGeneration_;
			const wasAlivePending = alivePending;
			const hadUserWake = userWakePending(reopenGeneration);
			wake.granted = granted;
			mutatePending({ wakes_ ~= wake; });
			enqueueWake(wake);
			if (onPendingChanged_ && (!wasAlivePending || (!reopenGeneration.isNull && !hadUserWake)))
				onPendingChanged_();
		}
		return wake.result;
	}

	private enum wakeSupersededReason = "superseded by a later end of the session";

	/// Supersede queued wakes while preserving the mapped session's stop handling.
	void supersedeQueuedWakes()
	{
		if (!alivePending)
			return;
		// Once the existing Dead retires the session, a trailing Dead also
		// returns the queue to Dead after the superseded Alive goals drain.
		if (deadPending)
		{
			requestDead().ignoreResult();
			return;
		}
		Vec!Wake pending;
		mutatePending({ pending = move(wakes_); });
		foreach (wake; pending[])
			++wake.ticket;
		if (onPendingChanged_)
			onPendingChanged_();
		foreach (wake; pending[])
			wake.reject(wake.superseded ? wake.cancellation
				: new SessionStartSuperseded(wakeSupersededReason));
	}

	/// Plain End cancels user requests and lets claimed work reach its result.
	bool supersedeQueuedUserWakes()
	{
		if (!userWakePending)
			return false;
		mutatePending({
			foreach (wake; wakes_[])
				if (!wake.reopenGeneration.isNull)
					wake.supersede(new SessionStartSuperseded(wakeSupersededReason));
		});
		if (onPendingChanged_)
			onPendingChanged_();
		return true;
	}

	void refuseWakesOnShutdown()
	{
		assert(!closed_);
		closed_ = true;
		const wasAlivePending = alivePending;
		Vec!Wake pending;
		mutatePending({ pending = move(wakes_); });
		if (wasAlivePending && onPendingChanged_)
			onPendingChanged_();
		foreach (wake; pending[])
		{
			wake.refusedOnShutdown = true;
			wake.reject(new TaskWakeFailed(new Exception("Shutting down")));
		}
	}

	private void enqueueWake(Wake wake)
	{
		auto ticket = ++wake.ticket;
		void removeHead()
		{
			assert(!wake.refusedOnShutdown && wakes_[0] is wake);
			mutatePending({ wakes_.popFront(); });
			if (onPendingChanged_ && !wake.superseded
				&& (!alivePending || (!wake.reopenGeneration.isNull && !userWakePending(wake.reopenGeneration))))
				onPendingChanged_();
		}
		queue_.addGoal(ProcessState.Alive).then((Queue.Lock lock) {
			scope(exit) queue_.release(lock);
			if (wake.ticket != ticket || wake.refusedOnShutdown)
				return;
			if (wake.superseded)
			{
				removeHead();
				wake.reject(wake.cancellation);
				return;
			}
			removeHead();
			try
			{
				auto write = wake.granted();
				write.then({ wake.result.fulfill(); },
					(Exception error) { wake.reject(error); }).ignoreResult();
			}
			catch (Exception error)
			{
				wake.reject(error);
			}
		}, (Exception error) {
			if (wake.ticket == ticket && !wake.refusedOnShutdown)
			{
				removeHead();
				wake.reject(error);
			}
		}).ignoreResult();
	}

	/// Move the whole pending Alive prefix behind one transport-implied Dead
	/// before another caller can enqueue a wake.
	void requeueWakesAfterTransportLoss(ulong incarnation, bool reopen = true)
	{
		assert(!deadPending);
		requestDead(supersedes: false, intent: DeadIntent.init, incarnation: incarnation).ignoreResult();
		const wasAlivePending = alivePending;
		const hadUserWake = userWakePending;
		mutatePending({
			auto pending = move(wakes_);
			foreach (wake; pending[])
				if (wake.sessionBound || !reopen)
				{
					++wake.ticket;
					wake.reject(new SessionSubmissionCancelled("session transport lost"));
				}
				else
				{
					wakes_ ~= wake;
					enqueueWake(wake);
				}
		});
		if (onPendingChanged_ && (wasAlivePending != alivePending || hadUserWake != userWakePending))
			onPendingChanged_();
	}

	/// Upgrade the existing barrier and optionally supersede later wakes.
	bool mergePendingDeadIntent(ulong incarnation, DeadIntent intent, bool supersedes = false)
	{
		foreach (request; pendingDead_.byKey)
		{
			if (request.incarnation != incarnation)
				continue;
			if (intent.mode > request.intent.mode)
				request.intent.mode = intent.mode;
			request.intent.userEnd |= intent.userEnd;
			if (supersedes && alivePending)
			{
				mutatePending({
					foreach (wake; wakes_[])
						wake.supersede(new SessionStartSuperseded(wakeSupersededReason));
				});
				if (onPendingChanged_)
					onPendingChanged_();
			}
			return true;
		}
		return false;
	}

	DeadIntent deadIntentFor(ulong incarnation)
	{
		DeadIntent intent;
		foreach (request; pendingDead_.byKey)
		{
			if (request.incarnation != incarnation)
				continue;
			if (request.intent.mode > intent.mode)
				intent.mode = request.intent.mode;
			intent.userEnd |= request.intent.userEnd;
		}
		return intent;
	}

	Promise!void requestDead(void delegate() granted = null, bool supersedes = true,
		DeadIntent intent = DeadIntent.init, ulong incarnation = 0)
	{
		return requestDeadImpl(granted, supersedes, intent, incarnation);
	}

	Promise!void requestDead(Promise!void delegate() granted, bool supersedes = true,
		DeadIntent intent = DeadIntent.init, ulong incarnation = 0)
	{
		return requestDeadImpl(granted, supersedes, intent, incarnation);
	}

	private Promise!void requestDeadImpl(Grant)(Grant granted, bool supersedes,
		DeadIntent intent, ulong incarnation)
	{
		auto request = new DeadRequest;
		request.intent = intent;
		request.incarnation = incarnation;
		const wasAlivePending = alivePending;
		mutatePending({
			pendingDead_[request] = true;
			if (supersedes && wasAlivePending)
				foreach (wake; wakes_[])
					wake.supersede(intent.unexpected
						? new SessionSubmissionCancelled(wakeSupersededReason)
						: new SessionStartSuperseded(wakeSupersededReason));
		});
		if ((pendingDead_.length == 1 || wasAlivePending != alivePending) && onPendingChanged_)
			onPendingChanged_();
		void dequeue()
		{
			mutatePending({ pendingDead_.remove(request); });
			if (!deadPending && onPendingChanged_)
				onPendingChanged_();
		}
		return queue_.addGoal(ProcessState.Dead).then((Queue.Lock lock) {
			bool handedOff;
			scope (exit)
				if (!handedOff)
					queue_.release(lock);
			dequeue();
			void afterDead()
			{
				if (!deadPending && afterDead_ !is null)
				{
					auto callback = afterDead_;
					afterDead_ = null;
					callback();
				}
			}
			static if (is(Grant == void delegate()))
			{
				if (granted !is null)
					granted();
				afterDead();
				return resolve();
			}
			else
			{
				void finish()
				{
					scope (exit) queue_.release(lock);
					afterDead();
				}
				try
				{
					auto pending = granted().then(&finish, (Exception error) {
						finish();
						throw error;
					});
					handedOff = true;
					return pending;
				}
				catch (Exception error)
				{
					afterDead();
					return reject!void(error);
				}
			}
		}, (Exception) {
			dequeue();
			return requestDeadImpl(granted, supersedes, intent, incarnation);
		});
	}
}

version (unittest) package(cydo) TaskData* withTestProcessQueue(TaskData* task)
{
	if (task !is null && task.processQueue is null)
		task.installProcessQueue(new TaskProcessQueue((ProcessState goal) => resolve(goal)));
	return task;
}

@("Dead requests and pending upgrades keep the strongest ending mode")
unittest
{
	import ae.net.asockets : socketManager;
	import std.algorithm : max;

	foreach (first; [EndMode.finishTurn, EndMode.cancelTurn, EndMode.terminate])
		foreach (second; [EndMode.finishTurn, EndMode.cancelTurn, EndMode.terminate])
		{
			auto queue = new TaskProcessQueue((ProcessState goal) => resolve(goal), ProcessState.Alive);
			queue.requestDead(supersedes: true, intent: TaskProcessQueue.DeadIntent(first), incarnation: 1).ignoreResult();
			queue.requestDead(supersedes: true, intent: TaskProcessQueue.DeadIntent(second, true), incarnation: 1).ignoreResult();
			assert(queue.deadIntentFor(1) == TaskProcessQueue.DeadIntent(max(first, second), true));

			queue.requestDead(supersedes: true, intent: TaskProcessQueue.DeadIntent(first), incarnation: 2).ignoreResult();
			assert(queue.mergePendingDeadIntent(2, TaskProcessQueue.DeadIntent(second, true)));
			assert(queue.deadIntentFor(2) == TaskProcessQueue.DeadIntent(max(first, second), true));
			socketManager.loop();
		}
}

@("Dead requests merge only for the session they target")
unittest
{
	import ae.net.asockets : socketManager;

	auto queue = new TaskProcessQueue((ProcessState goal) => resolve(goal), ProcessState.Alive);
	queue.requestDead(supersedes: true, intent: TaskProcessQueue.DeadIntent(EndMode.cancelTurn), incarnation: 1).ignoreResult();
	queue.requestDead(supersedes: true, intent: TaskProcessQueue.DeadIntent(EndMode.finishTurn, true), incarnation: 1).ignoreResult();
	queue.requestDead(supersedes: true, intent: TaskProcessQueue.DeadIntent.init, incarnation: 2).ignoreResult();
	assert(queue.deadIntentFor(1) == TaskProcessQueue.DeadIntent(EndMode.cancelTurn, true));
	assert(queue.deadIntentFor(2) == TaskProcessQueue.DeadIntent.init);
	socketManager.loop();
	assert(!queue.deadPending && queue.deadIntentFor(1) == TaskProcessQueue.DeadIntent.init);
}

unittest
{
	import ae.net.asockets : socketManager;

	// A wake behind Dead waits for exit, and wakes grant in request order.
	{
		auto exit = new Promise!ProcessState;
		int[] grants;
		auto queue = new TaskProcessQueue(state =>
			state == ProcessState.Dead ? exit : resolve(state), ProcessState.Alive);
		queue.requestDead(() { grants ~= 0; }).ignoreResult();
		queue.requestAlive(() {
			grants ~= 1;
			return resolve();
		}).ignoreResult();
		queue.requestAlive(() {
			grants ~= 2;
			return resolve();
		}).ignoreResult();
		socketManager.loop();
		assert(grants.length == 0 && queue.deadPending && queue.alivePending);

		exit.fulfill(ProcessState.Dead);
		socketManager.loop();
		assert(grants == [0, 1, 2]);
		assert(!queue.deadPending && !queue.alivePending);
	}

	// Only explicit Dead supersedes a wake that was queued before it.
	foreach (supersedes; [true, false])
	{
		auto queue = new TaskProcessQueue(state => resolve(state), ProcessState.Alive);
		string[] outcomes;
		queue.requestAlive(() {
			outcomes ~= "wake granted";
			return resolve();
		}).then({}, (Exception error) {
			assert(cast(SessionSubmissionCancelled) error);
			outcomes ~= "wake cancelled";
		}).ignoreResult();
		queue.requestDead(() { outcomes ~= "dead granted"; }, supersedes).ignoreResult();
		assert(queue.alivePending == !supersedes);
		socketManager.loop();

		assert(outcomes == [supersedes ? "wake cancelled" : "wake granted", "dead granted"]);
		assert(!queue.deadPending && !queue.alivePending);
	}

	// Only a requested Dead marks the cancelled start as superseded.
	foreach (unexpected; [false, true])
	{
		auto queue = new TaskProcessQueue(state => resolve(state), ProcessState.Alive);
		Exception rejected;
		queue.requestAlive(delegate Promise!void() {
			assert(false, "superseded wake granted");
		}).then({}, (Exception error) { rejected = error; }).ignoreResult();
		queue.requestDead(intent: TaskProcessQueue.DeadIntent(unexpected: unexpected)).ignoreResult();
		socketManager.loop();

		assert(cast(SessionSubmissionCancelled) rejected);
		assert((cast(SessionStartSuperseded) rejected !is null) == !unexpected);
	}

	// Reject the in-flight Alive transition with Dead already queued behind it.
	{
		auto spawn = new Promise!ProcessState;
		auto failure = new Exception("spawn failed");
		auto queue = new TaskProcessQueue(state => spawn);
		Exception rejected;
		int deadGrants;
		queue.requestAlive(delegate Promise!void() {
			assert(false, "failed wake granted");
		}).then({}, (Exception error) { rejected = error; }).ignoreResult();
		socketManager.loop();
		queue.requestDead(() { ++deadGrants; }).ignoreResult();
		socketManager.loop();
		assert(deadGrants == 0 && queue.deadPending);

		spawn.reject(failure);
		socketManager.loop();
		assert(rejected is failure);
		assert(deadGrants == 1);
		assert(!queue.deadPending && !queue.alivePending);
	}

	// A throwing grant must release the lock and forward the exception.
	{
		auto queue = new TaskProcessQueue(state => resolve(state));
		auto failure = new Exception("grant failed");
		Exception rejected;
		bool nextGranted;
		queue.requestAlive(delegate Promise!void() { throw failure; })
			.then({}, (Exception error) { rejected = error; }).ignoreResult();
		queue.requestAlive(() {
			nextGranted = true;
			return resolve();
		}).ignoreResult();
		socketManager.loop();
		assert(rejected is failure && nextGranted);
	}

	// The next request can grant while the first write is still unsettled.
	{
		auto queue = new TaskProcessQueue(state => resolve(state));
		auto write = new Promise!void;
		bool completed, deadGranted;
		queue.requestAlive(() => write).then({ completed = true; }).ignoreResult();
		socketManager.loop();
		queue.requestDead(() { deadGranted = true; }).ignoreResult();
		socketManager.loop();
		assert(deadGranted && !completed);

		write.fulfill();
		socketManager.loop();
		assert(completed);
	}
}

@("repumpAfterDead calls the first registration after both Dead grants")
unittest
{
	import ae.net.asockets : socketManager;
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto exit = new Promise!ProcessState;
	auto queue = new TaskProcessQueue(state => exit, ProcessState.Alive);
	string[] calls;
	queue.repumpAfterDead({ calls ~= "repump"; });
	assert(calls.length == 0 && !queue.deadPending);
	queue.requestDead(() { calls ~= "first Dead"; }).ignoreResult();
	queue.requestDead(() { calls ~= "second Dead"; }).ignoreResult();
	queue.repumpAfterDead({ calls ~= "duplicate"; });
	socketManager.loop();
	assert(calls.length == 0);

	exit.fulfill(ProcessState.Dead);
	socketManager.loop();
	assert(calls == ["first Dead", "second Dead", "repump"]);
	assertThrown!AssertError(queue.repumpAfterDead(null));
}

@("TaskProcessQueue holds Dead through asynchronous grants and releases on failure")
unittest
{
	import ae.net.asockets : socketManager;

	enum Completion { fulfill, reject, throwSynchronously }
	foreach (completion; [Completion.fulfill, Completion.reject, Completion.throwSynchronously])
	{
		string[] calls;
		auto queue = new TaskProcessQueue((ProcessState state) {
			if (state == ProcessState.Alive)
				calls ~= "Alive transition";
			return resolve(state);
		}, ProcessState.Alive);
		auto grant = new Promise!void;
		auto failure = new Exception("Dead grant failed");
		bool deadFulfilled;
		Exception deadRejected;
		queue.repumpAfterDead({ calls ~= "afterDead"; });
		queue.requestDead(delegate Promise!void() {
			calls ~= "Dead granted";
			queue.requestAlive(() {
				calls ~= "Alive granted";
				return resolve();
			}).ignoreResult();
			if (completion == Completion.throwSynchronously)
				throw failure;
			return grant;
		}).then({
			deadFulfilled = true;
		}, (Exception error) {
			deadRejected = error;
		}).ignoreResult();
		socketManager.loop();

		if (completion != Completion.throwSynchronously)
		{
			assert(calls == ["Dead granted"]);
			assert(queue.alivePending && !deadFulfilled && deadRejected is null);
			if (completion == Completion.fulfill)
				grant.fulfill();
			else
				grant.reject(failure);
			socketManager.loop();
		}

		assert(calls == ["Dead granted", "afterDead", "Alive transition", "Alive granted"]);
		assert(!queue.alivePending);
		assert(deadFulfilled == (completion == Completion.fulfill));
		assert(deadRejected is (completion == Completion.fulfill ? null : failure));
	}
}

@("A throwing Dead dequeue observer releases both grant locks")
unittest
{
	import ae.net.asockets : socketManager;

	foreach (asyncGrant; [false, true])
	{
		auto queue = new TaskProcessQueue((ProcessState state) => resolve(state), ProcessState.Alive);
		auto failure = new Exception("Dead dequeue observer failed");
		bool deadQueued, aliveGranted;
		Exception deadRejected;
		queue.observePendingChanges({
			if (queue.deadPending)
				deadQueued = true;
			else if (deadQueued)
			{
				deadQueued = false;
				queue.requestAlive(() {
					aliveGranted = true;
					return resolve();
				}).ignoreResult();
				throw failure;
			}
		});
		auto dead = asyncGrant
			? queue.requestDead(delegate Promise!void() { assert(false, "Dead grant ran after observer failure"); })
			: queue.requestDead(delegate void() { assert(false, "Dead grant ran after observer failure"); });
		dead.then({ assert(false, "Dead fulfilled after observer failure"); },
			(Exception error) { deadRejected = error; }).ignoreResult();
		socketManager.loop();
		assert(deadRejected is failure && aliveGranted && !queue.deadPending && !queue.alivePending);
	}
}

@("TaskProcessQueue clears dequeued wakes from its backing array")
unittest
{
	import ae.net.asockets : socketManager;

	auto spawn = new Promise!ProcessState;
	auto queue = new TaskProcessQueue(state => spawn);
	queue.requestAlive(() => resolve()).ignoreResult();
	queue.requestAlive(() => resolve()).ignoreResult();
	auto backing = queue.wakes_[];
	assert(backing.length == 2 && backing[0] !is null && backing[1] !is null);

	spawn.fulfill(ProcessState.Alive);
	socketManager.loop();

	assert(!queue.alivePending);
	assert(backing[0] is null && backing[1] is null);
}

@("submitThroughWake preserves cancellation from an explicit Dead")
unittest
{
	import ae.net.asockets : socketManager;

	auto queue = new TaskProcessQueue(state => resolve(state), ProcessState.Alive);
	Exception wakeError;
	Exception outcomeError;
	auto submitted = submitThroughWake((int, TaskWakeWrite grant) =>
		queue.requestAlive(() => grant(null)).then({}, (Exception error) {
			wakeError = error;
			throw error;
		}), 1, delegate Promise!SubmissionOutcome(AgentSession) {
			assert(false, "superseded wake called send");
		});
	submitted.then((SubmissionOutcome outcome) {
		outcomeError = outcome.rejection;
	}).ignoreResult();
	queue.requestDead().ignoreResult();
	socketManager.loop();

	assert(cast(SessionSubmissionCancelled) wakeError);
	assert(outcomeError is wakeError);
}

@("submitThroughWake preserves the transition failure and its cause")
unittest
{
	import ae.net.asockets : socketManager;

	auto cause = new Exception("spawn failed");
	auto wakeError = new TaskWakeFailed(cause);
	auto spawn = new Promise!ProcessState;
	auto queue = new TaskProcessQueue(state => spawn);
	Exception outcomeError;
	submitThroughWake((int, TaskWakeWrite grant) =>
		queue.requestAlive(() => grant(null)), 1,
		delegate Promise!SubmissionOutcome(AgentSession) {
			assert(false, "failed wake called send");
		}).then((SubmissionOutcome outcome) {
			outcomeError = outcome.rejection;
		}).ignoreResult();
	socketManager.loop();

	spawn.reject(wakeError);
	socketManager.loop();
	assert(outcomeError is wakeError);
	assert(outcomeError.next is cause);
}

@("submitThroughWake returns the send outcome after settlement")
unittest
{
	import ae.net.asockets : socketManager;

	foreach (expected; [SubmissionOutcome.init, SubmissionOutcome(new Exception("refused"))])
	{
		auto write = new Promise!SubmissionOutcome;
		int sends, completions;
		Exception outcomeError;
		submitThroughWake((int tid, TaskWakeWrite grant) {
			assert(tid == 17);
			return grant(null);
		}, 17, (AgentSession) {
			++sends;
			return write;
		}).then((SubmissionOutcome outcome) {
			++completions;
			outcomeError = outcome.rejection;
		}).ignoreResult();
		socketManager.loop();
		assert(sends == 1 && completions == 0);

		write.fulfill(expected);
		socketManager.loop();
		assert(sends == 1 && completions == 1);
		assert(outcomeError is expected.rejection);
	}
}

@("submitThroughWake propagates an unexpected send promise rejection")
unittest
{
	import ae.net.asockets : socketManager;

	auto write = new Promise!SubmissionOutcome;
	auto writeError = new TaskWakeFailed(new Exception("receipt commit failed"));
	Exception rejected;
	submitThroughWake((int, TaskWakeWrite grant) => grant(null), 1,
		(AgentSession) => write).then((SubmissionOutcome) {
			assert(false, "send promise rejection became an outcome");
		}, (Exception error) {
			rejected = error;
		}).ignoreResult();

	write.reject(writeError);
	socketManager.loop();
	assert(rejected is writeError);
}

enum ArchiveState : bool { Unarchived = false, Archived = true }

struct TaskArchiveState
{
	bool effective;
	bool inheritedByChildren;
}

/// A virtual task's archive bit applies only to its own row.
TaskArchiveState taskArchiveState(bool archived, bool virtualResource, bool ancestorArchived = false) pure
{
	return TaskArchiveState(ancestorArchived || archived,
		ancestorArchived || (archived && !virtualResource));
}
enum HistoryLeaseKind { mutation, preview }
enum OwnHistoryLease { none, mutation, preview }

enum NativeUndoState { idle, backingUp, inFlight, unverified }

struct ConditionWaitSpec
{
	string description;
	string command;
	long intervalSeconds;
	Nullable!long timeoutSeconds;
	/// The command waits by itself and has no per-check timeout.
	bool blocking;
}

static assert(isOwnedJson!ConditionWaitSpec);

struct ConditionWaitState
{
	ConditionWaitSpec spec;
	long startedAt;
	Nullable!long lastCheckAt;
	Nullable!long nextCheckAt;
	/// Start time of the running check; null when none runs.
	Nullable!long checkingSince;
	long checkCount;
	long consecutiveErrors;
	Nullable!ConditionCheck lastCheck;
}

static assert(isOwnedJson!ConditionWaitState);

/// Pending terminal turn action (SwitchMode, Handoff, WaitUntil), set by the
/// tool handler and consumed by onExit. Null when no continuation is pending.
struct PendingContinuation
{
	enum Kind { switchMode, handoff, waitUntil }
	Kind kind;
	string key;           // continuation key (was pendingContinuation)
	string handoffPrompt; // only set for Kind.handoff
	/// Tool result CyDo intended to return before transport dropped it; consumed
	/// by the on-exit persisted-history repair.
	string resultText;
	/// Validated and clamped WaitUntil request; only set for Kind.waitUntil.
	ConditionWaitSpec wait;
	OwnedJSONFragment resultStructuredContent;
	/// Native UUID of the structurally linked Claude interruption record removed
	/// by the persisted repair, set only after the JSONL rewrite succeeds.
}

static assert(isOwnedJson!PendingContinuation);

enum SubmissionTailState { pending, canonical, absorbed }

struct NativeSubmissionObservation
{
	bool found;
	bool browserOriginated;
	string correlationId;
	bool stdoutSeen;
	SubmissionTailState tailState;
}

private struct AppServerAcceptedSubmission
{
	ulong generation;
	bool browserOriginated;
}

final class SendOrderingViolation : Exception
{
	NativeSubmissionObservation observation;

	this(string details, NativeSubmissionObservation observation)
	{
		super(details);
		this.observation = observation;
	}
}

private enum NativeSendStep { reserved, stdinEnqueueRequested, receiptPublished, harnessQueued, stdoutEchoObserved, mirrorTailObserved }

private struct NativeSendTrace
{
	long timestamp;
	NativeSendStep step;
	string uuid;
	string correlationId;
	ulong generation;
	bool browserOriginated;
}

private struct NativeSubmission
{
	bool browserOriginated;
	string correlationId;
	ulong generation;
	bool stdoutSeen;
	bool receiptPublished;
	bool orderingViolationReported;
	SubmissionTailState tailState;
	void delegate() onConfirmed;
}

struct UnadmittedSubmission
{
	string nonce;
	string text;
}

static assert(isOwnedJson!UnadmittedSubmission);

struct PendingSubmission
{
	string text;
	string nativeUuid;
}

/// Why CyDo put a submission into the session. When several submissions fold
/// into one turn, the highest purpose decides what happens to the report.
enum TurnPurpose
{
	aside,    // reminders and incoming questions: the report stays
	gate,     // yield-gate retry, restart nudge after the yield, or End gate: appends a note
	mainWork, // the task's own work: replaces the report
	userWork, // a user reopen: replaces the report and takes ownership
}

final class TurnClaim
{
	private bool settled_, questionDelivery_;
	private ulong acceptedGeneration_;
	private TurnPurpose purpose_;
	private void delegate() submissionStateChanged_;

	void bindPurpose(TurnPurpose purpose)
	{
		assert(!settled_);
		purpose_ = purpose;
	}

	void bindQuestionDelivery()
	{
		assert(!settled_);
		questionDelivery_ = true;
	}

	@property bool accepted() const { return acceptedGeneration_ != 0; }
}

struct TurnResult
{
	string failureReason;
	bool failedYield, batchWaiting;
}

struct TurnLedger
{
	import core.time : MonoTime;
	import std.logger : infof;

	private struct Announcement
	{
		string itemId, tool;
		ulong step;
		ulong carrier;
		bool correlated, resulted;

		bool available() const { return !carrier && !resulted; }
	}

	private struct LockCarrier
	{
		string itemId;
		int tid;
		string tool;
		MonoTime started;
		size_t announcement;
		bool continued;
	}

	private Announcement[] announcements_;
	private LockCarrier[ulong] lockCarriers_;
	private ulong nextLockCarrier_, modelStep_, lastWorkStep_;
	private struct AdmittedLockTool
	{
		MonoTime start;
		string caller;
	}
	private AdmittedLockTool[string] admittedTools_;
	private bool continued_;

	bool waitingLockCarrier() const
	{
		foreach (ref carrier; lockCarriers_)
			if (carrier.announcement && !carrier.continued
				&& !announcements_[carrier.announcement - 1].resulted)
				return true;
		return false;
	}

	bool admittedTool() const { return admittedTools_.length != 0; }
	bool continuedWork() const { return continued_; }

	private ulong addLockCarrier(int tid, string itemId, string tool)
	{
		auto id = ++nextLockCarrier_;
		lockCarriers_[id] = LockCarrier(itemId, tid, tool, MonoTime.currTime);
		reconcileLockCarriers();
		return id;
	}

	private void removeLockCarrier(ulong id, bool continued)
	{
		continued_ |= continued && id in lockCarriers_;
		if (lockCarriers_.remove(id))
			reconcileLockCarriers();
	}

	private void matchLockCarrier(ulong id, ref LockCarrier carrier)
	{
		foreach (i, ref announcement; announcements_)
			if (announcement.available
				&& (carrier.itemId.length ? announcement.itemId == carrier.itemId : announcement.tool == carrier.tool))
			{
				carrier.announcement = i + 1;
				carrier.continued = lastWorkStep_ > announcement.step;
				announcement.carrier = id;
				announcement.correlated = carrier.itemId.length != 0;
				if (!carrier.continued)
					infof("carrier waiting tid=%d tool=%s item=%s announce_ms=%d",
						carrier.tid, carrier.tool, announcement.itemId,
						(MonoTime.currTime - carrier.started).total!"msecs");
				return;
			}
	}

	private void observeLockAnnouncement(string itemId, string tool)
	{
		announcements_ ~= Announcement(itemId, tool, modelStep_);
		reconcileLockCarriers();
	}

	/// An uncorrelated carrier must never stay unmatched while an eligible
	/// announcement of its tool is available.
	private void reconcileLockCarriers()
	{
		import std.algorithm : sort;

		foreach (ref announcement; announcements_)
		{
			if (announcement.correlated || !announcement.carrier)
				continue;
			auto carrier = announcement.carrier in lockCarriers_;
			if (carrier is null || announcement.resulted)
			{
				announcement.carrier = 0;
				if (carrier !is null)
				{
					carrier.announcement = 0;
					carrier.continued = false;
				}
			}
		}
		foreach (id, ref carrier; lockCarriers_)
			if (!carrier.announcement && carrier.itemId.length)
				matchLockCarrier(id, carrier);
		foreach (id; lockCarriers_.keys.sort)
		{
			auto carrier = &lockCarriers_[id];
			if (!carrier.announcement && !carrier.itemId.length)
				matchLockCarrier(id, *carrier);
		}
	}

	version (unittest) bool lockCarrierMatchesComplete() const
	{
		foreach (ref carrier; lockCarriers_)
			if (!carrier.announcement && !carrier.itemId.length)
				foreach (ref announcement; announcements_)
					if (announcement.available && announcement.tool == carrier.tool)
						return false;
		return true;
	}

	private void observeLockStepStop() { ++modelStep_; }

	private bool observeLockWork()
	{
		bool changed;
		lastWorkStep_ = modelStep_;
		foreach (ref carrier; lockCarriers_)
			if (!carrier.continued && carrier.announcement
				&& announcements_[carrier.announcement - 1].step < modelStep_)
			{
				carrier.continued = true;
				changed = continued_ = true;
				infof("carrier released tid=%d tool=%s source=continued", carrier.tid, carrier.tool);
			}
		return changed;
	}

	private void admitLockTool(string itemId, string caller)
		{ admittedTools_.require(itemId, AdmittedLockTool(MonoTime.currTime, caller)); }

	private void settleLockTool(int tid, string itemId)
	{
		if (auto admitted = itemId in admittedTools_)
		{
			infof("tool-gate tid=%s owner=%d item=%s settled waited_ms=0 held_ms=%d",
				admitted.caller, tid, itemId, (MonoTime.currTime - admitted.start).total!"msecs");
			admittedTools_.remove(itemId);
		}
		foreach (ref announcement; announcements_)
			if (announcement.itemId == itemId)
			{
				announcement.resulted = true;
				reconcileLockCarriers();
				break;
			}
	}

	private void clearLockObservations()
	{
		announcements_ = null;
		lockCarriers_ = null;
		modelStep_ = lastWorkStep_ = 0;
		continued_ = false;
		reconcileLockCarriers();
	}

	private size_t pending_;
	private ulong generation_;
	private bool idleWaitingOnCydo_;
	void delegate() onIdleWaitChanged;
	private bool turnOpen_, questionDelivered_;
	private bool userOwned_; // Set on reopen, kept through detach, cleared when the task finishes.
	private TurnPurpose turnPurpose_;
	private bool yielded_;
	private bool endRequested_;
	private TurnClaim endGateClaim_;
	private string failureReason_;
	private bool interrupted_;
	// Completion effects are consumed by idle settlement. The outcome stays
	// available through both idle settlement and process exit.
	private struct IdleEffects { bool failedYield, batchWaiting; }
	private Nullable!IdleEffects owed_;

	@property string failureReason() const { return failureReason_; }
	@property bool failed() const { return failureReason_.length > 0; }

	@property bool interrupted() const { return interrupted_; }

	/// The user interrupted the open turn and its result is still to come.
	private bool interrupting_;
	@property bool interrupting() const { return interrupting_; }
	void interrupt() { interrupting_ = turnOpen_; }

	void resetOutcome()
	{
		failureReason_ = null;
		interrupted_ = false;
	}
	private bool[string] remindedBackgroundWork_;

	@property bool idleWaitingOnCydo() const { return idleWaitingOnCydo_; }
	/// The wait belongs to the current writable attachment or its recovery seed.
	void setIdleWaitingOnCydo(bool waiting)
	{
		assert(!waiting || quiescent);
		if (idleWaitingOnCydo_ == waiting) return;
		idleWaitingOnCydo_ = waiting;
		if (onIdleWaitChanged) onIdleWaitChanged();
	}

	@property bool submissionPending() const { return pending_ != 0; }
	@property bool quiescent() const { return !submissionPending && !turnOpen_; }
	@property bool busy() const { return !quiescent; }
	@property bool userOwned() const { return userOwned_; }
	void reopenForUser() { userOwned_ = true; }
	void endUserOwnership() { userOwned_ = false; }
	@property bool turnOpen() const { return turnOpen_; }
	@property ulong generation() const { return generation_; }

	version (unittest) @property TurnPurpose turnPurpose() const
	{
		assert(turnOpen_);
		return turnPurpose_;
	}

	@property bool yielded() const { return yielded_; }

	@property bool endRequested() const { return endRequested_; }

	void requestEnd()
	{
		assert(!endRequested_);
		endRequested_ = true;
	}

	TurnClaim claim(TurnPurpose purpose, bool endGate = false, void delegate() submissionStateChanged = null)
	{
		auto claim = new TurnClaim;
		claim.purpose_ = purpose;
		if (endGate) endGateClaim_ = claim;
		claim.submissionStateChanged_ = submissionStateChanged;
		setIdleWaitingOnCydo(false);
		++pending_;
		if (pending_ == 1 && submissionStateChanged)
			submissionStateChanged();
		return claim;
	}

	void accept(TurnClaim claim)
	{
		release(claim);
		userOwned_ |= claim.purpose_ == TurnPurpose.userWork;
		if (!turnOpen_)
			++generation_;
		claim.acceptedGeneration_ = generation_;
		if (!turnOpen_ || claim.purpose_ > turnPurpose_)
			turnPurpose_ = claim.purpose_;
		turnOpen_ = true;
		questionDelivered_ |= claim.questionDelivery_;
	}

	bool release(TurnClaim claim)
	{
		assert(!claim.settled_ && pending_ > 0);
		claim.settled_ = true;
		if (claim is endGateClaim_) endGateClaim_ = null;
		if (--pending_ == 0 && claim.submissionStateChanged_)
			claim.submissionStateChanged_();
		claim.submissionStateChanged_ = null;
		return quiescent;
	}

	bool observeTurn()
	{
		bool wasClosed = !turnOpen_;
		setIdleWaitingOnCydo(false);
		if (wasClosed)
		{
			++generation_;
			turnPurpose_ = TurnPurpose.mainWork;
		}
		turnOpen_ = true;
		return wasClosed;
	}

	@property bool resultHadQuestionDelivery() const { return turnOpen_ && questionDelivered_; }

	@property TurnPurpose resultPurpose() const
	{
		return turnOpen_ ? turnPurpose_ : TurnPurpose.mainWork;
	}

	TurnPurpose turnResult(TurnResult result, bool interrupted = false)
	{
		auto purpose = resultPurpose;
		assert(purpose != TurnPurpose.gate || yielded_ || endRequested_,
			"A gate turn belongs to a yielded assignment or a held End");
		if (purpose != TurnPurpose.aside || questionDelivered_)
		{
			failureReason_ = result.failureReason;
			interrupted_ = interrupted;
			owed_ = IdleEffects(result.failedYield, result.batchWaiting);
		}
		else if (owed_.isNull)
			owed_ = IdleEffects(false, result.batchWaiting);
		turnOpen_ = false;
		interrupting_ = false;
		questionDelivered_ = false;
		clearLockObservations();
		return purpose;
	}

	void yield()
	{
		yielded_ = true;
	}

	void startAssignment()
	{
		yielded_ = false;
	}

	@property Nullable!TurnResult owed() const
	{
		if (owed_.isNull)
			return Nullable!TurnResult.init;
		return Nullable!TurnResult(TurnResult(failureReason_, owed_.get.failedYield,
			owed_.get.batchWaiting));
	}

	Nullable!TurnResult takeResult()
	{
		assert(quiescent);
		auto result = owed;
		owed_.nullify();
		return result;
	}
	version (unittest) void closeTurnForTest()
	{
		turnOpen_ = false;
		questionDelivered_ = false;
	}

	bool detach()
	{
		if (endGateClaim_ !is null) release(endGateClaim_);
		bool wasOpen = turnOpen_;
		turnOpen_ = false;
		interrupting_ = false;
		questionDelivered_ = false;
		owed_.nullify();
		remindedBackgroundWork_ = null;
		clearLockObservations();
		admittedTools_ = null;
		endRequested_ = false;
		setIdleWaitingOnCydo(false);
		return wasOpen;
	}

	bool remindBackgroundWork(const(BackgroundWork)[] running)
	{
		bool anyNew;
		foreach (work; running)
		{
			anyNew |= work.id !in remindedBackgroundWork_;
			remindedBackgroundWork_[work.id] = true;
		}
		return anyNew;
	}
}

@("Worktree carriers need an observed announcement and remain waiting through same-step work")
unittest
{
	TurnLedger ledger;
	const exact = ledger.addLockCarrier(1, "task-call", "Task");
	assert(!ledger.waitingLockCarrier);
	ledger.observeLockAnnouncement("task-call", "Task");
	assert(ledger.waitingLockCarrier);
	assert(!ledger.observeLockWork());
	assert(ledger.waitingLockCarrier);
	ledger.observeLockStepStop();
	assert(ledger.waitingLockCarrier);
	assert(ledger.observeLockWork());
	assert(!ledger.waitingLockCarrier);
	ledger.removeLockCarrier(exact, false);

	ledger.observeLockAnnouncement("already-settled", "Ask");
	ledger.settleLockTool(1, "already-settled");
	ledger.observeLockAnnouncement("oldest", "Ask");
	ledger.observeLockAnnouncement("next", "Ask");
	const uncorrelated = ledger.addLockCarrier(1, "", "Ask");
	assert(ledger.waitingLockCarrier);
	ledger.settleLockTool(1, "oldest");
	assert(ledger.waitingLockCarrier);
	ledger.settleLockTool(1, "next");
	assert(!ledger.waitingLockCarrier);
	ledger.removeLockCarrier(uncorrelated, false);
	const second = ledger.addLockCarrier(1, "", "Request");
	ledger.observeLockAnnouncement("request", "Request");
	assert(ledger.waitingLockCarrier);
	ledger.removeLockCarrier(second, true);
	assert(!ledger.waitingLockCarrier && ledger.continuedWork);
}

// Harnesses without MCP call IDs announce every CyDo call of a message, but
// only some of those calls hold a carrier.
@("An uncorrelated carrier still waits after an earlier carrierless CyDo call settles")
unittest
{
	TurnLedger ledger;
	// One message: Answer (returns "delivered", no carrier), then Task.
	ledger.observeLockAnnouncement("answer", "Answer");
	ledger.observeLockAnnouncement("task", "Task");
	ledger.addLockCarrier(1, "", "Task");
	ledger.settleLockTool(1, "answer");
	assert(ledger.waitingLockCarrier,
		"the Task carrier was bound to the carrierless Answer announcement");
}

// Concurrent calls of one message can reach CyDo in another order than they
// were announced, so a carrier can borrow a sibling's announcement.
@("An uncorrelated carrier still waits after a sibling borrowed its announcement and returned")
unittest
{
	foreach (continued; [false, true])
	{
		TurnLedger ledger;
		ledger.observeLockAnnouncement("first", "Ask");
		ledger.observeLockAnnouncement("second", "Ask");
		// The second call arrives first and is delivered or withdrawn.
		const second = ledger.addLockCarrier(1, "", "Ask");
		ledger.removeLockCarrier(second, continued);
		ledger.addLockCarrier(1, "", "Ask");
		ledger.settleLockTool(1, "second");
		assert(ledger.waitingLockCarrier && ledger.lockCarrierMatchesComplete,
			"the announcement of the waiting call stayed bound to its removed sibling");
	}
}

@("Uncorrelated same-tool carriers rematch after refusal in both announcement orders")
unittest
{
	foreach (resultFirst; [false, true])
	{
		TurnLedger ledger;
		ledger.observeLockAnnouncement("refused", "Task");
		auto waiting = ledger.addLockCarrier(1, "", "Task");
		assert(ledger.waitingLockCarrier);
		ledger.observeLockStepStop();
		ledger.observeLockWork();
		assert(!ledger.waitingLockCarrier);
		if (!resultFirst)
			ledger.observeLockAnnouncement("waiting", "Task");
		ledger.settleLockTool(1, "refused");
		assert(ledger.waitingLockCarrier == !resultFirst);
		if (resultFirst)
			ledger.observeLockAnnouncement("waiting", "Task");
		assert(ledger.waitingLockCarrier);
		ledger.removeLockCarrier(waiting, false);
		assert(!ledger.waitingLockCarrier);
	}
}

@("Two uncorrelated same-tool carriers are removed together before their result rows")
unittest
{
	TurnLedger ledger;
	ledger.observeLockAnnouncement("second-request", "Ask");
	auto first = ledger.addLockCarrier(1, "", "Ask");
	auto second = ledger.addLockCarrier(1, "", "Ask");
	ledger.observeLockAnnouncement("first-request", "Ask");
	assert(ledger.waitingLockCarrier);
	ledger.removeLockCarrier(first, false);
	ledger.removeLockCarrier(second, false);
	ledger.settleLockTool(1, "first-request");
	ledger.settleLockTool(1, "second-request");
	assert(!ledger.waitingLockCarrier);
}

@("Idle waiting changes publish once and belong to the current attachment")
unittest
{
	TurnLedger ledger;
	bool[] changes;
	ledger.onIdleWaitChanged = () { changes ~= ledger.idleWaitingOnCydo; };

	ledger.setIdleWaitingOnCydo(false);
	ledger.setIdleWaitingOnCydo(true);
	ledger.setIdleWaitingOnCydo(true);
	assert(changes == [true]);
	assert(ledger.release(ledger.claim(TurnPurpose.userWork)));
	assert(ledger.release(ledger.claim(TurnPurpose.userWork)));
	assert(changes == [true, false]);

	ledger.setIdleWaitingOnCydo(true);
	assert(ledger.observeTurn());
	assert(!ledger.observeTurn());
	assert(changes == [true, false, true, false]);
	assert(ledger.detach());

	ledger.setIdleWaitingOnCydo(true);
	assert(!ledger.detach());
	assert(!ledger.detach());
	assert(changes == [true, false, true, false, true, false]);
}

@("Accepted submissions merge to the highest turn purpose")
unittest
{
	TurnLedger ledger;
	ledger.yield();
	ledger.accept(ledger.claim(TurnPurpose.aside));
	ledger.accept(ledger.claim(TurnPurpose.gate));
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.gate);
	ledger.accept(ledger.claim(TurnPurpose.aside));
	ledger.accept(ledger.claim(TurnPurpose.mainWork));
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.mainWork);
	ledger.accept(ledger.claim(TurnPurpose.mainWork));
	ledger.accept(ledger.claim(TurnPurpose.gate));
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.mainWork);
}

@("Observed agent work sets the report unless a claim opened the turn")
unittest
{
	TurnLedger ledger;
	ledger.observeTurn();
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.mainWork);
	ledger.accept(ledger.claim(TurnPurpose.aside));
	ledger.observeTurn();
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.aside);
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.mainWork);
}

@("A deferred result does not carry its purpose into a successor turn")
unittest
{
	TurnLedger ledger;
	ledger.yield();
	auto gate = ledger.claim(TurnPurpose.gate);
	auto aside = ledger.claim(TurnPurpose.aside);
	ledger.accept(gate);
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.gate);
	assert(ledger.busy);
	ledger.accept(aside);
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.aside);
}

@("A gate result can settle a held End without a yielded assignment")
unittest
{
	TurnLedger ledger;
	ledger.requestEnd();
	ledger.accept(ledger.claim(TurnPurpose.gate));
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.gate);
	assert(ledger.endRequested && ledger.quiescent);
}

@("A gate result requires a yielded assignment")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	TurnLedger ledger;
	ledger.accept(ledger.claim(TurnPurpose.gate));
	assertThrown!AssertError(ledger.turnResult(TurnResult.init));
}

@("A claim can bind its purpose before acceptance")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	TurnLedger ledger;
	auto claim = ledger.claim(TurnPurpose.aside);
	claim.bindPurpose(TurnPurpose.mainWork);
	ledger.accept(claim);
	assertThrown!AssertError(claim.bindPurpose(TurnPurpose.aside));
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.mainWork);
}

@("Yield survives detach and clears when the next assignment starts")
unittest
{
	TurnLedger ledger;
	ledger.yield();
	ledger.detach();
	assert(ledger.yielded);
	ledger.startAssignment();
	assert(!ledger.yielded);
}

@("A turn claim opens a turn until its result")
unittest
{
	TurnLedger ledger;
	auto claim = ledger.claim(TurnPurpose.mainWork);
	assert(ledger.busy && !ledger.turnOpen);
	ledger.accept(claim);
	assert(claim.accepted && ledger.busy && ledger.turnOpen);
	ledger.closeTurnForTest();
	assert(ledger.quiescent);
}

@("Releasing a claim settles only when there is no other work")
unittest
{
	TurnLedger ledger;
	assert(ledger.release(ledger.claim(TurnPurpose.mainWork)));
	auto first = ledger.claim(TurnPurpose.mainWork);
	auto second = ledger.claim(TurnPurpose.mainWork);
	ledger.accept(first);
	ledger.closeTurnForTest();
	assert(ledger.busy);
	assert(ledger.release(second));
}

@("A turn claim settles exactly once")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	TurnLedger ledger;
	auto released = ledger.claim(TurnPurpose.mainWork);
	assert(ledger.release(released));
	auto accepted = ledger.claim(TurnPurpose.mainWork);
	assertThrown!AssertError(ledger.release(released));
	ledger.accept(accepted);
	auto pending = ledger.claim(TurnPurpose.mainWork);
	assertThrown!AssertError(ledger.release(accepted));
	assertThrown!AssertError(ledger.accept(accepted));
	ledger.release(pending);
}

@("An observed turn detaches without cancelling pending claims")
unittest
{
	TurnLedger ledger;
	assert(ledger.observeTurn());
	assert(!ledger.observeTurn());
	auto pending = ledger.claim(TurnPurpose.mainWork);
	assert(ledger.detach());
	assert(ledger.busy && !ledger.turnOpen);
	assert(!ledger.detach());
	assert(ledger.release(pending));
}

@("Each piece of background work gets one reminder per session")
unittest
{
	TurnLedger ledger;
	BackgroundWork a, b;
	a.id = "a";
	b.id = "b";
	assert(ledger.remindBackgroundWork([a]));
	assert(!ledger.remindBackgroundWork([a]));
	assert(ledger.remindBackgroundWork([a, b]));
	ledger.detach();
	assert(ledger.remindBackgroundWork([a]));
}

version (unittest) SubmissionOutcome receiveForTest(TaskData* task, TurnClaim claim,
	SubmissionOutcome outcome, bool targetOwnsSession, void delegate(TaskData*) commit)
{
	if (outcome.rejection !is null)
		return outcome;
	if (!targetOwnsSession)
		return SubmissionOutcome(new SessionSubmissionCancelled("session ended before acceptance"));
	if (commit !is null)
		commit(task);
	task.acceptTurn(claim);
	return outcome;
}

@("Owed turn results survive claims, are replaced by later results, and clear at detach")
unittest
{
	TurnLedger ledger;
	auto first = TurnResult("first", false, true);
	auto second = TurnResult("second", true, false);
	ledger.turnResult(first);
	assert(ledger.takeResult().get == first && ledger.takeResult().isNull);
	auto a = ledger.claim(TurnPurpose.mainWork);
	auto b = ledger.claim(TurnPurpose.mainWork);
	ledger.accept(a);
	ledger.turnResult(first);
	assert(ledger.busy && ledger.release(b));
	assert(ledger.takeResult().get == first);
	ledger.turnResult(first);
	auto c = ledger.claim(TurnPurpose.mainWork);
	ledger.detach();
	assert(ledger.busy && ledger.release(c) && ledger.takeResult().isNull);
	ledger.turnResult(first);
	ledger.accept(ledger.claim(TurnPurpose.aside));
	ledger.turnResult(TurnResult.init);
	assert(ledger.takeResult().get == first);
	ledger.turnResult(first);
	ledger.accept(ledger.claim(TurnPurpose.mainWork));
	ledger.turnResult(second);
	assert(ledger.takeResult().get == second);
}


@("Only turns that replace the outcome update its interruption flag")
unittest
{
	TurnLedger ledger;
	foreach (mainInterrupted; [false, true])
	{
		auto main = TurnResult(null, false, true);
		ledger.turnResult(main, mainInterrupted);
		ledger.accept(ledger.claim(TurnPurpose.aside));
		ledger.turnResult(TurnResult.init, !mainInterrupted);
		assert(ledger.interrupted == mainInterrupted && ledger.takeResult().get == main);

		ledger.accept(ledger.claim(TurnPurpose.aside));
		ledger.turnResult(TurnResult.init, !mainInterrupted);
		assert(ledger.interrupted == mainInterrupted && ledger.takeResult().get == TurnResult.init);

		auto delivery = ledger.claim(TurnPurpose.aside);
		delivery.bindQuestionDelivery();
		ledger.accept(delivery);
		ledger.turnResult(TurnResult.init, !mainInterrupted);
		assert(ledger.interrupted == !mainInterrupted);
	}
}

bool isHistoryCopyRelation(string relationType)
{
	return relationType == "fork" || relationType == "undo-backup";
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

enum NativeRunOutcome { none, completed, failed }

struct NativeRunView
{
	bool running;
	NativeRunOutcome outcome;
	bool hostGone;
}

interface NativeRunWatch
{
	void cancel();
}

interface NativeRunHost
{
	/// Push the current view synchronously, then changes and confirmed host exit.
	NativeRunWatch watch(string threadId, void delegate(NativeRunView) push);
	Promise!void interruptThread(string threadId);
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
}

ResourceDiscovery resourceIdentity(scope const ref TaskData task, int owner, scope TaskData* delegate(int) lookup)
{
	return ResourceDiscovery(task.resource, task.parentTid == owner ? null : lookup(task.parentTid).resource.id,
		task.title, toolUseId: task.resourceToolUseId);
}

int ownerTid(scope const ref TaskData task, scope TaskData* delegate(int) lookup)
{
	auto current = &task;
	bool[int] visited;
	while (current.resource.isVirtual)
	{
		enforce(current.tid !in visited, "Cycle in virtual task parent chain");
		visited[current.tid] = true;
		enforce(current.parentTid > 0, "Virtual task requires a parent");
		current = enforce(lookup(current.parentTid), "Virtual task parent does not exist");
	}
	return current.tid;
}

bool runStateFromOwnerHost(TaskResourceKind kind) pure
{
	final switch (kind)
	{
	case TaskResourceKind.codex_thread:
	case TaskResourceKind.agy_subagent:
	case TaskResourceKind.opencode_session:
	case TaskResourceKind.copilot_subagent:
		return true;
	case TaskResourceKind.whole_session:
	case TaskResourceKind.claude_subagent:
	case TaskResourceKind.claude_pre_undo:
		return false;
	}
}

struct RecordedImageRefusal
{
	string reason;
	string agentName;
	Nullable!string refusingModel;
}

struct OutboxReturnObligation
{
	AgentSession owner;
	ReturnCause cause;
	long throughSeq;
}

struct OutboxLifecycle
{
	bool scheduled;
	bool starting;
	bool wakePending;
	AgentSession owned;
	AgentSession ending;
	OutboxReturnObligation[] owed;
	ulong stopEpoch;
}

/// Post-compaction task-mode reminder obligation, kept in memory only.
struct CompactionReminder
{
	private bool owed_;
	private string outstanding_;
	private TurnClaim claim_;

	@property bool sendable() const { return owed_ && outstanding_ is null; }
	@property bool owed() const { return owed_; }
	version (unittest) @property string outstanding() const { return outstanding_; }

	void compacted() { owed_ = true; }

	void submitted(string nonce, TurnClaim claim)
	{
		assert(sendable && nonce.length && claim !is null);
		outstanding_ = nonce;
		claim_ = claim;
	}

	void echoed(string correlationId)
	{
		if (outstanding_ is null || correlationId != outstanding_)
			return;
		owed_ = false;
		clearOutstanding();
	}

	bool failed(string nonce, bool cancelled)
	{
		assert(nonce.length);
		if (nonce != outstanding_)
			return false;
		owed_ = cancelled;
		clearOutstanding();
		return true;
	}

	void interrupted(ulong generation)
	{
		if (claim_ !is null && claim_.accepted && claim_.acceptedGeneration_ == generation)
			clearOutstanding();
	}

	void sessionEnded()
	{
		// If a session dies after ingestion but before we see the echo,
		// retrying the unconfirmed reminder can deliver it twice.
		clearOutstanding();
	}
	private void clearOutstanding()
	{
		outstanding_ = null;
		claim_ = null;
	}

}

@("A compaction reminder is discharged only by its outstanding nonce")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	CompactionReminder reminder;
	reminder.compacted();
	assert(reminder.sendable);
	reminder.submitted("a", new TurnClaim);
	assert(reminder.owed && !reminder.sendable);
	reminder.echoed("b");
	reminder.echoed(null);
	assert(!reminder.failed("b", false) && reminder.outstanding == "a");
	reminder.sessionEnded();
	assert(reminder.sendable);
	reminder.submitted("c", new TurnClaim);
	reminder.echoed("c");
	assert(!reminder.owed);

	reminder.compacted();
	reminder.submitted("d", new TurnClaim);
	reminder.compacted();
	assert(reminder.owed && reminder.outstanding == "d");
	assertThrown!AssertError(reminder.submitted("e", new TurnClaim));
}

@("An interrupted carrier only releases a reminder admitted to that turn")
unittest
{
	CompactionReminder reminder;
	TurnLedger turns;
	auto claim = turns.claim(TurnPurpose.aside);
	reminder.compacted();
	reminder.submitted("reminder", claim);
	reminder.interrupted(turns.generation);
	assert(reminder.outstanding == "reminder" && !reminder.sendable);
	turns.accept(claim);
	reminder.interrupted(turns.generation);
	assert(reminder.sendable);
}

@("An unrelated interruption does not rearm an earlier turn's reminder")
unittest
{
	CompactionReminder reminder;
	TurnLedger turns;
	auto claim = turns.claim(TurnPurpose.aside);
	reminder.compacted();
	reminder.submitted("reminder", claim);
	turns.accept(claim);
	const admittingTurn = turns.generation;
	turns.turnResult(TurnResult.init);

	turns.observeTurn();
	assert(turns.generation != admittingTurn);
	reminder.interrupted(turns.generation);
	turns.turnResult(TurnResult.init, true);
	assert(reminder.owed && reminder.outstanding == "reminder" && !reminder.sendable);
}

interface CatalogObserver
{
	void taskChanged(int tid);
}

struct TaskTable
{
	@disable this(this);
	@disable void opAssign(TaskTable);

	private struct Slot
	{
		TaskData task;

		@disable this(this);
		void opAssign(Slot replacement)
		{
			import core.lifetime : move;
			move(replacement.task, task);
		}
	}

	private Slot[int] entries;
	private CatalogObserver observer;

	void bindObserver(CatalogObserver value)
	{
		assert(observer is null && value !is null);
		observer = value;
		foreach (ref entry; entries)
			entry.task.bindCatalogObserver(value);
	}

	void opIndexAssign(TaskData entry, int tid)
	{
		import core.lifetime : move;

		assert(tid == entry.tid && entry.observer_ is null);
		if (auto previous = tid in entries)
		{
			assert(!entry.catalogPending || previous.task.catalogPending,
				"A pending task cannot replace a visible task");
			previous.task.bindCatalogObserver(null);
		}
		entries[tid] = Slot(move(entry));
		auto stored = &entries[tid].task;
		stored.bindCatalogObserver(observer);
		if (observer !is null && !stored.catalogPending)
			observer.taskChanged(tid);
	}

	bool remove(int tid)
	{
		auto entry = tid in entries;
		if (entry is null)
			return false;
		entry.task.bindCatalogObserver(null);
		entries.remove(tid);
		if (observer !is null)
			observer.taskChanged(tid);
		return true;
	}

	ref TaskData opIndex(int tid) return { return entries[tid].task; }

	TaskData* opBinaryRight(string op : "in")(int tid)
	{
		auto slot = tid in entries;
		return slot is null ? null : &slot.task;
	}
	@property size_t length() const { return entries.length; }
	@property int[] keys() const { return entries.keys; }

	int opApply(scope int delegate(ref TaskData) visit)
	{
		foreach (ref entry; entries)
			if (auto result = visit(entry.task))
				return result;
		return 0;
	}

	int opApply(scope int delegate(int, ref TaskData) visit)
	{
		foreach (tid, ref entry; entries)
			if (auto result = visit(tid, entry.task))
				return result;
		return 0;
	}
}

struct OwnedMcpStatusSnapshot
{
	bool live;
	long observed_at;
	McpServerStatus[] servers;
	string error, toggle_persistence;
	OwnedJSONFragment source = OwnedJSONFragment("null");

	McpStatusSnapshot wire()
	{
		return McpStatusSnapshot(live, observed_at, servers, error,
			toggle_persistence, JSONFragment(source.json));
	}
}

static assert(isOwnedJson!OwnedMcpStatusSnapshot);

struct TaskData
{
	@disable this(this);
	@disable void opAssign(TaskData);

	private CatalogObserver observer_;
	private bool catalogPending_;

	@property bool catalogPending() const { return catalogPending_; }
	@property void catalogPending(bool value)
	{
		assert(catalogPending_ && !value);
		catalogPending_ = false;
		catalogChanged();
	}

	private void catalogChanged()
	{
		if (observer_ !is null)
			observer_.taskChanged(tid_);
	}

	private auto mutateTurns(string method, Args...)(Args args)
	{
		const busy = turns_.busy;
		const endRequested = turns_.endRequested;
		const submissionPending = turns_.submissionPending;
		const waitingLockCarrier = turns_.waitingLockCarrier;
		const admittedTool = turns_.admittedTool;
		scope (exit)
			if (busy != turns_.busy || endRequested != turns_.endRequested
				|| submissionPending != turns_.submissionPending
				|| waitingLockCarrier != turns_.waitingLockCarrier
				|| admittedTool != turns_.admittedTool)
				catalogChanged();
		return __traits(getMember, turns_, method)(args);
	}

	auto claimTurn(TurnPurpose purpose, bool endGate = false, void delegate() submissionStateChanged = null)
	{
		return mutateTurns!"claim"(purpose, endGate, submissionStateChanged);
	}
	void setIdleWaitingOnCydo(bool waiting) { turns_.setIdleWaitingOnCydo(waiting); }
	void observeIdleWaitChanges(void delegate() callback) { turns_.onIdleWaitChanged = callback; }
	ulong addLockCarrier(string itemId, string tool) { return mutateTurns!"addLockCarrier"(tid, itemId, tool); }
	void removeLockCarrier(ulong id, bool continued = false) { mutateTurns!"removeLockCarrier"(id, continued); }
	void observeLockAnnouncement(string itemId, string tool) { mutateTurns!"observeLockAnnouncement"(itemId, tool); }
	void observeLockStepStop() { turns_.observeLockStepStop(); }
	void observeLockWork() { mutateTurns!"observeLockWork"(); }
	void admitLockTool(string itemId, string caller) { mutateTurns!"admitLockTool"(itemId, caller); }
	void settleLockTool(string itemId) { mutateTurns!"settleLockTool"(tid, itemId); }
	auto acceptTurn(TurnClaim claim) { return mutateTurns!"accept"(claim); }
	auto releaseTurn(TurnClaim claim) { return mutateTurns!"release"(claim); }
	auto observeTurn() { return mutateTurns!"observeTurn"(); }
	auto recordTurnResult(TurnResult result, bool interrupted = false) { return mutateTurns!"turnResult"(result, interrupted); }
	auto yieldTurn() { return mutateTurns!"yield"(); }
	auto takeTurnResult() { return mutateTurns!"takeResult"(); }
	auto resetTurnOutcome() { return mutateTurns!"resetOutcome"(); }
	auto detachTurn() { return mutateTurns!"detach"(); }
	auto remindTurnBackgroundWork(const(BackgroundWork)[] running) { return mutateTurns!"remindBackgroundWork"(running); }
	void interruptTurn() { turns_.interrupt(); }
	auto requestTurnEnd() { return mutateTurns!"requestEnd"(); }
	auto endTurnUserOwnership() { return mutateTurns!"endUserOwnership"(); }
	auto reopenTurnForUser() { return mutateTurns!"reopenForUser"(); }
	auto startTurnAssignment() { return mutateTurns!"startAssignment"(); }
	version (unittest) auto closeTurnForTest() { return mutateTurns!"closeTurnForTest"(); }

	void installLaunch(LaunchLease lease)
	{
		assert(launchLease_ is null);
		launchLease_ = lease;
		launch_ = lease.launch;
		catalogChanged();
	}

	void releaseLaunch()
	{
		if (launchLease_ !is null)
		{
			launchLease_.release();
			launchLease_ = null;
		}
		launch_ = null;
		catalogChanged();
	}

	version (unittest) void installLaunch(ProcessLaunch launch)
	{
		launch_ = launch;
		catalogChanged();
	}


	this(int tid, string workspace, string projectPath, bool catalogPending = false)
	{
		enforce(tid > 0, "Task id must be positive");
		this.tid_ = tid;
		this.catalogPending_ = catalogPending;
		this.workspace_ = workspace;
		this.projectPath_ = projectPath;
	}

	private int tid_;
	@property int tid() const pure { return tid_; }
	private string agentSessionId_;
	@property string agentSessionId() const { return agentSessionId_; }
	@property void agentSessionId(string value) { agentSessionId_ = value; catalogChanged(); }

	package(cydo) static void rebindSessionIds(ref TaskData source, ref TaskData backup,
		string sourceId, string backupId) nothrow
	{
		source.agentSessionId_ = sourceId;
		backup.agentSessionId_ = backupId;
	}

	bool isRunning(bool sessionAlive) const pure
	{
		if (runStateFromOwnerHost(resource.kind))
			return resourceNativeRun.running;
		return resource.isVirtual ? resourceRunState == ResourceRunState.running : sessionAlive;
	}

	private NativeRunView resourceNativeRun_;
	@property const(NativeRunView) resourceNativeRun() const pure { return resourceNativeRun_; }
	@property void resourceNativeRun(NativeRunView value) { resourceNativeRun_ = value; catalogChanged(); }

	@property bool agentBound() const
	{
		return agentSessionId.length > 0 || launch !is null;
	}

	string description;
	// The browser must leave the initial prompt alone once accepted or assigned by a workflow.
	private bool firstSubmissionAccepted_;
	@property bool firstSubmissionAccepted() const { return firstSubmissionAccepted_; }
	@property void firstSubmissionAccepted(bool value) { firstSubmissionAccepted_ = value; catalogChanged(); }
	private string entryPoint_;
	@property string entryPoint() const { return entryPoint_; }
	@property void entryPoint(string value) { entryPoint_ = value; catalogChanged(); }
	private string taskType_ = "blank";
	@property string taskType() const { return taskType_; }
	@property void taskType(string value) { taskType_ = value; catalogChanged(); }
	private string agentName_ = "claude";
	@property string agentName() const { return agentName_; }
	@property void agentName(string value) { agentName_ = value; catalogChanged(); }
	private int parentTid_;
	@property int parentTid() const pure { return parentTid_; }
	@property void parentTid(int value) { parentTid_ = value; catalogChanged(); }
	private string relationType_;
	@property string relationType() const { return relationType_; }
	@property void relationType(string value) { relationType_ = value; catalogChanged(); }
	private int creatorTid_;
	@property int creatorTid() const { return creatorTid_; }
	@property void creatorTid(int value) { creatorTid_ = value; catalogChanged(); }
	private string workspace_;
	@property string workspace() const { return workspace_; }
	@property void workspace(string value) { assert(!ownsWorktree); workspace_ = value; catalogChanged(); }
	private string projectPath_;
	@property string projectPath() const { return projectPath_; }
	@property void projectPath(string value) { assert(!ownsWorktree); projectPath_ = value; catalogChanged(); }
	private int worktreeTid_;  // 0 = no worktree; own tid = owns worktree; other tid = shares worktree
	@property int worktreeTid() const pure { return worktreeTid_; }
	@property void worktreeTid(int value) { worktreeTid_ = value; catalogChanged(); }
	private bool paused_;
	@property bool paused() const pure { return paused_; }
	@property void paused(bool value) { paused_ = value; catalogChanged(); }
	private uint[HistoryLeaseKind.max + 1] historyLeases_;
	@property uint historyMutations() const { return historyLeases_[HistoryLeaseKind.mutation]; }
	@property uint historyOperations() const { return historyMutations + historyLeases_[HistoryLeaseKind.preview]; }

	void acquireHistoryOperation(HistoryLeaseKind kind, void delegate(int) changed)
	{
		assert(!paused);
		if (++historyLeases_[kind] == 1)
		{
			catalogChanged();
			changed(tid);
		}
	}

	void releaseHistoryOperation(HistoryLeaseKind kind, void delegate(int) changed)
	{
		assert(historyLeases_[kind] > 0);
		if (--historyLeases_[kind] == 0)
		{
			catalogChanged();
			changed(tid);
		}
	}
	private TaskResource resource_;
	@property const(TaskResource) resource() const pure { return resource_; }
	@property void resource(TaskResource value) { resource_ = value; catalogChanged(); }
	private string resourceToolUseId_;
	@property string resourceToolUseId() const pure { return resourceToolUseId_; }
	@property void resourceToolUseId(string value) { resourceToolUseId_ = value; catalogChanged(); }
	@property ResourceRunState resourceRunState() const pure { return history.resourceRunState; }
	private Nullable!bool resourceDirectInput_;
	@property const(Nullable!bool) resourceDirectInput() const pure { return resourceDirectInput_; }
	@property void resourceDirectInput(Nullable!bool value) { resourceDirectInput_ = value; catalogChanged(); }
	private bool resourceMissing_;
	@property bool resourceMissing() const pure { return resourceMissing_; }
	@property void resourceMissing(bool value) { resourceMissing_ = value; catalogChanged(); }
	Nullable!ulong resourceHistoryByteLimit;
	bool resourceMarkerAbsent;

	bool needsRewindDiscovery() const
	{
		return resource.kind == TaskResourceKind.claude_pre_undo
			&& resourceHistoryByteLimit.isNull && !resourceMarkerAbsent;
	}
	string taskStartHead;
	private TaskOverrides overrides_;
	@property ref const(TaskOverrides) overrides() const { return overrides_; }
	@property void overrides(TaskOverrides value) { overrides_ = value; catalogChanged(); }
	private string title_;
	@property string title() const { return title_; }
	@property void title(string value) { title_ = value; catalogChanged(); }
	private TaskStatus status_ = TaskStatus.pending;
	@property TaskStatus status() const pure { return status_; }
	@property void status(TaskStatus value) { status_ = value; catalogChanged(); }
	private bool archived_;
	@property bool archived() const { return archived_; }
	@property void archived(bool value) { archived_ = value; catalogChanged(); }
	private long createdAt_;    // StdTime; 0 = not set
	@property long createdAt() const { return createdAt_; }
	@property void createdAt(long value) { createdAt_ = value; catalogChanged(); }
	private long lastActive_;   // StdTime; 0 = not set
	@property long lastActive() const { return lastActive_; }
	@property void lastActive(long value) { lastActive_ = value; catalogChanged(); }
	NaggedGates naggedYieldGates;

	/// Returns true if this task owns its worktree (worktreeTid == own tid).
	bool ownsWorktree() const
	{
		return worktreeTid == tid && worktreeTid > 0;
	}

	/// True if this task uses any worktree (owned or shared).
	@property bool hasWorktree() const
	{
		return worktreeTid > 0;
	}

	private string draft_ = "";
	@property string draft() const { return draft_; }
	@property void draft(string value) { draft_ = value; catalogChanged(); }
	private DraftImage[] draftImages_;
	@property const(DraftImage)[] draftImages() const { return draftImages_; }
	@property void draftImages(const(DraftImage)[] value) { draftImages_ = value.dup; catalogChanged(); }
	private long draftRev_;
	@property long draftRev() const { return draftRev_; }
	@property void draftRev(long value) { draftRev_ = value; catalogChanged(); }
	private OutboxItem[] outbox_;
	private Nullable!OutboxItem sending_;
	@property const(OutboxItem)[] outbox() const { return outbox_; }
	@property ref const(Nullable!OutboxItem) sending() const return { return sending_; }

	void mutateOutbox(scope void delegate(ref OutboxItem[], ref Nullable!OutboxItem) mutate)
	{
		mutate(outbox_, sending_);
		catalogChanged();
	}
	bool sendingReceiptAccepted;
	OutboxLifecycle outboxLifecycle;
	RecordedImageRefusal recordedImageRefusal;
	private enum SessionStartOwner { none, browser, workflow }
	private SessionStartOwner sessionStartOwner_;

	@property bool workflowStartPending() const { return sessionStartOwner_ == SessionStartOwner.workflow; }

	bool claimSessionStart(bool workflow = false)
	{
		if (sessionStartOwner_ != SessionStartOwner.none || (firstSubmissionAccepted && !workflow))
			return false;
		sessionStartOwner_ = workflow ? SessionStartOwner.workflow : SessionStartOwner.browser;
		if (workflow)
			catalogChanged();
		return true;
	}

	void releaseSessionStart()
	{
		assert(sessionStartOwner_ != SessionStartOwner.none);
		const changed = workflowStartPending;
		sessionStartOwner_ = SessionStartOwner.none;
		if (changed)
			catalogChanged();
	}
	bool[string] drainedOutboxIds;
	AgentSession nativeIdOnStartOwner;

	void updateComposer(string text, string site, string detail = null)
	{
		auto old = draft;
		draft_ = text;
		++draftRev_;
		logDraftWrite(tid, status, site, old, text, detail);
		catalogChanged();
	}

	OutboxEntry[] outboxEntries()
	{
		import std.algorithm : map;
		import std.array : array;

		OutboxEntry[] entries;
		if (!sending.isNull)
		{
			auto item = sending.get;
			entries ~= OutboxEntry(item.id, item.text, item.images.dup, OutboxItemState.sending);
		}
		return entries ~ outbox.map!(item => OutboxEntry(item.id, item.text, item.images.dup,
			OutboxItemState.queued)).array;
	}

	// Runtime state (not persisted)
	/// Exact caller UUID registrations for this history lineage.
	/// The outbox item ID correlates the echo. Native UUID ownership is explicit.
	private NativeSubmission[string] nativeSubmissions;
	private enum nativeSendTraceCapacity = 32;
	private NativeSendTrace[] nativeSendTrace;
	private size_t nativeSendTraceCount;
	private AppServerAcceptedSubmission[string] appServerAcceptedSubmissions;
	private ProcessLaunch launch_;
	private LaunchLease launchLease_;
	@property ProcessLaunch launch() { return launch_; }
	@property const(ProcessLaunch) launch() const { return launch_; }
	UnsandboxedCommandExecution unsandboxedCommandExecution;
	private HistoryStore history_;
	@property ref HistoryStore history() pure return { return history_; }
	@property ref const(HistoryStore) history() const pure return { return history_; }

	void installHistory(HistoryStore replacement)
	{
		import core.lifetime : move;

		move(replacement, history_);
		catalogChanged();
	}

	auto mutateResourceTail(Result)(scope Result delegate(ref ResourceRunTail) mutate)
	{
		const previous = resourceRunState;
		scope (exit)
			if (previous != resourceRunState)
				catalogChanged();
		return mutate(history_.resourceTail_);
	}
	private TaskProcessQueue processQueue_;
	@property TaskProcessQueue processQueue() { return processQueue_; }
	@property const(TaskProcessQueue) processQueue() const { return processQueue_; }

	void installProcessQueue(TaskProcessQueue queue)
	{
		assert(queue is null || queue.catalogTask_ is null || queue.catalogTask_ is &this);
		if (observer_ !is null && processQueue_ !is null)
			processQueue_.catalogTask_ = null;
		processQueue_ = queue;
		if (observer_ !is null && processQueue_ !is null)
			processQueue_.catalogTask_ = &this;
		catalogChanged();
	}

	private void bindCatalogObserver(CatalogObserver observer)
	{
		// Associative-array values have stable addresses while their entries are present.
		if (processQueue_ !is null)
		{
			if (observer !is null)
			{
				assert(processQueue_.catalogTask_ is null || processQueue_.catalogTask_ is &this);
				processQueue_.catalogTask_ = &this;
			}
			else if (processQueue_.catalogTask_ is &this)
				processQueue_.catalogTask_ = null;
		}
		observer_ = observer;
	}

	private bool archiving_;  // true while an archive/unarchive request is queued or running
	@property bool archiving() const { return archiving_; }
	@property void archiving(bool value) { archiving_ = value; catalogChanged(); }
	private bool archivingTo_;  // goal of the accepted request, valid only while archiving
	@property bool archivingTo() const { return archivingTo_; }
	@property void archivingTo(bool value) { archivingTo_ = value; catalogChanged(); }
	Promise!ProcessState killPromise;  // non-null during active Dead transition
	private TurnLedger turns_;
	@property ref const(TurnLedger) turns() const { return turns_; }
	@property bool processing() const { return turns.busy && !hasPendingQuestion; }
	bool hadTurnResult = false;    // true after first turn/result in this session lifetime
	int memoryKillResumes;
	/// An explicit Kill targets this session directly or through its shared owner.
	private bool sessionKilled_;
	@property bool sessionKilled() const { return sessionKilled_; }
	@property void sessionKilled(bool value) { sessionKilled_ = value; catalogChanged(); }
	private bool treeKilled_;
	@property bool treeKilled() const { return treeKilled_; }
	@property void treeKilled(bool value) { treeKilled_ = value; catalogChanged(); }
	private ulong treeKillGeneration_;
	@property ulong treeKillGeneration() const { return treeKillGeneration_; }

	@property bool currentUserWakePending() const
	{
		return processQueue !is null && processQueue.userWakePending(Nullable!ulong(treeKillGeneration));
	}

	void fenceTree()
	{
		treeKilled_ = true;
		++treeKillGeneration_;
		catalogChanged();
	}

	bool wasKilledByUser = false;  // set when user explicitly kills via stop button
	private bool undoStopInProgress_; // true while undo fallback owns post-stop reload/finalization
	void delegate() applyCodexUndoStopStatus; // set on exit and consumed by revert settlement
	/// Runtime-only native rollback serialization. This is intentionally not
	/// persisted: uncertainty blocks this server process only.
	private NativeUndoState nativeUndoState_ = NativeUndoState.idle;
	ulong sessionIncarnation;
	bool exitRequested;
	private bool ending_;
	@property bool ending() const { return ending_; }
	@property void ending(bool value) { ending_ = value; catalogChanged(); }
	@property bool sessionEndPending() { return ending || processQueue.deadPending; }
	package(cydo) ulong mailboxTerminalGeneration;
	private bool needsAttention_ = false;
	@property bool needsAttention() const { return needsAttention_; }
	@property void needsAttention(bool value) { needsAttention_ = value; catalogChanged(); }
	private bool hasPendingQuestion_ = false;
	@property bool hasPendingQuestion() const { return hasPendingQuestion_; }
	@property void hasPendingQuestion(bool value) { hasPendingQuestion_ = value; catalogChanged(); }

	/// Acknowledging attention can clear the indicator while the prompt remains.
	/// Return whether the cleared indicator should be persisted.
	bool clearTaskNotification(bool dismissAttention = false)
	{
		if (!hasPendingQuestion)
			notificationBody = "";
		if (hasPendingQuestion && !dismissAttention)
			return false;
		needsAttention = false;
		return true;
	}

	Nullable!OwnedMcpStatusSnapshot mcpStatus;
	string lastSessionStatus;
	string livePermissionMode;
	long lastSessionStatusTs; // StdTime, 0 when unset
	long turnWorkingTs; // StdTime, 0 when unset
	private string notificationBody_;
	@property string notificationBody() const { return notificationBody_; }
	@property void notificationBody(string value) { notificationBody_ = value; catalogChanged(); }
	string resultText;    // result from the "result" event (canonical sub-task output)
	string resultNote;        // note from the creatable_tasks edge, returned with result
	private const(PendingContinuation)* pendingContinuation_;
	@property const(PendingContinuation)* pendingContinuation() const { return pendingContinuation_; }
	@property void pendingContinuation(const(PendingContinuation)* value)
	{
		PendingContinuation* owned;
		if (value !is null)
		{
			owned = new PendingContinuation;
			*owned = *value;
		}
		pendingContinuation_ = owned;
		catalogChanged();
	}
	private Nullable!ConditionWaitState conditionWait_;
	@property const(Nullable!ConditionWaitState) conditionWait() const { return conditionWait_; }
	@property void conditionWait(Nullable!ConditionWaitState value) { conditionWait_ = value; catalogChanged(); }
	ulong acceptedSubmissionCount;

	void acceptSubmission(TurnClaim claim)
	{
		acceptTurn(claim);
		++acceptedSubmissionCount;
	}

	@property bool hasPendingWait() const
	{
		return pendingContinuation !is null && pendingContinuation.kind == PendingContinuation.Kind.waitUntil;
	}

	void dropPendingWait()
	{
		if (hasPendingWait)
			pendingContinuation = null;
	}
	bool titleGenDone; // automatic titling settled (generated, adopted, or overridden)
	bool nativeTitlePending; // awaiting native title from a NativeTitleAgent session
	Promise!string titleGenHandle;   // prevent GC while running
	VisibleTurnAnchors visibleTurnAnchors;
	CompactionReminder compactionReminder;

	void clearSubmissionCorrelationState()
	{
		nativeSubmissions = null;
		appServerAcceptedSubmissions = null;
	}

	void reserveNativeSubmission(string uuid, bool browserOriginated, ulong generation,
		string correlationId = null, void delegate() onConfirmed = null)
	{
		assert(uuid.length > 0, "native submission UUID must not be empty");
		assert(uuid !in nativeSubmissions, "duplicate native submission UUID");
		nativeSubmissions[uuid] = NativeSubmission(browserOriginated, correlationId, generation,
			onConfirmed: onConfirmed);
		recordNativeSendStep(NativeSendStep.reserved, uuid, nativeSubmissions[uuid]);
	}

	void recordNativeStdinEnqueueRequested(string uuid, ulong generation)
	{
		auto submission = uuid in nativeSubmissions;
		assert(submission !is null && submission.generation == generation,
			"stdin enqueue must belong to a current reservation");
		recordNativeSendStep(NativeSendStep.stdinEnqueueRequested, uuid, *submission);
	}

	void publishNativeSubmissionReceipt(string uuid, ulong generation)
	{
		auto submission = uuid in nativeSubmissions;
		assert(submission !is null && submission.generation == generation,
			"receipt must belong to a current reservation");
		assert(!submission.receiptPublished, "native submission receipt already published");
		// observeNativeStdout is the only writer of stdoutSeen. Its caller
		// reports early echoes before returning to the event loop, so an
		// unreported early echo here violates the model invariant.
		assert(!submission.stdoutSeen || submission.orderingViolationReported,
			"early stdout echo ordering violation was not reported");
		submission.receiptPublished = true;
		recordNativeSendStep(NativeSendStep.receiptPublished, uuid, *submission);
		if (submission.stdoutSeen && submission.tailState != SubmissionTailState.pending)
			nativeSubmissions.remove(uuid);
	}

	private void recordNativeSendStep(NativeSendStep step, string uuid, ref const NativeSubmission submission)
	{
		import std.datetime : Clock;

		if (nativeSendTrace is null)
			nativeSendTrace = new NativeSendTrace[nativeSendTraceCapacity];
		nativeSendTrace[nativeSendTraceCount++ % nativeSendTraceCapacity] =
			NativeSendTrace(Clock.currStdTime, step, uuid, submission.correlationId,
				submission.generation, submission.browserOriginated);
	}

	private SendOrderingViolation sendOrderingViolation(string reason, string uuid, ref const NativeSubmission submission,
		NativeSubmissionObservation observation) const
	{
		return new SendOrderingViolation(format("tid=%s uuid=%s %s=%s generation=%s: %s; timeline: %s",
			tid, uuid, submission.browserOriginated ? "browser_nonce" : "correlation_id",
			submission.correlationId, submission.generation, reason, nativeSendTimeline()), observation);
	}

	private string nativeSendTimeline() const
	{
		import std.array : appender;

		auto timeline = appender!string;
		auto count = nativeSendTraceCount;
		auto first = count > nativeSendTraceCapacity ? count - nativeSendTraceCapacity : 0;
		foreach (i; first .. count)
		{
			const entry = nativeSendTrace[i % nativeSendTraceCapacity];
			if (i != first)
				timeline.put(", ");
			timeline.put(format("%s %s uuid=%s %s=%s generation=%s",
				entry.timestamp, entry.step, entry.uuid,
				entry.browserOriginated ? "browser_nonce" : "correlation_id", entry.correlationId, entry.generation));
		}
		return timeline.data;
	}

	/// Whether the browser submission under this UUID is still withdrawable.
	bool unconsumedNativeSubmission(string uuid) const
	{
		auto submission = uuid in nativeSubmissions;
		return submission !is null && submission.browserOriginated && !submission.stdoutSeen
			&& submission.tailState == SubmissionTailState.pending;
	}

	/// Resolve the browser's correlation ID to a withdrawable native command.
	string unconsumedBrowserNativeSubmission(string nonce) const
	{
		foreach (uuid, ref submission; nativeSubmissions)
			if (submission.correlationId == nonce && unconsumedNativeSubmission(uuid))
				return uuid;
		return null;
	}

	Nullable!UnadmittedSubmission takeUnadmittedBrowserSubmission(string uuid)
	{
		import std.algorithm : countUntil;

		if (!unconsumedNativeSubmission(uuid))
			return Nullable!UnadmittedSubmission.init;
		auto submission = nativeSubmissions[uuid];
		if (submission.generation != history.generation)
			return Nullable!UnadmittedSubmission.init;

		auto index = pendingSubmissions[].countUntil!(entry => entry.nativeUuid == uuid);
		assert(index >= 0, "completed submission must have a pending receipt");
		auto result = UnadmittedSubmission(submission.correlationId, pendingSubmissions[index].text);
		withdrawNativeSubmission(uuid, submission.generation);
		return nullable(result);
	}

	/// Forget the withdrawn submission and its pending history entry.
	void withdrawNativeSubmission(string uuid, ulong generation)
	{
		import std.algorithm : countUntil;

		assert(uuid in nativeSubmissions, "withdrawn native submission must be reserved");
		cancelUnobservedNativeSubmission(uuid, generation);
		auto index = pendingSubmissions[].countUntil!(entry => entry.nativeUuid == uuid);
		// Acceptance may still be pending when the CLI confirms withdrawal.
		if (index >= 0)
			pendingSubmissions.remove(cast(size_t) index);
	}

	NativeSubmissionObservation observeNativeQueued(string uuid, ulong generation)
	{
		auto submission = uuid in nativeSubmissions;
		if (submission is null || submission.generation != generation)
			return NativeSubmissionObservation.init;

		recordNativeSendStep(NativeSendStep.harnessQueued, uuid, *submission);
		auto observation = NativeSubmissionObservation(true, submission.browserOriginated,
			submission.correlationId, submission.stdoutSeen, submission.tailState);
		if (!submission.receiptPublished)
			throw sendOrderingViolation("harness queue report before receipt", uuid, *submission, observation);
		return observation;
	}

	NativeSubmissionObservation observeNativeStdout(string uuid, ulong generation)
	{
		auto submission = uuid in nativeSubmissions;
		if (submission is null) return NativeSubmissionObservation.init;
		assert((*submission).generation == generation,
			"native submission belongs to a stale history lineage");
		recordNativeSendStep(NativeSendStep.stdoutEchoObserved, uuid, *submission);
		const reportEarlyEcho = !submission.receiptPublished && !submission.orderingViolationReported;
		submission.stdoutSeen = true;
		auto result = NativeSubmissionObservation(true, (*submission).browserOriginated,
			(*submission).correlationId,
			true, (*submission).tailState);
		if (auto confirm = submission.onConfirmed)
		{
			submission.onConfirmed = null;
			confirm();
		}
		if (reportEarlyEcho)
		{
			submission.orderingViolationReported = true;
			throw sendOrderingViolation("stdout echo before receipt", uuid, *submission, result);
		}
		if (submission.receiptPublished && submission.tailState != SubmissionTailState.pending)
			nativeSubmissions.remove(uuid);
		return result;
	}

	/// Validate a file-supplied terminal state before committing a batch.
	bool canObserveNativeTail(string uuid, SubmissionTailState terminal, ulong generation) const
	{
		auto submission = uuid in nativeSubmissions;
		return submission is null || ((*submission).generation == generation
			&& ((*submission).tailState == SubmissionTailState.pending || (*submission).tailState == terminal));
	}

	NativeSubmissionObservation observeNativeTail(string uuid,
		SubmissionTailState terminal, ulong generation)
	{
		assert(terminal != SubmissionTailState.pending,
			"tail observation must be terminal");
		auto submission = uuid in nativeSubmissions;
		if (submission is null) return NativeSubmissionObservation.init;
		assert((*submission).generation == generation,
			"native submission belongs to a stale history lineage");
		assert((*submission).tailState == SubmissionTailState.pending
			|| (*submission).tailState == terminal,
			"native submission has conflicting terminal observations");
		recordNativeSendStep(NativeSendStep.mirrorTailObserved, uuid, *submission);
		(*submission).tailState = terminal;
		auto result = NativeSubmissionObservation(true, (*submission).browserOriginated,
			(*submission).correlationId,
			(*submission).stdoutSeen, terminal);
		if (submission.receiptPublished && submission.stdoutSeen)
			nativeSubmissions.remove(uuid);
		return result;
	}

	void cancelUnobservedNativeSubmission(string uuid, ulong generation)
	{
		if (uuid.length == 0) return;
		auto submission = uuid in nativeSubmissions;
		if (submission is null) return;
		assert((*submission).generation == generation,
			"native submission belongs to a stale history lineage");
		assert(!(*submission).stdoutSeen && (*submission).tailState == SubmissionTailState.pending,
			"cannot cancel an observed native submission");
		nativeSubmissions.remove(uuid);
	}

	@property size_t nativeSubmissionCount() const { return nativeSubmissions.length; }
	NativeSubmissionObservation nativeSubmission(string uuid) const
	{
		auto submission = uuid in nativeSubmissions;
		return submission is null ? NativeSubmissionObservation.init
			: NativeSubmissionObservation(true, (*submission).browserOriginated,
				(*submission).correlationId, (*submission).stdoutSeen, (*submission).tailState);
	}

	void reserveAppServerAcceptedCorrelation(string correlationId, ulong generation, bool browserOriginated)
	{
		assert(correlationId.length > 0, "app-server receipt requires a correlation key");
		assert(correlationId !in appServerAcceptedSubmissions,
			"duplicate app-server accepted correlation key");
		appServerAcceptedSubmissions[correlationId] = AppServerAcceptedSubmission(generation, browserOriginated);
	}

	version (unittest) const(NativeSendTrace)[] nativeSendTraceForTest() const
	{
		auto count = nativeSendTraceCount < nativeSendTraceCapacity
			? nativeSendTraceCount : nativeSendTraceCapacity;
		return nativeSendTrace[0 .. count];
	}

	version (unittest) bool hasAppServerAcceptedCorrelationForTest(string correlationId)
	{
		return (correlationId in appServerAcceptedSubmissions) !is null;
	}

	bool consumeAppServerAcceptedCorrelation(string correlationId, ulong generation)
	{
		auto accepted = correlationId in appServerAcceptedSubmissions;
		assert(accepted !is null && accepted.generation == generation,
			"Agent user echo correlation does not match an accepted submission");
		auto browserOriginated = accepted.browserOriginated;
		appServerAcceptedSubmissions.remove(correlationId);
		return browserOriginated;
	}

	@property NativeUndoState nativeUndoState() const { return nativeUndoState_; }
	@property bool undoStopInProgress() const { return undoStopInProgress_; }

	void setUndoStopInProgress(bool value, void delegate(int) changed)
	{
		if (undoStopInProgress_ == value)
			return;
		undoStopInProgress_ = value;
		catalogChanged();
		changed(tid);
	}

	@property bool nativeUndoBlocksDelivery() const
	{
		return nativeUndoState_ != NativeUndoState.idle;
	}

	private void transitionNativeUndo(NativeUndoState from, NativeUndoState to, void delegate(int) changed)
	{
		assert(nativeUndoState_ == from);
		nativeUndoState_ = to;
		catalogChanged();
		changed(tid);
	}

	void beginNativeUndoBackup(void delegate(int) changed)
	{
		transitionNativeUndo(NativeUndoState.idle, NativeUndoState.backingUp, changed);
	}

	void releaseNativeUndoBackup(void delegate(int) changed)
	{
		transitionNativeUndo(NativeUndoState.backingUp, NativeUndoState.idle, changed);
	}

	void beginConfirmedNativeUndo(void delegate(int) changed)
	{
		transitionNativeUndo(NativeUndoState.idle, NativeUndoState.inFlight, changed);
	}

	void clearNativeUndoRefusalBeforeDispatch(void delegate(int) changed)
	{
		transitionNativeUndo(NativeUndoState.inFlight, NativeUndoState.idle, changed);
	}

	void completeVerifiedNativeUndoCleanup(void delegate(int) changed)
	{
		transitionNativeUndo(NativeUndoState.inFlight, NativeUndoState.idle, changed);
	}

	void markNativeUndoUnverified(void delegate(int) changed)
	{
		transitionNativeUndo(NativeUndoState.inFlight, NativeUndoState.unverified, changed);
	}

	void setLastSessionStatus(string translatedStatus, long ts)
	{
		lastSessionStatus = translatedStatus;
		lastSessionStatusTs = ts;
	}

	void clearLastSessionStatus()
	{
		lastSessionStatus = null;
		lastSessionStatusTs = 0;
	}

	@property bool hasLastSessionStatus() const
	{
		return lastSessionStatus.length > 0;
	}

	/// Accepted prompts for file-backed replay recovery.
	Vec!PendingSubmission pendingSubmissions;
	private string failureText_;
	/// Why the task failed, while failed or while an unaccepted draft has a failed launch.
	/// Persisted as tasks.failure_text.
	@property string failureText() const { return failureText_; }
	void recordFailure(string reason, string fallback)
	{
		failureText_ = failureNote(reason, fallback);
		catalogChanged();
	}
	void clearFailure()
	{
		failureText_ = null;
		catalogChanged();
	}
}

unittest
{
	import core.exception : AssertError;
	import cydo.foundation.json : jsonParse, toJson;
	import std.exception : assertThrown;

	auto task = TaskData(1, "local", "/tmp");
	task.reserveNativeSubmission("u-one", false, 4);
	task.publishNativeSubmissionReceipt("u-one", 4);
	assert(task.nativeSubmissionCount == 1
		&& task.nativeSubmission("u-one").found);
	auto canonical = task.observeNativeTail("u-one", SubmissionTailState.canonical, 4);
	assert(canonical.found && !canonical.stdoutSeen);
	auto stdout = task.observeNativeStdout("u-one", 4);
	assert(stdout.found && stdout.tailState == SubmissionTailState.canonical
		&& task.nativeSubmissionCount == 0);
	task.reserveNativeSubmission("u-two", true, 4);
	task.publishNativeSubmissionReceipt("u-two", 4);
	auto absorbed = task.observeNativeStdout("u-two", 4);
	assert(absorbed.browserOriginated);
	task.observeNativeTail("u-two", SubmissionTailState.absorbed, 4);
	assert(task.nativeSubmissionCount == 0);
	task.reserveNativeSubmission("u-three", false, 4);
	task.cancelUnobservedNativeSubmission("u-three", 4);
	assert(task.nativeSubmissionCount == 0);
	assert(task.nativeUndoState == NativeUndoState.idle
		&& !task.nativeUndoBlocksDelivery);
	assertThrown!AssertError(task.clearNativeUndoRefusalBeforeDispatch((int) {}));
	assertThrown!AssertError(task.completeVerifiedNativeUndoCleanup((int) {}));
	assertThrown!AssertError(task.markNativeUndoUnverified((int) {}));

	task.beginConfirmedNativeUndo((int) {});
	assert(task.nativeUndoState == NativeUndoState.inFlight
		&& task.nativeUndoBlocksDelivery);
	assertThrown!AssertError(task.beginConfirmedNativeUndo((int) {}));
	task.clearNativeUndoRefusalBeforeDispatch((int) {});
	assert(task.nativeUndoState == NativeUndoState.idle
		&& !task.nativeUndoBlocksDelivery);

	task.beginConfirmedNativeUndo((int) {});
	task.completeVerifiedNativeUndoCleanup((int) {});
	assert(task.nativeUndoState == NativeUndoState.idle
		&& !task.nativeUndoBlocksDelivery);

	task.beginConfirmedNativeUndo((int) {});
	task.markNativeUndoUnverified((int) {});
	assert(task.nativeUndoState == NativeUndoState.unverified
		&& task.nativeUndoBlocksDelivery);
	assertThrown!AssertError(task.beginConfirmedNativeUndo((int) {}));
	assertThrown!AssertError(task.clearNativeUndoRefusalBeforeDispatch((int) {}));
	assertThrown!AssertError(task.completeVerifiedNativeUndoCleanup((int) {}));
	assertThrown!AssertError(task.markNativeUndoUnverified((int) {}));

	auto undoPreview = UndoPreviewMessage("undo_preview", 7, "preview-7", 3, UndoCountUnit.history_entries, true, "3 anchor");
	assert(toJson(undoPreview)
		== `{"type":"undo_preview","tid":7,"correlation_id":"preview-7","messages_removed":3,"count_unit":"history_entries","can_revert_files":true,"scope":"3 anchor"}`);
	undoPreview.file_changes = FileRevertPreview(Nullable!(string[])(["/work/file.txt"]), Nullable!uint(1), Nullable!uint(2));
	assert(toJson(undoPreview)
		== `{"type":"undo_preview","tid":7,"correlation_id":"preview-7","messages_removed":3,"count_unit":"history_entries","can_revert_files":true,"scope":"3 anchor",`
		~ `"file_changes":{"files_changed":["/work/file.txt"],"insertions":1,"deletions":2}}`);

	auto confirmation = jsonParse!WsMessage(
		`{"type":"undo_task","tid":7,"expected_scope":"3 anchor"}`);
	assert(confirmation.expected_scope == "3 anchor");
	assert(jsonParse!WsMessage(`{"type":"undo_task","tid":7}`).expected_scope is null);
}

/// Build a synthetic item/started (type=user_message) struct with optional flags.
/// Callers should set additional fields (e.g. uuid) and call toJson() to serialize.
ItemStartedEvent buildSyntheticUserEvent(string text,
	bool isSteering = false, bool pending = false)
{
	ItemStartedEvent ev;
	ev.item_id   = "synthetic-user";
	ev.item_type = "user_message";
	ev.content   = [ContentBlock("text", text)];
	ev.is_steering = isSteering;
	ev.pending     = pending;
	return ev;
}

/// A tool call put to a person, waiting on their decision.
struct PendingPermission
{
	PermissionPrompt prompt; // empty toolUseId when none
	/// When CyDo stops waiting and denies the call; SysTime.init: never.
	SysTime deadline;
	PermissionPromptDraft draft;
}


private import std.traits : FieldNameTuple;
static foreach (field; FieldNameTuple!PendingPermission)
	static if (field != "deadline")
		static assert(isOwnedJson!(typeof(__traits(getMember, PendingPermission, field))));

PermissionPromptPayload permissionPromptPayload(const PendingPermission pending)
{
	import std.datetime.systime : unixTimeToStdTime;

	auto prompt = pending.prompt;
	string name = prompt.toolName;
	string server = prompt.toolServer;
	string source = prompt.toolSource;
	if (server is null)
		decomposeToolName(prompt.toolName, name, server, source);
	return PermissionPromptPayload(prompt.allowForSession, prompt.denyReason, prompt.toolUseId,
		prompt.toolName, name, server, source, JSONFragment(prompt.input.json), prompt.reason,
		pending.deadline == SysTime.init ? 0
			: (pending.deadline - SysTime(unixTimeToStdTime(0))).total!"msecs",
		pending.draft);
}

PermissionPromptMessage permissionPromptMessage(int tid, const PendingPermission pending)
{
	auto payload = permissionPromptPayload(pending);
	return PermissionPromptMessage("permission_prompt", tid, payload.tupleof);
}

unittest
{
	import std.datetime.systime : unixTimeToStdTime;
	import core.time : msecs;
	import std.datetime.timezone : UTC;

	auto prompt = PermissionPrompt("toolu_1", "Bash", OwnedJSONFragment("{}"), "",
		allowForSession: false, denyReason: true);
	assert(permissionPromptMessage(1, PendingPermission(prompt)).expires_at == 0);
	auto deadline = SysTime(unixTimeToStdTime(1_700_000_000), UTC()) + 250.msecs;
	assert(permissionPromptMessage(1, PendingPermission(prompt, deadline)).expires_at
		== 1_700_000_000_250);
}

@("One parsed task directory template renders distinct task IDs")
unittest
{
	const template_ = parsePromptTemplateText("{{ workspace_root }}/runs/{{ tid }}");
	assert(resolveTaskDir(7, "main", "/tmp/ws", "/tmp/data", "/tmp/ws/project", "/tmp/ws/project", template_)
		== buildPath("/tmp/ws", "runs", "7"));
	assert(resolveTaskDir(42, "main", "/tmp/ws", "/tmp/data", "/tmp/ws/project", "/tmp/ws/project", template_)
		== buildPath("/tmp/ws", "runs", "42"));
}

@("A parsed task directory template reads current file contents on each render")
unittest
{
	import std.file : write;

	auto scratch = TestDir("td");
	auto dataDir = buildPath(scratch.path, "data");
	auto file = buildPath(scratch.path, "task-root");
	auto firstRoot = buildPath(scratch.path, "first");
	auto secondRoot = buildPath(scratch.path, "second");
	write(file, firstRoot);
	const template_ = parsePromptTemplateText(`{{ read_file("` ~ file ~ `") }}/{{ tid }}`);
	assert(resolveTaskDir(7, "local", scratch.path, dataDir, "", "", template_)
		== buildPath(firstRoot, "7"));

	write(file, secondRoot);
	assert(resolveTaskDir(7, "local", scratch.path, dataDir, "", "", template_)
		== buildPath(secondRoot, "7"));
}

unittest
{
	auto taskDir = buildPath("/tmp/ws", ".cydo", "tasks", "42");
	auto worktreePath = buildPath(taskDir, "worktree");
	assert(outputPathForTaskDir(taskDir) == buildPath(taskDir, "output.md"));
	assert(worktreePathForTaskDir(taskDir) == worktreePath);
	assert(checkoutCwdForProject(
		buildPath("/tmp/repo", "project"),
		"/tmp/repo",
		worktreePath,
	) == buildPath(worktreePath, "project"));
}

/// Convert D StdTime (hnsecs since Windows epoch) to unix milliseconds.
/// Returns 0 if the input is 0 (not set).
long stdTimeToUnixMillis(long stdTime)
{
	if (stdTime == 0)
		return 0;
	import std.datetime : SysTime, UTC;
	enum long unixEpochStdTime = SysTime.fromUnixTime(0, UTC()).stdTime;
	return (stdTime - unixEpochStdTime) / 10_000;
}

struct TaskEnvelope(T)
{
	int tid;
	long ts;
	bool isUnconfirmed;
	private T eventValue;

	@property T event()
	{
		if (isUnconfirmed)
			assert(false, "Expected a canonical task envelope");
		return eventValue;
	}
}

@JSONPartial private struct TaskEnvelopeObject {}

@JSONPartial private struct TaskEnvelopeProbe(T)
{
	int tid;
	long ts;
	Nullable!TaskEnvelopeObject unconfirmedUserEvent;
	// A JSONFragment event borrows from the envelope.
	static if (is(T == JSONFragment))
		JSONFragment event;
	else
		Nullable!T event;
}

version (unittest) size_t taskEnvelopeParses;

TaskEnvelope!T parseTaskEnvelope(T, C)(scope C[] envelope)
{
	version (unittest) taskEnvelopeParses++;
	try
	{
		auto probe = jsonParse!(TaskEnvelopeProbe!T)(envelope);
		static if (is(T == JSONFragment))
		{
			auto event = probe.event;
			if (event.json.length)
			{
				if (event.json[0] != '{')
					assert(false, "Task envelope event must be an object");
				return TaskEnvelope!T(probe.tid, probe.ts, false, event);
			}
		}
		else if (!probe.event.isNull)
			return TaskEnvelope!T(probe.tid, probe.ts, false, probe.event.get);
		if (probe.unconfirmedUserEvent.isNull)
			assert(false, "Task envelope has no event");
		return TaskEnvelope!T(probe.tid, probe.ts, true);
	}
	catch (Exception e)
		assert(false, "Invalid task envelope: " ~ e.msg);
}

package(cydo) struct RawTaskEnvelope
{
	int tid;
	long ts;
	bool isUnconfirmed;
	string event;
}

static assert(isOwnedJson!RawTaskEnvelope);

package(cydo) RawTaskEnvelope parseRawTaskEnvelope(C)(scope C[] envelope)
{
	auto view = parseTaskEnvelope!JSONFragment(envelope);
	return RawTaskEnvelope(view.tid, view.ts, view.isUnconfirmed, view.eventValue.json.idup);
}

version (unittest) package(cydo) void assertNoTaskDiagnostic(ref TaskData task)
{
	@JSONPartial static struct Event { string type; }
	foreach (ref const(Data) entry; task.history)
	{
		auto event = extractEventFromEnvelope(cast(string) entry.toGC());
		assert(event.length == 0 || jsonParse!Event(event).type != "cydo/task_diagnostic", event);
	}
}

/// Read an optional event from a replay fixture.
version (unittest) package(cydo) string extractEventFromEnvelope(string envelope)
{
	@JSONPartial static struct Envelope { JSONFragment event; }
	return jsonParse!Envelope(envelope).event.json.idup;
}

unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    // Helper to make a minimal Data from a string
    auto makeData(string s) { return Data(cast(void[]) s.dup); }

    // 1. Default state is uninitialized — operations assert except isLoaded and reset.
    {
        HistoryStore hs;
        assert(!hs.isLoaded);
        assertThrown!AssertError(hs.appendLive(makeData("x"), null));
        assertThrown!AssertError(hs.lastEventContents());
        assertThrown!AssertError(hs.lastEventTs());
        assertThrown!AssertError(hs.replaceLastEvent(makeData("x")));
        assertThrown!AssertError(hs.load((_) => LoadedHistory.init));
    }

    // 2. Watermark.none() → loaded+empty; appendLive returns sequential seqs.
    {
        HistoryStore hs;
        hs.reset(Watermark.none());
        assert(hs.isLoaded);
        assert(hs.length == 0);
        assert(hs.lastEventContents().length == 0);
        auto seq0 = hs.appendLive(makeData("e0"), "raw0");
        assert(seq0 == 0);
        auto seq1 = hs.appendLive(makeData("e1"), "raw1");
        assert(seq1 == 1);
        assert(hs.length == 2);
        assert(hs.rawAt(0) == "raw0");
        assert(hs.rawAt(1) == "raw1");
        assert(hs.sourceLineAt(0) == noSourceLine);
        assert(hs.sourceLineAt(1) == noSourceLine);
    }

    // 3. Watermark.atBytes(N) → deferred; length asserts; appendLive returns cast(size_t)-1.
    {
        HistoryStore hs;
        hs.reset(Watermark.atBytes(42));
        assert(!hs.isLoaded);
        assertThrown!AssertError(hs.length);
        assertThrown!AssertError(hs.rawAt(0));
        assertThrown!AssertError({ foreach (i, ref d; hs) {} }());
        auto deferred = hs.appendLive(makeData("live"), "rawlive");
        assert(deferred == cast(size_t) -1);
        assert(hs.lastEventContents() == cast(const(char)[]) "live");
    }

    // 4. load() delegates with correct maxBytes and splices in order.
    {
        HistoryStore hs;
        hs.reset(Watermark.atBytes(42));
        hs.appendLive(makeData("pending0"), "praw0");
        hs.appendLive(makeData("pending1"), "praw1");

        bool called = false;
        hs.load((ulong maxBytes) {
            assert(maxBytes == 42);
            assert(!called);
            called = true;
            LoadedHistory lh;
            lh.history ~= makeData("loaded0");
            lh.rawSource ~= "lraw0";
            lh.sourceLine ~= 10;
            lh.history ~= makeData("loaded1");
            lh.rawSource ~= "lraw1";
            lh.sourceLine ~= 11;
            lh.history ~= makeData("loaded2");
            lh.rawSource ~= "lraw2";
            lh.sourceLine ~= 12;
            return lh;
        });
        assert(called);
        assert(hs.isLoaded);
        assert(hs.length == 5);
        assert(cast(string) hs[0].unsafeContents == "loaded0");
        assert(cast(string) hs[1].unsafeContents == "loaded1");
        assert(cast(string) hs[2].unsafeContents == "loaded2");
        assert(cast(string) hs[3].unsafeContents == "pending0");
        assert(cast(string) hs[4].unsafeContents == "pending1");
        assert(hs.rawAt(0) == "lraw0");
        assert(hs.rawAt(3) == "praw0");
        assert(hs.rawAt(4) == "praw1");
        assert(hs.sourceLineAt(0) == 10);
        assert(hs.sourceLineAt(1) == 11);
        assert(hs.sourceLineAt(2) == 12);
        assert(hs.sourceLineAt(3) == noSourceLine);
        assert(hs.sourceLineAt(4) == noSourceLine);
    }

    // 5. load() keeps collecting deferred live events until the loader returns,
    //    then appends the full pending buffer after the loaded prefix.
    {
        HistoryStore hs;
        hs.reset(Watermark.atBytes(42));
        hs.appendLive(makeData("pending-before"), "praw-before");

        hs.load((_) {
            auto deferred0 = hs.appendLive(makeData("pending-during0"), "praw-during0");
            auto deferred1 = hs.appendLive(makeData("pending-during1"), "praw-during1");
            assert(deferred0 == cast(size_t) -1);
            assert(deferred1 == cast(size_t) -1);

            LoadedHistory lh;
            lh.history ~= makeData("loaded0");
            lh.rawSource ~= "lraw0";
            lh.sourceLine ~= 20;
            lh.history ~= makeData("loaded1");
            lh.rawSource ~= "lraw1";
            lh.sourceLine ~= 21;
            return lh;
        });

        assert(hs.isLoaded);
        assert(hs.length == 5);
        assert(cast(string) hs[0].unsafeContents == "loaded0");
        assert(cast(string) hs[1].unsafeContents == "loaded1");
        assert(cast(string) hs[2].unsafeContents == "pending-before");
        assert(cast(string) hs[3].unsafeContents == "pending-during0");
        assert(cast(string) hs[4].unsafeContents == "pending-during1");
        assert(hs.rawAt(0) == "lraw0");
        assert(hs.rawAt(1) == "lraw1");
        assert(hs.rawAt(2) == "praw-before");
        assert(hs.rawAt(3) == "praw-during0");
        assert(hs.rawAt(4) == "praw-during1");
        assert(hs.sourceLineAt(0) == 20);
        assert(hs.sourceLineAt(1) == 21);
        assert(hs.sourceLineAt(2) == noSourceLine);
        assert(hs.sourceLineAt(3) == noSourceLine);
        assert(hs.sourceLineAt(4) == noSourceLine);
    }

    // 6. load() with empty result: pending event at seq 0.
    {
        HistoryStore hs;
        hs.reset(Watermark.atBytes(42));
        hs.appendLive(makeData("ev"), "r");
        hs.load((_) => LoadedHistory.init);
        assert(hs.isLoaded);
        assert(hs.length == 1);
        assert(cast(string) hs[0].unsafeContents == "ev");
        assert(hs.rawAt(0) == "r");
        assert(hs.sourceLineAt(0) == noSourceLine);
    }

    // 7. replaceLastEvent in both states.
    {
        // Deferred: replaceLastEvent mutates pending tail.
        HistoryStore hs;
        hs.reset(Watermark.atBytes(10));
        hs.appendLive(makeData("orig"), "r");
        hs.replaceLastEvent(makeData("replaced"));
        hs.load((_) => LoadedHistory.init);
        assert(hs.length == 1);
        assert(cast(string) hs[0].unsafeContents == "replaced");

        // Loaded: replaceLastEvent mutates history tail.
        hs.appendLive(makeData("first"), null);
        hs.appendLive(makeData("second"), null);
        hs.replaceLastEvent(makeData("mutated"));
        assert(cast(string) hs[hs.length - 1].unsafeContents == "mutated");
    }

    // 8. foldBoundary asserts for non-loaded state (deferred).
    {
        HistoryStore hs;
        hs.reset(Watermark.atBytes(5));
        hs.appendLive(makeData("x"), null);
        assertThrown!AssertError(hs.foldBoundary(0, makeData("y")));
    }

    // 9. Invariant: loaded state must have empty pending buffer; parallel arrays
    //    must stay length-matched. D's invariant fires on every public method entry.
    {
        // Violate loaded-implies-empty-pending by directly setting pendingEvents_.
        HistoryStore hs;
        hs.reset(Watermark.none());
        assert(hs.isLoaded);
        // Sneak a pending event in while bypassing the API — only possible from
        // within this module (private field access).
        hs.pendingEvents_ ~= makeData("ghost");
        hs.pendingRaw_ ~= "ghostraw";
        assertThrown!AssertError(hs.isLoaded);  // invariant fires on re-entry
        // Restore valid state before scope exit — the invariant also fires on
        // the implicit destructor, so leaving the struct in corrupt state would
        // re-trigger the assertion during cleanup.
        hs.pendingEvents_ = DataVec();
        hs.pendingRaw_ = null;
    }
    {
        // Violate parallel-array invariant: history length != rawSource length.
        HistoryStore hs2;
        hs2.reset(Watermark.none());
        hs2.history_ ~= makeData("ev");
        hs2.sourceLine_ ~= noSourceLine;
        // rawSource_ intentionally left empty → length mismatch
        assertThrown!AssertError(hs2.isLoaded);
        // Restore before scope exit.
        hs2.history_ = DataVec();
        hs2.sourceLine_ = null;
    }
    {
        // Violate parallel-array invariant: history length != sourceLine length.
        HistoryStore hs3;
        hs3.reset(Watermark.none());
        hs3.history_ ~= makeData("ev");
        hs3.rawSource_ ~= null;
        assertThrown!AssertError(hs3.isLoaded);
        // Restore before scope exit.
        hs3.history_ = DataVec();
        hs3.rawSource_ = null;
    }

    // 10. reset() re-snapshots the watermark; next load receives new maxBytes.
    {
        HistoryStore hs;
        hs.reset(Watermark.atBytes(10));
        hs.appendLive(makeData("pending"), null);
        hs.reset(Watermark.atBytes(99));  // re-reset clears pending and updates watermark
        hs.load((ulong maxBytes) {
            assert(maxBytes == 99);
            return LoadedHistory.init;
        });
        assert(hs.isLoaded);
        assert(hs.length == 0);
    }

    // 11. Watermark.unreadable() → deferred with maxBytes==0.
    {
        HistoryStore hs;
        hs.reset(Watermark.unreadable());
        assert(!hs.isLoaded);
        bool loaderCalled = false;
        hs.load((ulong maxBytes) {
            assert(maxBytes == 0);
            loaderCalled = true;
            return LoadedHistory.init;
        });
        assert(loaderCalled);
        assert(hs.isLoaded);
        assert(hs.length == 0);
    }
}

unittest
{
    import std.algorithm : move;

    HistoryStore store;
    store.reset(Watermark.driverServed());
    assert(store.isDriverServed && !store.isLoaded);
    store.appendLive(Data("first live"), "first raw");
    auto generation = store.beginDriverLoad();
    assert(!store.isLoaded);
    store.appendLive(Data("second live"), "second raw");

    LoadedHistory persisted;
    persisted.history ~= Data("persisted");
    persisted.rawSource = ["persisted raw"];
    persisted.sourceLine = [7];
    store.completeDriverLoad(generation, move(persisted), 3);
    assert(store.isLoaded && store.isDriverServed && store.historyMode == 3);
    assert(store.length == 3);
    assert(cast(string) store[0].unsafeContents == "persisted");
    assert(cast(string) store[1].unsafeContents == "first live");
    assert(cast(string) store[2].unsafeContents == "second live");
    assert(store.rawAt(0) == "persisted raw" && store.sourceLineAt(0) == 7);
    assert(store.rawAt(1) == "first raw" && store.rawAt(2) == "second raw");
}

@("A dialog's source event is found at its sequence in the current history")
unittest
{
    auto event(bool open)
    {
        return Data(cast(void[]) (`{"event":{"type":"agent/dialog_source","dialog_id":"d","open":`
            ~ (open ? "true" : "false") ~ `}}`).dup);
    }

    HistoryStore store;
    store.reset(Watermark.atBytes(42));
    store.appendLive(event(true), "request");
    assert(store.dialogSourceSeq("d").isNull);
    store.load((_) {
        LoadedHistory loaded;
        loaded.history ~= Data("persisted");
        loaded.rawSource ~= "persisted raw";
        loaded.sourceLine ~= 1;
        return loaded;
    });
    assert(store.dialogSourceSeq("d").get == 1);
    store.appendLive(event(false), "reply");
    assert(store.dialogSourceSeq("d").get == 1);
    assert(store.dialogSourceSeq("other").isNull);
    store.reset(Watermark.none());
    assert(store.dialogSourceSeq("d").isNull);
}

@("Resetting resource history clears context before notifying listeners")
unittest
{
    import cydo.protocol : TranslatedEvent;
    import cydo.agent.contract : TaskHistoryResolution;

    HistoryStore store;
    auto resolution = TaskHistoryResolution.unavailableResourceLookup("test resource");
    store.resetResource(resolution);
    LoadedHistory loaded, feeds;
    auto installed = store.installResource(store.generation, loaded, null, 0, feeds);
    assert(installed);

    auto generation = store.generation;
    auto context = TranslatedEvent(`{"uuid":"context","owner":{"kind":"message","id":"old-echo"}}`, null);
    store.contextOrder.establish(ContextOrder.target("item/started", "user_message", null, "old-echo"));
    auto acceptedBeforeReset = store.contextOrder.accept(context, true);
    assert(acceptedBeforeReset);
    size_t resets;
    store.onReset = () {
        ++resets;
        assert(store.generation == generation + 1);
        assert(!store.isLoaded);
        auto acceptedAfterReset = store.contextOrder.accept(context, true);
        assert(!acceptedAfterReset);
    };

    store.resetResource(resolution);
    assert(resets == 1);
}

@("Loaded resource history replays the installed prefix and appended live frames")
unittest
{
    import cydo.agent.contract : TaskHistoryResolution;

    foreach (recheck; [false, true])
    {
        HistoryStore store;
        store.resetResource(TaskHistoryResolution.unavailableResourceLookup("test resource"));
        LoadedHistory loaded, feeds;
        loaded.history ~= Data("resource prefix");
        auto installed = store.installResource(store.generation, loaded, null, 0, feeds, recheck: recheck);
        assert(installed && store.needsResourceRecheck == recheck);
        assert(store.length == 1);
        assert(cast(string) store.replayFrameAt(0).unsafeContents == "resource prefix");

        auto seq = store.appendLive(Data("resource live"), null);
        assert(seq == 1);
        assert(store.length == 2);
        assert(cast(string) store.replayFrameAt(0).unsafeContents == "resource prefix");
        assert(cast(string) store.replayFrameAt(1).unsafeContents == "resource live");
    }
}

@("Native submission records receipt before echo and mirror tail")
unittest
{
	import std.algorithm.searching : endsWith;
	import std.array : split;

	auto task = TaskData(1, "local", "/tmp");
	task.reserveNativeSubmission("native-uuid", true, 4, "browser-nonce");
	task.recordNativeStdinEnqueueRequested("native-uuid", 4);
	task.publishNativeSubmissionReceipt("native-uuid", 4);
	auto echo = task.observeNativeStdout("native-uuid", 4);
	assert(echo.found && echo.browserOriginated && echo.correlationId == "browser-nonce");
	task.observeNativeTail("native-uuid", SubmissionTailState.canonical, 4);
	assert(task.nativeSubmissionCount == 0);

	auto timeline = task.nativeSendTimeline().split(", ");
	auto steps = ["reserved", "stdinEnqueueRequested", "receiptPublished",
		"stdoutEchoObserved", "mirrorTailObserved"];
	assert(timeline.length == steps.length);
	foreach (index, step; steps)
		assert(timeline[index].endsWith(" " ~ step
			~ " uuid=native-uuid browser_nonce=browser-nonce generation=4"), timeline[index]);
}

@("Native queue acknowledgement keeps the submission available for its echo and mirror tail")
unittest
{
	auto task = TaskData(1, "local", "/tmp");
	task.reserveNativeSubmission("u", true, 4, "n");
	task.publishNativeSubmissionReceipt("u", 4);

	assert(!task.observeNativeQueued("unknown", 4).found);
	assert(!task.observeNativeQueued("u", 3).found);
	auto queued = task.observeNativeQueued("u", 4);
	assert(queued.found && queued.browserOriginated && queued.correlationId == "n");

	auto echo = task.observeNativeStdout("u", 4);
	assert(echo.found && echo.correlationId == "n");
	task.observeNativeTail("u", SubmissionTailState.canonical, 4);
	assert(!task.observeNativeQueued("u", 4).found);

	task.reserveNativeSubmission("withdrawn", true, 4, "other-nonce");
	task.publishNativeSubmissionReceipt("withdrawn", 4);
	task.withdrawNativeSubmission("withdrawn", 4);
	assert(!task.observeNativeQueued("withdrawn", 4).found);
}

@("Completion takes only current, unadmitted browser submissions")
unittest
{
	auto task = TaskData(1, "local", "/tmp");
	auto generation = task.history.generation;
	foreach (uuid; ["refused", "echoed", "mirrored", "internal", "stale"])
	{
		auto reservationGeneration = uuid == "stale" ? generation + 1 : generation;
		task.reserveNativeSubmission(uuid, uuid != "internal", reservationGeneration, "nonce");
		task.publishNativeSubmissionReceipt(uuid, reservationGeneration);
		task.pendingSubmissions ~= PendingSubmission(" \n ", uuid);
	}
	task.observeNativeStdout("echoed", generation);
	task.observeNativeTail("mirrored", SubmissionTailState.canonical, generation);
	foreach (uuid; ["echoed", "mirrored", "internal", "stale", "unknown"])
		assert(task.takeUnadmittedBrowserSubmission(uuid).isNull);

	auto returned = task.takeUnadmittedBrowserSubmission("refused");
	assert(returned.get == UnadmittedSubmission("nonce", " \n "));
	assert(task.takeUnadmittedBrowserSubmission("refused").isNull);
	assert(task.pendingSubmissions[].length == 4 && task.nativeSubmissionCount == 4);
}

@("Native queue reports before receipt publication carry an ordering timeline")
unittest
{
	import std.algorithm.searching : canFind;
	import std.exception : collectException;

	auto task = TaskData(1, "local", "/tmp");
	task.reserveNativeSubmission("u", true, 4, "n");
	task.recordNativeStdinEnqueueRequested("u", 4);
	auto violation = collectException!SendOrderingViolation(task.observeNativeQueued("u", 4));
	assert(violation !is null);
	assert(violation.msg.canFind("harness queue report before receipt; timeline:"));
	foreach (step; ["reserved", "stdinEnqueueRequested", "harnessQueued"])
		assert(violation.msg.canFind(step ~ " uuid=u browser_nonce=n generation=4"), violation.msg);
}

@("Duplicate native receipt fails fast after normal stdout echo")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto task = TaskData(1, "local", "/tmp");
	task.reserveNativeSubmission("native-uuid", false, 4);
	task.publishNativeSubmissionReceipt("native-uuid", 4);
	task.observeNativeStdout("native-uuid", 4);
	assertThrown!AssertError(task.publishNativeSubmissionReceipt("native-uuid", 4));
}

@("Early harness stdout echo labels the correlation in its ordering diagnostic")
unittest
{
	import std.algorithm.searching : canFind, endsWith, startsWith;
	import std.array : split;
	import std.exception : collectException;

	auto task = TaskData(1, "local", "/tmp");
	task.reserveNativeSubmission("native-uuid", false, 4, "follow-up:1");
	auto violation = collectException!SendOrderingViolation(task.observeNativeStdout("native-uuid", 4));
	assert(violation !is null);
	assert(violation.msg.startsWith("tid=1 uuid=native-uuid correlation_id=follow-up:1 generation=4:"));
	assert(!violation.msg.canFind("browser_nonce="));
	foreach (entry; task.nativeSendTimeline().split(", "))
		assert(entry.endsWith(" uuid=native-uuid correlation_id=follow-up:1 generation=4"), entry);
}

@("Task envelopes parse the top-level event before trailing fields")
unittest
{
	import cydo.protocol : ProcessStderrEvent;

	enum rawEvent = `{"type":"process/stderr","text":"line 1\n\"line 2\"\\tail"}`;
	enum envelope = `{"tid":7,"unconfirmedUserEvent":{"type":"process/stderr","text":"decoy"},"event":`
		~ rawEvent ~ `,"ts":638900000000000000}`;

	auto parsed = parseTaskEnvelope!ProcessStderrEvent(envelope);
	assert(parsed.event.type == "process/stderr");
	assert(parsed.event.text == "line 1\n\"line 2\"\\tail");
	assert(parsed.ts == 638900000000000000L);
	assert(parseRawTaskEnvelope(envelope).event == rawEvent);
}

@("Typed and raw task envelopes ignore unknown fields and use the last duplicate")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.foundation.json : toJson;
	import cydo.protocol : TaskEventEnvelope, UnconfirmedUserEventEnvelope;

	@JSONPartial static struct Head { string type, item_id; }
	enum stop = `{"type":"turn/stop"}`;
	enum duplicate = `{"tid":1,"tid":7,"ts":9,"ts":123,"future":{"note":true},`
		~ `"event":{"type":"ignored","item_id":"decoy"},"ev\u0065nt":` ~ stop ~ "}";

	void check(C)(C[] input)
	{
		auto typed = parseTaskEnvelope!Head(input);
		auto raw = parseRawTaskEnvelope(input);
		assert(typed.tid == 7 && raw.tid == 7 && typed.ts == 123 && raw.ts == 123);
		assert(!typed.isUnconfirmed && !raw.isUnconfirmed);
		assert(typed.event.type == "turn/stop" && typed.event.item_id is null && raw.event == stop);
	}
	check(duplicate);
	check(duplicate.dup);
	check(cast(const(char)[]) duplicate.dup);

	auto mutableInput = duplicate.dup;
	auto detached = parseRawTaskEnvelope(mutableInput);
	mutableInput[] = ' ';
	assert(detached.event == stop);

	auto canonical = toJson(TaskEventEnvelope(7, 123, JSONFragment(stop)));
	check(canonical);
	auto receipt = toJson(UnconfirmedUserEventEnvelope(8, JSONFragment("{}"),
		"correlation", "browser-nonce", "native-uuid"));
	auto typed = parseTaskEnvelope!Head(receipt);
	auto raw = parseRawTaskEnvelope(receipt);
	assert(typed.isUnconfirmed && raw.isUnconfirmed && typed.tid == 8 && raw.tid == 8);
	assert(raw.event is null);

	foreach (malformed; ["", "[]", `{"tid":7,"event":{"type":"turn/stop"`, canonical ~ " []"])
	{
		assertThrown!AssertError(parseTaskEnvelope!Head(malformed), malformed);
		assertThrown!AssertError(parseRawTaskEnvelope(malformed), malformed);
	}
}

@("History timestamp lookup handles unconfirmed events")
unittest
{
	HistoryStore history;
	history.reset(Watermark.none());
	history.appendLive(Data(`{"tid":7,"unconfirmedUserEvent":{}}`), null);
	assert(history.lastEventTs() == 0);
}

@("An End request is per session and independent of yield")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	TurnLedger ledger;
	assert(!ledger.endRequested);
	ledger.yield();
	assert(!ledger.endRequested);
	ledger.requestEnd();
	assert(ledger.endRequested && ledger.yielded);
	assertThrown!AssertError(ledger.requestEnd());
	ledger.detach();
	assert(!ledger.endRequested && ledger.yielded);
}

@("A user reopen is owned from acceptance through later turns and detach")
unittest
{
	TurnLedger ledger;
	auto rejected = ledger.claim(TurnPurpose.userWork);
	assert(!ledger.userOwned);
	ledger.release(rejected);
	assert(!ledger.userOwned);

	ledger.accept(ledger.claim(TurnPurpose.userWork));
	assert(ledger.userOwned);
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.userWork);
	ledger.accept(ledger.claim(TurnPurpose.aside));
	assert(ledger.turnResult(TurnResult.init) == TurnPurpose.aside);
	assert(ledger.userOwned);
	ledger.detach();
	assert(ledger.userOwned);
}

unittest
{
	TaskData task;
	assert(!task.agentBound);
	task.agentSessionId = "native-session";
	assert(task.agentBound);
	task.agentSessionId = null;
	auto lease = testLaunch(profile: NativeHistoryProfile(AgentDriver.claude, "/running-profile"));
	scope (exit) lease.release();
	task.installLaunch(lease.launch);
	assert(task.agentBound);
}

@("History references survive installation, coalescing and replacement until reload")
unittest
{
    import std.string : representation;

    auto start = Data(`{"event":{"type":"item/started","item_type":"text","item_id":"item"}}`);
    auto delta = Data(`{"event":{"type":"item/delta","item_id":"item","content":"a"}}`);
    auto coalesced = Data(`{"event":{"type":"item/delta","item_id":"item","content":"ab"}}`);
    HistoryStore live;
    live.reset(Watermark.none());
    live.appendLive(start, null);
    Base base;
    auto seq = live.appendLive(delta, null, base);
    assert(seq == 1 && base == Base(0));

    HistoryStore buffered;
    buffered.reset(Watermark.atBytes(1));
    buffered.appendLive(delta, null);
    auto echo = Data(`{"event":{"type":"item/started","item_type":"user_message","uuid":"echo"}}`.representation);
    auto receipt = Data(`{"unconfirmedUserEvent":{},"native_uuid":"echo"}`.representation);
    buffered.appendLive(echo, null);
    buffered.appendLive(receipt, null);
    buffered.load((ulong) {
        LoadedHistory prefix;
        prefix.history ~= start;
        return prefix;
    });
    live.replaceLastEvent(coalesced, Nullable!ulong(2));
    assert(live.baseAt(seq) == base);
    live.foldBoundary(seq, delta);
    assert(live.baseAt(seq) == base);

    live.appendLive(echo, null);
    live.appendLive(receipt, null);
    foreach (i; 0 .. live.length)
        assert(live.baseAt(i) == buffered.baseAt(i));
    assert(live.baseAt(3) == Base(2));

    live.reload(Watermark.none());
    seq = live.appendLive(delta, null, base);
    assert(seq == 0 && base == Base(Base.missing));
}

@("History frame access cannot mutate stored bytes or replace a stored slot")
unittest
{
    static assert(!__traits(compiles, (ref HistoryStore history) {
        history.replayFrameAt(0).unsafeContents[0] = 0;
    }));
    static assert(!__traits(compiles, (ref HistoryStore history) {
        history[0] = Data.init;
    }));
    static assert(!__traits(compiles, (ref HistoryStore history) {
        foreach (seq, ref frame; history)
            frame = Data.init;
    }));
    static assert(!__traits(compiles, (ref HistoryStore history) {
        foreach (ref frame; history)
            frame = Data.init;
    }));
    static assert(!__traits(compiles, (ref HistoryStore history) {
        foreach_reverse (ref frame; history)
            frame = Data.init;
    }));
}

@("History indexing rejects eventless envelopes and misplaced populated boundaries")
unittest
{
    import std.exception : assertThrown;
    import std.string : representation;

    foreach (invalid; [
        `{"tid":7,"ts":0}`,
        `{"event":{"type":"test","history_boundary":{"anchor":"misplaced"}}}`,
    ])
    {
        auto row = Data(invalid.representation);
        HistoryStore live;
        live.reset(Watermark.none());
        assertThrown(live.appendLive(row, null));
        assert(live.length == 0);

        enum valid = `{"event":{"type":"test","history_boundary":{"anchor":""}}}`;
        live.appendLive(Data(valid.representation), null);
        assertThrown(live.replaceAt(0, row));
        assert(live.length == 1);
        assert(cast(string) live[0].unsafeContents == valid);

        HistoryStore file;
        file.reset(Watermark.atBytes(1));
        assertThrown(file.load((ulong) {
            LoadedHistory loaded;
            loaded.history ~= row;
            return loaded;
        }));
        assert(!file.isLoaded);
        assert(file.lastEventContents().length == 0);
        // Length is only available after installation. Retry with no rows to expose any partial install.
        file.load((ulong) => LoadedHistory.init);
        assert(file.length == 0);

        HistoryStore driver;
        driver.reset(Watermark.driverServed());
        assert(driver.appendLive(row, null) == size_t.max);
        auto generation = driver.beginDriverLoad();
        assertThrown(driver.completeDriverLoad(generation, LoadedHistory.init, 0));
        assert(!driver.isLoaded);
        assert(driver.lastEventContents() == invalid);
        // Skip the rejected pending row so the retry exposes any previously installed rows.
        driver.completeDriverLoad(generation, LoadedHistory.init, 0, envelope => envelope == invalid);
        assert(driver.length == 0);
    }
}

@("File history completion splices live rows and rebases accepted receipt indices")
unittest
{
    enum prefix = `{"event":{"type":"session/init"}}`;
    enum live = `{"event":{"type":"turn/stop"}}`;
    enum receipt = `{"unconfirmedUserEvent":{},"native_uuid":"accepted"}`;
    HistoryStore history;
    history.reset(Watermark.atBytes(42));
    auto ticket = history.beginFileLoad();
    assert(history.isLoading && !history.isLoaded);
    assert(ticket.generation == history.generation && ticket.maxBytes == 42);
    assert(history.appendLive(Data(live), null) == size_t.max);
    assert(history.appendLive(Data(receipt), null, acceptedReceipt: true) == size_t.max);

    LoadedHistory loaded;
    loaded.history ~= Data(prefix);
    assert(history.completeFileLoad(ticket.generation, loaded));
    assert(history.isLoaded && !history.isLoading);
    assert(history.length == 3);
    assert(cast(string) history[0].unsafeContents == prefix);
    assert(cast(string) history[1].unsafeContents == live);
    assert(cast(string) history[2].unsafeContents == receipt);
    assert(history.takeBufferedReceipts() == [2]);
}

@("File history completion rejects a stale generation after reload")
unittest
{
    HistoryStore history;
    history.reset(Watermark.atBytes(42));
    auto stale = history.beginFileLoad();
    history.reload(Watermark.atBytes(84));
    assert(!history.isLoaded && !history.isLoading);
    assert(history.generation != stale.generation);

    LoadedHistory loaded;
    loaded.history ~= Data(`{"event":{"type":"session/init"}}`);
    assert(!history.completeFileLoad(stale.generation, loaded));
    assert(!history.isLoaded && !history.isLoading);
    assert(history.lastEventContents().length == 0);
    auto retry = history.beginFileLoad();
    assert(retry.generation == history.generation && retry.maxBytes == 84);
}

@("Abandoning a file history load allows retry at the same generation")
unittest
{
    HistoryStore history;
    history.reset(Watermark.atBytes(42));
    auto ticket = history.beginFileLoad();
    history.abandonFileLoad(ticket.generation);
    assert(!history.isLoaded && !history.isLoading);
    auto retry = history.beginFileLoad();
    assert(retry == ticket);
}

@("Synchronous file history load installs while an async load is in flight")
unittest
{
    enum prefix = `{"event":{"type":"session/init"}}`;
    HistoryStore history;
    history.reset(Watermark.atBytes(42));
    history.beginFileLoad();
    assert(history.load((ulong maxBytes) {
        assert(maxBytes == 42);
        LoadedHistory loaded;
        loaded.history ~= Data(prefix);
        return loaded;
    }));
    assert(history.isLoaded && !history.isLoading);
    assert(history.length == 1);
    assert(cast(string) history[0].unsafeContents == prefix);
}

@("History facts survive streaming delta coalescing")
unittest
{
    import cydo.protocol.references : EventFlag;

    HistoryStore history;
    history.reset(Watermark.none());
    history.appendLive(Data(`{"event":{"type":"item/started","item_type":"text","item_id":"item","parent_tool_use_id":"tool"}}`), null);
    const seq = history.appendLive(Data(`{"event":{"type":"item/delta","item_id":"item","parent_tool_use_id":"tool","content":"a"}}`), null);
    const facts = history.factsAt(seq);
    assert(facts.kind == EventKind.itemDelta && facts.flags == EventFlag.nested);

    enum coalesced = `{"event":{"type":"item/delta","item_id":"item","parent_tool_use_id":"tool","content":"ab"}}`;
    history.replaceLastEvent(Data(coalesced));
    assert(cast(string) history[seq].unsafeContents == coalesced);
    assert(history.factsAt(seq) == facts);
}

@("History replacements preserve flags used by the outline")
unittest
{
    import std.exception : assertThrown;

    foreach (field; ["isCompactSummary", "is_replay", "is_steering"])
    {
        HistoryStore history;
        history.reset(Watermark.none());
        history.appendLive(Data(`{"event":{"type":"item/started","item_type":"user_message"}}`), null);
        auto replacement = `{"event":{"type":"item/started","item_type":"user_message","` ~ field ~ `":true}}`;
        assertThrown(history.replaceAt(0, Data(replacement)));
    }
}

@("History facts survive boundary backfill and reject a different event kind")
unittest
{
    import std.exception : assertThrown;

    HistoryStore history;
    history.reset(Watermark.none());
    const seq = history.appendLive(Data(`{"event":{"type":"item/started","item_type":"user_message","uuid":"user"}}`), null);
    history.appendLive(Data(`{"event":{"type":"turn/stop"}}`), null);
    const facts = history.factsAt(seq);
    assert(facts.isConversationUser);

    enum backfilled = `{"event":{"type":"item/started","item_type":"user_message","uuid":"user","history_boundary":{"anchor":"native","kind":"user"},"native_uuid_ambiguous":true}}`;
    history.replaceAt(seq, Data(backfilled));
    assert(cast(string) history[seq].unsafeContents == backfilled);
    assert(history.factsAt(seq) == facts);

    assertThrown(history.replaceAt(seq, Data(`{"event":{"type":"session/init"}}`)));
    assertThrown(history.replaceLastEvent(Data(`{"event":{"type":"turn/result"}}`)));
    assert(cast(string) history[seq].unsafeContents == backfilled);
    assert(history.factsAt(seq) == facts);
    assert(history.factsAt(1).kind == EventKind.turnStop);
    assert(!history.hasSessionInit);
}

@("History install indexes amended pending events and omits skipped events")
unittest
{
    enum skipped = `{"event":{"type":"session/init"}}`;
    auto prefix = Data(`{"event":{"type":"session/metadata"}}`);
    auto amended = Data(`{"event":{"type":"item/started","item_type":"user_message","uuid":"user"}}`);
    HistoryStore buffered;
    buffered.reset(Watermark.driverServed());
    assert(!buffered.hasSessionInit);
    buffered.appendLive(Data(skipped), null);
    buffered.appendLive(Data(`{"event":{"type":"item/started","item_type":"user_message","uuid":"user","pending":true}}`), null);
    assert(buffered.hasSessionInit);
    const generation = buffered.beginDriverLoad();
    buffered.amendPending((ref Data event) {
        event = amended;
        return true;
    });

    LoadedHistory loaded;
    loaded.history ~= prefix;
    import std.algorithm.mutation : move;
    buffered.completeDriverLoad(generation, move(loaded), 0, envelope => envelope == skipped);

    HistoryStore clean;
    clean.reset(Watermark.none());
    clean.appendLive(prefix, null);
    clean.appendLive(amended, null);
    assert(buffered.length == clean.length);
    foreach (seq; 0 .. clean.length)
        assert(buffered.factsAt(seq) == clean.factsAt(seq));
    assert(buffered.factsAt(1).isConversationUser);
    assert(!buffered.hasSessionInit && !clean.hasSessionInit);
}

@("Resource history preserves buffered prompts when the prefix read fails")
unittest
{
    import cydo.agent.contract : TaskHistoryResolution;

    auto diagnostic = Data(`{"event":{"type":"cydo/task_diagnostic","subject":"Failed to load session history"}}`);
    auto prompt = Data(`{"event":{"type":"item/started","item_type":"user_message","uuid":"opening-prompt"}}`);
    enum raw = `{"message":"Opening prompt"}`;
    auto resolution = TaskHistoryResolution.unavailableResourceLookup("test resource");
    HistoryStore history;
    history.resetResource(resolution);
    assert(history.appendLive(prompt, raw) == size_t.max);

    LoadedHistory failed, feeds;
    failed.history ~= diagnostic;
    assert(history.installResource(history.generation, failed, null, 0, feeds));
    assert(history.length == 2);
    assert(history[0] == diagnostic && history[1] == prompt);
    assert(history.rawAt(1) == raw);

    history.resetResource(resolution);
    LoadedHistory reread;
    reread.history ~= prompt;
    reread.rawSource = [raw];
    assert(history.installResource(history.generation, reread, null, 0, feeds));
    assert(history.length == 1 && history[0] == prompt);
    assert(history.rawAt(0) == raw);
}

@("Resource history indexes installed feeds and retained diagnostics across resets")
unittest
{
    import std.exception : assertThrown;
    import std.string : representation;
    import cydo.agent.contract : TaskHistoryResolution;

    enum metadata = `{"event":{"type":"session/metadata"}}`;
    enum initEvent = `{"event":{"type":"session/init"}}`;
    enum pendingUser = `{"event":{"type":"item/started","item_type":"user_message","pending":true}}`;
    enum user = `{"event":{"type":"item/started","item_type":"user_message"}}`;
    enum close = `{"event":{"type":"turn/stop"}}`;
    enum diagnostic = `{"event":{"type":"cydo/task_diagnostic","subject":"resource"}}`;
    enum liveDiagnostic = `{"event":{"type":"cydo/task_diagnostic","subject":"mirror"}}`;
    auto resolution = TaskHistoryResolution.unavailableResourceLookup("test resource");

    HistoryStore history;
    history.resetResource(resolution);
    auto generation = history.generation;
    assert(history.appendLive(Data(initEvent.representation), null) == size_t.max);
    assert(history.appendLive(Data(pendingUser.representation), null) == size_t.max);
    history.amendPending((ref Data event) {
        event = Data(user.representation);
        return true;
    });
    assert(history.hasSessionInit && history.facts_.length == 0);

    size_t seq;
    assert(history.retainResourceDiagnostic(new Object, Data(diagnostic.representation), null, seq));
    assert(seq == size_t.max && history.facts_.length == 0);
    LoadedHistory loaded, feeds;
    loaded.history ~= Data(metadata.representation);
    feeds.history ~= Data(close.representation);
    assert(history.installResource(generation, loaded, null, 0, feeds, recheck: true));
    assert(history.needsResourceRecheck);
    assert(history.hasSessionInit);

    assert(history.retainResourceDiagnostic(new Object, Data(liveDiagnostic.representation), null, seq));
    assert(seq == history.length - 1);
    auto expected = [metadata, initEvent, user, close, diagnostic, liveDiagnostic];
    assert(history.length == expected.length);
    foreach (i, event; expected)
        assert(history.factsAt(i) == ReferenceIndex.classify(event));

    history.replaceAt(0, Data(metadata.representation));
    history.replaceLastEvent(Data(liveDiagnostic.representation));
    assertThrown(history.replaceAt(0, Data(initEvent.representation)));
    assertThrown(history.replaceLastEvent(Data(close.representation)));
    assert(history.factsAt(0).kind == EventKind.sessionMetadata);
    assert(history.factsAt(seq).kind == EventKind.other);

    history.resetResource(resolution, recheck: true);
    assert(!history.isLoaded && !history.hasSessionInit && history.facts_.length == 0);
    assert(!history.installResource(generation, loaded, null, 0, feeds));
    assert(history.facts_.length == 0);
    LoadedHistory empty;
    assert(history.installResource(history.generation, empty, null, 0, empty));
    assert(history.length == 2 && !history.hasSessionInit);
    assert(history.factsAt(0) == ReferenceIndex.classify(diagnostic));
    assert(history.factsAt(1) == ReferenceIndex.classify(liveDiagnostic));
}

@("History reload rebuilds facts for retained receipts and diagnostics")
unittest
{
    auto receipt = Data(`{"unconfirmedUserEvent":{},"browser_nonce":"client"}`);
    auto diagnostic = Data(`{"event":{"type":"cydo/task_diagnostic","subject":"diagnostic"}}`);
    HistoryStore history;
    history.reset(Watermark.atBytes(1));
    history.appendLive(receipt, null, true);
    history.appendLive(diagnostic, null, false, true);
    history.load((ulong) {
        LoadedHistory loaded;
        loaded.history ~= Data(`{"event":{"type":"session/init"}}`);
        return loaded;
    });
    assert(history.hasSessionInit);

    history.reload(Watermark.none());
    HistoryStore clean;
    clean.reset(Watermark.none());
    clean.appendLive(receipt, null);
    clean.appendLive(diagnostic, null);
    assert(history.length == clean.length);
    foreach (seq; 0 .. clean.length)
    {
        assert(cast(string) history[seq].unsafeContents == cast(string) clean[seq].unsafeContents);
        assert(history.factsAt(seq) == clean.factsAt(seq));
    }
    assert(!history.hasSessionInit);
}

@("A retained event survives reloads only while it is the conversation tail")
unittest
{
    import std.algorithm : move;

    static struct Case { string event; bool advances; }
    enum user = `{"event":{"type":"item/started","item_type":"user_message","uuid":"u"}}`;
    enum diagnostic = `{"event":{"type":"cydo/task_diagnostic","subject":"d"}}`;
    static Case item(string type, string fields, bool advances)
    {
        return Case(`{"event":{"type":"item/started","item_type":"` ~ type ~ `","item_id":"a"`
            ~ fields ~ `}}`, advances);
    }
    static Case other(string type)
    {
        return Case(`{"event":{"type":"` ~ type ~ `","item_id":"a","uuid":"a"}}`, false);
    }
    foreach (test; [
        item("user_message", "", true),
        item("user_message", `,"is_replay":true`, true),
        item("user_message", `,"pending":true`, false),
        Case(`{"unconfirmedUserEvent":{"type":"item/started","item_type":"user_message"},`
            ~ `"browser_nonce":"client"}`, false),
        item("user_message", `,"is_synthetic":true`, false),
        item("user_message", `,"is_meta":true`, false),
        item("user_message", `,"parent_tool_use_id":"p"`, false),
        item("user_message", `,"is_sidechain":true`, false),
        item("text", "", true),
        item("thinking", "", true),
        item("tool_use", `,"name":"Bash"`, true),
        item("text", `,"parent_tool_use_id":"p"`, false),
        item("thinking", `,"is_sidechain":true`, false),
        item("tool_use", `,"name":"Bash","parent_tool_use_id":"p"`, false),
        Case(`{"event":{"type":"item/delta","item_id":"a","delta_type":"text_delta","content":"x"}}`,
            false),
        other("item/completed"),
        other("item/result"),
        other("turn/stop"),
        other("turn/result"),
        other("process/exit"),
        other("process/stderr"),
        other("session/init"),
        other("session/metadata"),
        other("agent/context"),
        other("cydo/item_enriched"),
        other("cydo/task_diagnostic"),
        other("agent/notice"),
    ])
    foreach (deferred; [false, true])
    {
        HistoryStore history;
        history.reset(deferred ? Watermark.driverServed() : Watermark.none());
        history.appendLive(Data(diagnostic), "raw", false, true);
        history.appendLive(Data(test.event), null);
        history.reload(Watermark.driverServed());
        history.reload(Watermark.driverServed());
        LoadedHistory loaded;
        loaded.history ~= Data(user);
        loaded.rawSource ~= null;
        loaded.sourceLine ~= noSourceLine;
        history.completeDriverLoad(history.beginDriverLoad(), move(loaded), 0);
        assert(history.length == (test.advances ? 1 : 2), test.event);
        if (!test.advances)
        {
            assert(cast(string) history[1].unsafeContents == diagnostic, test.event);
            assert(history.rawAt(1) == "raw", test.event);
        }
    }
}

@("A retained event does not move below a later prompt and reply")
unittest
{
    import std.algorithm : move;

    enum prompt = `{"event":{"type":"item/started","item_type":"user_message","uuid":"u"}}`;
    enum reply = `{"event":{"type":"item/started","item_type":"text","item_id":"a"}}`;

    static LoadedHistory rows(string[] events...)
    {
        LoadedHistory loaded;
        foreach (event; events)
        {
            loaded.history ~= Data(event);
            loaded.rawSource ~= null;
            loaded.sourceLine ~= noSourceLine;
        }
        return loaded;
    }

    HistoryStore history;
    history.reset(Watermark.driverServed());
    history.appendLive(Data(`{"event":{"type":"cydo/task_diagnostic","subject":"d"}}`), "raw",
        false, true);
    auto first = rows();
    history.completeDriverLoad(history.beginDriverLoad(), move(first), 0);
    assert(history.length == 1);

    history.appendLive(Data(prompt), null);
    history.appendLive(Data(reply), null);
    history.reload(Watermark.driverServed());
    auto durable = rows(prompt, reply);
    history.completeDriverLoad(history.beginDriverLoad(), move(durable), 0);

    assert(history.length == 2);
    assert(cast(string) history[0].unsafeContents == prompt);
    assert(cast(string) history[1].unsafeContents == reply);
}

@("A retained event and an accepted receipt keep their order across reloads")
unittest
{
    import std.algorithm : move;

    enum diagnostic = `{"event":{"type":"cydo/task_diagnostic","subject":"d"}}`;
    enum receipt = `{"unconfirmedUserEvent":{"type":"item/started","item_type":"user_message"},`
        ~ `"browser_nonce":"client"}`;

    foreach (receiptFirst; [false, true])
    {
        HistoryStore history;
        // Receipts are tracked from the deferred state.
        history.reset(Watermark.driverServed());
        if (receiptFirst)
            history.appendLive(Data(receipt), null, true);
        history.appendLive(Data(diagnostic), "raw", false, true);
        if (!receiptFirst)
            history.appendLive(Data(receipt), null, true);
        history.reload(Watermark.driverServed());
        history.reload(Watermark.driverServed());
        LoadedHistory loaded;
        history.completeDriverLoad(history.beginDriverLoad(), move(loaded), 0);

        assert(history.length == 2);
        auto diagnosticAt = receiptFirst ? 1 : 0;
        assert(cast(string) history[diagnosticAt].unsafeContents == diagnostic);
        assert(history.rawAt(diagnosticAt) == "raw");
        assert(cast(string) history[1 - diagnosticAt].unsafeContents == receipt);
    }
}

@("History reset and reload restore the configured driver before replaying events")
unittest
{
    import std.string : representation;

    auto receipt = Data(`{"unconfirmedUserEvent":{},"browser_nonce":"client"}`.representation);
    auto echo = Data(`{"event":{"type":"item/started","item_type":"user_message","uuid":"client"}}`.representation);
    auto init = Data(`{"event":{"type":"session/init","agent":"codex"}}`.representation);
    HistoryStore history;
    history.configureDriver("claude");
    history.reset(Watermark.none());
    history.appendLive(init, null);
    history.appendLive(receipt, null);
    history.appendLive(echo, null);
    assert(history.baseAt(2) == Base(Base.missing));

    history.reload(Watermark.none());
    history.appendLive(receipt, null);
    history.appendLive(echo, null);
    assert(history.baseAt(1) == Base(0));

    history.reset(Watermark.atBytes(1));
    history.appendLive(echo, null);
    history.load((ulong) {
        LoadedHistory loaded;
        loaded.history ~= receipt;
        return loaded;
    });
    assert(history.baseAt(1) == Base(0));
}

@("History preserves row references through mutation and rebuilds them on reload")
unittest
{
    auto start = Data(`{"event":{"type":"item/started","item_type":"text","item_id":"text"}}`);
    auto delta = Data(`{"event":{"type":"turn/delta","usage":{"output_tokens":1}}}`);
    auto coalesced = Data(`{"event":{"type":"turn/delta","usage":{"output_tokens":2}}}`);
    HistoryStore history;
    history.reset(Watermark.atBytes(1));
    history.appendLive(delta, null);
    history.load((ulong) {
        LoadedHistory prefix;
        prefix.history ~= start;
        return prefix;
    });
    assert(history.baseAt(0).row == 0 && history.baseAt(1).row == 0);

    history.replaceLastEvent(coalesced);
    assert(history.baseAt(1).row == 0);
    history.replaceAt(1, delta);
    assert(history.baseAt(1).row == 0);

    history.reload(Watermark.none());
    Base base;
    auto seq = history.appendLive(delta, null, base);
    assert(seq == 0);
    assert(base.row == Base.missing && history.baseAt(seq).row == Base.missing);
}

@("Only Codex threads get run state from the owner host")
unittest
{
	assert(runStateFromOwnerHost(TaskResourceKind.codex_thread));
	assert(runStateFromOwnerHost(TaskResourceKind.agy_subagent));
	assert(!runStateFromOwnerHost(TaskResourceKind.whole_session));
	assert(!runStateFromOwnerHost(TaskResourceKind.claude_subagent));
	assert(!runStateFromOwnerHost(TaskResourceKind.claude_pre_undo));
	assert(runStateFromOwnerHost(TaskResourceKind.copilot_subagent));
}

@("History boundary patches reference an earlier row and pre-delivery folds stop at delivery")
unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    auto target = Data(`{"tid":1,"ts":0,"event":{"type":"turn/stop"}}`);
    auto patch = Data(`{"tid":1,"ts":1,"event":{"type":"cydo/event_patch","boundary":null,"native_uuid_ambiguous":false}}`);
    HistoryStore history;
    history.reset(Watermark.none());
    history.appendLive(target, null);
    assertThrown!AssertError(history.appendEventPatch(patch, 1));
    auto seq = history.appendEventPatch(patch, 0);
    assert(seq == 1 && history.baseAt(seq).primary == 0);
    history.noteDelivered();
    assertThrown!AssertError(history.foldBoundaryBeforeDelivery(0, target));
    history.reload(Watermark.none());
    history.appendLive(target, null);
    history.foldBoundaryBeforeDelivery(0, target);
}

@("history generations identify one store incarnation process-wide")
unittest
{
    HistoryStore first, second;
    first.reset(Watermark.none());
    second.reset(Watermark.none());
    const firstGeneration = first.generation;
    assert(firstGeneration != second.generation);
    first.reset(Watermark.none());
    assert(first.generation != firstGeneration && first.generation != second.generation);
}


@("Catalog setters mark their bound task and ledger edges")
unittest
{
	import core.lifetime : move;
	import core.exception : AssertError;
	import std.exception : assertThrown;

	static class Observer : CatalogObserver
	{
		int[] changes;
		override void taskChanged(int tid) { changes ~= tid; }
	}
	auto observer = new Observer;
	TaskTable table;
	auto detached = TaskData(1, "local", "/project");
	detached.title = "detached";
	assert(observer.changes.length == 0);
	table[1] = move(detached);
	table.bindObserver(observer);
	auto task = 1 in table;
	static assert(!__traits(compiles, task.turns.requestEnd()));
	static assert(!__traits(compiles, ((ref long value) => &value)(task.draftRev)));
	static assert(!__traits(compiles, task.outbox = null));
	static assert(!__traits(compiles, task.outbox[0].images[0].name = "changed"));
	static assert(!__traits(compiles, task.sending.nullify()));
	static assert(__traits(compiles, ((ref const(TurnLedger) ledger) => &ledger)(task.turns)));
	static assert(!__traits(compiles, ((ref TurnLedger ledger) => &ledger)(task.turns)));
	static assert(!__traits(compiles, *task = TaskData(1, "local", "/project")));
	static assert(!__traits(compiles, *(&table[1]) = TaskData(1, "local", "/project")));
	static foreach (name; ["status", "parentTid", "relationType", "workspace",
		"projectPath", "worktreeTid", "title", "taskType", "archived", "archiving",
		"archivingTo", "agentSessionId", "hasPendingQuestion", "ending",
		"needsAttention", "lastActive", "draft", "draftRev", "notificationBody",
		"firstSubmissionAccepted", "entryPoint", "agentName", "creatorTid",
		"createdAt"])
	{
		observer.changes = null;
		__traits(getMember, *task, name) = __traits(getMember, *task, name);
		assert(observer.changes == [1], name);
	}
	observer.changes = null;
	task.recordFailure("", "Task failed");
	assert(task.failureText == "Task failed" && observer.changes == [1]);
	task.clearFailure();
	assert(task.failureText == "" && observer.changes == [1, 1]);
	observer.changes = null;
	auto images = [DraftImage("id", "original.png", "image/png")];
	task.draftImages = images;
	images[0].name = "modified.png";
	assert(task.draftImages[0].name == "original.png");
	task.overrides = TaskOverrides.init;
	task.installLaunch(cast(ProcessLaunch) null);
	task.releaseLaunch();
	assert(observer.changes == [1, 1, 1, 1]);
	observer.changes = null;
	task.mutateOutbox((ref queued, ref sending) {
		queued ~= OutboxItem("message", "queued", null, 1);
	});
	task.mutateOutbox((ref queued, ref sending) {
		sending = Nullable!OutboxItem(queued[0]);
		queued = null;
	});
	assert(task.outbox.length == 0 && task.sending.get.id == "message");
	assert(observer.changes == [1, 1]);
	observer.changes = null;
	task.updateComposer("composer", "test");
	assert(task.draft == "composer" && task.draftRev == 1 && observer.changes == [1]);
	observer.changes = null;
	task.observeTurn();
	task.observeTurn();
	assert(observer.changes == [1]);
	task.requestTurnEnd();
	assert(observer.changes == [1, 1]);
	task.worktreeTid = 1;
	assertThrown!AssertError(task.workspace = "other");
	assertThrown!AssertError(task.projectPath = "/other");
	assertThrown!AssertError(task.catalogPending = true);

	observer.changes = null;
	table[2] = TaskData(2, "local", "/project", true);
	assert(observer.changes.length == 0);
	table[2].catalogPending = false;
	table[3] = TaskData(3, "local", "/project");
	assert(table.remove(2));
	assert(observer.changes == [2, 3, 2]);

	table[1] = TaskData(1, "local", "/replacement");
	(1 in table).title = "Still observed";
	assert(observer.changes == [2, 3, 2, 1, 1]);
	assertThrown!AssertError(table[1] = TaskData(1, "local", "/replacement", true));
	assert(table[1].title == "Still observed");
	assert(observer.changes == [2, 3, 2, 1, 1]);
}

version (unittest) private final class CatalogRecorder : CatalogObserver
{
	int[] marks;
	override void taskChanged(int tid) { marks ~= tid; }
}

@("Condition wait and kill setters mark the bound task")
unittest
{
	auto observer = new CatalogRecorder;
	TaskTable table;
	table[4] = TaskData(4, "local", "/project");
	table.bindObserver(observer);
	auto task = 4 in table;

	ConditionWaitState wait;
	wait.spec.command = "test -f ready";
	task.conditionWait = Nullable!ConditionWaitState(wait);
	assert(task.conditionWait.get.spec.command == "test -f ready");
	assert(observer.marks == [4]);
	task.sessionKilled = true;
	assert(task.sessionKilled && observer.marks == [4, 4]);
	task.treeKilled = true;
	assert(task.treeKilled && observer.marks == [4, 4, 4]);
}

@("Resource history marks run state changes and ignores replay and tail bookkeeping")
unittest
{
	auto observer = new CatalogRecorder;
	TaskTable table;
	table[5] = TaskData(5, "local", "/project");
	auto task = 5 in table;
	task.resource = TaskResource(TaskResourceKind.claude_subagent, "child");
	table.bindObserver(observer);

	task.mutateResourceTail((ref ResourceRunTail tail) {
		tail.observe("run", ResourceRunState.running);
	});
	assert(task.isRunning(false) && observer.marks == [5]);
	observer.marks = null;
	task.history.reset(Watermark.none());
	task.mutateResourceTail((ref ResourceRunTail tail) {
		tail.observe("run", ResourceRunState.running);
	});
	assert(!task.mutateResourceTail((ref ResourceRunTail tail) => tail.deliver()));
	assert(task.isRunning(false) && observer.marks.length == 0);

	task.mutateResourceTail((ref ResourceRunTail tail) {
		tail.observe("run", ResourceRunState.finished);
	});
	assert(!task.isRunning(false) && observer.marks == [5]);
	assert(task.mutateResourceTail((ref ResourceRunTail tail) => tail.deliver()));
	assert(observer.marks == [5]);

	task.mutateResourceTail((ref ResourceRunTail tail) {
		tail.observe("next", ResourceRunState.running);
	});
	assert(task.mutateResourceTail((ref ResourceRunTail tail) => tail.release()));
	assert(!task.isRunning(false) && observer.marks == [5, 5, 5]);

	task.mutateResourceTail((ref ResourceRunTail tail) {
		tail.observe("third", ResourceRunState.running);
	});
	task.installHistory(HistoryStore.init);
	assert(!task.isRunning(false) && observer.marks == [5, 5, 5, 5, 5]);
}

@("Task process queues mark Pause and current-generation Kill wake edges")
unittest
{
	import ae.net.asockets : socketManager;

	foreach (withPause; [false, true])
	{
		auto observer = new CatalogRecorder;
		TaskTable table;
		table[1] = TaskData(1, "local", "/project");
		auto task = 1 in table;
		auto queue = new TaskProcessQueue((ProcessState goal) => resolve(goal), ProcessState.Alive);
		task.installProcessQueue(queue);
		table.bindObserver(observer);

		int pauseChanges;
		if (withPause)
			queue.observePendingChanges(() { ++pauseChanges; });

		task.fenceTree();
		assert(task.treeKilled && task.treeKillGeneration == 1 && observer.marks == [1]);
		observer.marks = null;
		void delegate() release;
		queue.holdLockForTest(ProcessState.Alive).then((void delegate() unlock) {
			release = unlock;
		}).ignoreResult();
		socketManager.loop();
		assert(release !is null);

		auto stale = Nullable!ulong(0);
		auto current = Nullable!ulong(task.treeKillGeneration);
		int grants;
		queue.requestAlive(() { ++grants; return resolve(); }, null, false, stale).ignoreResult();
		assert(queue.userWakePending(stale) && !task.currentUserWakePending);
		assert(observer.marks == [1]);

		queue.requestAlive(() {
			assert(queue.userWakePending(stale) && !task.currentUserWakePending);
			assert(observer.marks == [1, 1, 1]);
			++grants;
			return resolve();
		}, null, false, current).ignoreResult();
		assert(task.currentUserWakePending && observer.marks == [1, 1]);
		queue.requestAlive(() { ++grants; return resolve(); }, null, false, stale).ignoreResult();
		assert(queue.userWakePending(stale) && task.currentUserWakePending);
		assert(observer.marks == [1, 1]);
		socketManager.loop();
		assert(grants == 0 && observer.marks == [1, 1]);

		release();
		socketManager.loop();
		assert(grants == 3 && !task.currentUserWakePending);
		assert(observer.marks == [1, 1, 1, 1]);
		assert(pauseChanges == (withPause ? 4 : 0));
	}
}

@("Task process queues mark Dead edges and wake supersession during a queued Dead")
unittest
{
	import ae.net.asockets : socketManager;

	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto observer = new CatalogRecorder;
	TaskTable table;
	table[2] = TaskData(2, "local", "/project");
	table[3] = TaskData(3, "local", "/project");
	table.bindObserver(observer);
	auto queue = new TaskProcessQueue((ProcessState goal) => resolve(goal), ProcessState.Alive);
	table[2].installProcessQueue(queue);
	assertThrown!AssertError(table[3].installProcessQueue(queue));
	assert(observer.marks == [2]);
	observer.marks = null;

	void delegate() release;
	queue.holdLockForTest(ProcessState.Alive).then((void delegate() unlock) {
		release = unlock;
	}).ignoreResult();
	socketManager.loop();
	assert(release !is null);

	queue.requestDead(() {
		assert(queue.deadPending && observer.marks == [2, 2, 2]);
	}).ignoreResult();
	queue.requestDead(() {
		assert(!queue.deadPending && observer.marks == [2, 2, 2, 2]);
	}).ignoreResult();
	bool rejected;
	queue.requestAlive(delegate Promise!void() {
		assert(false, "Superseded wake was granted");
	}, reopenGeneration: Nullable!ulong(0)).then({}, (Exception error) {
		assert(cast(SessionSubmissionCancelled) error !is null);
		rejected = true;
	}).ignoreResult();
	socketManager.loop();
	assert(queue.deadPending && queue.alivePending && table[2].currentUserWakePending);
	assert(observer.marks == [2, 2]);

	assert(queue.mergePendingDeadIntent(0, TaskProcessQueue.DeadIntent(EndMode.terminate), supersedes: true));
	assert(queue.deadPending && !queue.alivePending && !table[2].currentUserWakePending && !rejected);
	assert(observer.marks == [2, 2, 2]);

	release();
	socketManager.loop();
	assert(rejected && !queue.deadPending && observer.marks == [2, 2, 2, 2]);
}

@("Deferred queue removals do not mark a removed or replaced task")
unittest
{
	import ae.net.asockets : socketManager;

	foreach (replace; [false, true])
	{
		auto observer = new CatalogRecorder;
		TaskTable table;
		table[3] = TaskData(3, "local", "/project");
		table.bindObserver(observer);
		auto queue = new TaskProcessQueue((ProcessState goal) => resolve(goal), ProcessState.Alive);
		table[3].installProcessQueue(queue);

		void delegate() release;
		queue.holdLockForTest(ProcessState.Alive).then((void delegate() unlock) {
			release = unlock;
		}).ignoreResult();
		socketManager.loop();
		assert(release !is null);

		bool wakeGranted, deadGranted;
		queue.requestAlive(() {
			wakeGranted = true;
			return resolve();
		}, null, false, Nullable!ulong(table[3].treeKillGeneration)).ignoreResult();
		queue.requestDead(() { deadGranted = true; }, false).ignoreResult();
		socketManager.loop();
		assert(!wakeGranted && !deadGranted);
		assert(table[3].currentUserWakePending && queue.deadPending);

		observer.marks = null;
		if (replace)
			table[3] = TaskData(3, "local", "/replacement");
		else
			assert(table.remove(3));
		assert(observer.marks == [3]);

		release();
		socketManager.loop();
		assert(wakeGranted && deadGranted);
		assert(!queue.userWakePending && !queue.deadPending);
		assert(observer.marks == [3]);
	}
}

version (unittest)
@("History user enrichment changes the operation index, summary fact and raw source")
unittest
{
    enum live = `{"event":{"type":"item/started","item_type":"user_message","is_synthetic":true}}`;
    enum summary = `{"event":{"type":"item/started","item_type":"user_message","is_synthetic":true,"isCompactSummary":true}}`;
    enum raw = `{"cydo_primary":{"uuid":"prompt"},"cydo_attached":[{"uuid":"prompt","isCompactSummary":true}]}`;
    HistoryStore history;
    history.reset(Watermark.none());
    auto seq = history.appendLive(Data(live), `{"uuid":"prompt"}`);
    assert(!history.factsAt(seq).isCompactSummary);
    history.enrichUserAt(seq, Data(summary), raw);
    assert(cast(string) history.opIndex(seq).toGC() == summary);
    assert(history.factsAt(seq).isCompactSummary);
    assert(history.rawAt(seq) == raw);
}

version (unittest)
@("History user enrichment requires a loaded user target and preserves its other facts and outline input")
unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    enum prefix = `{"event":{"type":"item/started","item_type":"user_message","uuid":"prompt"`;
    enum live = prefix ~ "}}";
    enum summary = prefix ~ `,"isCompactSummary":true`;
    enum raw = `{"uuid":"prompt"}`;
    HistoryStore history;
    history.reset(Watermark.atBytes(1));
    assert(!history.isLoaded);
    assertThrown!AssertError(history.enrichUserAt(0, Data(summary ~ "}}"), raw));

    history.reset(Watermark.none());
    auto nonUser = history.appendLive(Data(`{"event":{"type":"turn/stop"}}`), raw);
    assertThrown!AssertError(history.enrichUserAt(nonUser, Data(summary ~ "}}"), raw));

    auto seq = history.appendLive(Data(live), raw);
    foreach (change; [`,"is_synthetic":true`, `,"content":[{"type":"text","text":"changed"}]`])
        assertThrown!AssertError(history.enrichUserAt(seq, Data(summary ~ change ~ "}}"), raw));
    assert(cast(string) history.opIndex(seq).toGC() == live);
}

string failureNote(string reason, string fallback)
{
	import std.string : strip;

	assert(fallback.strip.length);
	return reason.strip.length ? reason : fallback;
}

@("failure notes retain the reason or use a nonblank diagnostic subject")
unittest
{
	enum subject = "Disk usage evaluation failed";
	assert(failureNote("", subject) == subject);
	assert(failureNote(" \t", subject) == subject);
	assert(failureNote("disk unavailable", subject) == "disk unavailable");
}
