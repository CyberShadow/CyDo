module cydo.workflow.sessions.task_runner;

version (unittest) import cydo.workflow.tools.backend : makeTestWorkflowToolsBackend;

version (unittest) import cydo.domain.tasks.model : receiveForTest, withTestProcessQueue;

version (unittest) import cydo.foundation.testing : ScopedEnv, initTestRepo, repositoryTestPath, checkedTestGit, testGitEnvironment, TestDir;


import std.conv : to;
import std.algorithm : canFind;
import std.file : exists, isFile, mkdirRecurse, tempDir;
import std.exception : enforce;
import std.path : buildPath, dirName, isAbsolute;
import std.stdio : File;
import std.logger : infof, tracef, warningf;
import std.typecons : Nullable, Rebindable, rebindable;

import ae.net.asockets : onNextTick, socketManager;
import ae.utils.json : JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise, reject, resolve;

import cydo.agent.contract : Agent, DriverHistory, DriverHistoryLaunch, SessionConfig;
import cydo.agent.process : AgentProcess, ExecFailure, FramingMode;
import cydo.agent.resolver : PrivilegedTaskOverrideRefusal, privilegedTaskOverrideError, resolveAllowPrivilegedTaskOverrides,
	resolveUnsandboxedCommandExecution;
import cydo.agent.session : AgentSession, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
	MessageSource, ModelChange, SessionSubmissionCancelled, SubmissionOutcome, TaskWakeFailed;
import cydo.mcp.tool_descriptions : RenderedCydoToolsOptions,
	ToolDescriptionViolation, buildCydoSessionTools, buildRenderedCydoToolsList,
	checkToolDescriptionViolations;
import cydo.protocol : TaskReloadReason;
import cydo.protocol : ContentBlock, ItemDeltaEvent, ItemStartedEvent, ProcessExitEvent,
	ProcessStderrEvent, TaskOverrides, TranslatedEvent, markdownLiteral, translatedEventAs;
import cydo.domain.usage.claude_usage : UsageSource;
import cydo.runtime.config : AgentDriver, CydoConfig, ModelSpec, PathMode, SandboxConfig, UnsandboxedCommandExecution,
	driverSupportsEffort, parseUnsandboxedCommandExecution;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.sandbox_materialization : taskTmpAgentPath, taskTmpHostPath;
import cydo.runtime.launch.types : RuntimeDirBase, AgentSandboxConfig, AgentScopeHost, NativeHistoryProfile,
	MemoryKill, MemoryKiller, NativeHistoryRule, ProcessLaunch, TaskIsolationOverrides;
import launchSandbox = cydo.runtime.launch.sandbox;
import cydo.workflow.history.native_history : ConfiguredNativeHistoryContext,
	HistoryAccess, LiveHistoryContext, LiveHistoryWatchResolution,
	LiveHistoryWatchResolutionKind, LiveHistoryWatchTarget,
	ResolvedNativeHistoryContext, TaskHistoryResolution, TaskHistoryResolutionKind, UnavailableHistory,
	UnavailableHistoryKind, resolveNativeHistoryContext;
import cydo.agent.drivers.claude : ClaudeCodeSession, ToolPermissionRequest;
import cydo.agent.drivers.codex : CodexAgent, CodexForkSourceOwner, CodexSession;
import cydo.domain.tasks.model : NativeUndoState, PendingContinuation, ProcessState,
	TaskProcessQueue, TaskWakeWrite, TurnClaim, TurnPurpose, TurnResult, submitThroughWake,
	TaskData, TaskStatus;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt,
	PermissionSettings, ToolCallRuling;
import cydo.domain.policy.unsandboxed_command : effectiveUnsandboxedCommandExecution,
	evaluateUnsandboxedCommandExecution, restrictivenessRank;
import cydo.workflow.sessions.yield_gates : YieldGateFinding, appendYieldNote, appendYieldFailure, failureNote, checkYieldGates,
	checkDiskCleanupGate, shouldEvaluateDiskCleanup, shouldRetryYieldGate;
import cydo.runtime.storage.disk_usage : SharedTmpBaseline, snapshotSharedTmp;
import cydo.workflow.sessions.disk_usage : DiskEvaluation;
import cydo.workflow.sessions.shared_tmp_runs : SharedTmpRuns;
import cydo.domain.tasks.yield_gate : YieldGate;
import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.workflow.workspace.worktree : linkCheckoutFiles;
import cydo.workflow.workspace.worktree_allocator : createWorktreeUnavailableReason;
import cydo.domain.task_types.definition : TaskTypeDef, formatCompactSingletonToolSummary, singletonsOfferedTo,
	isInteractive, loadTaskTypeSystemPrompt, byName, applyTaskOverrides, resolveModelClass;
import cydo.workflow.history.jsonl_store : repairInterruptedToolCallFile;

version (unittest) import std.exception : assertThrown;
version (unittest) import cydo.foundation.testing : drainNextTicks;
version (unittest) import std.process : execute;
version (unittest) import std.string : strip;
version (unittest) import cydo.agent.drivers.claude : ClaudeCodeAgent;
version (unittest) import cydo.agent.drivers.copilot : CopilotAgent;

package(cydo):

struct TaskMountPolicy
{
	bool readOnly;
	TaskIsolationOverrides isolation;
	string[] loosenedFields;
}

struct TaskSandboxPolicy
{
	TaskMountPolicy mount;
	alias mount this;
	UnsandboxedCommandExecution verdict;
	bool loosens;
}

bool effectiveReadOnly(const TaskTypeDef inherited, const TaskOverrides overrides) pure
{
	return overrides.read_only.isNull ? inherited.read_only : overrides.read_only.get;
}

void validateTaskReadOnly(bool inheritedReadOnly, const Nullable!bool readOnlyOverride,
	bool hasWorktree, bool ownsWorktree) pure
{
	if (inheritedReadOnly && !readOnlyOverride.isNull && !readOnlyOverride.get
		&& !canLoosenTaskReadOnly(hasWorktree, ownsWorktree))
		throw new Exception("A shared worktree cannot be made writable. "
			~ "Reset the override or use a task with its own worktree.");
}

TaskMountPolicy resolveTaskMountPolicy(const TaskTypeDef inherited, const TaskOverrides overrides,
	bool hasWorktree, bool ownsWorktree)
{
	validateTaskReadOnly(inherited.read_only, overrides.read_only, hasWorktree, ownsWorktree);
	return taskMountPolicy(inherited, overrides);
}

private TaskMountPolicy taskMountPolicy(const TaskTypeDef inherited, const TaskOverrides overrides)
{
	TaskMountPolicy result;
	result.readOnly = effectiveReadOnly(inherited, overrides);
	result.isolation = TaskIsolationOverrides(overrides);
	if (inherited.read_only && !result.readOnly)
		result.loosenedFields ~= "read_only";
	static foreach (field; ["isolate_filesystem", "isolate_processes", "isolate_environment"])
		if (!__traits(getMember, result.isolation, field).isNull)
			result.loosenedFields ~= field;
	return result;
}

TaskSandboxPolicy resolveTaskSandboxPolicy(ref CydoConfig config, string agentName,
	string workspaceName, const TaskTypeDef inherited, const TaskOverrides overrides,
	bool interactive, string* errorField = null)
{
	TaskSandboxPolicy result;
	result.mount = taskMountPolicy(inherited, overrides);
	result.verdict = evaluateUnsandboxedCommandExecution(inherited.unsandboxed_command_execution,
		"task type '" ~ inherited.name ~ "'", inherited.name, interactive);
	string source;
	auto setting = resolveUnsandboxedCommandExecution(config, agentName, workspaceName, source);
	if (setting.set)
		result.verdict = evaluateUnsandboxedCommandExecution(setting.value, source,
			inherited.name, interactive, to!string(result.verdict));
	if (!overrides.unsandboxed_command_execution.isNull)
	{
		UnsandboxedCommandExecution requested;
		try
			requested = parseUnsandboxedCommandExecution(
				overrides.unsandboxed_command_execution.get, "Task override");
		catch (Exception e)
		{
			if (errorField !is null)
				*errorField = "unsandboxed_command_execution";
			throw e;
		}
		bool loosensVerdict = restrictivenessRank(requested) > restrictivenessRank(result.verdict);
		if (loosensVerdict)
			result.loosenedFields ~= "unsandboxed_command_execution";
		if (!loosensVerdict || resolveAllowPrivilegedTaskOverrides(config, agentName, workspaceName))
			result.verdict = requested;
	}
	result.loosens = result.loosenedFields.length > 0;
	return result;
}

TaskSandboxPolicy resolveCheckedTaskSandboxPolicy(ref CydoConfig config, const TaskData* task,
	const TaskTypeDef inherited, const TaskOverrides overrides, bool interactive,
	bool rendersDeveloperPrompt)
{
	validateTaskReadOnly(inherited.read_only, overrides.read_only, task.hasWorktree, task.ownsWorktree);
	auto policy = resolveTaskSandboxPolicy(config, task.agentName, task.workspace,
		inherited, overrides, interactive);
	TaskOverrides renderedOverrides;
	if (rendersDeveloperPrompt)
		renderedOverrides.system_prompt_template = overrides.system_prompt_template;
	auto error = privilegedTaskOverrideError(renderedOverrides, task.agentName, task.workspace,
		resolveAllowPrivilegedTaskOverrides(config, task.agentName, task.workspace), policy.loosenedFields);
	if (error !is null)
		throw new PrivilegedTaskOverrideRefusal(error);
	return policy;
}

bool canLoosenTaskReadOnly(bool hasWorktree, bool ownsWorktree) pure
{
	return !hasWorktree || ownsWorktree;
}

private PathAccess pathAccessFor(PathMode mode)
{
	final switch (mode)
	{
	case PathMode.ro:
		return PathAccess.ro;
	case PathMode.rw:
		return PathAccess.rw;
	case PathMode.dev:
		// Keep Git metadata writable without enabling device access there.
	case PathMode.always_rw:
		return PathAccess.alwaysRw;
	case PathMode.tmpfs:
	case PathMode.empty_dir:
	case PathMode.empty_file:
		assert(false, "Git metadata requires an exposed checkout");
	}
}

private bool isAssistantTurnWork(TranslatedEvent ev)
{
	@JSONPartial struct EventType
	{
		string type;
	}

	auto eventType = translatedEventAs!EventType(ev.translated).type;
	if (eventType == "turn/working")
		return true;
	if (eventType == "item/started")
	{
		auto started = translatedEventAs!ItemStartedEvent(ev.translated);
		if (started.is_replay || started.is_synthetic || started.is_meta)
			return false;
		// A call to one of CyDo's own tools reaches CyDo as the call itself,
		// and the tool decides there what becomes of the task (Task and Ask
		// put it to wait). The agent also announces the call in its output,
		// over another channel, and nothing orders the two: Codex sends the
		// announcement and the call at the same moment. An announcement that
		// arrives after its call says nothing the call did not, and must not
		// wake the task the call has just put to wait. Tool input deltas
		// follow their start on the same stream and add no evidence of work.
		if (started.item_type == "tool_use")
			return started.tool_server != "cydo";
		return started.item_type == "text"
			|| started.item_type == "thinking";
	}
	if (eventType == "item/delta")
	{
		auto delta = translatedEventAs!ItemDeltaEvent(ev.translated);
		return delta.delta_type == "text_delta"
			|| delta.delta_type == "thinking_delta";
	}
	return false;
}

unittest
{
	foreach (eventJson; [
		`{"type":"turn/working"}`,
		`{"type":"item/started","item_id":"text","item_type":"text"}`,
		`{"type":"item/started","item_id":"thinking","item_type":"thinking"}`,
		`{"type":"item/started","item_id":"tool","item_type":"tool_use"}`,
		`{"type":"item/started","item_id":"tool","item_type":"tool_use","name":"search","tool_server":"github","tool_source":"mcp"}`,
		`{"type":"item/delta","item_id":"text","delta_type":"text_delta","content":"work"}`,
		`{"type":"item/delta","item_id":"thinking","delta_type":"thinking_delta","content":"work"}`,
	])
		assert(isAssistantTurnWork(TranslatedEvent(eventJson, null)), eventJson);
}

unittest
{
	foreach (eventJson; [
		`{"type":"session/init","session_id":"session"}`,
		`{"type":"session/status","status":"idle"}`,
		`{"type":"session/compacted"}`,
		`{"type":"item/started","item_id":"user","item_type":"user_message"}`,
		`{"type":"item/started","item_id":"replay","item_type":"text","is_replay":true}`,
		`{"type":"item/started","item_id":"synthetic","item_type":"thinking","is_synthetic":true}`,
		`{"type":"item/started","item_id":"meta","item_type":"tool","is_meta":true}`,
		`{"type":"item/started","item_id":"call","item_type":"tool_use","name":"Task","tool_server":"cydo","tool_source":"mcp"}`,
		`{"type":"item/delta","item_id":"tool","delta_type":"input_json_delta","content":"{}"}`,
		`{"type":"item/delta","item_id":"background","delta_type":"output_delta","content":"late output"}`,
		`{"type":"item/completed","item_id":"text","text":"done"}`,
		`{"type":"item/result","item_id":"tool","content":"done"}`,
		`{"type":"turn/result","subtype":"success"}`,
		`{"type":"process/stderr","text":"warning"}`,
		`{"type":"process/exit","code":0}`,
		`{"type":"task/notification","message":"waiting"}`,
	])
		assert(!isAssistantTurnWork(TranslatedEvent(eventJson, null)), eventJson);
}

unittest
{
	import core.exception : AssertError;
	assertThrown!AssertError(isAssistantTurnWork(
		TranslatedEvent(`{"type":"item/started"`, null)));
}

/// Whether a translated turn/result event reports a terminal agent error
/// (e.g. Codex usage limit exceeded) instead of a normal completion.
private bool isErrorTurnResult(string translated)
{
	@JSONPartial struct ResultProbe
	{
		@JSONOptional bool is_error;
	}

	return translatedEventAs!ResultProbe(translated).is_error;
}

unittest
{
	assert(isErrorTurnResult(
		`{"type":"turn/result","subtype":"error","is_error":true,"result":"limit"}`));
	assert(!isErrorTurnResult(`{"type":"turn/result","subtype":"success","result":"ok"}`));
	assert(!isErrorTurnResult(`{"type":"turn/result"}`));
}

enum HistoryOwner { none, unbound, bound }

struct TaskSessionLaunch
{
	ProcessLaunch processLaunch;
	SessionConfig sessionConfig;
}

struct SandboxedCommandResult
{
	int status;
	immutable(ubyte)[] stdout;
	string stderr;
}

enum maxMemoryKillResumes = 3;

struct MemoryKillNotice
{
	MemoryKill attribution;
	string taskMemoryMax;
	int attempt;

	string reason() const
	{
		final switch (attribution.killer)
		{
		case MemoryKiller.kernelTaskLimit:
			return "Agent process killed by kernel OOM killer (task memory limit"
				~ (taskMemoryMax.length ? " " ~ taskMemoryMax : "") ~ ")";
		case MemoryKiller.kernelSharedLimit:
			return "Agent process killed by kernel OOM killer (shared memory limit)";
		case MemoryKiller.oomd:
			return "Agent process killed by systemd-oomd (memory pressure)";
		}
	}
}

private struct Interruption
{
	Nullable!MemoryKillNotice memoryKill;
}

struct TaskSessionRunnerHost
{
	RuntimeDirBase runtimeBase;
	Nullable!(string[]) bwrapCandidates;
	void delegate(int, UsageSource, string, string) usageSessionStarted;
	void delegate(int) usageSessionEnded;
	string delegate(int) usageProfileForSession;
	void delegate(int, string) observeUsageEvent;
	TaskData* delegate(int tid) getTask;
	string delegate(const TaskData* td) taskDir;
	string delegate(const TaskData* td) outputPath;
	string delegate(const TaskData* td) effectiveCwd;
	string delegate(const TaskData* td) worktreePath;
	CydoConfig* delegate() currentConfig;
	Nullable!AgentScopeHost delegate() currentAgentScopeHost;
	PermissionSettings delegate(string agentName, string workspaceName) permissionSettings;
	void delegate(string projectPath, string taskType,
		ToolDescriptionViolation[] violations) reportMcpToolDescriptionLimit;
	string delegate(int tid) resolveSharedTmpPath;
	string delegate() mcpSocketPath;
	Agent delegate(int tid) agentForTask;
	Agent delegate(int tid) tryAgentForTask;
	void delegate(int tid, string agentSessionId) setAgentSessionId;
	void delegate(int tid, TranslatedEvent ev) broadcastTask;
	void delegate(int tid, string subject, string body) appendTaskDiagnostic;
	void delegate(int tid) publishTaskSnapshot;
	void delegate(int tid) onTaskTurnCompletedAlive;
	bool delegate(int tid) pump;
	void delegate(int tid) unparkMailbox;
	bool delegate(int tid) hasLiveBatchOwner;
	bool delegate(int tid) hasPendingChildQuestion;
	void delegate(int tid, string reason) failPresentedChildQuestions;
	bool delegate(int tid, AgentSession target) sendPendingChildAnswerReminder;
	void delegate(int tid, AgentSession target, const(BackgroundWork)[] running) sendBackgroundWorkReminder;
	YieldGateFinding delegate(int tid) checkOutputGate;
	YieldGateFinding delegate(int tid) checkWorktreeBranchGate;
	Promise!DiskEvaluation delegate(int tid) evaluateDiskUsage;
	bool delegate(int tid) finalizeCompletedSubTask;
	bool delegate(int tid) recordChildTerminal;
	void delegate(int tid, bool plannedContinuation) failSessionQuestionsOnExit;
	void delegate(int tid) failPendingPermissionPromptOnExit;
	void delegate(int tid) abandonToolCalls;
	void delegate(int tid) closeToolCalls;
	void delegate(int tid) openToolCalls;
	/// Decide a Claude `can_use_tool` request (policy or user prompt);
	/// resolves to the decision JSON sent back to the CLI.
	Promise!string delegate(int tid, PermissionPrompt prompt,
		PermissionEscalation escalation) decideToolPermission;
	/// The workspace policy's ruling on a tool call of a Claude session,
	/// consulted before the CLI's own checks and its classifier.
	ToolCallRuling delegate(int tid, string toolName, JSONFragment input) decidePreToolUse;
	/// The CLI cancelled a `can_use_tool` request it is no longer waiting on.
	void delegate(int tid, string toolUseId) withdrawToolPermissionPrompt;
	void delegate(int tid) cancelExitBackgroundWork;
	/// Returns true when the reset already emitted a task reload (unavailable
	/// history), so the caller must not emit a redundant one.
	bool delegate(int tid) resetHistoryWatermarkOnly;
	bool delegate(int tid) resetHistoryWatermarkAfterExit; /// ditto
	void delegate(int tid) unsubscribeTaskHistorySubscribers;
	void delegate(int tid) touchAndPersistLastActive;
	void delegate(int tid, TaskStatus expectedFrom, TaskStatus to,
		TaskNotificationChange notification) transitionTask;
	void delegate(int tid, TaskStatus[] expectedFrom, TaskStatus to,
		TaskNotificationChange notification) transitionTaskFrom;
	void delegate(int tid, TaskStatus[] expectedFrom, TaskStatus to,
		TaskNotificationChange notification) applyTaskTransition;
	void delegate(int tid, string resultText) persistResultText;
	void delegate(int tid, string resultText) persistYieldedOutcome;
	void delegate(int tid, YieldGate gate) markYieldGateNagged;
	void delegate(int tid, YieldGateFinding finding) requestYieldGateRetry;
	void delegate(int tid) spawnContinuation;
	void delegate(int tid) spawnOnYieldContinuation;
	void delegate(int tid) emitTaskReload;
	void delegate(int tid, const(string)[] rows) ingestTranscriptRows;
	void delegate(int tid) startJsonlWatch;
	/// Returns the resolution used, or null when history was already loaded
	/// (no resolution was performed). Never reports an unavailable
	/// resolution: the post-exit reset that runs later in onExit is the sole
	/// owner of that diagnostic.
	Nullable!TaskHistoryResolution delegate(int tid) ensureHistoryLoadedForExit;
	/// `resolution` is what the immediately preceding ensureHistoryLoadedForExit
	/// call returned; passing it through avoids re-resolving the same B
	/// resolution. Never reports, for the same reason.
	void delegate(int tid, Nullable!TaskHistoryResolution resolution)
		finalReconcileJsonlIfPresent;
	void delegate(int tid) stopJsonlWatch;
	void delegate(int tid) broadcastHistoryOperations;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim, bool retryToolCall) sendSystemRestartNudge;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim, MemoryKillNotice notice) sendMemoryKillResume;
	int[] delegate() snapshotTaskIds;
	bool delegate(const TaskData* td) isSingletonTask;
	bool delegate(int tid) hasRestoredWork;
	bool delegate() shuttingDown;
	TaskTypeCatalog taskTypeCatalog;
}

private struct LiveHistoryBinding
{
	AgentSession owner;
	Agent agent;
	NativeHistoryProfile profile;
	string sessionId;
	bool resuming;
}

private enum LaunchOwnership { task, operation }

/// Owns the current-profile launch and private real CodexSession used to
/// resume a stopped source thread solely for one native fork. It is never a
/// normal task session or a live-history binding.
final class CodexForkSourceOperation
{
private:
	CodexForkSourceOwner owner_;
	ProcessLaunch launch_;
	bool released_;
	void delegate() releasedHandler_;

public:
	this(ProcessLaunch launch)
	{
		launch_ = launch;
	}

	void attachOwner(CodexForkSourceOwner owner)
	{
		enforce(owner_ is null,
			"Codex fork source operation already has an owner");
		enforce(owner !is null,
			"Codex fork source operation requires an owner");
		owner_ = owner;
		owner_.onClosed = &release;
	}

	@property Promise!CodexSession routeReady()
	{
		enforce(owner_ !is null,
			"Codex fork source operation has no owner yet");
		return owner_.routeReady;
	}

	void activate(void delegate() releasedHandler)
	{
		enforce(releasedHandler_ is null,
			"Codex fork source operation was activated more than once");
		releasedHandler_ = releasedHandler;
	}

	void closeStdin(EndMode mode = EndMode.finishTurn)
	{
		if (released_)
			return;
		if (owner_ !is null)
			owner_.closeStdin(mode);
		else
			release();
	}

private:
	void release()
	{
		if (released_)
			return;
		released_ = true;
		launchSandbox.cleanup(launch_.sandbox);
		if (releasedHandler_)
			releasedHandler_();
	}
}

class TaskSessionRunner
{
	private struct PendingDiskExit
	{
		ulong token;
		ulong generation;
		TaskStatus status;
		int exitCode;
		SharedTmpRuns.Run sharedTmpRun;
	}

	private TaskSessionRunnerHost host_;
	private AgentSession[int] sessions_;
	private SharedTmpRuns sharedTmpRuns_;
	private Rebindable!(immutable(SharedTmpBaseline))[int] sharedTmpBaselines_;
	private string[ConfiguredNativeHistoryContext] usageProfiles_;
	private ulong nextIncarnation_;
	private LiveHistoryBinding[int] liveHistoryBindings_;
	private CodexForkSourceOperation[int] forkSourceOperations_;
	private ulong nextDiskGateToken_;
	private PendingDiskExit[int] pendingDiskExits_;

	void discardPendingExit(int tid)
	{
		if (auto pending = tid in pendingDiskExits_)
		{
			sharedTmpRuns_.finish(pending.sharedTmpRun);
			pendingDiskExits_.remove(tid);
		}
	}

	void settlePendingExit(int tid)
	{
		auto pending = tid in pendingDiskExits_;
		if (pending is null)
			return;
		auto exitCode = pending.exitCode;
		discardPendingExit(tid);
		finishTaskExit(tid, exitCode);
	}

	this(TaskSessionRunnerHost host)
	{
		host_ = host;
	}

	private void completeIdleSubtask(TaskData* task)
	{
		assert(task.relationType == "subtask" && task.turns.quiescent);
		host_.persistResultText(task.tid, task.resultText);
		host_.transitionTaskFrom(task.tid,
			[TaskStatus.active, TaskStatus.alive, TaskStatus.waiting],
			TaskStatus.completed, TaskNotificationChange.preserve);
	}

	private bool exitStillAwaited(int tid, PendingDiskExit pending)
	{
		auto task = host_.getTask(tid);
		return task !is null
			&& task.history.generation == pending.generation
			&& task.status == pending.status
			&& sessionForTask(tid) is null && !task.processQueue.alivePending
			&& host_.hasLiveBatchOwner(tid);
	}

	// Persist the outcome and the marker that opens the gate window together.
	private void beginYieldWindow(TaskData* task)
	{
		if (task.turns.yielded)
			return;
		host_.persistYieldedOutcome(task.tid, task.resultText);
		task.turns.yield();
	}

	private bool inYieldGateWindow(const TaskData* task)
	{
		return task.turns.yielded && host_.hasLiveBatchOwner(task.tid);
	}

	private void applySessionFailure(TaskData* task, string reason, string fallback)
	{
		task.resultText = inYieldGateWindow(task)
			? appendYieldFailure(task.resultText, reason, fallback)
			: failureNote(reason, fallback);
	}

	void settleFailedOutcome(int tid, string reason, string fallback)
	{
		auto task = requireTask(tid, "Settled outcome task must exist");
		applySessionFailure(task, reason, fallback);
		host_.transitionTaskFrom(tid,
			[TaskStatus.pending, TaskStatus.active, TaskStatus.alive, TaskStatus.waiting,
				TaskStatus.completed], TaskStatus.failed, TaskNotificationChange.preserve);
		host_.recordChildTerminal(tid);
	}

	private enum failedTurnSubject = "Agent turn failed";

	private static string turnFailureReason(string translated, string turnText)
	{
		import std.array : join;

		@JSONPartial struct ErrorDetails
		{
			@JSONOptional string subtype;
			@JSONOptional string[] errors;
		}

		auto details = translatedEventAs!ErrorDetails(translated);
		return failureNote(details.errors.join("\n"),
			failureNote(turnText, failureNote(details.subtype, failedTurnSubject)));
	}

	private void applyUnexpectedExit(TaskData* task)
	{
		enum subject = "Process exited unexpectedly";
		task.error = failureNote(task.error, subject);
		applySessionFailure(task, task.error, subject);
	}

	private static string memoryKillLimitError(MemoryKillNotice notice)
	{
		return notice.reason() ~ "; automatic resume limit of "
			~ maxMemoryKillResumes.to!string ~ " reached";
	}

	private void refuseYield(int tid, YieldGateFinding finding)
	{
		host_.markYieldGateNagged(tid, finding.gate);
		host_.requestYieldGateRetry(tid, finding);
	}

	private void failDiskGateEvaluation(int tid, Exception e,
		string subject = "Disk usage evaluation failed")
	{
		auto task = host_.getTask(tid);
		task.error = failureNote(e.msg, subject);
		settleFailedOutcome(tid, e.msg, subject);
		host_.appendTaskDiagnostic(tid, subject, task.error);
	}

	private void finishTaskExit(int tid, int exitCode)
	{
		auto current = host_.getTask(tid);
		bool deliveredPendingSubTask = false;
		bool statusWasAlreadyTarget;
		if (exitKeepsStatus(current.status))
		{
			statusWasAlreadyTarget = true;
			deliveredPendingSubTask = host_.recordChildTerminal(tid);
		}
		else if (exitCode == 0 && !current.lastTurnFailed && host_.hasLiveBatchOwner(tid))
			deliveredPendingSubTask = host_.finalizeCompletedSubTask(tid);
		else
		{
			statusWasAlreadyTarget = applyStoppedTaskStatus(tid, current, exitCode,
				host_.transitionTaskFrom);
			if (current.status != TaskStatus.completed)
				deliveredPendingSubTask = host_.recordChildTerminal(tid);
		}

		current = host_.getTask(tid);
		if (current is null)
			return;

		if (!deliveredPendingSubTask && statusWasAlreadyTarget)
			host_.publishTaskSnapshot(tid);
	}

	bool canWrite(int tid, AgentSession target)
	{
		return target !is null && sessionForTask(tid) is target && !sessionEnding(tid) && !target.inputClosed;
	}

	AgentSession writableSession(int tid)
	{
		auto session = sessionForTask(tid);
		return canWrite(tid, session) ? session : null;
	}

	bool sessionEnding(int tid)
	{
		auto session = sessionForTask(tid);
		if (session is null)
			return false;
		auto task = requireTask(tid, "Mapped task must exist");
		return task.ending || task.processQueue.deadPending;
	}

	Promise!void wakeSession(int tid, TaskWakeWrite write,
		void delegate(Exception) onRejected = null)
	{
		auto task = host_.getTask(tid);
		if (task is null)
		{
			auto error = new TaskWakeFailed(new Exception("Task not found"));
			if (onRejected !is null)
				onRejected(error);
			return reject!(void, Exception)(error);
		}
		auto queue = task.processQueue;

		Promise!void grant()
		{
			auto current = host_.getTask(tid);
			if (current is null)
				throw new TaskWakeFailed(new Exception("Task not found"));
			auto session = sessionForTask(tid);
			assert(session !is null);
			return write(session);
		}

		return queue.requestAlive(&grant, onRejected);
	}

	private void codexOwnerKilled(int tid, AgentSession session)
	{
		auto current = host_.getTask(tid);
		if (sessionForTask(tid) is session)
			current.sessionKilled = true;
	}

	Promise!void requestDead(int tid, void delegate() granted = null,
		EndMode mode = EndMode.finishTurn, bool intentional = true, bool userEnd = false)
	{
		auto task = requireTask(tid, "Task must exist when requesting exit");
		if (sessionForTask(tid) !is null)
			task.exitRequested |= intentional;
		return task.processQueue.requestDead(granted, true,
			TaskProcessQueue.DeadIntent(mode, userEnd), task.sessionIncarnation);
	}

	Promise!void waitForTaskExit(int tid, void delegate() granted)
	{
		auto task = requireTask(tid, "Task must exist when waiting for exit");
		return task.processQueue.requestDead(granted, false,
			TaskProcessQueue.DeadIntent.init, task.sessionIncarnation);
	}

	AgentSession sessionForTask(int tid)
	{
		if (auto session = tid in sessions_)
			return *session;
		return null;
	}

	bool taskAlive(int tid)
	{
		auto session = sessionForTask(tid);
		return session !is null && session.alive;
	}

	/// A mapped session owns history until its exit settles. The live binding
	/// confirms which native history it owns.
	HistoryOwner historyOwner(int tid)
	{
		auto session = sessionForTask(tid);
		if (auto binding = tid in liveHistoryBindings_)
		{
			enforce(session !is null && (*binding).owner is session,
				"Live history binding does not match the mapped session owner");
			return HistoryOwner.bound;
		}
		return session is null ? HistoryOwner.none : HistoryOwner.unbound;
	}

	void invalidateUsageProfiles()
	{
		usageProfiles_.clear();
	}

	string usageProfileForTask(int tid)
	{
		if (host_.usageProfileForSession is null)
			return null;
		auto liveProfile = host_.usageProfileForSession(tid);
		if (liveProfile.length > 0)
			return liveProfile;

		auto agent = host_.tryAgentForTask(tid);
		if (agent is null || agent.driver != AgentDriver.claude)
			return null;

		auto td = host_.getTask(tid);
		auto context = ConfiguredNativeHistoryContext(td.agentName, td.workspace,
			td.repoPath, taskReadOnly(td), TaskIsolationOverrides(td.overrides));
		if (auto cached = context in usageProfiles_)
			return *cached;

		string profile;
		try
			profile = resolveNativeHistoryContext(*host_.currentConfig(), agent, context, host_.currentAgentScopeHost(), host_.runtimeBase).profile.root;
		catch (Exception)
		{
			// A historical task can outlive the configuration needed to resolve its profile.
		}
		return usageProfiles_[context] = profile;
	}

	private void removeSession(int tid)
	{
		auto session = sessionForTask(tid);
		sessions_.remove(tid);
		host_.closeToolCalls(tid);
		if (host_.usageSessionEnded !is null)
			host_.usageSessionEnded(tid);
		if (!host_.shuttingDown() && host_.getTask(tid) !is null
			&& (cast(CodexSession) session !is null || cast(ClaudeCodeSession) session !is null))
			host_.broadcastHistoryOperations(tid);
	}

	bool forkSourceOperationInProgress(int tid)
	{
		return (tid in forkSourceOperations_) !is null;
	}

	CodexForkSourceOperation openCodexForkSourceOperation(int tid,
		const ref HistoryAccess source)
	{
		auto td = requireTask(tid,
			"Codex fork source operation requires an existing task");
		auto sourceAgent = cast(Agent) source.agent;
		auto codex = cast(CodexAgent) sourceAgent;
		enforce(codex !is null && source.profile.driver == AgentDriver.codex,
			"Codex fork source operation requires Codex history access");
		enforce(source.sessionId == td.agentSessionId,
			"Codex fork source operation must use the task's exact session ID");
		auto configuredAgent = host_.tryAgentForTask(tid);
		enforce(configuredAgent !is null && configuredAgent is sourceAgent,
			"Codex fork source operation must use the task's configured Agent");
		enforce(sessionForTask(tid) is null,
			"Codex fork source operation cannot retain a task session");
		enforce(tid !in forkSourceOperations_,
			"Codex fork source operation is already active for this task");

		auto typeDef = inheritedTaskTypeDef(td);
		TaskSessionLaunch launch;
		CodexForkSourceOperation operation;
		try
		{
			launch = prepareOperationSessionLaunch(tid, sourceAgent, typeDef);
			enforce(launch.processLaunch.nativeHistoryProfile.driver == source.profile.driver
				&& launch.processLaunch.nativeHistoryProfile.root == source.profile.root,
				"Codex fork source operation launch must use the captured source profile");
			operation = new CodexForkSourceOperation(launch.processLaunch);
			forkSourceOperations_[tid] = operation;
			operation.activate(() {
				auto mapped = tid in forkSourceOperations_;
				if (mapped !is null && *mapped is operation)
				{
					forkSourceOperations_.remove(tid);
					host_.broadcastHistoryOperations(tid);
				}
			});
			host_.broadcastHistoryOperations(tid);
			auto owner = codex.openForkSourceOwner(tid, source.sessionId,
				launch.processLaunch, launch.sessionConfig);
			operation.attachOwner(owner);
			return operation;
		}
		catch (Exception e)
		{
			if (operation !is null)
				operation.closeStdin();
			else if (launch.processLaunch.nativeHistoryProfile.root.length > 0)
				launchSandbox.cleanup(launch.processLaunch.sandbox);
			throw e;
		}
	}

	bool taskCanKill(int tid)
	{
		string killScope;
		return taskCanKill(tid, killScope);
	}

	bool taskCanKill(int tid, out string killScope)
	{
		auto session = sessionForTask(tid);
		if (session !is null && session.canKill)
		{
			killScope = session.killScope;
			return true;
		}
		return (tid in pendingDiskExits_) !is null;
	}

	TaskHistoryResolution resolveTaskHistory(int tid)
	{
		auto td = requireTask(tid,
			"Task history resolution requires an existing task");
		if (auto binding = tid in liveHistoryBindings_)
		{
			auto owner = tid in sessions_;
			enforce(owner !is null && *owner is (*binding).owner,
				"Live history binding does not match the mapped session owner");
			return resolveHistoryAccess((*binding).agent, (*binding).profile,
				(*binding).sessionId, td.agentName,
				(*binding).agent.nativeHistoryRule);
		}

		if (td.agentSessionId.length == 0)
			return TaskHistoryResolution.noSession();
		auto agent = host_.tryAgentForTask(tid);
		if (agent is null)
			return TaskHistoryResolution.orphanAgent(td.agentName, td.agentSessionId);

		ResolvedNativeHistoryContext resolved;
		try
		{
			auto context = taskNativeHistoryContext(td);
			resolved = resolveNativeHistoryContext(*host_.currentConfig(), agent, context, host_.currentAgentScopeHost(), host_.runtimeBase);
		}
		catch (Exception e)
		{
			return TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.context, td.agentName, td.agentSessionId,
				e.msg, NativeHistoryRule.init, NativeHistoryProfile.init));
		}
		return resolveHistoryAccess(resolved.agent, resolved.profile,
			td.agentSessionId, td.agentName, resolved.rule);
	}

	LiveHistoryWatchResolution resolveLiveHistoryWatch(int tid)
	{
		auto binding = tid in liveHistoryBindings_;
		if (binding is null)
			return LiveHistoryWatchResolution.noLiveBinding();
		auto owner = tid in sessions_;
		enforce(owner !is null && *owner is (*binding).owner,
			"Live history watch binding does not match the mapped session owner");
		// A driver that serves its history knows its boundaries as it emits
		// them; there is no file to watch for them.
		if (HistoryAccess.driverServingHistory((*binding).agent) !is null)
			return LiveHistoryWatchResolution.noLiveBinding();
		auto context = LiveHistoryContext((*binding).agent, (*binding).profile,
			(*binding).sessionId, (*binding).resuming);
		auto path = (*binding).agent.historyPath((*binding).sessionId,
			(*binding).profile);
		return LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(context, path));
	}

	ProcessLaunch requireLiveHistoryLaunch(int tid, const ref HistoryAccess access)
	{
		auto td = requireTask(tid,
			"Live history launch requires an existing task");
		auto binding = tid in liveHistoryBindings_;
		enforce(binding !is null,
			"Live history launch requires a live history binding");
		auto owner = tid in sessions_;
		enforce(owner !is null && *owner is (*binding).owner,
			"Live history launch binding does not match the mapped session owner");
		enforce(access.agent is (*binding).agent
			&& access.profile.driver == (*binding).profile.driver
			&& access.profile.root == (*binding).profile.root
			&& access.sessionId == (*binding).sessionId,
			"Live history access does not match its live binding");
		enforce(td.launch.nativeHistoryProfile.driver == (*binding).profile.driver
			&& td.launch.nativeHistoryProfile.root == (*binding).profile.root,
			"Live history launch does not match its binding profile");
		return td.launch;
	}

private:
	TaskHistoryResolution resolveHistoryAccess(Agent agent,
		const ref NativeHistoryProfile profile, string sessionId,
		string agentName, NativeHistoryRule rule)
	{
		if (auto driver = HistoryAccess.driverServingHistory(agent))
			return TaskHistoryResolution.access(HistoryAccess.driverServed(driver,
				profile, sessionId));
		auto path = agent.historyPath(sessionId, profile);
		if (path.length == 0 || !isAbsolute(path))
			return TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.profilePath, agentName, sessionId,
				"The derived history path is unavailable", rule, profile));
		if (!exists(path))
			return TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.profilePath, agentName, sessionId,
				"The derived history file does not exist", rule, profile));
		if (!isFile(path))
			return TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.profilePath, agentName, sessionId,
				"The derived history path is not a regular file", rule, profile));
		try
		{
			auto file = File(path, "r");
		}
		catch (Exception e)
		{
			return TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.profilePath, agentName, sessionId, e.msg,
				rule, profile));
		}
		return TaskHistoryResolution.access(HistoryAccess(agent, profile, sessionId,
			path));
	}

public:

	Promise!DriverHistory loadDriverHistory(int tid, HistoryAccess access)
	{
		// The launch a read without a live session starts its process from
		// is the read's own, as a fork's is; it is given up when the read settles.
		ProcessLaunch readLaunch;
		bool launched;
		auto history = access.historyDriver.loadHistory(access.sessionId, access.profile,
			() => sessionForTask(tid), () {
				auto td = host_.getTask(tid);
				return td is null ? null : td.history.liveNativeTurnIds;
			}, () {
				assert(!launched, "A history read obtains one launch");
				auto td = requireTask(tid, "History launch requires an existing task");
				auto launch = buildTaskSessionLaunch(tid, access.agent, inheritedTaskTypeDef(td),
					LaunchOwnership.operation, access.previewWorkspace);
				readLaunch = launch.processLaunch;
				launched = true;
				return DriverHistoryLaunch(launch.processLaunch, launch.sessionConfig);
			});
		void release()
		{
			if (launched)
				launchSandbox.cleanup(readLaunch.sandbox);
		}
		history.then((DriverHistory) { release(); }, (Exception) { release(); }).ignoreResult();
		return history;
	}

	void shutdownSessions()
	{
		CodexForkSourceOperation[] operationSnapshot;
		foreach (operation; forkSourceOperations_)
			operationSnapshot ~= operation;
		foreach (operation; operationSnapshot)
			operation.closeStdin(EndMode.terminate);

		foreach (tid; sessions_.keys)
		{
			auto task = requireTask(tid, "Shutdown session requires an existing task");
			auto upgraded = task.processQueue.mergePendingDeadIntent(task.sessionIncarnation,
				TaskProcessQueue.DeadIntent(EndMode.terminate));
			if (task.killPromise !is null)
				sessionForTask(tid).end(EndMode.terminate);
			else if (!upgraded)
				requestDead(tid, null, EndMode.terminate).ignoreResult();
		}
	}

	void interruptTask(int tid)
	{
		if (auto session = writableSession(tid))
			session.interrupt();
	}

	/// Plain End waits for settlement. A repeated End starts closing.
	void requestTaskEnd(int tid)
	{
		auto task = requireTask(tid, "End requires a live task");
		if (writableSession(tid) is null || host_.shuttingDown() || task.turns.endRequested)
		{
			endTask(tid);
			return;
		}
		task.turns.requestEnd();
		host_.publishTaskSnapshot(tid);
		if (task.turns.quiescent)
			settleIdle(tid);
	}

	void endTask(int tid)
	{
		if (auto session = sessionForTask(tid))
		{
			auto task = requireTask(tid, "Mapped task must exist");
			if (task.processQueue.mergePendingDeadIntent(task.sessionIncarnation,
				TaskProcessQueue.DeadIntent(EndMode.finishTurn, true)))
				task.exitRequested = true;
			else if (!task.ending && !session.inputClosed)
				requestDead(tid, userEnd: true).ignoreResult();
		}
	}

	void killTask(int tid)
	{
		if (tid in pendingDiskExits_)
		{
			settlePendingExit(tid);
			return;
		}
		if (auto operation = tid in forkSourceOperations_)
			(*operation).closeStdin();
		if (auto session = sessionForTask(tid))
		{
			if (!session.canKill)
				return;
			auto task = requireTask(tid, "Mapped task must exist");
			task.wasKilledByUser = true;
			task.sessionKilled = true;
			requestDead(tid).ignoreResult();
			auto effective = session.kill();
			assert(effective);
			endSessionToolCalls(tid, session);
		}
	}

	/// Settle prompts and close the call gate while this session still owns the task.
	private void endSessionToolCalls(int tid, AgentSession session)
	{
		auto mapped = tid in sessions_;
		if (mapped is null || *mapped !is session)
			return;
		host_.failPendingPermissionPromptOnExit(tid);
		host_.closeToolCalls(tid);
	}

	private void endSession(int tid, AgentSession session, EndMode mode)
	{
		session.end(mode);
		if (!session.toolCallsSurviveStdinClose)
			endSessionToolCalls(tid, session);
	}

	TaskSessionLaunch prepareTaskSessionLaunch(int tid, Agent taskAgent,
		TaskTypeDef* typeDef)
	{
		return buildTaskSessionLaunch(tid, taskAgent, typeDef,
			LaunchOwnership.task);
	}

	/// Build a current-config launch for a one-shot operation without assigning
	/// it to TaskData.launch. The operation caller owns sandbox cleanup.
	TaskSessionLaunch prepareOperationSessionLaunch(int tid, Agent taskAgent,
		TaskTypeDef* typeDef)
	{
		return buildTaskSessionLaunch(tid, taskAgent, typeDef,
			LaunchOwnership.operation);
	}

	/// Use the live session's launch while one runs, else a launch built from
	/// the current configuration for this one command.
	Promise!SandboxedCommandResult runInTaskSandbox(int tid, string[] command)
	{
		return runSandboxedCommand(tid, command, tempDir());
	}

	private Promise!SandboxedCommandResult runSandboxedCommand(int tid, string[] command,
		lazy string prefixTempDir)
	{
		auto td = requireTask(tid, "Task not found");
		enforce(td.status != TaskStatus.importable, "The task is importable");
		bool owned = td.launch.nativeHistoryProfile.root.length == 0;
		auto launch = owned
			? buildTaskSessionLaunch(tid, host_.agentForTask(tid),
				inheritedTaskTypeDef(td), LaunchOwnership.operation,
				prefixTempDir: prefixTempDir).processLaunch
			: td.launch;

		AgentProcess child;
		try
			child = new AgentProcess(launch.sandboxPrefix ~ command, null, null,
				noStdin: true, mode: FramingMode.raw);
		catch (Exception e)
		{
			if (owned)
				launchSandbox.cleanup(launch.sandbox);
			return reject!SandboxedCommandResult(e);
		}

		import std.array : appender;
		auto stdout = appender!(immutable(ubyte)[])();
		auto stderr = appender!string();
		auto result = new Promise!SandboxedCommandResult;
		child.onStdoutLine = (string chunk) { stdout.put(cast(immutable(ubyte)[]) chunk); };
		child.onStderrLine = (string line) {
			if (stderr.data.length)
				stderr.put('\n');
			stderr.put(line);
		};
		child.onExit = (int status) {
			if (owned)
				launchSandbox.cleanup(launch.sandbox);
			result.fulfill(SandboxedCommandResult(status, stdout.data, stderr.data));
		};
		return result;
	}

	private TaskSessionLaunch buildTaskSessionLaunch(int tid, Agent taskAgent,
		TaskTypeDef* typeDef, LaunchOwnership ownership, Nullable!string previewWorkspace = Nullable!string.init,
		lazy string prefixTempDir = tempDir())
	{
		auto td = requireTask(tid,
			"Task must exist before preparing session launch");
		if (ownership == LaunchOwnership.operation)
			enforce(td.launch.nativeHistoryProfile.root.length == 0,
				"Operation launch requires TaskData.launch to have been cleared");

		SessionConfig sessionConfig;
		auto taskTypes = host_.taskTypeCatalog.getTaskTypesForProject(td.projectPath);
		auto entryPoints = host_.taskTypeCatalog.getEntryPointsForProject(td.projectPath);
		bool interactive = taskTypes.isInteractive(entryPoints, td.taskType);
		assert(td.status != TaskStatus.importable || !previewWorkspace.isNull,
			"Importable driver history requires an explicit preview workspace");
		auto workspace = previewWorkspace.isNull ? td.workspace : previewWorkspace.get;
		auto inherited = typeDef is null ? TaskTypeDef.init : *typeDef;
		inherited.name = td.taskType;
		TaskMountPolicy mount;
		auto verdict = UnsandboxedCommandExecution.no;
		const rendersDeveloperPrompt = ownership == LaunchOwnership.task && taskAgent.supportsDeveloperPrompt;
		if (ownership == LaunchOwnership.task)
		{
			auto policy = resolveCheckedTaskSandboxPolicy(*host_.currentConfig(), td,
				inherited, td.overrides, interactive, rendersDeveloperPrompt);
			verdict = policy.verdict;
			mount = policy.mount;
		}
		else
			mount = resolveTaskMountPolicy(inherited, td.overrides, td.hasWorktree, td.ownsWorktree);
		auto patched = applyTaskOverrides(inherited, td.overrides);
		if (patched.allow_native_subagents)
		{
			enforce(patched.creatable_tasks.length == 0,
				"Native subagents require a task type that cannot create tasks");
			sessionConfig.allowNativeSubagents = true;
		}
		auto singletons = singletonsOfferedTo(taskTypes, entryPoints,
			host_.taskTypeCatalog.singletonsForProject(td.projectPath), td.taskType);
		auto singletonsSummary = formatCompactSingletonToolSummary(singletons);
		if (typeDef !is null || !td.overrides.model_class.isNull || !td.overrides.effort.isNull)
		{
			auto spec = resolveTaskModel(td, taskAgent, patched, td.overrides);
			sessionConfig.model = spec.model;
			sessionConfig.effort = spec.effort;
		}
		if (rendersDeveloperPrompt && (typeDef !is null || !td.overrides.system_prompt_template.isNull))
			sessionConfig.appendSystemPrompt = loadTaskTypeSystemPrompt(patched, taskTypes,
				td.taskType, host_.taskTypeCatalog.promptSearchPath(td.projectPath),
				host_.outputPath(td), singletons: singletons,
				sourceOverride: td.overrides.system_prompt_template);
		sessionConfig.mcpSocketPath = host_.mcpSocketPath();

		auto workDir = td.repoPath.length > 0 ? td.repoPath : null;

		auto tdDir = host_.taskDir(td);
		mkdirRecurse(tdDir);

		auto taskCwd = host_.effectiveCwd(td);
		auto chdir = taskCwd.length > 0 ? taskCwd : workDir;

		bool readOnly = mount.readOnly;
		auto context = ConfiguredNativeHistoryContext(td.agentName, workspace, workDir, readOnly,
			mount.isolation);
		auto nativeHistoryContext = resolveNativeHistoryContext(*host_.currentConfig(),
			taskAgent, context, host_.currentAgentScopeHost(), host_.runtimeBase);
		enforce(nativeHistoryContext.agent.driver == taskAgent.driver,
			"Configured native history Agent does not match the task Agent driver");
		auto sandbox = nativeHistoryContext.sandbox;
		verdict = effectiveUnsandboxedCommandExecution(verdict,
			sandbox.isolate_filesystem, sandbox.isolate_processes);
		sandbox.bwrapCandidates = host_.bwrapCandidates;

		if (td.hasWorktree && workDir.length > 0)
		{
			sandbox.paths.require(workDir, PathAccess.ro,
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, workDir,
					"base checkout"));
			sandbox.paths.restrictExactToReadOnly(workDir,
				SandboxPathOrigin(SandboxPathOriginKind.exactReadOnly, workDir,
					"base checkout"));
		}

		if (workDir.length > 0 && (td.isGitCheckout || td.hasWorktree))
		{
			auto workDirView = sandbox.paths.exact(workDir);
			enforce(!workDirView.isNull,
				"Sandbox must expose the task checkout: " ~ workDir);
			bool maskedCheckout;
			if (!workDirView.get.declaration.isNull)
			{
				final switch (workDirView.get.declaration.get.mode)
				{
				case PathMode.ro:
				case PathMode.rw:
				case PathMode.always_rw:
				case PathMode.dev:
					break;
				case PathMode.tmpfs:
				case PathMode.empty_dir:
				case PathMode.empty_file:
					maskedCheckout = true;
					break;
				}
			}
			if (!maskedCheckout)
				launchSandbox.grantGitMetadata(sandbox.paths, workDir,
					pathAccessFor(workDirView.get.effectiveMode),
					SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, workDir,
						"checkout Git metadata"));
		}

		sandbox.paths.require(tdDir, PathAccess.rw,
			SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, tdDir,
				"task directory"));

		// Other tasks' outputs are part of the workflow contract (sub-task
		// results are delivered to the parent as paths into the sub-tasks'
		// directories), and the tasks container is not necessarily reachable
		// through the workspace-root mount (it may live on another volume) —
		// mount it read-only.
		auto tasksRoot = dirName(tdDir);
		sandbox.paths.require(tasksRoot, PathAccess.ro,
			SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, tasksRoot,
				"task root"));

		if (td.hasWorktree && workDir.length > 0)
		{
			// An owned worktree lives in the always-writable task directory.
			// Launching again must preserve that write access.
			auto wtPath = host_.worktreePath(td);
			enforce(wtPath.length > 0, "Worktree path must not be empty for worktree task");
			linkWorktreeFiles(td);
			bool worktreeReadOnly = readOnly && !td.ownsWorktree;
			auto wtAccess = worktreeReadOnly ? PathAccess.ro : PathAccess.rw;
			sandbox.paths.require(wtPath, wtAccess,
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, wtPath,
					"active worktree"));
			if (worktreeReadOnly)
				sandbox.paths.restrictExactToReadOnly(wtPath,
					SandboxPathOrigin(SandboxPathOriginKind.exactReadOnly, wtPath,
						"active worktree"));
			auto wtView = sandbox.paths.exact(wtPath);
			assert(!wtView.isNull);
			launchSandbox.grantGitMetadata(sandbox.paths, wtPath,
				pathAccessFor(wtView.get.effectiveMode),
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, wtPath,
					"active worktree Git metadata"));
		}

		auto reachesWorktree = host_.taskTypeCatalog.reachesWorktreeFor(td.projectPath);
		if (workDir.length > 0 && (td.isGitCheckout || td.hasWorktree)
			&& td.taskType in reachesWorktree && reachesWorktree[td.taskType])
			launchSandbox.grantGitMetadata(sandbox.paths, workDir, PathAccess.alwaysRw,
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, workDir,
					"worktree-reachable checkout Git metadata"));

		auto mcpSocketPath = host_.mcpSocketPath();
		if (mcpSocketPath.length > 0)
			sandbox.paths.require(mcpSocketPath, PathAccess.ro,
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, mcpSocketPath,
					"MCP socket"));

		if (workDir.length > 0)
		{
			auto memoryDir = buildPath(workDir, ".cydo", "memory");
			mkdirRecurse(memoryDir);
			sandbox.paths.require(memoryDir, PathAccess.alwaysRw,
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, memoryDir,
					"canonical memory"));
		}

		sandbox.sharedTmpPath = host_.resolveSharedTmpPath(tid);
		auto taskTmpPath = launchSandbox.taskTmpHostPath(sandbox.sharedTmpPath, tid);
		mkdirRecurse(taskTmpPath);
		sandbox.env["TMPDIR"] = launchSandbox.taskTmpAgentPath(
			sandbox.sharedTmpPath, tid, sandbox.isolate_filesystem);
		auto processLaunch = launchSandbox.prepareProcessLaunch(sandbox,
			nativeHistoryContext.rule, nativeHistoryContext.profile, chdir,
			taskAgent.executableName(sandbox.env), prefixTempDir);
		if (ownership == LaunchOwnership.task)
		{
			td.launch = processLaunch;
			td.unsandboxedCommandExecution = verdict;
		}

		sessionConfig.workspace = context.workspaceName;
		sessionConfig.workDir = chdir !is null ? chdir : "";
		sessionConfig.tasksDir = tasksRoot;
		RenderedCydoToolsOptions renderedToolOptions;
		renderedToolOptions.includeBash = taskAgent.needsBash();
		renderedToolOptions.includeUnsandboxedCommand = verdict != UnsandboxedCommandExecution.no;
		renderedToolOptions.includeCreateWorktree = createWorktreeUnavailableReason(td, taskTypes) is null;
		auto sessionTools = buildCydoSessionTools(taskTypes, entryPoints,
			td.taskType, singletonsSummary, renderedToolOptions);
		sessionConfig.toolPlaceholders = sessionTools.placeholders;
		sessionConfig.includeTools = sessionTools.includeTools;
		sessionConfig.allowScheduledWakeups = interactive;

		sessionConfig.permissions = host_.permissionSettings(td.agentName, td.workspace);

		host_.reportMcpToolDescriptionLimit(td.projectPath, td.taskType,
			checkToolDescriptionViolations(td.taskType, buildRenderedCydoToolsList(sessionTools)));
		sessionConfig.agentName = td.agentName;

		return TaskSessionLaunch(processLaunch, sessionConfig);
	}

	immutable(SharedTmpBaseline) sharedTmpBaseline(int tid)
	{
		return sharedTmpBaselines_[tid].get;
	}

	private struct StartedTaskSession
	{
		AgentSession session;
		Agent agent;
		TaskSessionLaunch launch;
		string resumeSessionId;
		Rebindable!(immutable(SharedTmpBaseline)) sharedBaseline;
		SharedTmpRuns.Run sharedTmpRun;
	}

	package(cydo) void spawnTaskSession(int tid)
	{
		installTaskSession(tid, startTaskSession(tid));
	}

	private StartedTaskSession startTaskSession(int tid)
	{
		auto td = requireTask(tid, "Task must exist before spawning session");
		assert(td.taskType.length > 0,
			"Task must have a task_type before spawning session");
		auto taskAgent = host_.agentForTask(tid);
		auto typeDef = inheritedTaskTypeDef(td);
		auto launch = prepareTaskSessionLaunch(tid, taskAgent, typeDef);
		td = requireTask(tid, "Task disappeared before session creation");
		discardPendingExit(tid);
		td.wasKilledByUser = false;
		td.sessionKilled = false;
		td.exitRequested = false;
		td.hadTurnResult = false;
		td.lastTurnFailed = false;
		td.ending = false;
		td.clearLastSessionStatus();
		td.turnWorkingTs = 0;
		td.compactionReminderInFlight = false;
		auto resumeSessionId = td.agentSessionId;
		// The shared directory and TMPDIR exist, and the agent cannot write yet.
		auto sharedBaseline = snapshotSharedTmp(launch.processLaunch.sandbox.sharedTmpPath);
		auto sharedTmpRun = sharedTmpRuns_.start(launch.processLaunch.sandbox.sharedTmpPath, tid,
			(int taskTid) {
				auto task = host_.getTask(taskTid);
				return task is null ? 0 : task.parentTid;
			});
		scope (failure) sharedTmpRuns_.finish(sharedTmpRun);
		auto session = taskAgent.createSession(tid, resumeSessionId,
			launch.processLaunch, launch.sessionConfig);
		return StartedTaskSession(session, taskAgent, launch, resumeSessionId,
			rebindable(sharedBaseline), sharedTmpRun);
	}

	private void installTaskSession(int tid, StartedTaskSession started)
	{
		auto td = requireTask(tid, "Task must exist before installing session");
		auto session = started.session;
		auto taskAgent = started.agent;
		auto launch = started.launch;
		auto resumeSessionId = started.resumeSessionId;
		if (auto binding = tid in liveHistoryBindings_)
		{
			auto previous = tid in sessions_;
			if (previous is null || (*binding).owner is *previous)
				liveHistoryBindings_.remove(tid);
		}
		sessions_[tid] = session;
		sharedTmpBaselines_[tid] = started.sharedBaseline;
		const incarnation = td.sessionIncarnation = ++nextIncarnation_;
		host_.openToolCalls(tid);
		void recordConfirmedNativeSession(TaskData* current, string sessionId)
		{
			if (current.agentSessionId.length > 0)
				enforce(current.agentSessionId == sessionId,
					"Resumed native session ID does not match the persisted task ID");
			else
			{
				current.agentSessionId = sessionId;
				host_.setAgentSessionId(tid, sessionId);
			}
		}

		session.onNativeSessionStarted = (string sessionId) {
			enforce(sessionId.length > 0,
				"Native session lifecycle callback returned an empty session ID");
			auto current = host_.getTask(tid);
			if (current is null)
				return;
			auto mapped = tid in sessions_;
			enforce(mapped !is null && *mapped is session,
				"Native session lifecycle callback does not own the mapped session");
			if (session.nativeSessionResumable || current.agentSessionId.length > 0)
				recordConfirmedNativeSession(current, sessionId);
			enforce(launch.processLaunch.nativeHistoryProfile.driver == taskAgent.driver,
				"Native session launch profile does not match the launch Agent");
			liveHistoryBindings_[tid] = LiveHistoryBinding(session, taskAgent,
				launch.processLaunch.nativeHistoryProfile, sessionId, resumeSessionId.length > 0);
			if (!host_.shuttingDown())
				host_.startJsonlWatch(tid);
		};

		if (auto codex = cast(CodexSession) session)
			codex.onLiveTurn = (string id) {
				auto current = host_.getTask(tid);
				if (current is null)
					return;
				auto mapped = tid in sessions_;
				enforce(mapped !is null && *mapped is session,
					"Live native turn callback does not own the mapped session");
				current.history.noteLiveNativeTurn(id);
			};

		if (taskAgent.lastMcpConfigPath.length > 0)
			td.launch.sandbox.tempFiles ~= taskAgent.lastMcpConfigPath;

		session.onOutput = (TranslatedEvent ev) {
			auto stored = tid in sessions_;
			if (stored is null || *stored !is session)
				return;
			// Copilot binds live history to its client-generated ID before it
			// confirms that the native session exists.
			if (session.nativeSessionResumable)
				if (auto task = host_.getTask(tid))
					if (task.agentSessionId.length == 0)
						if (auto binding = tid in liveHistoryBindings_)
							recordConfirmedNativeSession(task, binding.sessionId);
			if (host_.shuttingDown())
				return;
			if (host_.observeUsageEvent !is null)
				host_.observeUsageEvent(tid, ev.translated);
			host_.broadcastTask(tid, ev);

			auto current = host_.getTask(tid);
			if (current is null)
			{
				host_.stopJsonlWatch(tid);
				liveHistoryBindings_.remove(tid);
				endSessionToolCalls(tid, session);
				removeSession(tid);
				return;
			}

			if (!sessionEnding(tid) && isAssistantTurnWork(ev))
				assistantTurnWorkObserved(tid, current);

			if (!taskAgent.isTurnResult(ev.translated))
				return;

			current = host_.getTask(tid);
			if (current is null)
			{
				host_.stopJsonlWatch(tid);
				liveHistoryBindings_.remove(tid);
				endSessionToolCalls(tid, session);
				removeSession(tid);
				return;
			}

			current.hadTurnResult = true;
			host_.touchAndPersistLastActive(tid);
			current.compactionReminderInFlight = false;

			if (!host_.shuttingDown())
				host_.startJsonlWatch(tid);
			if (!host_.shuttingDown() && taskAgent.driver != AgentDriver.codex)
				host_.broadcastHistoryOperations(tid);

			current = host_.getTask(tid);
			if (current is null)
			{
				host_.stopJsonlWatch(tid);
				liveHistoryBindings_.remove(tid);
				endSessionToolCalls(tid, session);
				removeSession(tid);
				return;
			}

			auto turnText = taskAgent.extractResultText(ev.translated);
			current.lastTurnFailed = isErrorTurnResult(ev.translated);
			bool hasOnYield = taskHasOnYield(current);
			bool batchWaiting = host_.hasLiveBatchOwner(tid);
			bool awaited = batchWaiting && current.pendingContinuation is null && !hasOnYield;
			auto failureReason = current.lastTurnFailed
				? turnFailureReason(ev.translated, turnText) : null;
			bool failedYield = inYieldGateWindow(current) && current.lastTurnFailed && awaited;
			bool wasBusy = current.turns.busy;
			auto purpose = current.turns.turnResult(TurnResult(failureReason, failedYield, batchWaiting));
			if (wasBusy && current.turns.quiescent)
				host_.publishTaskSnapshot(tid);
			if (failedYield)
			{
				// Terminal cleanup fails unpresented Asks with the child-ended notice.
				// Presented questions get the turn failure reason first.
				if (host_.hasPendingChildQuestion(tid))
					host_.failPresentedChildQuestions(tid, failureReason);
				settleFailedOutcome(tid, failureReason, failedTurnSubject);
			}
			else if (current.lastTurnFailed && inYieldGateWindow(current))
			{
				applySessionFailure(current, failureReason, failedTurnSubject);
				host_.persistResultText(tid, current.resultText);
			}
			else if (current.lastTurnFailed)
				current.resultText = turnText;
			else final switch (purpose)
			{
			case TurnPurpose.aside:
				break;
			case TurnPurpose.gate:
				current.resultText = appendYieldNote(current.resultText, turnText);
				host_.persistResultText(tid, current.resultText);
				break;
			case TurnPurpose.mainWork:
				current.resultText = turnText;
				if (current.turns.yielded)
					host_.persistResultText(tid, current.resultText);
				break;
			}

			// A pending claim settles with this result.
			if (current.turns.busy)
			{
				host_.publishTaskSnapshot(tid);
				return;
			}
			settleIdle(tid);
		};

		session.onReaped = {
			auto task = host_.getTask(tid);
			if (task !is null && task.ending && sessionForTask(tid) is session)
				host_.publishTaskSnapshot(tid);
		};
		session.onEnding = (EndingCause cause, string reason) {
			auto stored = tid in sessions_;
			if (stored is null || *stored !is session)
				return;
			auto current = host_.getTask(tid);
			if (current is null)
				return;
			current.ending = true;
			infof("Session ending: tid=%d: %s", tid, reason);
			final switch (cause)
			{
			case EndingCause.requested:
				assert(current.processQueue.deadPending);
				break;
			case EndingCause.lost:
				if (!current.processQueue.deadPending)
					current.processQueue.requeueWakesAfterTransportLoss(current.sessionIncarnation);
				break;
			case EndingCause.startupFailed:
				if (!current.processQueue.mergePendingDeadIntent(current.sessionIncarnation,
					TaskProcessQueue.DeadIntent(EndMode.cancelTurn)))
					requestDead(tid, null, EndMode.cancelTurn, intentional: false).ignoreResult();
				break;
			case EndingCause.exited:
				if (!current.processQueue.deadPending)
					requestDead(tid, null, EndMode.cancelTurn, intentional: false).ignoreResult();
				break;
			}
			if (cause != EndingCause.requested && !current.wasKilledByUser)
				endSessionToolCalls(tid, session);
			host_.publishTaskSnapshot(tid);
		};

		session.onToolCallsAbandoned = () {
			auto stored = tid in sessions_;
			if (stored !is null && *stored is session)
				host_.abandonToolCalls(tid);
		};

		string lastStderr;

		bool showProcessText(string line)
		{
			auto stored = tid in sessions_;
			if (stored is null || *stored !is session || host_.shuttingDown())
				return false;
			ProcessStderrEvent ev;
			ev.text = line;
			host_.broadcastTask(tid, TranslatedEvent(toJson(ev), null));
			return true;
		}

		session.onStderr = (string line) {
			if (showProcessText(line))
				lastStderr = line;
		};

		void publishSessionHistoryOperations()
		{
			auto stored = tid in sessions_;
			if (stored !is null && *stored is session && !host_.shuttingDown())
				host_.broadcastHistoryOperations(tid);
		}

		if (auto codex = cast(CodexSession) session)
		{
			codex.onRevertAvailabilityChanged = &publishSessionHistoryOperations;
			codex.onSharedKill = () => codexOwnerKilled(tid, session);
			codex.onStartupWait = (string line) { showProcessText(line); };
			if (resumeSessionId.length > 0)
				publishSessionHistoryOperations();
		}
		if (auto claude = cast(ClaudeCodeSession) session)
		{
			if (host_.usageSessionStarted !is null)
				host_.usageSessionStarted(tid, claude, launch.processLaunch.nativeHistoryProfile.root,
					td.agentName);
			claude.onToolPermissionRequest = (PermissionPrompt prompt,
				PermissionEscalation escalation) =>
				host_.decideToolPermission(tid, prompt, escalation);
			claude.onPreToolUse = (ToolPermissionRequest req) =>
				host_.decidePreToolUse(tid, req.toolName, req.input);
			claude.onToolPermissionRequestWithdrawn = (string toolUseId) =>
				host_.withdrawToolPermissionPrompt(tid, toolUseId);
			claude.onRewindAvailabilityChanged = &publishSessionHistoryOperations;
			claude.onTranscriptRows = (const(string)[] rows) {
				auto stored = tid in sessions_;
				if (stored is null || *stored !is session)
					return;
				if (host_.shuttingDown())
					return;
				host_.ingestTranscriptRows(tid, rows);
			};
		}

		auto sharedTmpRun = started.sharedTmpRun;
		session.onExit = (int exitCode) {
			sharedTmpRuns_.markExited(sharedTmpRun);
			bool diskExitPending;
			scope (exit)
				if (!diskExitPending)
					sharedTmpRuns_.finish(sharedTmpRun);
			auto stored = tid in sessions_;
			if (stored is null || *stored !is session)
				return;
			scope (exit)
				if (tid !in sessions_)
					sharedTmpBaselines_.remove(tid);
			if (auto binding = tid in liveHistoryBindings_)
				enforce((*binding).owner is session,
					"Exiting session does not own its live history binding");
			auto current = host_.getTask(tid);
			if (current !is null)
			{
				if (current.turns.detach())
				{
					host_.touchAndPersistLastActive(tid);
					if (current.turns.quiescent)
						host_.publishTaskSnapshot(tid);
				}
				current.turnWorkingTs = 0;
				current.compactionReminderInFlight = false;
				current.ending = false;
			}
			bool shuttingDown = host_.shuttingDown();
			if (shuttingDown || current is null)
			{
				host_.stopJsonlWatch(tid);
				liveHistoryBindings_.remove(tid);
				removeSession(tid);
				if (current !is null)
				{
					cleanupTaskLaunch(current);
					current.launch = ProcessLaunch.init;
					current.unsandboxedCommandExecution = UnsandboxedCommandExecution.no;
					settleProcessExit(tid, current);
				}
				return;
			}

			bool killed = current.sessionKilled;
			bool explicitExit = killed || current.exitRequested || current.undoStopInProgress;
			auto execFailure = session.execFailure;
			auto startupFailure = session.startupFailure;
			endSessionToolCalls(tid, session);

			bool failedStartup = (!execFailure.isNull || startupFailure.length > 0) && !explicitExit;

			tracef("onExit: tid=%d exitCode=%d status=%s",
				tid, exitCode, currentStatusForLog(tid));

			ProcessExitEvent ev;
			ev.code = exitCode;

			auto onYieldDef = currentOnYieldDef(current);
			bool hasOnYield = onYieldDef !is null;
			bool userEnd = current.processQueue.deadIntentFor(current.sessionIncarnation).userEnd;
			auto cleanExit = !killed && !failedStartup && current.status != TaskStatus.failed
				&& (exitCode == 0 || (!userEnd && (current.pendingContinuation !is null || hasOnYield)))
				&& !current.undoStopInProgress;
			if (cleanExit && (current.pendingContinuation !is null || hasOnYield))
				ev.is_continuation = true;
			if (!ev.is_continuation && host_.hasPendingChildQuestion(tid))
				ev.is_continuation = true;

			host_.broadcastTask(tid, TranslatedEvent(toJson(ev), null));

			current = host_.getTask(tid);
			if (current is null)
			{
				host_.stopJsonlWatch(tid);
				liveHistoryBindings_.remove(tid);
				removeSession(tid);
				return;
			}

			if (exitCode != 0 && current.status != TaskStatus.completed
				&& current.status != TaskStatus.failed)
				current.error = lastStderr;
			if (HistoryAccess.driverServingHistory(taskAgent) is null)
			{
				scope(failure)
				{
					host_.stopJsonlWatch(tid);
					liveHistoryBindings_.remove(tid);
					removeSession(tid);
				}
				auto historyResolution = host_.ensureHistoryLoadedForExit(tid);
				host_.finalReconcileJsonlIfPresent(tid, historyResolution);
			}
			host_.stopJsonlWatch(tid);
			repairInterruptedContinuationOnExit(tid, current, cleanExit);
			liveHistoryBindings_.remove(tid);
			removeSession(tid);
			current = host_.getTask(tid);
			if (current is null)
				return;
			auto memoryKill = session.memoryKill;
			bool memoryInterrupted = !explicitExit && !memoryKill.isNull
				&& current.agentSessionId.length > 0
				&& (current.agentSessionId == resumeSessionId || session.nativeSessionResumable)
				&& (current.status == TaskStatus.active || current.status == TaskStatus.waiting
					|| current.status == TaskStatus.alive);
			// A handshake interrupted by an attributed kill can report a
			// startup error even though the task has a resumable session.
			bool reportStartupFailure = failedStartup && !memoryInterrupted;
			bool memoryResume = memoryInterrupted && current.memoryKillResumes < maxMemoryKillResumes;
			MemoryKillNotice notice;
			if (memoryInterrupted)
			{
				auto scopeConfig = current.launch.sandbox.memoryScope;
				auto max = scopeConfig.get.limits.max;
				notice = MemoryKillNotice(memoryKill.get, max.isNull ? null : max.get.toDisplay(),
					current.memoryKillResumes + 1);
			}
			cleanupTaskLaunch(current);
			current.launch = ProcessLaunch.init;
			current.unsandboxedCommandExecution = UnsandboxedCommandExecution.no;

			host_.cancelExitBackgroundWork(tid);

			bool plannedContinuation = explicitExit && cleanExit
				&& (current.pendingContinuation !is null || hasOnYield);
			host_.failSessionQuestionsOnExit(tid, plannedContinuation || memoryResume);

			// A Codex revert settles and reloads its own history, even
			// if the app-server exits before the request callback runs.
			bool revertOwnsHistory = cast(CodexSession) session !is null
				&& (current.undoStopInProgress || current.nativeUndoState == NativeUndoState.inFlight);
			if (reportStartupFailure)
				resetFailedStartupHistory(tid);
			else if (!revertOwnsHistory && !current.undoStopInProgress)
			{
				if (!host_.resetHistoryWatermarkAfterExit(tid))
					host_.emitTaskReload(tid);
			}

			current = host_.getTask(tid);
			if (current is null)
				return;

			current.clearSubmissionCorrelationState();

			bool intentionalExit = !failedStartup && explicitExit;
			settleProcessExit(tid, current);

			if (reportStartupFailure)
			{
				if (!execFailure.isNull)
					finalizeLaunchFailure(tid, execFailureMessage(execFailure.get),
						"Failed to resume session", buildExecFailureBody(tid, execFailure.get));
				else
					finalizeLaunchFailure(tid, startupFailure,
						"Agent startup failed", markdownLiteral(startupFailure), session.startupFailureReport);
				return;
			}

			if (current.undoStopInProgress)
			{
				current.undoStopInProgress = false;
				if (cast(CodexSession) session !is null)
					current.applyCodexUndoStopStatus = () {
						applyStoppedTaskStatus(tid, requireTask(tid, "Stopped undo task must exist"),
							exitCode, host_.applyTaskTransition);
					};
				return;
			}

			if (!intentionalExit && !exitKeepsStatus(current.status))
			{
				if (memoryResume)
				{
					current.error = null;
					++current.memoryKillResumes;
					resumeInterruptedTask(tid, Interruption(Nullable!MemoryKillNotice(notice)));
					return;
				}
				if (memoryInterrupted)
					current.error = memoryKillLimitError(notice);
				applyUnexpectedExit(current);
				host_.transitionTaskFrom(tid,
					[TaskStatus.pending, TaskStatus.active, TaskStatus.alive,
						TaskStatus.waiting], TaskStatus.failed,
					TaskNotificationChange.preserve);
				host_.recordChildTerminal(tid);
				if (memoryInterrupted)
					host_.appendTaskDiagnostic(tid, "Agent killed for memory", current.error);
				return;
			}

			if (cleanExit && current.pendingContinuation !is null)
			{
				host_.spawnContinuation(tid);
				return;
			}

			if (hasOnYield && cleanExit)
			{
				infof("on_yield: tid=%d type=%s → %s",
					tid, current.taskType, onYieldDef.on_yield.task_type);
				host_.spawnOnYieldContinuation(tid);
				return;
			}

			bool consumerWaiting = host_.hasLiveBatchOwner(tid);
			if (cleanExit && consumerWaiting && !current.lastTurnFailed)
			{
				beginYieldWindow(current);
				auto finding = checkYieldGates(current.naggedYieldGates,
					tid, host_.checkOutputGate, host_.checkWorktreeBranchGate);
				if (shouldRetryYieldGate(current.naggedYieldGates, finding))
				{
					refuseYield(tid, finding);
					return;
				}
				if (shouldEvaluateDiskCleanup(current.naggedYieldGates))
				{
					auto token = ++nextDiskGateToken_;
					pendingDiskExits_[tid] = PendingDiskExit(token,
						current.history.generation, current.status, exitCode, sharedTmpRun);
					diskExitPending = true;
					try
					{
						auto threshold = host_.currentConfig().disk_cleanup_threshold_bytes;
						auto taskDir = host_.taskDir(current);
						auto sharedTmpPath = host_.resolveSharedTmpPath(tid);
						auto isolateFilesystem = launch.processLaunch.sandbox.isolate_filesystem;
						auto temporaryDir = taskTmpAgentPath(sharedTmpPath, tid, isolateFilesystem);
						auto sharedTmpDir = isolateFilesystem ? "/tmp" : sharedTmpPath;
						auto hostTemporaryDir = taskTmpHostPath(sharedTmpPath, tid);
						auto evaluationPromise = host_.evaluateDiskUsage(tid);
						evaluationPromise.then((DiskEvaluation evaluation) {
							auto pending = tid in pendingDiskExits_;
							if (pending is null || pending.token != token)
								return;
							auto exit = *pending;
							auto sharedTmpExclusivity = sharedTmpRuns_.finish(exit.sharedTmpRun);
							pendingDiskExits_.remove(tid);
							if (!exitStillAwaited(tid, exit))
							{
								tracef("Discarding stale disk evaluation for tid=%d token=%s", tid, token);
								return;
							}
							auto task = host_.getTask(tid);
							auto finding = checkDiskCleanupGate(evaluation, threshold,
								taskDir, temporaryDir, sharedTmpDir, hostTemporaryDir, sharedTmpExclusivity);
							if (shouldRetryYieldGate(task.naggedYieldGates, finding))
							{
								refuseYield(tid, finding);
							}
							else
							{
								finishTaskExit(tid, exitCode);
							}
						}, (Exception e) {
							auto pending = tid in pendingDiskExits_;
							if (pending is null || pending.token != token)
								return;
							auto exit = *pending;
							discardPendingExit(tid);
							if (!exitStillAwaited(tid, exit))
							{
								tracef("Discarding stale disk evaluation for tid=%d token=%s", tid, token);
								return;
							}
							failDiskGateEvaluation(tid, e);
						}).except(&failFast).ignoreResult();
					}
					catch (Exception e)
					{
						discardPendingExit(tid);
						failDiskGateEvaluation(tid, e);
					}
					return;
				}
			}
			finishTaskExit(tid, exitCode);
		};

		td.error = null;
		if (td.status == TaskStatus.pending)
			host_.transitionTask(tid, TaskStatus.pending, TaskStatus.active,
				TaskNotificationChange.preserve);
		else
			host_.publishTaskSnapshot(tid);
	}

	// A follow-up reactivates the task before its turn. Exit preserves settled status.
	private static bool exitKeepsStatus(TaskStatus status)
	{
		return status == TaskStatus.completed || status == TaskStatus.failed;
	}

	/// An ordinary stop and a failed Codex busy undo use the same exit status.
	private bool applyStoppedTaskStatus(int tid, TaskData* task, int exitCode,
		void delegate(int, TaskStatus[], TaskStatus, TaskNotificationChange) transition)
	{
		if (exitKeepsStatus(task.status))
			return true;
		auto targetStatus = exitCode == 0 && !task.lastTurnFailed
			? TaskStatus.completed : TaskStatus.failed;
		if (exitCode != 0 && !task.wasKilledByUser && inYieldGateWindow(task))
			applyUnexpectedExit(task);
		if (targetStatus == TaskStatus.completed)
			host_.persistResultText(tid, task.resultText);
		transition(tid,
			[TaskStatus.pending, TaskStatus.active, TaskStatus.alive, TaskStatus.waiting],
			targetStatus, TaskNotificationChange.preserve);
		return false;
	}

	/// A user may correct a refused override before asking the queue to launch.
	void preflightRetryableTaskLaunch(int tid)
	{
		auto task = requireTask(tid, "Task must exist before checking a user launch");
		if (task.overrides == TaskOverrides.init || sessionForTask(tid) !is null)
			return;

		try
		{
			auto typeDef = inheritedTaskTypeDef(task);
			auto inherited = typeDef is null ? TaskTypeDef.init : *typeDef;
			inherited.name = task.taskType;
			auto types = host_.taskTypeCatalog.getTaskTypesForProject(task.projectPath);
			auto entries = host_.taskTypeCatalog.getEntryPointsForProject(task.projectPath);
			resolveCheckedTaskSandboxPolicy(*host_.currentConfig(), task, inherited, task.overrides,
				types.isInteractive(entries, task.taskType), host_.agentForTask(tid).supportsDeveloperPrompt);
		}
		catch (PrivilegedTaskOverrideRefusal e)
			throw e;
		catch (Exception)
		{
			// The actual launch owns ordinary setup failures and their diagnostics.
		}
	}

	private void settleProcessExit(int tid, TaskData* task)
	{
		if (auto promise = task.killPromise)
		{
			task.killPromise = null;
			promise.fulfill(ProcessState.Dead);
		}
		else
			assert(task.processQueue.deadPending);
	}

	private void resetFailedStartupHistory(int tid)
	{
		auto reloadEmitted = host_.resetHistoryWatermarkOnly(tid);
		host_.unsubscribeTaskHistorySubscribers(tid);
		if (!reloadEmitted)
			host_.emitTaskReload(tid);
	}

	private Promise!ProcessState transitionToAlive(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return reject!ProcessState(new Exception("Task not found"));
		if (td.processQueue.deadPending)
			return resolve(ProcessState.Alive);
		if (host_.shuttingDown())
			return reject!ProcessState(new Exception("Shutting down"));
		if (tid in forkSourceOperations_)
			return reject!ProcessState(new Exception(
				"Codex fork source operation is in progress"));

		StartedTaskSession started;
		try
			started = startTaskSession(tid);
		catch (Exception e)
		{
			resetFailedStartupHistory(tid);
			finalizeLaunchFailure(tid, e.msg,
				"Failed to resume session", buildLaunchFailureBody(e));
			return reject!ProcessState(e);
		}
		installTaskSession(tid, started);
		return resolve(ProcessState.Alive);
	}

	Promise!ProcessState delegate(ProcessState) makeProcessQueueSF(int tid)
	{
		return (ProcessState goal) => processTransition(tid, goal).then((ProcessState state) => state, delegate ProcessState(Exception e) {
			throw new TaskWakeFailed(e);
		});
	}

	private Promise!ProcessState processTransition(int tid, ProcessState goal)
	{
		if (goal == ProcessState.Alive)
		{
			try
				return transitionToAlive(tid);
			catch (Exception e)
			{
				// StateQueue.onComplete can lose synchronous throws from the next transition.
				onNextTick(socketManager, { throw e; });
				return new Promise!ProcessState;
			}
		}

		// A session whose process has ended is gone only once its exit has
		// been handled: what waits for Dead may open the task's thread anew.
		auto session = sessionForTask(tid);
		if (session is null)
			return resolve(ProcessState.Dead);

		auto td = requireTask(tid, "Mapped session must have a task");
		auto exited = td.killPromise = new Promise!ProcessState;
		auto intent = td.processQueue.deadIntentFor(td.sessionIncarnation);
		if (intent.mode == EndMode.terminate || (!td.wasKilledByUser && !session.inputClosed))
			endSession(tid, session, intent.mode);
		return exited;
	}

	void resumeInFlightTasks()
	{
		int[] toResume;
		foreach (tid; host_.snapshotTaskIds())
		{
			auto td = host_.getTask(tid);
			if (td is null)
				continue;
			// The completed transition settles mailbox questions, so preserve
			// startup recovery for singletons with restored work.
			if (td.status == TaskStatus.alive && host_.isSingletonTask(td)
				&& !host_.hasRestoredWork(tid))
				host_.transitionTask(tid, TaskStatus.alive, TaskStatus.completed,
					TaskNotificationChange.preserve);
			else if (td.status == TaskStatus.alive || td.status == TaskStatus.active
				|| td.status == TaskStatus.waiting)
				toResume ~= tid;
		}

		if (toResume.length == 0)
			return;

		infof("Resuming %d in-flight task(s) after restart", toResume.length);

		foreach (i, tid; toResume)
		{
			auto td = host_.getTask(tid);
			if (td is null)
				continue;

			auto status = td.status;
			infof("Resuming session %d/%d (tid=%d, agent=%s, status=%s)",
				i + 1, toResume.length, tid, td.agentName, status);

			resumeInterruptedTask(tid, Interruption.init);
		}
	}

	private void resumeInterruptedTask(int tid, Interruption interruption)
	{
		auto status = requireTask(tid, "Interrupted task must exist").status;
		// Active tasks can owe restored results after another event released
		// their carrier. Capture restored work before waking the task.
		bool restoredWork = (status == TaskStatus.active || status == TaskStatus.waiting)
			&& host_.hasRestoredWork(tid);
		if (status == TaskStatus.active || (status == TaskStatus.waiting && !restoredWork))
			resumeActiveTask(tid, !restoredWork, interruption);
		else if (interruption.memoryKill.isNull)
			resumeTask(tid).ignoreResult();
		else
		{
			auto notice = interruption.memoryKill.get;
			wakeInterruptedSession(tid, interruption, target => resolve()).then(() {
				host_.appendTaskDiagnostic(tid, "Agent killed for memory",
					notice.reason() ~ "; resumed automatically (" ~ notice.attempt.to!string
					~ " of " ~ maxMemoryKillResumes.to!string ~ ")");
				host_.pump(tid);
			}).ignoreResult();
		}
	}

	Promise!void resumeTask(int tid)
	{
		return wakeSession(tid, (AgentSession target) => resolve());
	}

	private Promise!void wakeInterruptedSession(int tid, Interruption interruption, TaskWakeWrite write)
	{
		return wakeSession(tid, (AgentSession target) {
			if (!interruption.memoryKill.isNull)
				host_.unparkMailbox(tid);
			return write(target);
		});
	}

	void resumeActiveTask(int tid, bool retryToolCall, Interruption interruption = Interruption.init)
	{
		auto task = requireTask(tid, "Restart nudge requires a live task");
		auto claim = claimTurn(tid, task.turns.yielded ? TurnPurpose.gate : TurnPurpose.mainWork);
		submitThroughWake((int wakeTid, TaskWakeWrite write) => wakeInterruptedSession(wakeTid, interruption, write),
			tid, target => interruption.memoryKill.isNull
				? host_.sendSystemRestartNudge(tid, target, claim, retryToolCall)
				: host_.sendMemoryKillResume(tid, target, claim, interruption.memoryKill.get))
			.then((SubmissionOutcome outcome) {
				if (cast(TaskWakeFailed) outcome.rejection)
					settleRecoveryWakeFailure(tid);
				settleClaim(tid, claim, outcome);
			}).except(&failFast).ignoreResult();
	}

	TurnClaim claimTurn(int tid, TurnPurpose purpose)
	{
		auto task = requireTask(tid, "Turn claim requires a live task");
		bool wasIdle = task.turns.quiescent;
		auto claim = task.turns.claim(purpose);
		if (wasIdle)
			host_.publishTaskSnapshot(tid);
		return claim;
	}

	void settleClaim(int tid, TurnClaim claim, SubmissionOutcome outcome)
	{
		if (claim.accepted)
		{
			assert(outcome.rejection is null);
			return;
		}
		auto task = host_.getTask(tid);
		if (task is null || !task.turns.release(claim))
			return;
		host_.publishTaskSnapshot(tid);
		settleIdle(tid);
	}

	private void settleIdle(int tid)
	{
		auto current = requireTask(tid, "Idle settlement requires a live task");
		assert(current.turns.quiescent);
		if (host_.shuttingDown() || sessionEnding(tid) || host_.pump(tid))
			return;
		auto owed = current.turns.takeResult();
		auto result = owed.get(TurnResult(failedTurnSubject, false, host_.hasLiveBatchOwner(tid)));

		auto session = sessionForTask(tid);
		if (session is null)
			return;
		void closeSettledSession()
		{
			requestDead(tid, userEnd: current.turns.endRequested).ignoreResult();
		}
		if (owed.isNull && exitKeepsStatus(current.status))
		{
			closeSettledSession();
			host_.publishTaskSnapshot(tid);
			return;
		}

		bool hasOnYield = taskHasOnYield(current);
		bool awaited = result.batchWaiting && current.pendingContinuation is null && !hasOnYield;

		// The agent ended its turn with work still running in the
		// background. Either it waits for that work (it starts a turn of
		// its own when the work reports) or it forgot about it, and only
		// the agent can tell: ask it, once per piece of work. An agent
		// that ends its turn again with nothing new running is waiting.
		// Only an accepted continuation (which ends this session whatever
		// it left running) and a failed turn are final regardless.
		auto running = session.backgroundWork;
		if (running.length > 0 && current.pendingContinuation is null
			&& !current.lastTurnFailed)
		{
			if (current.turns.remindBackgroundWork(running))
			{
				host_.sendBackgroundWorkReminder(tid, session, running);
				host_.publishTaskSnapshot(tid);
			}
			else if (current.status == TaskStatus.waiting)
				host_.publishTaskSnapshot(tid);
			else
				host_.transitionTaskFrom(tid,
					[TaskStatus.active, TaskStatus.alive], TaskStatus.waiting,
					TaskNotificationChange.preserve);
			return;
		}

		bool consumerWaiting = result.batchWaiting
			|| current.pendingContinuation !is null || hasOnYield;
		bool completesOnIdle = !consumerWaiting && current.relationType == "subtask"
			&& !host_.shuttingDown();
		// An accepted continuation owns the turn result and any owed question.
		if (!result.failedYield && current.lastTurnFailed && current.pendingContinuation is null
			&& (consumerWaiting || completesOnIdle) && host_.hasPendingChildQuestion(tid))
			host_.failPresentedChildQuestions(tid, result.failureReason);

		bool canRemind = !current.lastTurnFailed && current.pendingContinuation is null
			&& (completesOnIdle || consumerWaiting || current.turns.endRequested);
		if (canRemind && host_.sendPendingChildAnswerReminder(tid, session))
		{
			host_.publishTaskSnapshot(tid);
			return;
		}
		if (consumerWaiting)
		{
			if (awaited && current.lastTurnFailed && !result.failedYield)
				settleFailedOutcome(tid, result.failureReason, failedTurnSubject);
			else if (awaited && !current.lastTurnFailed)
				beginYieldWindow(current);
			// Terminal cleanup can claim a mailbox delivery during settlement.
			if (current.turns.quiescent)
				closeSettledSession();
		}
		else if (host_.shuttingDown()) return;
		else if (completesOnIdle)
		{
			// A settled child keeps its completed status after a follow-up.
			completeIdleSubtask(current);
			closeSettledSession();
		}
		else if (current.turns.endRequested)
			// Unit D inserts the pre-yield gates for tasks that do not end on yield here.
			endTask(tid);
		else if (!owed.isNull)
		{
			host_.onTaskTurnCompletedAlive(tid);
			return;
		}

		host_.publishTaskSnapshot(tid);
	}

	void linkWorktreeFiles(const TaskData* td)
	{
		linkCheckoutFiles(td.repoPath, host_.worktreePath(td), worktreeLinks(td));
	}

private:
	/// The `worktree_links` of the task's workspace, rendered for its
	/// project. A workspace no longer in the configuration has none.
	string[] worktreeLinks(const TaskData* td)
	{
		import std.algorithm : filter, map;
		import std.array : array;
		import cydo.domain.task_types.definition : substituteVars;

		foreach (ref ws; host_.currentConfig().workspaces)
			if (ws.name == td.workspace)
				return ws.worktree_links
					.map!(link => substituteVars(link, [
						"workspace": ws.name,
						"workspace_root": ws.root,
						"project_path": td.projectPath,
						"repo_path": td.repoPath,
					]))
					.filter!(link => link.length > 0)
					.array;
		return null;
	}

	/// The agent of task `tid` is working on a turn.
	private void assistantTurnWorkObserved(int tid, TaskData* current)
	{
		bool processingChanged = current.turns.observeTurn();
		if (processingChanged)
		{
			host_.touchAndPersistLastActive(tid);
		}
		// A turn can start without CyDo having just sent anything: the
		// agent wakes for its background work, or takes a message that
		// was queued behind the turn that just ended.
		if (current.status == TaskStatus.waiting
			|| current.status == TaskStatus.alive)
			host_.transitionTaskFrom(tid,
				[TaskStatus.waiting, TaskStatus.alive], TaskStatus.active,
				TaskNotificationChange.preserve);
		else if (processingChanged)
			host_.publishTaskSnapshot(tid);
	}

	void failFast(Exception e)
	{
		onNextTick(socketManager, { throw e; });
	}

	void settleRecoveryWakeFailure(int tid)
	{
		auto current = requireTask(tid, "Recovered delivery attempt rejected after its task disappeared");
		if (current.status == TaskStatus.active || current.status == TaskStatus.alive)
			host_.transitionTaskFrom(tid,
				[TaskStatus.active, TaskStatus.alive], TaskStatus.waiting,
				TaskNotificationChange.preserve);
		assert(current.status == TaskStatus.waiting
			|| current.status == TaskStatus.failed,
			"Recovered delivery rejection escaped its process owner state");
	}

	TaskData* requireTask(int tid, string message)
	{
		auto td = host_.getTask(tid);
		assert(td !is null, message);
		return td;
	}

	private TaskTypeDef* inheritedTaskTypeDef(const TaskData* td)
	{
		return host_.taskTypeCatalog.getTaskTypesForProject(td.projectPath)
			.byName(td.taskType);
	}

public:
	TaskTypeDef currentTaskTypeDef(const TaskData* td)
	{
		auto inherited = inheritedTaskTypeDef(td);
		return applyTaskOverrides(inherited is null ? TaskTypeDef.init : *inherited, td.overrides);
	}

	ModelSpec resolveTaskModel(const TaskData* td)
	{
		return resolveTaskModel(td, td.overrides);
	}

	ModelSpec resolveTaskModel(const TaskData* td, const TaskOverrides overrides)
	{
		auto inherited = inheritedTaskTypeDef(td);
		return resolveTaskModel(td, host_.agentForTask(td.tid),
			inherited is null ? TaskTypeDef.init : *inherited, overrides);
	}

	package(cydo) static ModelSpec resolveTaskModel(const TaskData* td, Agent agent, TaskTypeDef def, const TaskOverrides overrides)
	{
		auto modelClass = overrides.model_class.isNull
			? resolveModelClass(def.model_class, td.workspace, td.agentName)
			: overrides.model_class.get;
		auto spec = agent.resolveModelSpec(modelClass);
		if (!overrides.effort.isNull)
			spec.effort = overrides.effort.get;
		enforce(spec.effort.length == 0 || driverSupportsEffort(agent.driver),
			"Agent '" ~ td.agentName ~ "' does not support model effort. Clear the effort setting.");
		return spec;
	}

	bool taskReadOnly(const TaskData* td)
	{
		auto typeDef = inheritedTaskTypeDef(td);
		return effectiveReadOnly(typeDef is null ? TaskTypeDef.init : *typeDef, td.overrides);
	}

	bool forkDestinationReadOnly(const TaskData* source)
	{
		auto typeDef = inheritedTaskTypeDef(source);
		auto inherited = typeDef is null ? TaskTypeDef.init : *typeDef;
		// A history fork inherits the source worktree without owning it.
		validateTaskReadOnly(inherited.read_only, source.overrides.read_only, source.hasWorktree, false);
		return effectiveReadOnly(inherited, source.overrides);
	}

	ConfiguredNativeHistoryContext taskNativeHistoryContext(const TaskData* td)
	{
		auto typeDef = inheritedTaskTypeDef(td);
		auto mount = resolveTaskMountPolicy(typeDef is null ? TaskTypeDef.init : *typeDef, td.overrides, td.hasWorktree, td.ownsWorktree);
		return ConfiguredNativeHistoryContext(td.agentName, td.workspace, td.repoPath,
			mount.readOnly, mount.isolation);
	}

	ConfiguredNativeHistoryContext forkDestinationHistoryContext(const TaskData* source)
	{
		auto readOnly = forkDestinationReadOnly(source);
		return ConfiguredNativeHistoryContext(source.agentName, source.workspace, source.repoPath,
			readOnly, TaskIsolationOverrides(source.overrides));
	}

private:
	TaskTypeDef* currentOnYieldDef(const TaskData* td)
	{
		if (td.pendingContinuation !is null)
			return null;
		auto typeDef = inheritedTaskTypeDef(td);
		if (typeDef is null || typeDef.on_yield.task_type.length == 0)
			return null;
		return typeDef;
	}

	bool taskHasOnYield(const TaskData* td)
	{
		return currentOnYieldDef(td) !is null;
	}

	private void repairInterruptedContinuationOnExit(int tid, TaskData* current,
		bool cleanExit)
	{
		auto pc = current.pendingContinuation;
		if (!cleanExit || pc is null || pc.resultText.length == 0)
			return;

		// Must run while the live binding still exists (before it is removed
		// below): the repair needs the exact agent/profile/cwd this session
		// was launched with, not a freshly re-resolved one.
		auto binding = tid in liveHistoryBindings_;
		if (binding is null || (*binding).sessionId.length == 0)
			return;
		// A driver-served history is not a file of CyDo's to correct; such an
		// agent is told at the continuation (AbortedToolCallCorrection).
		if (HistoryAccess.driverServingHistory((*binding).agent) !is null)
			return;

		string toolName;
		final switch (pc.kind)
		{
		case PendingContinuation.Kind.switchMode:
			toolName = "mcp__cydo__SwitchMode";
			break;
		case PendingContinuation.Kind.handoff:
			toolName = "mcp__cydo__Handoff";
			break;
		}

		repairInterruptedToolCallFile(
			(*binding).agent.historyPath((*binding).sessionId, (*binding).profile),
			&(*binding).agent.repairInterruptedToolCall, toolName, pc.resultText);
	}

	void cleanupTaskLaunch(TaskData* td)
	{
		import cydo.runtime.launch.sandbox : cleanup;

		cleanup(td.launch.sandbox);
	}

	string currentStatusForLog(int tid)
	{
		auto td = host_.getTask(tid);
		return td is null ? "(gone)" : td.status;
	}

	private void finalizeLaunchFailure(int tid, string message, string subject, string body,
		TranslatedEvent report = TranslatedEvent.init)
	{
		auto td = requireTask(tid, "Task must exist when launch fails");
		td.error = failureNote(message, subject);
		applySessionFailure(td, message, subject);
		if (td.status == TaskStatus.failed)
		{
			host_.persistResultText(tid, td.resultText);
			host_.publishTaskSnapshot(tid);
		}
		else
			host_.transitionTaskFrom(tid,
				[TaskStatus.pending, TaskStatus.active, TaskStatus.alive,
					TaskStatus.waiting, TaskStatus.completed], TaskStatus.failed,
				TaskNotificationChange.preserve);
		if (report.translated.length > 0)
			host_.broadcastTask(tid, report);
		else
			publishLaunchFailure(tid, subject, body);
		host_.recordChildTerminal(tid);
	}

	private void publishLaunchFailure(int tid, string subject, string body)
	{
		host_.appendTaskDiagnostic(tid, subject, body);
	}

	private static string buildLaunchFailureBody(Exception e)
	{
		return "Failed to resume session.\n\n```\n"
			~ e.classinfo.name ~ ": " ~ e.msg ~ "\n```";
	}

	private static string execFailureMessage(ExecFailure failure)
	{
		return "Failed to execute `" ~ failure.executable ~ "`: "
			~ execErrorDescription(failure.errorNumber);
	}

	private static string execErrorDescription(int errorNumber)
	{
		import core.stdc.string : strerror;
		import std.string : fromStringz;

		return strerror(errorNumber).fromStringz.idup;
	}

	private string buildExecFailureBody(int tid, ExecFailure failure)
	{
		import core.stdc.errno : ENOENT;
		import std.algorithm : canFind;
		import std.string : toUpper;

		auto td = requireTask(tid, "Task must exist while rendering launch failure");
		auto ta = host_.tryAgentForTask(tid);
		auto driverName = ta is null ? td.agentName : to!string(ta.driver);
		auto binEnvVar = "CYDO_" ~ driverName.toUpper ~ "_BIN";
		auto pathAdvice = " the `" ~ binEnvVar
			~ "` environment variable to its absolute path, then click **Resume** again.";

		if (failure.errorNumber != ENOENT)
			return "The **`" ~ td.agentName ~ "`** CLI (`" ~ failure.executable
				~ "`) could not be executed: " ~ execErrorDescription(failure.errorNumber)
				~ " (`" ~ execErrnoName(failure.errorNumber) ~ "`).\n\n"
				~ "Set" ~ pathAdvice;

		string installHint = "the appropriate package for your agent";
		if (ta !is null)
			final switch (ta.driver)
			{
			case AgentDriver.claude:
				installHint = "`npm install -g @anthropic-ai/claude-code`";
				break;
			case AgentDriver.codex:
				installHint = "`npm install -g @openai/codex`";
				break;
			case AgentDriver.copilot:
				break;
			}
		auto location = failure.executable.canFind('/') ? "" : " on `PATH`";
		return "The **`" ~ failure.executable ~ "`** CLI was not found" ~ location ~ ".\n\n"
			~ "Install it (e.g. via " ~ installHint ~ ") or set" ~ pathAdvice;
	}
}

private string execErrnoName(int errorNumber)
{
	import core.stdc.errno;

	switch (errorNumber)
	{
		case E2BIG: return "E2BIG";
		case EACCES: return "EACCES";
		case EFAULT: return "EFAULT";
		case EINVAL: return "EINVAL";
		case EIO: return "EIO";
		case EISDIR: return "EISDIR";
		version (linux) case ELIBBAD: return "ELIBBAD";
		case ELOOP: return "ELOOP";
		case EMFILE: return "EMFILE";
		case ENAMETOOLONG: return "ENAMETOOLONG";
		case ENFILE: return "ENFILE";
		case ENOENT: return "ENOENT";
		case ENOEXEC: return "ENOEXEC";
		case ENOMEM: return "ENOMEM";
		case ENOTDIR: return "ENOTDIR";
		case EPERM: return "EPERM";
		case ETXTBSY: return "ETXTBSY";
		default: return "errno " ~ errorNumber.to!string;
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;

	void assertRestart(TaskStatus before, bool singleton, bool restoredWork,
		TaskStatus after, ProcessState expectedGoal, bool[] expectedNudges)
	{
		enum tid = 1;
		auto task = TaskData(tid, "local", "/tmp/cydo-singleton-restart");
		task.status = before;
		bool[] nudges;
		auto runner = new TaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int id) {
				assert(id == tid);
				return &task;
			},
			snapshotTaskIds: () => [tid],
			publishTaskSnapshot: (int tid) {},
			isSingletonTask: (const TaskData* td) => singleton,
			hasRestoredWork: (int id) => restoredWork,
			transitionTask: (int id, TaskStatus from, TaskStatus to,
				TaskNotificationChange notification) {
				assert(id == tid && task.status == from);
				assert(notification == TaskNotificationChange.preserve);
				task.status = to;
			},
			sendSystemRestartNudge: (int id, AgentSession target, TurnClaim claim, bool retryToolCall) {
				assert(id == tid);
				nudges ~= retryToolCall;
				task.turns.accept(claim);
				return resolve(SubmissionOutcome());
			},
		));

		ProcessState observedGoal = ProcessState.Dead;
		task.processQueue = new TaskProcessQueue((ProcessState goal) {
			observedGoal = goal;
			assert(goal == ProcessState.Alive);
			runner.sessions_[tid] = new YieldGateTestSession;
			return resolve(goal);
		});
		runner.resumeInFlightTasks();
		drainNextTicks();
		assert(task.status == after);
		assert(observedGoal == expectedGoal);
		assert(nudges == expectedNudges);
	}

	assertRestart(TaskStatus.alive, true, false, TaskStatus.completed, ProcessState.Dead, []);
	assertRestart(TaskStatus.alive, true, true, TaskStatus.alive, ProcessState.Alive, []);
	assertRestart(TaskStatus.alive, false, false, TaskStatus.alive, ProcessState.Alive, []);
	assertRestart(TaskStatus.active, true, false, TaskStatus.active, ProcessState.Alive, [true]);
	assertRestart(TaskStatus.waiting, true, false, TaskStatus.waiting, ProcessState.Alive, [true]);
	assertRestart(TaskStatus.waiting, true, true, TaskStatus.waiting, ProcessState.Alive, []);
}

// Codex announces a call to a CyDo tool in its output and makes the call over
// MCP at the same moment, so the announcement can arrive after the call was
// handled. A parent that the Task call has put to wait stays waiting then,
// and still wakes when the agent resumes inference on its own.
unittest
{
	enum parentTid = 1;
	TaskData[int] tasks;
	tasks[parentTid] = TaskData(parentTid, "local", "/tmp/cydo-late-tool-announcement");
	tasks[parentTid].status = TaskStatus.active;
	tasks[parentTid].turns.observeTurn();

	string[] log;
	auto runner = new TaskSessionRunner(TaskSessionRunnerHost(
		transitionTaskFrom: (int tid, TaskStatus[] expectedFrom, TaskStatus to,
			TaskNotificationChange notification) {
			import std.algorithm : canFind;
			import std.conv : text;

			assert(tid == parentTid);
			assert(expectedFrom.canFind(tasks[tid].status));
			tasks[tid].status = to;
			log ~= text("status:", to);
		},
		publishTaskSnapshot: (int tid) { log ~= "snapshot"; },
		touchAndPersistLastActive: (int tid) {
			assert(tid == parentTid);
			log ~= "last-active";
		},
	));

	void output(string translated)
	{
		if (isAssistantTurnWork(TranslatedEvent(translated, null)))
			runner.assistantTurnWorkObserved(parentTid, &tasks[parentTid]);
	}

	enum taskAnnouncement = `{"type":"item/started","item_id":"call_1",`
		~ `"item_type":"tool_use","name":"Task","tool_server":"cydo",`
		~ `"tool_source":"mcp","input":{"tasks":[]}}`;

	// A non-CyDo tool starts while the parent is active.
	output(`{"type":"item/started","item_id":"shell_1","item_type":"tool_use","name":"Bash"}`);

	// The Task call arrives first and puts the parent to wait for its child;
	// its announcement follows.
	tasks[parentTid].status = TaskStatus.waiting;
	output(taskAnnouncement);
	assert(tasks[parentTid].status == TaskStatus.waiting);
	assert(log == []);

	// Copilot announces Answer with a tool start followed by the full input delta.
	output(`{"type":"item/started","item_id":"answer_1","item_type":"tool_use",`
		~ `"name":"Answer","tool_server":"cydo","tool_source":"mcp","input":{"qid":1,"message":"Done"}}`);
	assert(tasks[parentTid].status == TaskStatus.waiting);
	output(`{"type":"item/delta","item_id":"answer_1","delta_type":"input_json_delta",`
		~ `"content":"{\"qid\":1,\"message\":\"Done\"}"}`);
	assert(tasks[parentTid].status == TaskStatus.waiting);
	assert(log == []);

	// The parallel wait also survives further input for the earlier Bash call.
	output(`{"type":"item/delta","item_id":"shell_1","delta_type":"input_json_delta",`
		~ `"content":"{\"command\":\"pwd\"}"}`);
	assert(tasks[parentTid].status == TaskStatus.waiting);
	assert(log == []);

	// An AskUserQuestion call stops the task's processing the same way.
	tasks[parentTid].turns.closeTurnForTest();
	output(`{"type":"item/started","item_id":"call_2","item_type":"tool_use",`
		~ `"name":"AskUserQuestion","tool_server":"cydo","tool_source":"mcp"}`);
	assert(!tasks[parentTid].turns.busy);
	assert(log == []);

	// Codex gave up on the call and went on with its turn.
	output(`{"type":"item/started","item_id":"text_1","item_type":"text"}`);
	assert(tasks[parentTid].status == TaskStatus.active);
	assert(tasks[parentTid].turns.busy);
	assert(log == ["last-active", "status:active"]);

	// The usual order: the announcement precedes the call, in an active turn.
	output(taskAnnouncement);
	assert(tasks[parentTid].status == TaskStatus.active);
	assert(log == ["last-active", "status:active"]);
}

version (unittest) package(cydo) final class LinkedWorktreeSandboxTestAgent : ClaudeCodeAgent
{
	override string executableName(string[string] env)
	{
		return "/bin/true";
	}
}

version (unittest) private void assertLinkedWorktreeGitMetadataMode(scope ref const(ScopedEnv) gitEnv,
	string fixtureName, string taskTypeName, PathMode expectedMode,
	bool projectIsMasked = false)
{
	withGitMetadataLaunchFixture(gitEnv, fixtureName,
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  writable:\n"
				~ "    model_class: large\n"
				~ "  readonly:\n"
				~ "    model_class: large\n"
				~ "    read_only: true\n");
			auto taskTypes = catalog.getTaskTypesForProject(fixture.linkedCheckout);
			auto reachesWorktree = catalog.reachesWorktreeFor(fixture.linkedCheckout);
			assert(reachesWorktree !is null);
			assert(!reachesWorktree["writable"]);
			assert(!reachesWorktree["readonly"]);

			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = taskTypeName;
			tasks[1].agentName = "claude";
			assert(!tasks[1].hasWorktree);

			auto workspaceSandbox = unrestrictedLaunchTestSandbox();
			if (projectIsMasked)
				workspaceSandbox.paths[fixture.linkedCheckout] = expectedMode;

			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				workspaceSandbox, "", fixture.linkedCheckout);
			auto typeDef = taskTypes.byName(taskTypeName);
			assert(typeDef !is null);
			auto launch = runner.prepareTaskSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);
			auto projectMode = launch.processLaunch.sandbox.paths.exact(fixture.linkedCheckout);
			auto gitDirMode = launch.processLaunch.sandbox.paths.exact(fixture.linkedGitDir);
			auto gitCommonDirMode = launch.processLaunch.sandbox.paths.exact(fixture.commonGitDir);
			assert(!projectMode.isNull, "linked worktree checkout is not mounted");
			assert(projectMode.get.effectiveMode == expectedMode);
			if (projectIsMasked)
			{
				assert(gitDirMode.isNull, "masked checkout granted its git dir");
				assert(gitCommonDirMode.isNull, "masked checkout granted its common git dir");
			}
			else
			{
				assert(!gitDirMode.isNull, "linked worktree git dir is not mounted");
				assert(!gitCommonDirMode.isNull, "linked worktree common git dir is not mounted");
				assert(gitDirMode.get.effectiveMode == projectMode.get.effectiveMode);
				assert(gitCommonDirMode.get.effectiveMode == projectMode.get.effectiveMode);
			}
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertLinkedWorktreeGitMetadataMode(gitEnv,
		"cydo-task-runner-linked-worktree-writable", "writable", PathMode.rw);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertLinkedWorktreeGitMetadataMode(gitEnv,
		"cydo-task-runner-linked-worktree-readonly", "readonly", PathMode.ro);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertLinkedWorktreeGitMetadataMode(gitEnv,
		"cydo-task-runner-linked-worktree-tmpfs", "writable", PathMode.tmpfs, true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertLinkedWorktreeGitMetadataMode(gitEnv,
		"cydo-task-runner-linked-worktree-empty-dir", "writable", PathMode.empty_dir, true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertLinkedWorktreeGitMetadataMode(gitEnv,
		"cydo-task-runner-linked-worktree-empty-file", "writable", PathMode.empty_file, true);
}

version (unittest) package(cydo) struct GitMetadataLaunchFixture
{
	string root;
	string workspaceRoot;
	string primaryRepo;
	string linkedCheckout;
	string linkedGitDir;
	string commonGitDir;
}

version (unittest) package(cydo) void withGitMetadataLaunchFixture(scope ref const(ScopedEnv) gitEnv, string fixtureName,
	void delegate(GitMetadataLaunchFixture fixture) test)
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
	import std.process : environment;

	auto scratch = TestDir("gm");
	auto root = scratch.path;

	auto env = ScopedEnv([
		"HOME": buildPath(root, "home"), "XDG_CONFIG_HOME": null, "GIT_CONFIG_GLOBAL": null,
	]);

	auto workspaceRoot = buildPath(root, "workspace");
	auto primaryRepo = buildPath(workspaceRoot, "primary");
	auto linkedCheckout = buildPath(workspaceRoot, "linked");
	mkdirRecurse(primaryRepo);
	initTestRepo(gitEnv, primaryRepo);

	write(buildPath(primaryRepo, "README.md"), "linked worktree fixture\n");
	checkedTestGit(["-C", primaryRepo, "add", "README.md"]);
	checkedTestGit(["-C", primaryRepo, "commit", "-qm", "initial fixture"]);
	checkedTestGit(["-C", primaryRepo, "worktree", "add", "--detach", linkedCheckout]);

	string gitPath(string checkoutPath, string flag)
	{
		auto result = checkedTestGit(["-C", checkoutPath, "rev-parse",
			"--path-format=absolute", flag]);
		return result.strip;
	}

	GitMetadataLaunchFixture fixture;
	fixture.root = root;
	fixture.workspaceRoot = workspaceRoot;
	fixture.primaryRepo = primaryRepo;
	fixture.linkedCheckout = linkedCheckout;
	fixture.linkedGitDir = gitPath(linkedCheckout, "--git-dir");
	fixture.commonGitDir = gitPath(linkedCheckout, "--git-common-dir");
	assert(fixture.linkedGitDir != fixture.commonGitDir);
	assert(fixture.commonGitDir == buildPath(primaryRepo, ".git"));
	test(fixture);
}

version (unittest) package(cydo) TaskTypeCatalog gitMetadataTaskCatalog(
	GitMetadataLaunchFixture fixture, string yaml)
{
	import std.file : mkdirRecurse, write;

	auto defsDir = buildPath(fixture.root, "defs");
	mkdirRecurse(buildPath(defsDir, "prompts"));
	write(buildPath(defsDir, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(defsDir, "task-types.yaml"), yaml);
	return new TaskTypeCatalog(buildPath(fixture.root, "config"), defsDir, buildPath(defsDir, "task-types.yaml"),
		(string name) => name == "claude");
}

version (unittest) private SandboxConfig unrestrictedLaunchTestSandbox()
{
	import configy.attributes : SetInfo;

	return SandboxConfig(
		isolate_filesystem: SetInfo!bool(false),
		isolate_processes: SetInfo!bool(false),
		isolate_environment: SetInfo!bool(false),
	);
}

version (unittest) package(cydo) TaskSessionRunner gitMetadataTestRunner(
	TaskData[int]* tasks, TaskTypeCatalog catalog, GitMetadataLaunchFixture fixture,
	SandboxConfig workspaceSandbox, string worktreePath, string taskCwd,
	string mcpSocketPath = "", string taskDirPath = "",
	bool isolateFilesystem = false, string configuredTmpDir = "",
	AgentDriver driver = AgentDriver.claude, Agent delegate(int) agentForTask = null,
	Nullable!(string[]) bwrapCandidates = Nullable!(string[]).init)
{
	import std.conv : to;
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentConfig, WorkspaceConfig;

	auto config = new CydoConfig;
	config.sandbox = unrestrictedLaunchTestSandbox();
	AgentConfig configuredAgent;
	configuredAgent.driver = SetInfo!AgentDriver(driver, true);
	configuredAgent.sandbox = unrestrictedLaunchTestSandbox();
	configuredAgent.sandbox.isolate_filesystem = SetInfo!bool(isolateFilesystem);
	configuredAgent.sandbox.env = [
		"HOME": buildPath(fixture.root, "home"),
		"CLAUDE_CONFIG_DIR": buildPath(fixture.root, "claude-profile"),
		"CODEX_HOME": buildPath(fixture.root, "codex-profile"),
	];
	if (configuredTmpDir.length > 0)
		configuredAgent.sandbox.env["TMPDIR"] = configuredTmpDir;
	config.agents[driver.to!string] = configuredAgent;
	config.workspaces = [WorkspaceConfig(name: "local", root: fixture.workspaceRoot,
		sandbox: workspaceSandbox)];

	return new TaskSessionRunner(TaskSessionRunnerHost(
		runtimeBase: RuntimeDirBase(fixture.root, "cydo"),
		bwrapCandidates: bwrapCandidates,
		getTask: (int tid) {
			auto task = tid in *tasks;
			return task is null ? null : &(*tasks)[tid];
		},
		taskDir: (const TaskData* td) => taskDirPath.length > 0
			? taskDirPath : buildPath(fixture.root, "tasks", "task"),
		outputPath: (const TaskData* td) => taskDirPath.length > 0
			? buildPath(taskDirPath, "output.md")
			: buildPath(fixture.root, "tasks", "task", "output.md"),
		effectiveCwd: (const TaskData* td) => taskCwd,
		worktreePath: (const TaskData* td) => worktreePath,
		currentConfig: () => config,
		currentAgentScopeHost: () => Nullable!AgentScopeHost.init,
		permissionSettings: (string agentName, string workspaceName) => PermissionSettings.init,
		reportMcpToolDescriptionLimit: (string projectPath, string taskType,
			ToolDescriptionViolation[] violations) {},
		resolveSharedTmpPath: (int tid) => buildPath(fixture.root, "shared-tmp"),
		mcpSocketPath: () => mcpSocketPath,
		agentForTask: agentForTask,
		abandonToolCalls: (int tid) {},
		closeToolCalls: (int tid) {},
		openToolCalls: (int tid) {},
		taskTypeCatalog: catalog,
	));
}

unittest
{
	import std.file : exists, mkdirRecurse, readText, write;
	import std.process : environment;
	import configy.attributes : SetInfo;

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-persistent-tmp",
		(GitMetadataLaunchFixture fixture) {
			auto fakeBwrap = buildPath(fixture.root, "bwrap");
			write(fakeBwrap, "");

			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n  operation:\n    model_class: large\n");
			foreach (isolated; [false, true])
			{
				auto workspaceSandbox = unrestrictedLaunchTestSandbox();
				workspaceSandbox.isolate_filesystem =
					SetInfo!bool(isolated);
				TaskData[int] tasks;
				foreach (tid; [1, 2])
				{
					tasks[tid] = TaskData(tid, "local", fixture.linkedCheckout);
					tasks[tid].taskType = "operation";
					tasks[tid].agentName = "claude";
				}
				auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
					workspaceSandbox, "", fixture.linkedCheckout,
					"", "", isolated, buildPath(fixture.root, "configured-tmp"),
					bwrapCandidates: Nullable!(string[])([fakeBwrap]));
				auto typeDef = catalog.getTaskTypesForProject(fixture.linkedCheckout)
					.byName("operation");
				auto agent = new LinkedWorktreeSandboxTestAgent();
				auto first = runner.prepareOperationSessionLaunch(1, agent, typeDef);
				auto firstHost = launchSandbox.taskTmpHostPath(
					first.processLaunch.sandbox.sharedTmpPath, 1);
				auto expected = launchSandbox.taskTmpAgentPath(
					first.processLaunch.sandbox.sharedTmpPath, 1, isolated);
				assert(exists(firstHost));
				assert(first.processLaunch.sandbox.env["TMPDIR"] == expected);
				write(buildPath(firstHost, "resume-fixture"), "retained");

				auto second = runner.prepareOperationSessionLaunch(2, agent, typeDef);
				assert(first.processLaunch.sandbox.sharedTmpPath
					== second.processLaunch.sandbox.sharedTmpPath);
				assert(second.processLaunch.sandbox.env["TMPDIR"]
					== launchSandbox.taskTmpAgentPath(
						second.processLaunch.sandbox.sharedTmpPath, 2, isolated));
				assert(exists(launchSandbox.taskTmpHostPath(
					second.processLaunch.sandbox.sharedTmpPath, 2)));
				assert(first.processLaunch.sandbox.env["TMPDIR"]
					!= second.processLaunch.sandbox.env["TMPDIR"]);
				auto resumed = runner.prepareOperationSessionLaunch(1, agent, typeDef);
				assert(resumed.processLaunch.sandbox.env["TMPDIR"] == expected);
				assert(readText(buildPath(firstHost, "resume-fixture")) == "retained");
				launchSandbox.cleanup(first.processLaunch.sandbox);
				launchSandbox.cleanup(second.processLaunch.sandbox);
				launchSandbox.cleanup(resumed.processLaunch.sandbox);
			}
		});
}

@("Codex task launches in the same workspace have distinct server pool keys")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-codex-pool-key",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n  runner:\n    model_class: large\n");
			TaskData[int] tasks;
			foreach (tid; [1, 2])
			{
				tasks[tid] = TaskData(tid, "local", fixture.linkedCheckout);
				tasks[tid].taskType = "runner";
				tasks[tid].agentName = "codex";
			}
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout,
				driver: AgentDriver.codex);
			auto typeDef = catalog.getTaskTypesForProject(fixture.linkedCheckout)
				.byName("runner");
			auto agent = new UnattachedExitTestCodexAgent;
			auto first = runner.prepareTaskSessionLaunch(1, agent, typeDef);
			scope (exit) runner.cleanupTaskLaunch(&tasks[1]);
			auto second = runner.prepareTaskSessionLaunch(2, agent, typeDef);
			scope (exit) runner.cleanupTaskLaunch(&tasks[2]);

			assert(first.sessionConfig.workspace == second.sessionConfig.workspace);
			assert(first.processLaunch.sandbox.sharedTmpPath
				== second.processLaunch.sandbox.sharedTmpPath);
			assert(first.processLaunch.sandbox.env["TMPDIR"]
				!= second.processLaunch.sandbox.env["TMPDIR"]);
			assert(agent.serverPoolKeyForTest(first.sessionConfig.workspace, first.processLaunch)
				!= agent.serverPoolKeyForTest(second.sessionConfig.workspace, second.processLaunch));
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-operation-launch",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  operation:\n"
				~ "    model_class: large\n");
			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "operation";
			tasks[1].agentName = "claude";
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout);
			auto typeDef = catalog.getTaskTypesForProject(fixture.linkedCheckout)
				.byName("operation");
			auto launch = runner.prepareOperationSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);
			assert(tasks[1].launch.nativeHistoryProfile.root.length == 0);
			assert(launch.processLaunch.nativeHistoryProfile.root.length > 0);
			launchSandbox.cleanup(launch.processLaunch.sandbox);
		});
}

version (unittest) private final class SandboxedCommandTestAgent : ClaudeCodeAgent
{
	override string executableName(string[string] env)
	{
		return "/bin/sh";
	}
}

version (unittest) private void withSandboxedCommandTestRunner(scope ref const(ScopedEnv) gitEnv, string name,
	void delegate(TaskSessionRunner, TaskData*, GitMetadataLaunchFixture) test,
	Agent delegate(int) agentForTask = null, bool isolateFilesystem = false)
{
	import configy.attributes : SetInfo;

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-command-" ~ name,
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n  operation:\n    model_class: large\n");
			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "operation";
			tasks[1].agentName = "claude";
			auto sandbox = unrestrictedLaunchTestSandbox();
			sandbox.isolate_filesystem = SetInfo!bool(isolateFilesystem);
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				sandbox, "", fixture.linkedCheckout, "", "", isolateFilesystem,
				"", AgentDriver.claude, agentForTask);
			test(runner, &tasks[1], fixture);
		});
}

version (unittest) private SandboxedCommandResult waitForSandboxedCommand(
	Promise!SandboxedCommandResult command)
{
	import ae.net.asockets : socketManager;
	import std.typecons : Nullable;

	Nullable!SandboxedCommandResult result;
	command.then((SandboxedCommandResult value) { result = value; },
		(Exception e) { assert(false, e.msg); }).ignoreResult();
	socketManager.loop();
	assert(!result.isNull, "The sandboxed command did not finish");
	return result.get;
}

unittest
{
	auto gitEnv = testGitEnvironment();

	withSandboxedCommandTestRunner(gitEnv, "live",
		(TaskSessionRunner runner, TaskData* td, GitMetadataLaunchFixture fixture) {
			td.launch.nativeHistoryProfile.root = buildPath(fixture.root, "live-profile");
			td.launch.cmdPrefix = ["false", "--"];
			td.launch.sandboxPrefix = ["env", "MARK=live"];
			assert(td.overrides == TaskOverrides.init);
			runner.host_.currentConfig().workspaces = [];
			auto result = waitForSandboxedCommand(runner.runInTaskSandbox(1,
				["/bin/sh", "-c", "printf %s \"$MARK\""]));
			assert(result.status == 0);
			assert(cast(string) result.stdout == "live");
		},
		delegate Agent(int) { assert(false, "A live launch must be reused without building a launch"); });
}

unittest
{
	import std.range : empty;
	import std.file : dirEntries, mkdir, SpanMode, write;
	import cydo.runtime.launch.sandbox_materialization : runtimeDir;

	auto gitEnv = testGitEnvironment();

	withSandboxedCommandTestRunner(gitEnv, "operation",
		(TaskSessionRunner runner, TaskData* td, GitMetadataLaunchFixture fixture) {
			// The Nix build sandbox cannot create another mount namespace.
			// Run the command with the working directory from the rendered prefix.
			auto bin = buildPath(fixture.root, "bin");
			mkdir(bin);
			auto bwrap = buildPath(bin, "bwrap");
			write(bwrap, "#!/bin/sh\n"
				~ "while [ \"$#\" -gt 0 ]; do\n"
				~ "  case \"$1\" in\n"
				~ "    --chdir) cd \"$2\" || exit 1; shift ;;\n"
				~ "    --) shift; exec \"$@\" ;;\n"
				~ "  esac\n"
				~ "  shift\n"
				~ "done\n"
				~ "exit 1\n");
			assert(execute(["chmod", "+x", bwrap]).status == 0);
			runner.host_.bwrapCandidates = [bwrap];

			auto prefixTemps = TestDir("op");
			auto runtime = runtimeDir(runner.host_.runtimeBase);
			auto command = runner.runSandboxedCommand(1,
				["/bin/sh", "-c", "printf %s \"$PWD\""], prefixTemps.path);
			auto createdOverlay = !dirEntries(runtime, "cydo-gitconfig-*", SpanMode.shallow).empty;

			auto result = waitForSandboxedCommand(command);
			assert(createdOverlay, "The operation launch created no Git config overlay");
			assert(result.status == 0, result.stderr);
			assert(cast(string) result.stdout == fixture.linkedCheckout);
			assert(dirEntries(prefixTemps.path, SpanMode.shallow).empty,
				"The operation launch left temporary files");
			assert(dirEntries(runtime, "cydo-gitconfig-*", SpanMode.shallow).empty,
				"The operation launch left a Git config overlay");
			assert(td.launch.nativeHistoryProfile.root.length == 0);
		},
		(int) => new SandboxedCommandTestAgent(), true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	withSandboxedCommandTestRunner(gitEnv, "failure",
		(TaskSessionRunner runner, TaskData*, GitMetadataLaunchFixture) {
			auto result = waitForSandboxedCommand(runner.runInTaskSandbox(1,
				["/bin/sh", "-c", "printf 'first\\nsecond\\n' >&2; exit 7"]));
			assert(result.status == 7);
			assert(result.stderr == "first\nsecond");
			assert(result.stdout.length == 0);
		},
		(int) => new SandboxedCommandTestAgent());
}

unittest
{
	auto gitEnv = testGitEnvironment();

	withSandboxedCommandTestRunner(gitEnv, "importable",
		(TaskSessionRunner runner, TaskData* td, GitMetadataLaunchFixture) {
			td.status = TaskStatus.importable;
			assertThrown!Exception(runner.runInTaskSandbox(1, ["/bin/sh", "-c", ":"]));
		},
		delegate Agent(int) { assert(false, "An importable task must be rejected before building a launch"); });
}

version (unittest) private final class ColdImportPreviewTestAgent : CodexAgent
{
	DriverHistoryLaunch launch;

	override string executableName(string[string] env) { return "/bin/true"; }

	override Promise!DriverHistory loadHistory(string sessionId,
		const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
		const(bool[string]) delegate() liveTurnIds,
		DriverHistoryLaunch delegate() obtainLaunch)
	{
		assert(currentOwner() is null);
		launch = obtainLaunch();
		assert(launch.processLaunch.nativeHistoryProfile.sameHistory(profile));
		return resolve(DriverHistory.init);
	}
}

unittest
{

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-cold-import-preview",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n  operation:\n    model_class: large\n");
			auto workspaceProfile = buildPath(fixture.root, "workspace-codex-profile");
			auto workspaceSandbox = unrestrictedLaunchTestSandbox();
			workspaceSandbox.env["CODEX_HOME"] = workspaceProfile;
			TaskData[int] tasks;
			tasks[1] = TaskData(1, "", fixture.linkedCheckout);
			auto task = &tasks[1];
			task.status = TaskStatus.importable;
			task.agentName = "codex";
			task.agentSessionId = "imported-thread";
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				workspaceSandbox, "", fixture.linkedCheckout, driver: AgentDriver.codex);
			auto config = runner.host_.currentConfig();
			auto otherWorkspace = config.workspaces[0];
			otherWorkspace.name = "other";
			otherWorkspace.sandbox.env = ["CODEX_HOME": buildPath(fixture.root, "other-profile")];
			config.workspaces = [otherWorkspace, config.workspaces[0]];

			auto agent = new ColdImportPreviewTestAgent;
			auto profile = NativeHistoryProfile(AgentDriver.codex, workspaceProfile);
			auto access = HistoryAccess.driverServed(agent, profile, task.agentSessionId);
			access.previewWorkspace = Nullable!string("local");
			bool loaded;
			runner.loadDriverHistory(task.tid, access)
				.then((DriverHistory) { loaded = true; },
					(Exception e) { assert(false, e.msg); }).ignoreResult();
			drainNextTicks();

			assert(loaded);
			assert(agent.launch.sessionConfig.workspace == "local");
			assert(agent.launch.sessionConfig.workDir == fixture.linkedCheckout);
			assert(agent.launch.processLaunch.sandbox.env["CODEX_HOME"] == workspaceProfile);
			assert(task.launch.nativeHistoryProfile.root.length == 0);
		});
}

// A legacy task that has an agent session but no project path (and no
// worktree) has no effective CWD; history resolution must still locate the
// session by ID via the profile scan.
unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentConfig;

	auto scratch = TestDir("tr");
	auto root = buildPath(scratch.path, "cydo-task-runner-legacy-no-cwd");
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto defsDir = buildPath(root, "defs");
	mkdirRecurse(buildPath(defsDir, "prompts"));
	write(buildPath(defsDir, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(defsDir, "task-types.yaml"),
		"task_types:\n  conversation:\n    model_class: large\n");
	auto catalog = new TaskTypeCatalog(buildPath(root, "config"), defsDir, buildPath(defsDir, "task-types.yaml"),
		(string name) => name == "claude");

	auto config = new CydoConfig;
	config.sandbox = unrestrictedLaunchTestSandbox();
	AgentConfig configuredAgent;
	configuredAgent.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	configuredAgent.sandbox = unrestrictedLaunchTestSandbox();
	configuredAgent.sandbox.env = [
		"HOME": buildPath(root, "home"),
		"CLAUDE_CONFIG_DIR": buildPath(root, "claude-profile"),
	];
	config.agents["claude"] = configuredAgent;

	TaskData[int] tasks;
	tasks[1] = TaskData(1, "", "");
	tasks[1].taskType = "conversation";
	tasks[1].agentName = "claude";
	tasks[1].agentSessionId = "faafb5bd-2017-4d88-9ce7-03e1dcce30c9";

	auto projectDir = buildPath(root, "claude-profile", "projects",
		"-some-legacy-project");
	mkdirRecurse(projectDir);
	auto historyFile = buildPath(projectDir,
		tasks[1].agentSessionId ~ ".jsonl");
	write(historyFile, "{\"type\":\"user\"}\n");

	Agent agent = new ClaudeCodeAgent();
	auto runner = new TaskSessionRunner(TaskSessionRunnerHost(
		runtimeBase: RuntimeDirBase(root, "cydo"),
		getTask: (int tid) {
			auto task = tid in tasks;
			return task is null ? null : &tasks[tid];
		},
		effectiveCwd: (const TaskData* td) => td.effectiveCwd(""),
		currentConfig: () => config,
		currentAgentScopeHost: () => Nullable!AgentScopeHost.init,
		tryAgentForTask: (int tid) => agent,
		taskTypeCatalog: catalog,
	));

	auto resolution = runner.resolveTaskHistory(1);
	assert(resolution.kind == TaskHistoryResolutionKind.access);
	auto access = resolution.requireAccess();
	assert(access.sessionId == tasks[1].agentSessionId);
	assert(access.path == historyFile);
}

version (unittest) private void assertRunnerMcpConfigCleanup(scope ref const(ScopedEnv) gitEnv,
	string fixtureName, string agentName, string executableEnvName, Agent agent,
	bool stop = false,
	void delegate(TaskSessionRunner, TaskData[int]*, string[]*) checkSession = null,
	void delegate(int tid) failPermissionPrompt = null, bool shuttingDown = false,
	string childScript = "while IFS= read -r line; do :; done\n")
{
	import ae.net.asockets : socketManager;
	import configy.attributes : SetInfo;
	import std.algorithm : canFind, count;
	import std.conv : to;
	import std.file : exists, write;
	import cydo.runtime.config : AgentConfig, WorkspaceConfig;

	withGitMetadataLaunchFixture(gitEnv, fixtureName,
		(GitMetadataLaunchFixture fixture) {
			auto profileRoot = buildPath(fixture.root, agentName ~ "-profile");
			auto executable = buildPath(fixture.root, agentName ~ "-blocking-agent");
			write(executable, "#!/bin/sh\n" ~ childScript);
			assert(execute(["chmod", "+x", executable]).status == 0);

			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  runner:\n"
				~ "    model_class: large\n");
			auto mcpSocket = buildPath(fixture.root, "mcp.sock");
			write(mcpSocket, "");

			auto config = new CydoConfig;
			config.sandbox = unrestrictedLaunchTestSandbox();
			AgentConfig configuredAgent;
			configuredAgent.driver = SetInfo!AgentDriver(agent.driver, true);
			configuredAgent.sandbox = unrestrictedLaunchTestSandbox();
			configuredAgent.sandbox.env["HOME"] = buildPath(fixture.root, "agent-home");
			configuredAgent.sandbox.env[agent.nativeHistoryRule.profileEnvName] = profileRoot;
			configuredAgent.sandbox.env[executableEnvName] = executable;
			config.agents[agentName] = configuredAgent;
			config.workspaces = [WorkspaceConfig(name: "local", root: fixture.workspaceRoot,
				sandbox: unrestrictedLaunchTestSandbox())];

			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "runner";
			tasks[1].agentName = agentName;
			string[] lifecycle;
			bool shutdownInProgress;
			auto taskDir = buildPath(fixture.root, "tasks", "task");
			auto runner = new TaskSessionRunner(TaskSessionRunnerHost(
				runtimeBase: RuntimeDirBase(fixture.root, "cydo"),
				getTask: (int tid) {
					auto task = tid in tasks;
					return task is null ? null : &tasks[tid];
				},
				taskDir: (const TaskData* td) => taskDir,
				outputPath: (const TaskData* td) => buildPath(taskDir, "output.md"),
				effectiveCwd: (const TaskData* td) => fixture.linkedCheckout,
				worktreePath: (const TaskData* td) => "",
				currentConfig: () => config,
				currentAgentScopeHost: () => Nullable!AgentScopeHost.init,
				permissionSettings: (string agentName, string workspaceName) => PermissionSettings.init,
				reportMcpToolDescriptionLimit: (string projectPath, string taskType,
					ToolDescriptionViolation[] violations) {},
				resolveSharedTmpPath: (int tid) => buildPath(fixture.root, "shared-tmp"),
					mcpSocketPath: () => mcpSocket,
					agentForTask: (int tid) => agent,
					tryAgentForTask: (int tid) => agent,
					setAgentSessionId: (int tid, string sessionId) {
						tasks[tid].agentSessionId = sessionId;
					},
				broadcastTask: (int tid, TranslatedEvent event) {},
				publishTaskSnapshot: (int tid) {},
				pump: (int tid) => false,
				hasLiveBatchOwner: (int tid) => false,
				hasPendingChildQuestion: (int tid) => false,
				sendPendingChildAnswerReminder: (int tid, AgentSession target) => false,
				touchAndPersistLastActive: (int tid) { assert(tid == 1); lifecycle ~= "last-active"; },
					ensureHistoryLoadedForExit: (int tid) => Nullable!TaskHistoryResolution.init,
					finalReconcileJsonlIfPresent: (int tid, Nullable!TaskHistoryResolution) {},
					ingestTranscriptRows: (int tid, const(string)[] rows) {},
					startJsonlWatch: (int tid) {},
					stopJsonlWatch: (int tid) {},
					broadcastHistoryOperations: (int tid) {},
				failSessionQuestionsOnExit: (int tid, bool plannedContinuation) {},
				failPendingPermissionPromptOnExit: (int tid) {
					assert(tid == 1);
					lifecycle ~= "fail";
					if (failPermissionPrompt !is null)
						failPermissionPrompt(tid);
				},
				abandonToolCalls: (int tid) { assert(tid == 1); lifecycle ~= "abandon"; },
				closeToolCalls: (int tid) { assert(tid == 1); lifecycle ~= "close"; },
				openToolCalls: (int tid) { assert(tid == 1); lifecycle ~= "open"; },
				decideToolPermission: delegate Promise!string(int tid, PermissionPrompt prompt,
					PermissionEscalation escalation) { assert(0, "unexpected call"); },
				decidePreToolUse: delegate ToolCallRuling(int tid, string toolName,
					JSONFragment input) { assert(0, "unexpected call"); },
				withdrawToolPermissionPrompt: (int tid, string toolUseId) {},
				cancelExitBackgroundWork: (int tid) {},
				resetHistoryWatermarkAfterExit: (int tid) => false,
				recordChildTerminal: (int tid) => false,
				persistResultText: (int tid, string resultText) {},
				persistYieldedOutcome: (int tid, string resultText) {},
				transitionTask: (int tid, TaskStatus expectedFrom, TaskStatus to,
					TaskNotificationChange notification) {
					assert(tasks[tid].status == expectedFrom);
					tasks[tid].status = to;
				},
				transitionTaskFrom: (int tid, TaskStatus[] expectedFrom, TaskStatus to,
					TaskNotificationChange notification) {
					tasks[tid].status = to;
				},
				emitTaskReload: (int tid) {},
				shuttingDown: () => shutdownInProgress,
				taskTypeCatalog: catalog,
			));
			tasks[1].processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1));
			runner.resumeTask(1).ignoreResult();
			drainNextTicks();
			assert(lifecycle == ["open"]);
			shutdownInProgress = shuttingDown;
			if (checkSession !is null)
			{
				checkSession(runner, &tasks, &lifecycle);
				return;
			}
			auto configPath = buildPath(profileRoot, "mcp-configs", "cydo-1.json");
			assert(tasks[1].launch.nativeHistoryProfile.root == profileRoot);
			assert(agent.lastMcpConfigPath == configPath);
			assert(exists(configPath));
			assert(tasks[1].launch.sandbox.tempFiles.canFind(configPath));

			if (stop)
				runner.killTask(1);
			else
				runner.endTask(1);
			auto beforeExit = lifecycle;
			auto stillMapped = runner.sessionForTask(1) !is null;
			socketManager.loop();

			assert(stillMapped);
			assert(runner.sessionForTask(1) is null);
			assert(!exists(configPath));
			assert(tasks[1].launch.sandbox.tempFiles.length == 0);

			assert(lifecycle.count("open") == 1, lifecycle.to!string);
			assert(lifecycle.length >= 3 && lifecycle[$-3 .. $] == ["fail", "close", "close"],
				lifecycle.to!string);
			assert(!lifecycle.canFind("last-active"), lifecycle.to!string);
			if (stop)
				assert(beforeExit == ["open", "fail", "close"], beforeExit.to!string);
			else
				assert(beforeExit == ["open"], beforeExit.to!string);
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-copilot-mcp-cleanup", "copilot",
		"CYDO_COPILOT_BIN", new CopilotAgent());
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-claude-stop", "claude",
		"CYDO_CLAUDE_BIN", new ClaudeCodeAgent(), true);
}

@("Claude MCP startup failure requests cancel through the runner without an intentional exit")
unittest
{
	auto gitEnv = testGitEnvironment();
	import ae.net.asockets : socketManager;
	import std.file : exists, readText;
	import std.string : splitLines;

	@JSONPartial struct ControlRequest
	{
		struct Request { string subtype; }
		string type;
		Request request;
	}

	foreach (userEnd; [false, true])
	assertRunnerMcpConfigCleanup(gitEnv, userEnd ? "cydo-task-runner-claude-end-before-mcp-failure"
		: "cydo-task-runner-claude-mcp-failure", "claude",
		"CYDO_CLAUDE_BIN", new ClaudeCodeAgent(), false, (runner, tasks, lifecycle) {
			auto task = &(*tasks)[1];
			auto session = cast(ClaudeCodeSession) runner.sessionForTask(1);
			auto executable = task.launch.executablePath;
			int diagnostics;
			runner.host_.appendTaskDiagnostic = (int tid, string subject, string body) {
				assert(tid == 1 && subject == "Agent startup failed" && body == markdownLiteral(session.startupFailure));
				++diagnostics;
			};
			runner.host_.unsubscribeTaskHistorySubscribers = (int tid) {};
			runner.host_.resetHistoryWatermarkOnly = runner.host_.resetHistoryWatermarkAfterExit;
			bool publishedEnding;
			runner.host_.publishTaskSnapshot = (int tid) { publishedEnding |= task.ending; };
			auto ending = __traits(getMember, session, "ending_").handler;
			Exception rejected;
			void queueEarlyWake()
			{
				runner.wakeSession(1, (AgentSession) {
					assert(false, "startup failure granted an earlier wake");
					return resolve();
				}).except((Exception error) { rejected = error; }).ignoreResult();
			}
			bool delivered;
			bool classifiedAsEnd;
			if (userEnd)
			{
				auto process = __traits(getMember, session, "process");
				auto readLine = process.onStdoutLine;
				process.onStdoutLine = (string line) {
					queueEarlyWake();
					runner.endTask(1);
					assert(task.processQueue.deadIntentFor(task.sessionIncarnation).mode == EndMode.finishTurn);
					runner.wakeSession(1, (AgentSession target) {
						assert(target !is session);
						delivered = true;
						runner.endTask(1);
						return resolve();
					}).ignoreResult();
					readLine(line);
				};
				auto exited = __traits(getMember, session, "exitHandler");
				session.onExit = (int status) {
					exited(status);
					classifiedAsEnd = task.exitRequested && task.status == TaskStatus.completed;
				};
			}
			session.onEnding = (EndingCause cause, string reason) {
				if (!userEnd)
					queueEarlyWake();
				assert(cause == EndingCause.startupFailed);
				ending(cause, reason);
				assert(task.processQueue.deadPending);
				assert(task.exitRequested == userEnd && task.ending && !session.inputClosed);
			};
			session.sendMessage([ContentBlock("text", "start turn")]).ignoreResult();
			socketManager.loop();
			auto controls = readText(executable ~ ".controls").splitLines();
			assert(controls.length == 1 && exists(executable ~ ".eof"),
				"Expected exactly one interrupt before Claude's stdin EOF");
			assert(publishedEnding && !task.ending && cast(SessionSubmissionCancelled) rejected);
			if (userEnd)
				assert(delivered && classifiedAsEnd && diagnostics == 0 && session.startupFailure.length > 0);
			else
				assert(diagnostics == 1 && task.status == TaskStatus.failed && task.error == session.startupFailure);
			auto interrupt = jsonParse!ControlRequest(controls[0]);
			assert(interrupt.type == "control_request" && interrupt.request.subtype == "interrupt");
			assert(!exists(executable ~ ".term"));
		}, childScript: q"SCRIPT
if test -f "$0.started"; then exec cat >/dev/null; fi
touch "$0.started"
trap 'touch "$0.term"; exit 42' TERM
IFS= read -r initialize || exit 1
IFS= read -r user || exit 2
echo '{"type":"system","subtype":"init","session_id":"test","mcp_servers":[{"name":"cydo","status":"failed","source":"dynamic"}]}'
cat >"$0.controls" && touch "$0.eof"
SCRIPT");
}

version (unittest) private enum cancellableClaudeReplacement = q"SCRIPT
if test -f "$0.started"; then
	exec bash -c '
		while test -f "$1"; do
			IFS= read -r -t 0.05 line
			case $? in 1) exit 0 ;; esac
		done
	' replacement "$0.hold"
fi
SCRIPT";

@("Claude stdin loss withdraws pending permission and queues Dead without signalling")
unittest
{
	auto gitEnv = testGitEnvironment();
	import ae.net.asockets : socketManager;
	import core.sys.posix.signal : signal, SIGPIPE, SIG_IGN;
	import core.sys.posix.unistd : unlink;
	import cydo.agent.process : FixtureProcessCleanup;
	import std.string : toStringz;
	import std.file : exists, write;
	import cydo.foundation.testing : HangGuard;

	import cydo.protocol : ItemPermissionStage;

	auto previous = signal(SIGPIPE, SIG_IGN);
	scope (exit) signal(SIGPIPE, previous);
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-claude-stdin-loss", "claude",
		"CYDO_CLAUDE_BIN", new ClaudeCodeAgent(), false, (runner, tasks, lifecycle) {
			auto task = &(*tasks)[1];
			auto session = cast(ClaudeCodeSession) runner.sessionForTask(1);
			auto executable = task.launch.executablePath;
			auto hold = executable ~ ".hold";
			write(hold, "");
			auto holdName = hold.toStringz;
			auto originalFixture = new FixtureProcessCleanup(__traits(getMember, session, "process"), descendants: true);
			auto guard = HangGuard("Claude stdin loss, ending snapshot release and replacement exit", {
				unlink(holdName);
				originalFixture.kill();
			});
			scope (exit) guard.cancel();
			auto decision = new Promise!string;
			string[] withdrawn;
			string[] stages;
			int endingSnapshots;
			int[] writes;
			bool validEnding;
			bool validSnapshots = true;
			bool allWakesReplaced = true;
			bool replacementDetached;
			string[] prompted, permissionItems;
			auto ending = __traits(getMember, session, "ending_").handler;
			void queueWake(int index)
			{
				runner.wakeSession(1, (AgentSession target) {
					allWakesReplaced &= target !is session;
					writes ~= index;
					if (index == 2)
					{
						auto replacement = cast(ClaudeCodeSession) target;
						auto exited = __traits(getMember, replacement, "exitHandler");
						replacement.onExit = (int status) {
							exited(status);
							replacementDetached = runner.sessionForTask(1) is null && !task.ending;
							guard.cancel();
						};
						runner.endTask(1);
					}
					return resolve();
				}).ignoreResult();
			}
			session.onEnding = (EndingCause cause, string reason) {
				if (guard.fired())
				{
					ending(cause, reason);
					return;
				}
				validEnding = cause == EndingCause.lost && !task.exitRequested;
				queueWake(1);
				ending(cause, reason);
				queueWake(2);
			};

			runner.host_.decideToolPermission = (int tid, PermissionPrompt prompt,
				PermissionEscalation escalation) {
				prompted ~= prompt.toolUseId;
				session.sendMessage([ContentBlock("text", "detect broken stdin")]).ignoreResult();
				return decision;
			};
			runner.host_.withdrawToolPermissionPrompt = (int tid, string id) { withdrawn ~= id; };
			runner.host_.broadcastTask = (int tid, TranslatedEvent event) {
				@JSONPartial struct EventType { string type; }
				if (jsonParse!EventType(event.translated).type == "item/permission")
				{
					@JSONPartial struct PermissionEvent { string item_id, stage; }
					auto permission = jsonParse!PermissionEvent(event.translated);
					permissionItems ~= permission.item_id;
					stages ~= permission.stage;
				}
			};
			runner.host_.publishTaskSnapshot = (int tid) {
				if (!guard.fired() && task.ending && runner.sessionForTask(1) is session)
				{
					validSnapshots &= task.processQueue.deadPending && session.alive && session.inputClosed;
					++endingSnapshots;
					if (!session.canKill)
						return;
					decision.fulfill("{}");
					write(executable ~ ".release", "");
				}
			};
			socketManager.loop();
			guard.assertNotFired();
			assert(validEnding && validSnapshots && allWakesReplaced);
			assert(prompted == ["toolu_pending"] && permissionItems == ["toolu_pending", "toolu_pending"]);
			assert(writes == [1, 2]);
			assert(endingSnapshots == 2 && !task.ending && !task.processQueue.deadPending);
			assert(replacementDetached && runner.sessionForTask(1) is null,
				"Replacement exit did not clear task 1's session mapping and ending state");
			assert(withdrawn == ["toolu_pending"]);
			assert(stages == [cast(string) ItemPermissionStage.asked,
				cast(string) ItemPermissionStage.withdrawn]);
			assert(exists(executable ~ ".done") && !exists(executable ~ ".term"));
		}, childScript: cancellableClaudeReplacement ~ q"SCRIPT
touch "$0.started"
trap 'touch "$0.term"; exit 42' TERM
IFS= read -r initialize || exit 1
printf '{"type":"system","subtype":"init","session_id":"fixture","cwd":"%s","claude_code_version":"0.0.0"}\n' "$PWD"
exec 0<&-
echo '{"type":"control_request","request_id":"pending","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_pending","input":{}}}'
while ! test -f "$0.release"; do sleep 0.05; done
touch "$0.done"
SCRIPT");
}

@("Reap-first Claude exit notifies before settling queued wakes")
unittest
{
	auto gitEnv = testGitEnvironment();
	import ae.net.asockets : socketManager;
	import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDWR;
	import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
	import posix = core.sys.posix.unistd;
	import cydo.agent.process : FixtureProcessCleanup;
	import cydo.foundation.testing : FixtureExitHandshake;
	import std.exception : errnoEnforce;
	import std.file : write;
	import std.string : toStringz;

	assertRunnerMcpConfigCleanup(gitEnv, "cydo-claude-reap-first", "claude", "CYDO_CLAUDE_BIN",
		new ClaudeCodeAgent(), false, (runner, tasks, lifecycle) {
			auto task = &(*tasks)[1];
			auto original = cast(ClaudeCodeSession) runner.sessionForTask(1);
			auto originalEnding = __traits(getMember, original, "ending_").handler;
			auto originalExit = __traits(getMember, original, "exitHandler");
			auto originalReaped = __traits(getMember, original, "process").onReaped;
			auto queue = &__traits(getMember, task.processQueue, "queue_");
			alias Lock = typeof(*queue).Lock;
			Lock held;
			bool lockAcquired;
			void releaseHeldLock()
			{
				if (!lockAcquired)
					return;
				lockAcquired = false;
				queue.release(held);
			}

			string[] callbacks;
			AgentSession delivered;
			Exception rejected;
			bool unexpectedWake;
			bool replacementDetached;
			auto executable = task.launch.executablePath;
			auto release = executable ~ ".release";
			errnoEnforce(mkfifo(release.toStringz, S_IRUSR | S_IWUSR) == 0);
			auto releaseFd = open(release.toStringz, O_RDWR | O_CLOEXEC);
			errnoEnforce(releaseFd >= 0);
			scope (exit) if (releaseFd >= 0) posix.close(releaseFd);
			auto hold = executable ~ ".hold";
			write(hold, "");
			auto holdName = hold.toStringz;
			auto originalFixture = new FixtureProcessCleanup(__traits(getMember, original, "process"), descendants: true);
			auto handshake = new FixtureExitHandshake("Claude reap-first ending, inherited stdout release and replacement exit", {
				posix.close(releaseFd);
				releaseFd = -1;
				posix.unlink(holdName);
				originalFixture.kill();
			});
			scope (exit) handshake.dispose();
			write(executable ~ ".ack", handshake.ackPath ~ "\n");

			void queueWake(bool afterEnding)
			{
				runner.wakeSession(1, (AgentSession target) {
					if (!afterEnding || target is original)
					{
						unexpectedWake = true;
						return resolve();
					}
					delivered = target;
					auto replacement = cast(ClaudeCodeSession) target;
					auto exited = __traits(getMember, replacement, "exitHandler");
					replacement.onExit = (int status) {
						exited(status);
						replacementDetached = runner.sessionForTask(1) is null && !task.ending;
						handshake.observedExit();
					};
					runner.endTask(1);
					return resolve();
				}).except((Exception e) { rejected = e; }).ignoreResult();
			}

			bool observation, pendingAfterRelease;
			int[] statuses;
			original.onReaped = {
				originalReaped();
				if (handshake.fired())
					return;
				assert(callbacks.length == 0);
				errnoEnforce(posix.write(releaseFd, "x\n".ptr, 2) == 2);
			};
			original.onEnding = (EndingCause cause, string reason) {
				if (handshake.fired())
				{
					originalEnding(cause, reason);
					releaseHeldLock();
					return;
				}
				observation = cause == EndingCause.exited && reason == "Claude exited"
					&& original.alive && original.inputClosed && !runner.taskCanKill(1);
				callbacks ~= "ending";
				runner.killTask(1);
				observation &= !task.wasKilledByUser && !task.sessionKilled;
				originalEnding(cause, reason);
				queueWake(true);
				releaseHeldLock();
				pendingAfterRelease = task.processQueue.deadPending;
			};
			original.onExit = (int status) {
				statuses ~= status;
				callbacks ~= "exit";
				originalExit(status);
			};
			queue.addGoal(ProcessState.Alive).then((Lock lock) {
				held = lock;
				lockAcquired = true;
				if (handshake.fired())
				{
					releaseHeldLock();
					return;
				}
				queueWake(false);
				original.sendMessage([ContentBlock("text", "exit after reaping")]).ignoreResult();
			}).ignoreResult();
			socketManager.loop();

			handshake.assertComplete();
			assert(observation && pendingAfterRelease && statuses == [0]);
			assert(callbacks == ["ending", "exit"]);
			assert(!task.ending && !task.processQueue.deadPending);
			assert(replacementDetached && runner.sessionForTask(1) is null,
				"Replacement exit did not clear task 1's session mapping and ending state");
			assert(!unexpectedWake && delivered !is null && cast(SessionSubmissionCancelled) rejected);
		}, childScript: cancellableClaudeReplacement ~ q"SCRIPT
IFS= read -r initialize || exit 1
IFS= read -r user || exit 2
touch "$0.started"
IFS= read -r ack < "$0.ack" || exit 3
exec 3< "$0.release" 4> "$ack"
(IFS= read -r release <&3 && test "$release" = x && printf x >&4) &
exit 0
SCRIPT");
}

@("Codex thread setup failure settles a queued wake without a replacement")
unittest
{
	auto gitEnv = testGitEnvironment();
	import ae.net.asockets : socketManager;

	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-codex-thread-setup-failure", "codex", "CYDO_CODEX_BIN",
		agent, false, (runner, tasks, lifecycle) {
			auto task = &(*tasks)[1];
			auto session = cast(CodexSession) runner.sessionForTask(1);
			auto ending = __traits(getMember, session, "ending_").handler;
			enum failure = "thread setup rejected";
			int diagnostics;
			Exception rejection;
			runner.host_.appendTaskDiagnostic = (int tid, string subject, string body) {
				assert(subject == "Agent startup failed" && body == failure);
				++diagnostics;
			};
			runner.host_.unsubscribeTaskHistorySubscribers = (int tid) {};
			runner.host_.resetHistoryWatermarkOnly = runner.host_.resetHistoryWatermarkAfterExit;
			session.onEnding = (EndingCause cause, string reason) {
				assert(cause == EndingCause.startupFailed && reason == failure);
				runner.wakeSession(1, (AgentSession) {
					assert(false, "startup failure granted an earlier wake");
					return resolve();
				}).except((Exception error) { rejection = error; }).ignoreResult();
				ending(cause, reason);
			};
			socketManager.loop();
			assert(cast(SessionSubmissionCancelled) rejection && diagnostics == 1);
			assert(runner.sessionForTask(1) is null && task.sessionIncarnation == 1);
			assert(task.status == TaskStatus.failed && task.error == failure);
		}, childScript: q"SCRIPT
IFS= read -r initialize || exit 1
echo '{"jsonrpc":"2.0","id":1,"result":{}}'
IFS= read -r start || exit 2
echo '{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"thread setup rejected"}}'
cat >/dev/null
SCRIPT");
}

@("A queued End keeps its superseding Dead when transport ending arrives")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto agent = new SynchronousCloseTestAgent;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-end-before-loss", "claude", "CYDO_CLAUDE_BIN", agent,
		false, (runner, tasks, lifecycle) {
			Exception rejection;
			runner.wakeSession(1, (AgentSession) {
				assert(false, "explicit End must supersede the earlier wake");
				return resolve();
			}).except((Exception error) { rejection = error; }).ignoreResult();
			runner.endTask(1);
			agent.session.beginEnding(EndingCause.lost);
			drainNextTicks();
			assert(cast(SessionSubmissionCancelled) rejection);
			assert(agent.session.endModes == [EndMode.finishTurn]);
			assert(!(*tasks)[1].processQueue.deadPending);
		});
}

@("Cancelling the old session leaves a later End in finish mode")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto agent = new SynchronousCloseTestAgent;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-end-mode", "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			auto original = agent.session;
			original.exitOnClose = false;
			runner.endTask(1);
			runner.requestDead(1, null, EndMode.cancelTurn).ignoreResult();
			runner.resumeTask(1).ignoreResult();
			drainNextTicks();
			assert(original.endModes == [EndMode.cancelTurn]);
			original.exit(0);
			drainNextTicks();

			auto replacement = agent.session;
			assert(replacement !is original && !(*tasks)[1].ending);
			runner.endTask(1);
			drainNextTicks();
			assert(replacement.endModes == [EndMode.finishTurn]);
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-copilot-stop", "copilot",
		"CYDO_COPILOT_BIN", new CopilotAgent(), true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	auto agent = new SynchronousCloseTestAgent;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-sync-close", "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			runner.endTask(1);
			drainNextTicks();
			assert(agent.session.endModes == [EndMode.finishTurn]);
			assert(*lifecycle == ["open", "fail", "close", "close"]);
			assert(runner.sessionForTask(1) is null);
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	auto agent = new SynchronousCloseTestAgent;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-processing-exit", "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			(*tasks)[1].turns.observeTurn();
			runner.endTask(1);
			drainNextTicks();
			assert(*lifecycle == ["open", "last-active", "fail", "close", "close"]);
			assert(runner.sessionForTask(1) is null);
		});
}

unittest
{
	import cydo.domain.storage.persistence : Durability, Persistence;

	auto gitEnv = testGitEnvironment();

	auto agent = new SynchronousCloseTestAgent;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-subtask-turn-end", "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			auto task = &(*tasks)[1];
			task.status = TaskStatus.active;
			task.relationType = "subtask";
			task.turns.observeTurn();
			enum turnStart = 42;
			enum turnEnd = 43;
			auto persistence = Persistence(":memory:", Durability.fast);
			assert(persistence.createTask() == task.tid);
			persistence.setLastActive(task.tid, turnStart);
			int writes;
			runner.host_.touchAndPersistLastActive = (int tid) {
				assert(tid == task.tid && task.status == TaskStatus.active);
				assert(task.turns.turnOpen);
				persistence.setLastActive(tid, turnEnd);
				++writes;
			};

			agent.session.result();
			assert(task.status == TaskStatus.completed);
			drainNextTicks();
			assert(runner.sessionForTask(1) is null);
			assert(agent.session.endModes == [EndMode.finishTurn]);
			assert(writes == 1);
			assert(persistence.loadTasks()[0].lastActive == turnEnd);
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	foreach (processing; [false, true])
	{
		auto agent = new SynchronousCloseTestAgent;
		assertRunnerMcpConfigCleanup(gitEnv, processing ? "cydo-task-runner-processing-shutdown"
			: "cydo-task-runner-idle-shutdown", "claude", "CYDO_CLAUDE_BIN", agent,
			false, (runner, tasks, lifecycle) {
				if (processing)
					(*tasks)[1].turns.observeTurn();
				runner.endTask(1);
				runner.shutdownSessions();
				drainNextTicks();
				assert(agent.session.endModes == [EndMode.terminate]);
				assert(*lifecycle == (processing ? ["open", "last-active", "close"] : ["open", "close"]));
				assert(runner.sessionForTask(1) is null);
			}, null, true);
	}
}

@("Shutdown upgrades a pending startup cancellation before the Dead transition")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto agent = new SynchronousCloseTestAgent;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-startup-shutdown", "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			auto session = agent.session;
			auto task = &(*tasks)[1];
			session.beginEnding(EndingCause.startupFailed);
			assert(task.ending && !session.inputClosed && task.killPromise is null);
			assert(task.processQueue.deadIntentFor(task.sessionIncarnation).mode == EndMode.cancelTurn);
			runner.shutdownSessions();
			assert(session.endModes.length == 0);
			assert(task.processQueue.deadIntentFor(task.sessionIncarnation).mode == EndMode.terminate);
			drainNextTicks();
			assert(session.endModes == [EndMode.terminate]);
		}, null, true);
}

@("Shutdown terminates a session already closing after End")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto agent = new SynchronousCloseTestAgent;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-ending-shutdown", "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			auto session = agent.session;
			session.exitOnClose = false;
			(*tasks)[1].turns.observeTurn();
			runner.requestTaskEnd(1);
			runner.requestTaskEnd(1);
			drainNextTicks();
			assert((*tasks)[1].ending && session.endModes == [EndMode.finishTurn]);
			runner.shutdownSessions();
			assert(session.endModes == [EndMode.finishTurn, EndMode.terminate]);
			session.exit(0);
			drainNextTicks();
		});
}

unittest
{
	import std.algorithm : count;

	import cydo.foundation.testing : drainNextTicks;

	auto gitEnv = testGitEnvironment();

	foreach (replacementWorks; [false, true])
	{
		auto agent = new SynchronousCloseTestAgent;
		assertRunnerMcpConfigCleanup(gitEnv, replacementWorks ? "cydo-task-runner-resume-work"
			: "cydo-task-runner-resume-idle", "claude", "CYDO_CLAUDE_BIN", agent,
			false, (runner, tasks, lifecycle) {
				auto task = &(*tasks)[1];
				task.turns.observeTurn();
				task.compactionReminderInFlight = true;
				auto retiring = agent.session;
				retiring.exitOnClose = false;
				runner.endTask(1);
				drainNextTicks();
				assert(task.killPromise !is null);
				runner.resumeTask(1).ignoreResult();

				retiring.exitOnClose = true;
				retiring.end(EndMode.finishTurn);
				assert(*lifecycle == ["open", "fail", "close", "last-active", "fail", "close", "close"],
					(*lifecycle).to!string);
				assert(!task.turns.busy && !task.compactionReminderInFlight);
				assert(task.killPromise is null);

				drainNextTicks();
				assert(agent.session !is retiring && runner.sessionForTask(1) is agent.session);
				assert(!task.turns.busy);
				if (replacementWorks)
				{
					runner.assistantTurnWorkObserved(1, task);
					assert(task.turns.busy);
					assert((*lifecycle).count("last-active") == 2);
					runner.assistantTurnWorkObserved(1, task);
					assert((*lifecycle).count("last-active") == 2);
				}

				runner.endTask(1);
				drainNextTicks();
				assert(runner.sessionForTask(1) is null);
				assert((*lifecycle).count("last-active") == (replacementWorks ? 3 : 1));
			});
	}
}

unittest
{
	auto gitEnv = testGitEnvironment();

	auto agent = new SynchronousCloseTestAgent;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-unprompted-work", "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			auto task = &(*tasks)[1];
			assert(!task.turns.busy);
			runner.assistantTurnWorkObserved(1, task);
			assert(task.turns.busy);
			assert(*lifecycle == ["open", "last-active"]);

			runner.assistantTurnWorkObserved(1, task);
			assert(*lifecycle == ["open", "last-active"]);
			runner.endTask(1);
			drainNextTicks();
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	auto agent = new SynchronousCloseTestAgent;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-missing-task", "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			assert((*tasks).remove(1));
			agent.session.result();
			assert(*lifecycle == ["open", "fail", "close", "close"]);
			assert(runner.sessionForTask(1) is null);

			agent.session.end(EndMode.finishTurn);
			assert(*lifecycle == ["open", "fail", "close", "close"]);
		});
}

version (unittest) private enum PermissionTeardown
{
	stop, closeStdin, observedExit, missingTask,
}

version (unittest) private void assertPermissionPromptTeardown(scope ref const(ScopedEnv) gitEnv, PermissionTeardown path)
{
	import ae.net.asockets : socketManager;
	import std.process : environment;
	import cydo.domain.tasks.model : PendingPermission, PermissionPromptMessage, WsMessage;
	import cydo.mcp : McpResult, ToolCallCancellation;
	import cydo.workflow.tools.backend : WorkflowToolsBackend, WorkflowToolsHost;

	auto agent = new SynchronousCloseTestAgent;
	WorkflowToolsBackend backend;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-permission-" ~ path.to!string, "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			auto env = ScopedEnv(["SHELL": "/bin/sh"]);

			string[] shown;
			int clears;
			bool[] attentionWrites;
			backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
				getTask: (int tid) => tid in *tasks,
				permissionSettings: (string agentName, string workspaceName) => PermissionSettings.init,
				sendPermissionPrompt: (int tid, const PendingPermission pending) {
					assert(tid == 1);
					assert(pending.prompt.toolName == "UnsandboxedCommand");
					shown ~= pending.prompt.toolUseId;
				},
				clearPermissionPrompt: (int tid) { assert(tid == 1); clears++; },
				persistNeedsAttention: (int tid, bool needsAttention) {
					assert(tid == 1);
					attentionWrites ~= needsAttention;
				},
				touchTask: (int tid) {},
				persistLastActive: (int tid, long lastActive) {},
				broadcastTaskUpdate: (int tid) {},
			));

			auto task = 1 in *tasks;
			task.unsandboxedCommandExecution = UnsandboxedCommandExecution.ask;
			auto cwd = task.projectPath;
			string[] replay()
			{
				string[] ids;
				backend.replayPendingClientPrompts(1, (string payload) {
					ids ~= jsonParse!PermissionPromptMessage(payload).tool_use_id;
				});
				return ids;
			}

			McpResult[] visibleResults, queuedResults;
			backend.handleUnsandboxedCommand("1", "printf ran > visible-marker",
				"Write the visible marker", cwd, 5, new ToolCallCancellation).then((McpResult result) { visibleResults ~= result; });
			backend.handleUnsandboxedCommand("1", "printf ran > queued-marker",
				"Write the queued marker", cwd, 5, new ToolCallCancellation).then((McpResult result) { queuedResults ~= result; });
			assert(shown.length == 1 && replay() == shown);
			assert(task.needsAttention && task.hasPendingQuestion);
			assert(attentionWrites == [true]);

			final switch (path)
			{
				case PermissionTeardown.stop:
					runner.killTask(1);
					break;
				case PermissionTeardown.closeStdin:
					agent.session.exitOnClose = false;
					runner.endTask(1);
					drainNextTicks();
					break;
				case PermissionTeardown.observedExit:
					agent.session.exit(0);
					break;
				case PermissionTeardown.missingTask:
					assert((*tasks).remove(1));
					agent.session.result();
					break;
			}

			assert(clears == 1);
			assert(shown.length == 1);
			socketManager.loop();
			assert(visibleResults.length == 1 && visibleResults[0].isError);
			assert(visibleResults[0].text == "Task exited");
			assert(queuedResults.length == 1 && queuedResults[0].isError);
			assert(queuedResults[0].text == "Task exited");

			auto remaining = 1 in *tasks;
			if (path == PermissionTeardown.missingTask)
			{
				assert(remaining is null);
				assert(attentionWrites == [true]);
			}
			else
			{
				assert(remaining !is null);
				assert(!remaining.needsAttention && !remaining.hasPendingQuestion);
				assert(remaining.notificationBody == "");
				assert(attentionWrites == [true, false]);
				assert(replay().length == 0);
			}

			auto writesAfterTeardown = attentionWrites.length;
			WsMessage response;
			response.type = "permission_prompt_response";
			response.tid = 1;
			response.tool_use_id = shown[0];
			response.content = JSONFragment(toJson(`{"behavior":"allow"}`));
			backend.handlePermissionPromptResponse(response);
			socketManager.loop();

			assert(visibleResults.length == 1 && queuedResults.length == 1);
			assert(clears == 1 && shown.length == 1);
			assert(attentionWrites.length == writesAfterTeardown);
			// Replay requires a live task. Restore the ID to check for stale prompts.
			if (remaining is null)
				(*tasks)[1] = TaskData(1, "local", cwd);
			assert(replay().length == 0);
			assert(!exists(buildPath(cwd, "visible-marker")));
			assert(!exists(buildPath(cwd, "queued-marker")));
		}, (int tid) { backend.failPendingPermissionPromptOnExit(tid); });
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertPermissionPromptTeardown(gitEnv, PermissionTeardown.stop);
}
unittest
{
	auto gitEnv = testGitEnvironment();

	assertPermissionPromptTeardown(gitEnv, PermissionTeardown.closeStdin);
}
unittest
{
	auto gitEnv = testGitEnvironment();

	assertPermissionPromptTeardown(gitEnv, PermissionTeardown.observedExit);
}
unittest
{
	auto gitEnv = testGitEnvironment();

	assertPermissionPromptTeardown(gitEnv, PermissionTeardown.missingTask);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	auto agent = new SynchronousCloseTestAgent;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-turn-abandonment", "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			agent.session.abandonCallback();
			assert(*lifecycle == ["open", "abandon"]);
			assert(runner.sessionForTask(1) is agent.session);
			assert(agent.session.alive);
			runner.endTask(1);
			drainNextTicks();
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-claude-mcp-cleanup", "claude",
		"CYDO_CLAUDE_BIN", new ClaudeCodeAgent());
}

unittest
{
	import std.file : mkdirRecurse, write;

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-registry-requirements",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  writable:\n"
				~ "    model_class: large\n"
				~ "  readonly:\n"
				~ "    model_class: large\n"
				~ "    read_only: true\n");
			auto taskTypes = catalog.getTaskTypesForProject(fixture.linkedCheckout);
			auto writableDef = taskTypes.byName("writable");
			auto readonlyDef = taskTypes.byName("readonly");
			assert(writableDef !is null);
			assert(readonlyDef !is null);

			auto mcpSocket = buildPath(fixture.root, "mcp.sock");
			write(mcpSocket, "");
			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "writable";
			tasks[1].agentName = "claude";
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout, mcpSocket);
			auto writable = runner.prepareTaskSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), writableDef);
			auto writablePaths = writable.processLaunch.sandbox.paths;
			auto profileRoot = buildPath(fixture.root, "claude-profile");
			auto configuredHome = buildPath(fixture.root, "home");
			auto taskDir = buildPath(fixture.root, "tasks", "task");
			auto taskRoot = dirName(taskDir);
			auto memory = buildPath(fixture.linkedCheckout, ".cydo", "memory");
			assert(writable.processLaunch.nativeHistoryProfile.driver == AgentDriver.claude);
			assert(writable.processLaunch.nativeHistoryProfile.root == profileRoot);
			assert(writable.processLaunch.preProfileSandbox.paths.exact(profileRoot).isNull);
			assert(writablePaths.exact(profileRoot).get.effectiveMode == PathMode.rw);
			assert(writablePaths.exact(buildPath(configuredHome, ".claude.json")).isNull);
			assert(writablePaths.exact(buildPath(configuredHome, ".local", "share", "claude"))
				.get.effectiveMode == PathMode.ro);
			assert(writablePaths.exact(fixture.linkedCheckout).get.effectiveMode == PathMode.rw);
			assert(writablePaths.exact(fixture.linkedGitDir).get.effectiveMode == PathMode.rw);
			assert(writablePaths.exact(fixture.commonGitDir).get.effectiveMode == PathMode.rw);
			assert(writablePaths.exact(taskDir).get.effectiveMode == PathMode.rw);
			assert(writablePaths.exact(taskRoot).get.effectiveMode == PathMode.ro);
			assert(writablePaths.exact(mcpSocket).get.effectiveMode == PathMode.ro);
			assert(writablePaths.exact(memory).get.effectiveMode == PathMode.always_rw);
			assert(!writablePaths.exact(taskDir).get.requirement.isNull);
			assert(!writablePaths.exact(taskRoot).get.requirement.isNull);
			assert(!writablePaths.exact(mcpSocket).get.requirement.isNull);
			assert(!writablePaths.exact(memory).get.requirement.isNull);

			auto managedCheckout = buildPath(fixture.workspaceRoot, "readonly-managed");
			checkedTestGit(["-C", fixture.primaryRepo, "worktree", "add", "--detach",
				managedCheckout]);
			auto managedGitDir = checkedTestGit(["-C", managedCheckout, "rev-parse",
				"--path-format=absolute", "--git-dir"]);

			TaskData[int] readonlyTasks;
			readonlyTasks[2] = TaskData(2, "local", fixture.linkedCheckout);
			readonlyTasks[2].taskType = "readonly";
			readonlyTasks[2].agentName = "claude";
			readonlyTasks[2].parentTid = 1;
			readonlyTasks[2].worktreeTid = 1;
			auto readonlyRunner = gitMetadataTestRunner(&readonlyTasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), managedCheckout, managedCheckout, mcpSocket);
			auto readonly = readonlyRunner.prepareTaskSessionLaunch(2,
				new LinkedWorktreeSandboxTestAgent(), readonlyDef);
			auto readonlyPaths = readonly.processLaunch.sandbox.paths;
			assert(readonlyPaths.exact(fixture.linkedCheckout).get.effectiveMode == PathMode.ro);
			assert(readonlyPaths.exact(fixture.linkedGitDir).get.effectiveMode == PathMode.ro);
			assert(readonlyPaths.exact(managedCheckout).get.effectiveMode == PathMode.ro);
			assert(readonlyPaths.exact(managedGitDir.strip).get.effectiveMode == PathMode.ro);
			assert(readonlyPaths.exact(fixture.commonGitDir).get.effectiveMode == PathMode.ro);
			assert(readonlyPaths.exact(taskDir).get.effectiveMode == PathMode.rw);
			assert(readonlyPaths.exact(taskRoot).get.effectiveMode == PathMode.ro);
			assert(readonlyPaths.exact(mcpSocket).get.effectiveMode == PathMode.ro);
			assert(readonlyPaths.exact(memory).get.effectiveMode == PathMode.always_rw);
		});
}

unittest
{
	import std.algorithm : canFind;
	import std.file : write;

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-registry-conflicts",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  writable:\n"
				~ "    model_class: large\n");
			auto typeDef = catalog.getTaskTypesForProject(fixture.linkedCheckout)
				.byName("writable");
			assert(typeDef !is null);
			auto memory = buildPath(fixture.linkedCheckout, ".cydo", "memory");

			foreach (mode; [PathMode.ro, PathMode.tmpfs])
			{
				TaskData[int] tasks;
				tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
				tasks[1].taskType = "writable";
				tasks[1].agentName = "claude";
				auto workspaceSandbox = unrestrictedLaunchTestSandbox();
				workspaceSandbox.paths[memory] = mode;
				auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
					workspaceSandbox, "", fixture.linkedCheckout);
				bool thrown;
				try
					runner.prepareTaskSessionLaunch(1,
						new LinkedWorktreeSandboxTestAgent(), typeDef);
				catch (Exception e)
				{
					thrown = true;
					assert(e.msg.canFind(memory), e.msg);
					assert(e.msg.canFind("workspaceConfig"), e.msg);
					assert(e.msg.canFind("canonical memory"), e.msg);
				}
				assert(thrown);
			}

			auto mcpSocket = buildPath(fixture.root, "masked-parent-mcp.sock");
			write(mcpSocket, "");
			foreach (ancestorMode; [PathMode.rw, PathMode.tmpfs])
			{
				TaskData[int] tasks;
				tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
				tasks[1].taskType = "writable";
				tasks[1].agentName = "claude";
				auto workspaceSandbox = unrestrictedLaunchTestSandbox();
				workspaceSandbox.paths[fixture.root] = ancestorMode;
				auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
					workspaceSandbox, "", fixture.linkedCheckout, mcpSocket);
				auto launch = runner.prepareTaskSessionLaunch(1,
					new LinkedWorktreeSandboxTestAgent(), typeDef);
				auto paths = launch.processLaunch.sandbox.paths;
				auto taskDir = buildPath(fixture.root, "tasks", "task");
				auto taskRoot = dirName(taskDir);
				assert(paths.exact(fixture.root).get.effectiveMode == ancestorMode);
				assert(paths.exact(fixture.linkedCheckout).get.effectiveMode == PathMode.rw);
				assert(paths.exact(fixture.linkedGitDir).get.effectiveMode == PathMode.rw);
				assert(paths.exact(fixture.commonGitDir).get.effectiveMode == PathMode.rw);
				assert(paths.exact(taskDir).get.effectiveMode == PathMode.rw);
				assert(paths.exact(taskRoot).get.effectiveMode == PathMode.ro);
				assert(paths.exact(mcpSocket).get.effectiveMode == PathMode.ro);
				assert(paths.exact(buildPath(fixture.linkedCheckout, ".cydo", "memory"))
					.get.effectiveMode == PathMode.always_rw);
			}
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-git-requirement-joins",
		(GitMetadataLaunchFixture fixture) {
			auto base = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
				fixture.linkedCheckout, "base checkout");
			auto worktree = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
				fixture.primaryRepo, "active worktree");
			auto reachability = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
				fixture.linkedCheckout, "worktree-reachable checkout");
			SandboxPaths forward;
			launchSandbox.grantGitMetadata(forward, fixture.linkedCheckout, PathAccess.ro, base);
			launchSandbox.grantGitMetadata(forward, fixture.primaryRepo, PathAccess.rw, worktree);
			launchSandbox.grantGitMetadata(forward, fixture.linkedCheckout,
				PathAccess.alwaysRw, reachability);
			assert(forward.exact(fixture.commonGitDir).get.effectiveMode
				== PathMode.always_rw);

			SandboxPaths reverse;
			launchSandbox.grantGitMetadata(reverse, fixture.linkedCheckout,
				PathAccess.alwaysRw, reachability);
			launchSandbox.grantGitMetadata(reverse, fixture.primaryRepo, PathAccess.rw, worktree);
			launchSandbox.grantGitMetadata(reverse, fixture.linkedCheckout, PathAccess.ro, base);
			assert(reverse.exact(fixture.commonGitDir).get.effectiveMode
				== PathMode.always_rw);

			SandboxConfig configured;
			configured.paths[fixture.commonGitDir] = PathMode.always_rw;
			AgentSandboxConfig agent;
			agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env) {};
			agent.agentName = "test-agent";
			agent.workspaceName = "test-workspace";
			auto configuredSandbox = launchSandbox.resolveSandbox(SandboxConfig.init,
				SandboxConfig.init, configured, agent, "", "");
			launchSandbox.grantGitMetadata(configuredSandbox.paths, fixture.linkedCheckout,
				PathAccess.ro, base);
			auto configuredView = configuredSandbox.paths.exact(fixture.commonGitDir).get;
			assert(configuredView.declaration.get.mode == PathMode.always_rw);
			assert(configuredView.effectiveMode == PathMode.always_rw);
		});
}

unittest
{
	import std.algorithm : canFind;

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-git-metadata-conflicts",
		(GitMetadataLaunchFixture fixture) {
			auto modes = [PathMode.ro, PathMode.tmpfs, PathMode.empty_dir,
				PathMode.empty_file];
			auto modeClauses = ["configured ro declaration",
				"configured tmpfs declaration", "configured empty_dir declaration",
				"configured empty_file declaration"];
			auto accesses = [PathAccess.rw, PathAccess.alwaysRw];
			auto accessNames = ["rw", "alwaysRw"];

			foreach (modeIndex, mode; modes)
			foreach (accessIndex, access; accesses)
			{
				auto workspace = unrestrictedLaunchTestSandbox();
				workspace.paths[fixture.linkedGitDir] = mode;
				AgentSandboxConfig agent;
				agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env) {};
				agent.agentName = "selected-agent";
				agent.workspaceName = "selected-workspace";
				auto sandbox = launchSandbox.resolveSandbox(
					unrestrictedLaunchTestSandbox(), SandboxConfig.init, workspace,
					agent, "", "");
				auto baseOrigin = SandboxPathOrigin(
					SandboxPathOriginKind.launchRequirement, fixture.linkedCheckout,
					"linked checkout Git metadata");

				bool thrown;
				try
					launchSandbox.grantGitMetadata(sandbox.paths, fixture.linkedCheckout,
						access, baseOrigin);
				catch (Exception e)
				{
					thrown = true;
					foreach (fragment; [fixture.linkedGitDir, modeClauses[modeIndex],
						"workspaceConfig", "selected-workspace",
						"sandbox.paths (" ~ fixture.linkedGitDir ~ ")",
						accessNames[accessIndex], "launchRequirement",
						fixture.linkedCheckout,
						"linked checkout Git metadata --git-dir"])
						assert(e.msg.canFind(fragment), e.msg);
					assert(!e.msg.canFind("--git-common-dir"), e.msg);
				}
				assert(thrown);
				assert(sandbox.paths.exact(fixture.commonGitDir).isNull);
			}
		});
}

unittest
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;
	import std.file : exists, mkdirRecurse, remove, symlink, write;
	import std.process : environment;

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-relocated-task-paths",
		(GitMetadataLaunchFixture fixture) {
			auto physicalTaskRoot = buildPath(fixture.root, "moved", "tasks");
			auto logicalTaskRoot = buildPath(fixture.workspaceRoot, ".cydo", "tasks");
			auto logicalTaskDir = buildPath(logicalTaskRoot, "task");
			auto physicalTaskDir = buildPath(physicalTaskRoot, "task");
			mkdirRecurse(physicalTaskRoot);
			mkdirRecurse(buildPath(fixture.workspaceRoot, ".cydo"));
			symlink(physicalTaskRoot, logicalTaskRoot);

			auto fakeBwrap = buildPath(fixture.root, "bwrap");
			write(fakeBwrap, "");

			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  writable:\n"
				~ "    model_class: large\n");
			auto typeDef = catalog.getTaskTypesForProject(fixture.linkedCheckout)
				.byName("writable");
			assert(typeDef !is null);
			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "writable";
			tasks[1].agentName = "claude";
			auto workspaceSandbox = unrestrictedLaunchTestSandbox();
			workspaceSandbox.isolate_filesystem = SetInfo!bool(true);
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				workspaceSandbox, "", fixture.linkedCheckout, "", logicalTaskDir,
				bwrapCandidates: Nullable!(string[])([fakeBwrap]));
			auto launch = runner.prepareTaskSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);
			scope (exit)
				foreach (tempFile; launch.processLaunch.sandbox.tempFiles)
					if (exists(tempFile))
						remove(tempFile);
			assert(launch.processLaunch.cmdPrefix.canFind([
				"--ro-bind", physicalTaskRoot, physicalTaskRoot]));
			assert(launch.processLaunch.cmdPrefix.canFind([
				"--bind", physicalTaskDir, physicalTaskDir]));
			assert(!launch.processLaunch.cmdPrefix.canFind(logicalTaskRoot));
			assert(!launch.processLaunch.cmdPrefix.canFind(logicalTaskDir));
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-managed-linked-worktree",
		(GitMetadataLaunchFixture fixture) {
			auto managedCheckout = buildPath(fixture.workspaceRoot, "managed");
			checkedTestGit(["-C", fixture.primaryRepo, "worktree", "add", "--detach",
				managedCheckout]);
			auto managedGitDir = checkedTestGit(["-C", managedCheckout, "rev-parse",
				"--path-format=absolute", "--git-dir"]);

			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  managed:\n"
				~ "    model_class: large\n");
			auto taskTypes = catalog.getTaskTypesForProject(fixture.linkedCheckout);
			auto typeDef = taskTypes.byName("managed");
			assert(typeDef !is null);
			auto reachesWorktree = catalog.reachesWorktreeFor(fixture.linkedCheckout);
			assert(reachesWorktree !is null && !reachesWorktree["managed"]);

			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "managed";
			tasks[1].agentName = "claude";
			tasks[1].worktreeTid = 1;

			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), managedCheckout, managedCheckout);
			auto launch = runner.prepareTaskSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);
			auto workDirMode = launch.processLaunch.sandbox.paths.exact(fixture.linkedCheckout);
			auto baseGitMode = launch.processLaunch.sandbox.paths.exact(fixture.linkedGitDir);
			auto worktreeMode = launch.processLaunch.sandbox.paths.exact(managedCheckout);
			auto managedGitMode = launch.processLaunch.sandbox.paths.exact(managedGitDir.strip);
			auto commonGitMode = launch.processLaunch.sandbox.paths.exact(fixture.commonGitDir);
			assert(!workDirMode.isNull);
			assert(!baseGitMode.isNull);
			assert(!worktreeMode.isNull);
			assert(!managedGitMode.isNull);
			assert(!commonGitMode.isNull);
			assert(workDirMode.get.effectiveMode == PathMode.ro);
			assert(baseGitMode.get.effectiveMode == PathMode.ro);
			assert(worktreeMode.get.effectiveMode == PathMode.rw);
			assert(managedGitMode.get.effectiveMode == PathMode.rw);
			assert(commonGitMode.get.effectiveMode == PathMode.rw);
		});
}

version (unittest) private void assertReadOnlyManagedWorktreeAccess(scope ref const(ScopedEnv) gitEnv,
	string fixtureName, int tid, int parentTid, PathMode expectedMode)
{
	import std.conv : to;
	import std.file : mkdirRecurse;

	withGitMetadataLaunchFixture(gitEnv, fixtureName, (GitMetadataLaunchFixture fixture) {
		auto tasksRoot = buildPath(fixture.root, "tasks");
		auto ownerTaskDir = buildPath(tasksRoot, "1");
		mkdirRecurse(ownerTaskDir);
		auto managedCheckout = buildPath(ownerTaskDir, "worktree");
		checkedTestGit(["-C", fixture.primaryRepo, "worktree", "add", "--detach",
			managedCheckout]);
		auto managedGitDir = checkedTestGit(["-C", managedCheckout, "rev-parse",
			"--path-format=absolute", "--git-dir"]);

		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types:\n"
			~ "  readonly:\n"
			~ "    model_class: large\n"
			~ "    read_only: true\n");
		auto typeDef = catalog.getTaskTypesForProject(fixture.linkedCheckout).byName("readonly");
		assert(typeDef !is null);

		TaskData[int] tasks;
		tasks[tid] = TaskData(tid, "local", fixture.linkedCheckout);
		tasks[tid].taskType = "readonly";
		tasks[tid].agentName = "claude";
		tasks[tid].parentTid = parentTid;
		tasks[tid].worktreeTid = 1;

		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), managedCheckout, managedCheckout,
			taskDirPath: buildPath(tasksRoot, tid.to!string));
		auto launch = runner.prepareTaskSessionLaunch(tid,
			new LinkedWorktreeSandboxTestAgent(), typeDef);
		auto paths = launch.processLaunch.sandbox.paths;
		auto checkoutMode = paths.exact(fixture.linkedCheckout);
		auto worktreeMode = paths.exact(managedCheckout);
		auto gitDirMode = paths.exact(managedGitDir.strip);
		assert(!checkoutMode.isNull && checkoutMode.get.effectiveMode == PathMode.ro,
			"Base checkout must be mounted read-only");
		assert(!worktreeMode.isNull && worktreeMode.get.effectiveMode == expectedMode,
			"Managed worktree must be mounted " ~ expectedMode.to!string);
		assert(!gitDirMode.isNull && gitDirMode.get.effectiveMode == expectedMode,
			"Managed worktree Git directory must be mounted " ~ expectedMode.to!string);
	});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertReadOnlyManagedWorktreeAccess(gitEnv, "cydo-task-runner-readonly-owned-worktree",
		1, 0, PathMode.rw);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertReadOnlyManagedWorktreeAccess(gitEnv, "cydo-task-runner-readonly-shared-worktree",
		2, 1, PathMode.ro);
}

unittest
{
	import std.algorithm : canFind;

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-create-worktree-tool",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  parent:\n"
				~ "    model_class: large\n"
				~ "    creatable_tasks:\n"
				~ "      child:\n"
				~ "        worktree: require\n"
				~ "        prompt_template: prompts/blank.md\n"
				~ "  fork_only:\n"
				~ "    model_class: large\n"
				~ "    creatable_tasks:\n"
				~ "      child:\n"
				~ "        worktree: fork\n"
				~ "        prompt_template: prompts/blank.md\n"
				~ "  child:\n"
				~ "    model_class: large\n");
			auto types = catalog.getTaskTypesForProject(fixture.primaryRepo);

			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.primaryRepo);
			auto task = &tasks[1];
			task.taskType = "parent";
			task.agentName = "claude";
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), fixture.linkedCheckout, fixture.primaryRepo);

			bool offersCreateWorktree()
			{
				auto typeDef = types.byName(task.taskType);
				assert(typeDef !is null);
				auto launch = runner.prepareTaskSessionLaunch(1,
					new LinkedWorktreeSandboxTestAgent(), typeDef);
				return launch.sessionConfig.includeTools.canFind("CreateWorktree");
			}

			assert(offersCreateWorktree());
			task.worktreeTid = 1;
			assert(!offersCreateWorktree());
			task.worktreeTid = 0;
			task.parentTid = 5;
			assert(!offersCreateWorktree());
			task.parentTid = 0;
			task.taskType = "fork_only";
			assert(!offersCreateWorktree());
		});
}

unittest
{
	import std.algorithm : canFind;

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-create-worktree-cycle",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  b:\n"
				~ "    model_class: large\n"
				~ "    read_only: true\n"
				~ "    creatable_tasks:\n"
				~ "      a:\n"
				~ "        prompt_template: prompts/blank.md\n"
				~ "      child:\n"
				~ "        worktree: require\n"
				~ "        prompt_template: prompts/blank.md\n"
				~ "  a:\n"
				~ "    model_class: large\n"
				~ "    read_only: true\n"
				~ "    creatable_tasks:\n"
				~ "      b:\n"
				~ "        prompt_template: prompts/blank.md\n"
				~ "  child:\n"
				~ "    model_class: large\n");
			auto types = catalog.getTaskTypesForProject(fixture.linkedCheckout);
			auto typeDef = types.byName("a");
			assert(typeDef !is null);

			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "a";
			tasks[1].agentName = "claude";

			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout);
			auto launch = runner.prepareTaskSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);

			assert(launch.sessionConfig.includeTools.canFind("CreateWorktree"));
			auto paths = launch.processLaunch.sandbox.paths;
			assert(paths.exact(fixture.linkedGitDir).get.effectiveMode == PathMode.always_rw,
				"CreateWorktree requires writable checkout Git metadata");
			assert(paths.exact(fixture.commonGitDir).get.effectiveMode == PathMode.always_rw);
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-reaches-worktree-git-metadata",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  parent:\n"
				~ "    model_class: large\n"
				~ "    read_only: true\n"
				~ "    creatable_tasks:\n"
				~ "      child:\n"
				~ "        task_type: child\n"
				~ "        worktree: require\n"
				~ "        prompt_template: prompts/blank.md\n"
				~ "  child:\n"
				~ "    model_class: large\n");
			auto taskTypes = catalog.getTaskTypesForProject(fixture.linkedCheckout);
			auto typeDef = taskTypes.byName("parent");
			assert(typeDef !is null);
			auto reachesWorktree = catalog.reachesWorktreeFor(fixture.linkedCheckout);
			assert(reachesWorktree !is null && reachesWorktree["parent"]);

			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "parent";
			tasks[1].agentName = "claude";

			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout);
			auto launch = runner.prepareTaskSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);
			auto workDirMode = launch.processLaunch.sandbox.paths.exact(fixture.linkedCheckout);
			auto gitDirMode = launch.processLaunch.sandbox.paths.exact(fixture.linkedGitDir);
			auto commonGitMode = launch.processLaunch.sandbox.paths.exact(fixture.commonGitDir);
			assert(!workDirMode.isNull);
			assert(!gitDirMode.isNull);
			assert(!commonGitMode.isNull);
			assert(workDirMode.get.effectiveMode == PathMode.ro);
			assert(gitDirMode.get.effectiveMode == PathMode.always_rw);
			assert(commonGitMode.get.effectiveMode == PathMode.always_rw);
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-non-git-managed-worktree",
		(GitMetadataLaunchFixture fixture) {
			import std.algorithm : canFind;
			import std.file : mkdirRecurse;

			auto worktreePath = buildPath(fixture.root, "plain-worktree");
			mkdirRecurse(worktreePath);

			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  managed:\n"
				~ "    model_class: large\n");
			auto taskTypes = catalog.getTaskTypesForProject(fixture.linkedCheckout);
			auto typeDef = taskTypes.byName("managed");
			assert(typeDef !is null);

			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "managed";
			tasks[1].agentName = "claude";
			tasks[1].worktreeTid = 1;

			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), worktreePath, worktreePath);
			bool threw;
			try
				runner.prepareTaskSessionLaunch(1, new LinkedWorktreeSandboxTestAgent(), typeDef);
			catch (Exception e)
			{
				threw = true;
				assert(e.msg.canFind(worktreePath));
				assert(e.msg.canFind("--git-dir"));
			}
			assert(threw);
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-non-git-reaches-worktree",
		(GitMetadataLaunchFixture fixture) {
			import std.file : mkdirRecurse;

			auto projectPath = buildPath(fixture.workspaceRoot, "plain-project");
			mkdirRecurse(projectPath);

			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  parent:\n"
				~ "    model_class: large\n"
				~ "    creatable_tasks:\n"
				~ "      child:\n"
				~ "        task_type: child\n"
				~ "        worktree: require\n"
				~ "        prompt_template: prompts/blank.md\n"
				~ "  child:\n"
				~ "    model_class: large\n");
			auto taskTypes = catalog.getTaskTypesForProject(projectPath);
			auto typeDef = taskTypes.byName("parent");
			assert(typeDef !is null);
			auto reachesWorktree = catalog.reachesWorktreeFor(projectPath);
			assert(reachesWorktree !is null && reachesWorktree["parent"]);

			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", projectPath);
			tasks[1].taskType = "parent";
			tasks[1].agentName = "claude";
			assert(!tasks[1].isGitCheckout);

			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", projectPath);
			// A non-Git project may launch a worktree-reaching parent; only an
			// actually requested worktree child can fail. No metadata is granted.
			auto launch = runner.prepareTaskSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);
			auto projectMode = launch.processLaunch.sandbox.paths.exact(projectPath);
			assert(!projectMode.isNull);
			assert(projectMode.get.effectiveMode == PathMode.rw);
			assert(launch.processLaunch.sandbox.paths.exact(fixture.commonGitDir).isNull);
		});
}

version (unittest) class YieldGateTestSession : AgentSession
{
	Promise!void setModel(ModelChange change) { assert(false, "Live model changes are unsupported"); }

	void delegate(TranslatedEvent) outputCallback;
	void delegate(int) exitCallback;
	int stdinCloses;
	int submissions;

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content,
		string correlationId = null, bool isContextBootstrap = false,
		string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		++submissions;
		return resolve(AgentSubmissionReceipt.localEnqueued);
	}
	void invalidatePendingSubmittedMessages() {}
	@property bool supportsImages() const { return false; }
	void interrupt() {}

	bool kill() { return true; }
	EndMode[] endModes;
	void end(EndMode mode)
	{
		endModes ~= mode;
		++stdinCloses;
		beginEnding(EndingCause.requested);
	}
	private SessionEnding ending_;
	@property void onReaped(void delegate() callback) {}
	@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }
	void beginEnding(EndingCause cause)
	{
		if (ending_.begin(cause))
			ending_.notify("test ending");
	}
	@property bool stdinClosed() const { return stdinCloses != 0; }
	@property bool canKill() const { return true; }
	@property string killScope() const { return "test process"; }
	@property void onNativeSessionStarted(void delegate(string) callback) {}
	@property void onOutput(void delegate(TranslatedEvent) callback) { outputCallback = callback; }
	@property string startupFailure() { return null; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	Nullable!MemoryKill memoryKillAtExit;
	bool nativeSessionResumableAtExit;
	@property bool nativeSessionResumable() { return nativeSessionResumableAtExit; }
	@property Nullable!MemoryKill memoryKill() { return memoryKillAtExit; }
	@property Nullable!ExecFailure execFailure() { return Nullable!ExecFailure.init; }
	void delegate(string) stderr;
	@property void onStderr(void delegate(string) callback) { stderr = callback; }
	@property void onExit(void delegate(int) callback) { exitCallback = callback; }
	@property void onToolCallsAbandoned(void delegate() dg) {}
	@property bool toolCallsSurviveStdinClose() { return false; }
	@property bool alive() { return true; }
	@property bool inputClosed() { return stdinClosed; }
	@property const(BackgroundWork)[] backgroundWork() { return null; }

	void result(bool failed = false, string text = "done",
		string errorFields = `"subtype":"error","is_error":true,"errors":["first detail","π second detail"]`)
	{
		enum successFields = `"subtype":"success"`;
		outputCallback(TranslatedEvent(`{"type":"turn/result",`
			~ (failed ? errorFields : successFields) ~ `,"result":` ~ toJson(text) ~ "}", null));
	}

	void exit(int code)
	{
		beginEnding(EndingCause.exited);
		exitCallback(code);
	}
}

version (unittest) private final class SynchronousCloseTestSession : YieldGateTestSession
{
	void delegate() abandonCallback;
	bool exitOnClose = true;
	private bool alive_ = true;

	override void end(EndMode mode)
	{
		endModes ~= mode;
		beginEnding(EndingCause.requested);
		if (exitOnClose)
		{
			alive_ = false;
			exit(0);
		}
	}

	override @property bool alive() { return alive_; }
	override @property void onToolCallsAbandoned(void delegate() callback)
	{
		abandonCallback = callback;
	}
}

version (unittest) private final class SynchronousCloseTestAgent : ClaudeCodeAgent
{
	SynchronousCloseTestSession session;

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config = SessionConfig.init)
	{
		session = new SynchronousCloseTestSession;
		return session;
	}
}

version (unittest) final class YieldGateTestAgent : ClaudeCodeAgent
{
	YieldGateTestSession session;

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config = SessionConfig.init)
	{
		import std.file : write;
		write(buildPath(launch.sandbox.sharedTmpPath, "agent-first-write"), "agent");
		session = new YieldGateTestSession;
		return session;
	}
}

unittest
{

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-end-before-turn-result",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n  runner:\n    model_class: large\n");
			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			auto task = &tasks[1];
			task.taskType = "runner";
			task.agentName = "claude";
			task.status = TaskStatus.alive;
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), fixture.linkedCheckout, fixture.linkedCheckout);
			scope (exit) runner.cleanupTaskLaunch(task);
			auto agent = new YieldGateTestAgent;
			int mailboxPumps, completions;
			with (runner.host_)
			{
				agentForTask = (int tid) => agent;

				touchAndPersistLastActive = (int tid) {};
				persistResultText = (int tid, string result) {};
				shuttingDown = () => false;
				broadcastTask = (int tid, TranslatedEvent event) {};
				startJsonlWatch = (int tid) {};
				broadcastHistoryOperations = (int tid) {};
				failPendingPermissionPromptOnExit = (int tid) {};
				publishTaskSnapshot = (int tid) {};
				hasLiveBatchOwner = (int tid) => true;
				pump = (int tid) {
					++mailboxPumps;
					return false;
				};
				onTaskTurnCompletedAlive = (int tid) { ++completions; };
			}

			task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1));
			runner.resumeTask(1).ignoreResult();
			drainNextTicks();
			runner.endTask(1);
			assert(agent.session.stdinCloses == 0);
			const statusBeforeResult = task.status;

			agent.session.result(true, "failed");

			assert(agent.session.stdinCloses == 0);
			assert(task.status == statusBeforeResult && completions == 0);
			assert(task.processQueue.deadPending);
			assert(mailboxPumps == 0 && agent.session.submissions == 0);
			assert(task.hadTurnResult && task.lastTurnFailed && task.resultText == "failed");
			TaskStatus exitStatus;
			runner.applyStoppedTaskStatus(1, task, 0,
				(int, TaskStatus[], TaskStatus target, TaskNotificationChange) {
					exitStatus = target;
				});
			assert(exitStatus == TaskStatus.failed);
			drainNextTicks();
			assert(agent.session.stdinCloses == 1);
		});
}

version (unittest) private void assertYieldGateRunnerCase(scope ref const(ScopedEnv) gitEnv,
	string caseName, bool outputsPresent, bool consumerWaiting, bool failedTurn,
	int exitCode, bool continuation, bool onYield, bool secondExit,
	bool retryFails = false, bool highDisk = false, bool deferredScan = false,
	string staleMode = null, bool rejectScan = false,
	bool bothNagged = false, bool diskFirstThenMissing = false,
	bool laterHigh = false, bool laterMissing = false,
	bool diskRetryFails = false, bool heldEventAtIdle = false,
	bool unansweredFollowUp = false, bool branchOff = false,
	bool isolateFilesystem = false, bool repeatReminderTurn = false, bool userEnd = false,
	TaskStatus statusAtEnd = TaskStatus.active, bool overlappingSubtask = false,
	bool failDiskSetup = false)
{
	import ae.net.asockets : onNextTick, socketManager;
	import std.algorithm.searching : canFind;
	import std.conv : to;
	import std.file : readText, write;
	import cydo.runtime.storage.disk_usage : DiskScanInput, DiskSymlink, measureDiskUsage;
	import cydo.runtime.storage.nix_roots : NixClosureEntry;
	import cydo.workflow.sessions.shared_tmp_runs : SharedTmpExclusivity;
	import std.process : environment;
	import configy.attributes : SetInfo;
	import cydo.domain.task_types.definition : substituteVars;
	import cydo.domain.tasks.yield_gate : YieldGate;
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.mcp : McpResult, ToolCallCancellation;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.workflow.tools.backend : WorkflowToolsBackend, WorkflowToolsHost;
	import cydo.runtime.config : AgentConfig, WorkspaceConfig;
	import cydo.workflow.sessions.yield_gates : evaluateWorktreeBranchGate;
	import cydo.workflow.workspace.worktree : WorktreeHeadStatus;

	withGitMetadataLaunchFixture(gitEnv, "cydo-yield-gate-" ~ caseName,
		(GitMetadataLaunchFixture fixture) {
			ScopedEnv pathEnv;
			if (isolateFilesystem)
			{
				// The test agent never executes the sandbox command.
				auto fakeBin = buildPath(fixture.root, "bin");
				mkdirRecurse(fakeBin);
				write(buildPath(fakeBin, "bwrap"), "");
				pathEnv = ScopedEnv(["PATH": fakeBin ~ ":" ~ environment.get("PATH", "")]);
			}
			auto yaml = "task_types:\n"
				~ "  runner:\n"
				~ "    model_class: large\n";
			if (onYield)
				yaml ~= "    on_yield:\n      task_type: next\n      prompt_template: prompts/blank.md\n"
					~ "  next:\n    model_class: large\n";
			auto catalog = gitMetadataTaskCatalog(fixture, yaml);
			auto config = new CydoConfig;
			config.sandbox = unrestrictedLaunchTestSandbox();
			AgentConfig configuredAgent;
			configuredAgent.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
			configuredAgent.sandbox = unrestrictedLaunchTestSandbox();
			configuredAgent.sandbox.env = [
				"HOME": buildPath(fixture.root, "home"),
				"CLAUDE_CONFIG_DIR": buildPath(fixture.root, "claude-profile"),
			];
			config.agents["claude"] = configuredAgent;
			auto workspaceSandbox = unrestrictedLaunchTestSandbox();
			workspaceSandbox.isolate_filesystem = SetInfo!bool(isolateFilesystem);
			config.workspaces = [WorkspaceConfig(name: "local", root: fixture.workspaceRoot,
				sandbox: workspaceSandbox)];

			auto persistence = Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast);
			assert(persistence.createTask("local", fixture.linkedCheckout) == 1);
			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "runner";
			tasks[1].agentName = "claude";
			tasks[1].status = TaskStatus.active;
			if (bothNagged)
			{
				auto mask = tasks[1].naggedYieldGates;
				mask.mark(YieldGate.outputs);
				mask.mark(YieldGate.diskCleanup);
				tasks[1].naggedYieldGates = mask;
				persistence.setYieldGatesNagged(1, mask);
				assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
					.loadTasks()[0].naggedYieldGates.bits == 3);
			}
			auto agent = new YieldGateTestAgent;
			bool keptQuestions;
			int checks, scans, retries, diskRetries, deliveries, failedDeliveries,
				continuations,
				onYieldContinuations;
			auto pendingScan = deferredScan ? new Promise!DiskEvaluation : null;
			auto diskRetryError = new Exception("simulated disk retry failure");
			enum diskSetupError = "simulated disk setup failure";
			bool diskSetupFailureArmed;
			SharedTmpRuns.Run exitedRun;
			int diagnostics;
			DiskEvaluation diskEvaluation;
			diskEvaluation.usage.totalBytes = highDisk ? 10_485_760 : 0;
			auto sharedTmp = buildPath(fixture.root, "shared-tmp");
			auto hostTemporaryDir = buildPath(sharedTmp, "cydo-task-1");
			auto hostLink = buildPath(hostTemporaryDir, "result");
			enum storePath = "/nix/store/example";
			diskEvaluation.usage.symlinks = [DiskSymlink(hostLink, storePath, "")];
			diskEvaluation.nix.entries = [NixClosureEntry([hostLink], storePath, 1)];
			YieldGate[] retryGates;
			WorkflowToolsBackend backend;
			auto lifecycle = TaskLifecycle(
				getTask: (int tid) => tid in tasks,
				persistStatus: &persistence.setLifecycleStatus,
				onTaskTerminal: (int tid) => backend.onTaskTerminal(tid),
			);
			TaskSessionRunner runner;
			runner = new TaskSessionRunner(TaskSessionRunnerHost(
				runtimeBase: RuntimeDirBase(fixture.root, "cydo"),
				getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
				taskDir: (const TaskData* td) => buildPath(fixture.root, "tasks", "task"),
				outputPath: (const TaskData* td) => buildPath(fixture.root, "tasks", "task", "output.md"),
				effectiveCwd: (const TaskData* td) => fixture.linkedCheckout,
				worktreePath: (const TaskData* td) => "",
				currentConfig: () => config,
				currentAgentScopeHost: () => Nullable!AgentScopeHost.init,
				permissionSettings: (string agentName, string workspaceName) => PermissionSettings.init,
				reportMcpToolDescriptionLimit: (string path, string type,
					ToolDescriptionViolation[] violations) {},
				resolveSharedTmpPath: (int tid) {
					if (diskSetupFailureArmed)
					{
						assert(tid == 1);
						auto pending = tid in runner.pendingDiskExits_;
						assert(pending !is null);
						exitedRun = pending.sharedTmpRun;
						diskSetupFailureArmed = false;
						throw new Exception(diskSetupError);
					}
					return sharedTmp;
				},
				mcpSocketPath: () => "",
				agentForTask: (int tid) => agent,
				tryAgentForTask: (int tid) => agent,
				broadcastTask: (int tid, TranslatedEvent event) {},
				appendTaskDiagnostic: (int tid, string subject, string body) {
					diagnostics++;
					assert(subject == (diskRetryFails
						? "Failed to request disk cleanup" : "Disk usage evaluation failed"));
					assert(body == (diskRetryFails
						? "simulated disk retry failure"
						: failDiskSetup ? diskSetupError : "simulated disk scan failure"));
				},
				publishTaskSnapshot: (int tid) {},
				hasLiveBatchOwner: (int tid) =>
					backend is null ? consumerWaiting : backend.hasLiveBatchOwner(tid),
				hasPendingChildQuestion: (int tid) =>
					backend !is null && backend.hasPendingChildQuestion(tid),
				failPresentedChildQuestions: (int tid, string reason) {
					backend.failPresentedChildQuestions(tid, reason);
				},
				sendPendingChildAnswerReminder: (int tid, AgentSession target) =>
					backend !is null && backend.sendPendingChildAnswerReminder(tid, target),
				checkOutputGate: (int tid) {
					checks++;
					return YieldGateFinding(YieldGate.outputs,
						outputsPresent ? null : "missing report");
				},
				checkWorktreeBranchGate: (int tid) {
					assert(tid == 1);
					auto status = WorktreeHeadStatus(branchOff ? "abc" : null, "", "abc");
					return evaluateWorktreeBranchGate(status, fixture.linkedCheckout, 7);
				},
				evaluateDiskUsage: (int tid) {
					scans++;
					if (staleMode == "relaunch" && scans > 1)
						return resolve(DiskEvaluation.init);
					return deferredScan ? pendingScan : resolve(diskEvaluation);
				},
				finalizeCompletedSubTask: (int tid) {
					deliveries++;
					tasks[tid].status = TaskStatus.completed;
					return true;
				},
				recordChildTerminal: (int tid) {
					failedDeliveries++;
					return true;
				},
				failSessionQuestionsOnExit: (int tid, bool plannedContinuation) {
					keptQuestions = plannedContinuation;
				},
				failPendingPermissionPromptOnExit: (int tid) {},
				abandonToolCalls: (int tid) {},
				closeToolCalls: (int tid) {},
				openToolCalls: (int tid) {},
				pump: (int tid) => backend !is null && backend.pump(tid),
				cancelExitBackgroundWork: (int tid) {},
				resetHistoryWatermarkAfterExit: (int tid) => false,
				touchAndPersistLastActive: (int tid) {},
				transitionTask: (int tid, TaskStatus from, TaskStatus to,
					TaskNotificationChange change) { tasks[tid].status = to; },
				transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to,
					TaskNotificationChange change) {
					if (repeatReminderTurn)
						lifecycle.applyTransition(tid, from, to, change);
					else
						tasks[tid].status = to;
				},
				persistResultText: &persistence.setResultText,
				persistYieldedOutcome: &persistence.setYieldedOutcome,
				markYieldGateNagged: (int tid, YieldGate gate) {
					auto mask = tasks[tid].naggedYieldGates;
					mask.mark(gate);
					persistence.setYieldGatesNagged(tid, mask);
					tasks[tid].naggedYieldGates = mask;
				},
				requestYieldGateRetry: (int tid, YieldGateFinding finding) {
					if (heldEventAtIdle)
						assert(deliveries == 0 && failedDeliveries == 0);
					auto storedMask = Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
						.loadTasks()[0].naggedYieldGates;
					assert(storedMask.contains(finding.gate));
					if (finding.gate == YieldGate.outputs)
						assert(finding.detail == "missing report");
					else if (finding.gate == YieldGate.worktreeBranch)
					{
						assert(finding.vars["worktree_path"] == fixture.linkedCheckout);
						assert(finding.vars["branch"] == "cydo/7");
						assert(finding.vars["head"] == "a detached HEAD at abc");
						auto templatePath = buildPath(repositoryTestPath("defs"),
							"gates", "worktree_branch.md");
						auto body = substituteVars(readText(templatePath), finding.vars);
						assert(body.canFind("Your worktree " ~ fixture.linkedCheckout
							~ " is assigned the branch `cydo/7`"));
						assert(body.canFind("on a detached HEAD at abc."));
						assert(body.canFind("`git switch -C cydo/7`"));
						assert(storedMask.bits == (outputsPresent ? 4 : 5));
					}
					else
					{
						assert(finding.gate == YieldGate.diskCleanup);
						assert(finding.vars["total_bytes"] == "10485760");
						if (overlappingSubtask)
							assert(finding.vars["shared_tmp_attribution"] == "own_and_subtasks");
						auto templatePath = buildPath(repositoryTestPath("defs"),
							"gates", "disk_cleanup.md");
						auto body = substituteVars(readText(templatePath), finding.vars);
						auto temporaryDir = isolateFilesystem ? "/tmp/cydo-task-1" : hostTemporaryDir;
						assert(body.canFind("\nTemporary directory " ~ temporaryDir ~ ": 0 bytes\n"), body);
						assert(body.canFind("\n1 " ~ storePath ~ " "
							~ buildPath(temporaryDir, "result") ~ "\n"), body);
						diskRetries++;
					}
					retryGates ~= finding.gate;
					retries++;
					if (retryFails && finding.gate == YieldGate.outputs)
						throw new Exception("simulated retry submission failure");
					if (diskRetryFails && finding.gate == YieldGate.diskCleanup)
						throw diskRetryError;
				},
				spawnContinuation: (int tid) { continuations++; },
				spawnOnYieldContinuation: (int tid) { onYieldContinuations++; },
				emitTaskReload: (int tid) {},
				ingestTranscriptRows: (int tid, const(string)[] rows) {},
				startJsonlWatch: (int tid) {},
				broadcastHistoryOperations: (int tid) {},
				ensureHistoryLoadedForExit: (int tid) => Nullable!TaskHistoryResolution.init,
				finalReconcileJsonlIfPresent: (int tid, Nullable!TaskHistoryResolution r) {},
				stopJsonlWatch: (int tid) {},
				shuttingDown: () => false,
				taskTypeCatalog: catalog,
			));

			tasks[1].processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1));
			if (heldEventAtIdle || unansweredFollowUp)
			{
				assert(persistence.createTask("local", fixture.linkedCheckout) == 2);
				persistence.setParentTid(1, 2);
				persistence.setRelationType(1, "subtask");
				tasks[2] = TaskData(2, "local", fixture.linkedCheckout);
				tasks[2].status = TaskStatus.active;
				tasks[1].parentTid = 2;
				tasks[1].relationType = "subtask";
			}

			if (unansweredFollowUp)
			{
				enum question = "What did you verify?";
				tasks[1].status = TaskStatus.completed;
				string[] presented, reminders, batchSends;
				auto reminderAcceptance = new Promise!SubmissionOutcome;
				auto batchAcceptance = new Promise!SubmissionOutcome;
				assert(persistence.createTask("local", fixture.linkedCheckout) == 3);
				tasks[3] = TaskData(3, "local", fixture.linkedCheckout);
				tasks[3].parentTid = 1;
				tasks[3].status = TaskStatus.active;
				persistence.addTaskDep(1, 3, 1, 0);
				backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
					getTask: (int tid) => withTestProcessQueue(tid in tasks),
					shuttingDown: () => false,
					afterWorkspacesSettled: lookup => resolve().then(lookup),
					tasksShareWorkspace: (int asker, int answerer) => true,
					persistInsertQuestion: &persistence.insertQuestion,
					persistRemindQuestion: &persistence.remindQuestion,
					persistTaskDepResult: &persistence.setTaskDepResult,
					persistDeleteQuestion: &persistence.deleteQuestion,
					loadTaskDeps: &persistence.loadTaskDeps,
					loadQuestions: &persistence.loadQuestions,
					persistRemoveTaskBatch: &persistence.removeTaskBatch,
					outputPath: (const TaskData* td) => "",
					taskProducesCommitOutput: (string projectPath, string taskType) => false,
					onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
					transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to,
						TaskNotificationChange change) {
						assert(from.canFind(tasks[tid].status));
						tasks[tid].status = to;
					},
					broadcastFocusHint: (int asker, int answerer) {},
					broadcastTaskUpdate: (int tid) {},
					wakeSession: (int tid, TaskWakeWrite write) {
						assert(tid == 1);
						return runner.wakeSession(tid, write);
					},
					systemKeyword: () => "SYSTEM",
					readPromptFile: (string path, string projectPath, string[string] vars) =>
						vars[path == "prompts/follow_up_from_parent.md" ? "message" : "question"],
					buildKnownSystemMessageMeta: (KnownSystemMessageKind kind,
						string subject, string[string] vars, string bodyVar) => "{}",
					sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
						string meta, string nonce, void delegate(TaskData*) commit) {
						assert(tid == 1 && blocks.length == 1);
						if (nonce == "batch:1")
						{
							batchSends ~= blocks[0].text;
							return batchAcceptance.then((SubmissionOutcome outcome) =>
								receiveForTest(&tasks[tid], claim, outcome,
									runner.sessionForTask(tid) is target && !runner.sessionEnding(tid), commit));
						}
						tasks[tid].status = TaskStatus.active;
						presented ~= blocks[0].text;
						if (commit !is null) commit(&tasks[tid]);
						tasks[tid].turns.accept(claim);
						return resolve(SubmissionOutcome());
					},
					sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
						const(ContentBlock)[] broadcastContent, string meta, string nonce, void delegate(TaskData*) commit) {
						assert(tid == 1 && blocks.length == 1);
						reminders ~= blocks[0].text;
						return reminderAcceptance.then((SubmissionOutcome outcome) =>
							receiveForTest(&tasks[tid], claim, outcome,
								runner.sessionForTask(tid) is target && !runner.sessionEnding(tid), commit));
					},
				));

				backend.rebuildWaits();
				McpResult askResult;
				backend.handleAsk("2", null, question, 1, new ToolCallCancellation)
					.then((McpResult result) { askResult = result; }).ignoreResult();
				socketManager.loop();
				assert(presented.length == 1 && presented[0].canFind(question));
				assert(backend.hasPendingChildQuestion(1));
				assert(!backend.hasLiveBatchOwner(1) && !backend.hasBatchChild(1));
				assert(reminders.length == 0);

				if (failedTurn)
				{
					import std.format : format;

					// This fixture only drives the answerer's session.
					tasks[2].turns.observeTurn();
					if (continuation)
						tasks[1].pendingContinuation = new PendingContinuation(
							PendingContinuation.Kind.switchMode, "next");
					agent.session.result(true);
					socketManager.loop();
					assert(tasks[1].lastTurnFailed);
					auto afterFirstError = reminders.length;
					if (!agent.session.stdinClosed)
					{
						agent.session.result(true);
						socketManager.loop();
					}
					assert(reminders.length == 0,
						format!"Expected no answer reminders after error turns. After first: %s. Total: %s. Prompts: %s"(
							afterFirstError, reminders.length, reminders));
					assert(agent.session.stdinClosed);
					assert(backend.hasPendingChildQuestion(1) == continuation);
					return;
				}

				agent.session.result();
				socketManager.loop();
				assert(tasks[1].status == TaskStatus.active,
					"an unanswered follow-up must keep the reawakened subtask active");
				assert(reminders.length == 1 && reminders[0].canFind(question),
					"idle must send the existing answer reminder");
				assert(!agent.session.stdinClosed);
				if (repeatReminderTurn)
				{
					auto questions = persistence.loadQuestions();
					assert(questions.length == 1 && questions[0].reminded);
					// The asker receives the failure through its outstanding Ask.
					tasks[2].turns.observeTurn();
					reminderAcceptance.fulfill(SubmissionOutcome());
					drainNextTicks();
					agent.session.result(false, "I finished verifying the report.");
					socketManager.loop();
					assert(reminders.length == 1);
					assert(tasks[1].status == TaskStatus.completed && agent.session.stdinClosed);
					assert(!backend.hasPendingChildQuestion(1) && persistence.loadQuestions().length == 0);
					assert(askResult.isError
						&& askResult.text.canFind("Session ended while waiting for Ask response"));
					return;
				}

				// The sibling finishes before the driver confirms the reminder send.
				tasks[3].status = TaskStatus.completed;
				tasks[3].resultText = "sibling batch result";
				assert(backend.recordChildTerminal(3));
				drainNextTicks();
				assert(batchSends.length == 0);

				reminderAcceptance.fulfill(SubmissionOutcome());
				drainNextTicks();
				assert(batchSends.length == 0);
				agent.session.result();
				drainNextTicks();
				assert(batchSends.length == 1 && batchSends[0].canFind("sibling batch result"));
				assert(reminders.length == 1, "the claimed batch must take priority over another reminder");
				assert(!tasks[1].processQueue.deadPending && !agent.session.stdinClosed);
				assert(persistence.loadTaskDeps().length == 1);

				auto cancelledBatch = batchAcceptance;
				batchAcceptance = new Promise!SubmissionOutcome;
				cancelledBatch.fulfill(SubmissionOutcome(new SessionSubmissionCancelled("batch send cancelled")));
				drainNextTicks();
				assert(batchSends.length == 2 && batchSends[1] == batchSends[0],
					"cancelling the claimed send must retry the same batch");
				assert(persistence.loadTaskDeps().length == 1);

				batchAcceptance.fulfill(SubmissionOutcome());
				drainNextTicks();
				assert(batchSends.length == 2 && persistence.loadTaskDeps().length == 0,
					"accepting the retried batch must retire it without resending");
				return;
			}

			mkdirRecurse(sharedTmp);
			write(buildPath(sharedTmp, "pre-launch"), "preexisting");
			runner.resumeTask(1).ignoreResult();
			drainNextTicks();
			auto usage = measureDiskUsage(DiskScanInput(fixture.linkedCheckout,
				launchSandbox.taskTmpHostPath(sharedTmp, 1), sharedTmpDir: sharedTmp,
				sharedBaseline: runner.sharedTmpBaseline(1)));
			assert(usage.sharedTemporaryBytes == 5);
			if (heldEventAtIdle)
			{
				enum answer = "I verified the report format.";
				persistence.addTaskDep(2, 1, 1, 0);
				auto qid = persistence.insertQuestion(1, 2, "What did you verify?");
				persistence.answerQuestion(qid, answer);

				int wakeRequests;
				string[] preparedAnswers;
				backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
					getTask: (int tid) => withTestProcessQueue(tid in tasks),
					shuttingDown: () => false,
					persistTaskDepResult: &persistence.setTaskDepResult,
					loadTaskDeps: &persistence.loadTaskDeps,
					loadQuestions: &persistence.loadQuestions,
					persistRemoveTaskBatch: &persistence.removeTaskBatch,
					persistDeleteQuestion: &persistence.deleteQuestion,
					broadcastTaskUpdate: (int tid) {},
					wakeSession: (int tid, TaskWakeWrite write) {
						assert(tid == 1);
						wakeRequests++;
						return runner.wakeSession(tid, write);
					},
					systemKeyword: () => "SYSTEM",
					buildKnownSystemMessageMeta: (KnownSystemMessageKind kind,
						string subject, string[string] vars, string bodyVar) => "{}",
					sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
						string meta, string nonce, void delegate(TaskData*) commit) {
						assert(tid == 1 && blocks.length == 1);
						assert(nonce == "answer:" ~ qid.to!string);
						preparedAnswers ~= blocks[0].text;
						if (commit !is null) commit(&tasks[tid]);
						tasks[tid].turns.accept(claim);
						return resolve(SubmissionOutcome());
					},
					onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
				));
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();
				tasks[1].turns.observeTurn();
				backend.rebuildWaits();
				assert(backend.hasLiveBatchOwner(1) && backend.hasBatchChild(1));
				assert(backend.hasRestoredWork(1));
				backend.pumpRestoredMailboxes();
				socketManager.loop();
				assert(wakeRequests == 0 && preparedAnswers.length == 0);
				assert(persistence.loadQuestions().length == 1);

				auto session = agent.session;
				session.result();
				assert(wakeRequests == 1, "idle must wake the session for the held answer");
				assert(!session.stdinClosed, "idle must leave the session open for delivery");
				socketManager.loop();
				assert(preparedAnswers.length == 1 && preparedAnswers[0].canFind(answer),
					"idle must deliver the held answer");
				assert(persistence.loadQuestions().length == 0);
				assert(backend.hasLiveBatchOwner(1) && backend.hasBatchChild(1));
				assert(checks == 0 && retries == 0 && scans == 0);
				assert(deliveries == 0 && failedDeliveries == 0);
				assert(tasks[1].status == TaskStatus.active);

				assert(!backend.hasRestoredWork(1));
				session.result();
				assert(tasks[1].processQueue.deadPending && !session.stdinClosed);
				drainNextTicks();
				assert(session.endModes == [EndMode.finishTurn],
					"idle with an empty mailbox must initiate a clean exit");
				assert(checks == 0 && retries == 0 && scans == 0);
				assert(deliveries == 0 && failedDeliveries == 0);

				session.exit(0);
				socketManager.loop();
				assert(checks == 1 && retries == 1 && scans == 0 && diskRetries == 0);
				assert(tasks[1].naggedYieldGates.contains(YieldGate.outputs));
				assert(deliveries == 0 && failedDeliveries == 0);
				return;
			}
			void startOverlappingSubtask()
			{
				assert(persistence.createTask("local", fixture.linkedCheckout) == 2);
				tasks[2] = TaskData(2, "local", fixture.linkedCheckout);
				tasks[2].taskType = "runner";
				tasks[2].agentName = "claude";
				tasks[2].status = TaskStatus.active;
				tasks[2].parentTid = 1;
				tasks[2].relationType = "subtask";
				auto parentSession = agent.session;
				runner.spawnTaskSession(2);
				agent.session = parentSession;
			}
			if (overlappingSubtask)
			{
				diskEvaluation.usage.sharedTemporaryBytes = 10_485_760;
				if (!deferredScan)
					startOverlappingSubtask();
			}
			scope (exit) if (overlappingSubtask && 2 in tasks)
				runner.cleanupTaskLaunch(&tasks[2]);
			if (continuation)
				tasks[1].pendingContinuation = new PendingContinuation;
			if (consumerWaiting)
				agent.session.result(failedTurn);
			assert(deliveries == 0);
			if (userEnd)
			{
				tasks[1].status = statusAtEnd;
				runner.endTask(1);
			}
			else if (!consumerWaiting)
				runner.requestDead(1).ignoreResult();
			diskSetupFailureArmed = failDiskSetup;
			if (retryFails)
			{
				bool failureObserved;
				try
					agent.session.exit(exitCode);
				catch (Exception e)
					failureObserved = e.msg == "simulated retry submission failure";
				assert(failureObserved);
			}
			else
				agent.session.exit(exitCode);
			if (failDiskSetup)
			{
				assert(exitedRun !is null);
				assert(scans == 0 && retries == 0 && diskRetries == 0);
				assert((1 in runner.pendingDiskExits_) is null && !runner.taskCanKill(1));
				assert(diagnostics == 1 && tasks[1].error == diskSetupError);
				assert(tasks[1].status == TaskStatus.failed);
				assert(failedDeliveries == 1 && deliveries == 0);

				// A later unrelated run would change attribution if the exited run were still tracked.
				auto unrelatedRun = runner.sharedTmpRuns_.start(sharedTmp, 2, (int tid) => 0);
				scope (exit) runner.sharedTmpRuns_.finish(unrelatedRun);
				assert(runner.sharedTmpRuns_.finish(exitedRun) == SharedTmpExclusivity.alone);
				return;
			}
			if (branchOff)
			{
				auto expectedRetries = outputsPresent
					? [YieldGate.worktreeBranch] : [YieldGate.outputs, YieldGate.worktreeBranch];
				foreach (i; 0 .. expectedRetries.length)
				{
					assert(retryGates == expectedRetries[0 .. i + 1]);
					assert(scans == 0 && deliveries == 0);
					tasks[1].naggedYieldGates = Persistence(buildPath(fixture.root,
						"yield-gates.db"), Durability.fast).loadTasks()[0].naggedYieldGates;
					runner.resumeTask(1).ignoreResult();
					drainNextTicks();
					agent.session.result();
					agent.session.exit(0);
					socketManager.loop();
				}
				assert(retryGates == expectedRetries);
				assert(scans == 1 && deliveries == 1 && failedDeliveries == 0);
				assert(tasks[1].status == TaskStatus.completed);
				return;
			}
			if (deferredScan && scans > 0)
			{
				assert(deliveries == 0 && diskRetries == 0);
				if (overlappingSubtask)
					startOverlappingSubtask();
				assert(diskEvaluation.usage.totalBytes >= 10_485_760
					|| staleMode.length == 0);
				if (staleMode == "relaunch")
				{
					runner.resumeTask(1).ignoreResult();
					drainNextTicks();
				}
				else if (staleMode == "archive")
				{
					assert(runner.taskCanKill(1));
					runner.settlePendingExit(1);
					tasks[1].archived = true;
				}
				else if (staleMode == "removal")
				{
					runner.discardPendingExit(1);
					tasks.remove(1);
				}
				else if (staleMode == "stop" || staleMode == "stop-reject")
				{
					assert(runner.taskCanKill(1));
					runner.killTask(1);
					assert(!runner.taskCanKill(1));
				}
				else if (staleMode == "generation" || staleMode == "generation-reject")
				{
					import cydo.domain.tasks.model : Watermark;
					tasks[1].history.reset(Watermark.none());
				}
				else if (staleMode == "consumer")
					consumerWaiting = false;
				else if (staleMode == "goal-alive")
					runner.resumeTask(1).ignoreResult();
				auto beforeStatus = staleMode == "removal"
					? TaskStatus.active : tasks[1].status;
				if (staleMode == "stop" || staleMode == "stop-reject"
					|| staleMode == "archive")
				{
					assert(deliveries == 1 && retries == 0 && diskRetries == 0);
					assert(tasks[1].status == TaskStatus.completed);
				}
				if (rejectScan)
					pendingScan.reject(new Exception("simulated disk scan failure"));
				else
					pendingScan.fulfill(diskEvaluation);
				if (staleMode == "stop" || staleMode == "stop-reject"
					|| staleMode == "archive")
				{
					import ae.net.asockets : socketManager;
					socketManager.loop();
					assert(deliveries == 1 && retries == 0 && diskRetries == 0);
					assert(failedDeliveries == 0 && tasks[1].status == TaskStatus.completed);
					return;
				}
				if (staleMode.length)
				{
					import ae.net.asockets : socketManager;
					socketManager.loop();
					assert(deliveries == 0 && retries == 0 && failedDeliveries == 0);
					if (staleMode != "removal")
						assert(tasks[1].status == beforeStatus);
					if (staleMode == "generation" || staleMode == "generation-reject"
						|| staleMode == "consumer")
					{
						assert(!runner.taskCanKill(1));
						runner.killTask(1);
						assert(deliveries == 0 && retries == 0 && failedDeliveries == 0);
						assert(tasks[1].status == beforeStatus);
					}
					if (staleMode == "goal-alive")
						assert(runner.taskCanKill(1));
					if (staleMode == "relaunch")
					{
						agent.session.result();
						agent.session.exit(0);
						socketManager.loop();
						assert(deliveries == 1 && retries == 0
							&& tasks[1].status == TaskStatus.completed);
					}
					return;
				}
				if (rejectScan)
				{
					import ae.net.asockets : socketManager;
					socketManager.loop();
					assert(tasks[1].status == TaskStatus.failed);
					assert(tasks[1].resultText == "done\n\nNote added after a pre-yield check: simulated disk scan failure");
					assert(failedDeliveries == 1 && deliveries == 0 && retries == 0);
					return;
				}
				if (diskRetryFails)
				{
					import std.exception : collectException;
					assert(collectException(drainNextTicks()) is diskRetryError);
					assert(tasks[1].status == TaskStatus.active);
					assert(tasks[1].naggedYieldGates.bits == 2);
					assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
						.loadTasks()[0].naggedYieldGates.bits == 2);
					assert(failedDeliveries == 0 && retries == 1 && deliveries == 0);
					return;
				}
			}
			if (consumerWaiting && outputsPresent && !failedTurn && exitCode == 0
				&& !continuation && !onYield)
			{
				import ae.net.asockets : socketManager;
				socketManager.loop();
			}
			bool eligible = consumerWaiting && !failedTurn && exitCode == 0
				&& !continuation && !onYield;
			bool outputsFire = eligible && !outputsPresent && !bothNagged;
			bool diskRuns = eligible && !outputsFire && !bothNagged;
			bool diskFires = diskRuns && highDisk;
			assert(scans == (diskRuns ? 1 : 0));
			assert(retries == (outputsFire || diskFires ? 1 : 0));
			assert(tasks[1].naggedYieldGates.contains(YieldGate.outputs)
				== (bothNagged || outputsFire));
			assert(tasks[1].naggedYieldGates.contains(YieldGate.diskCleanup)
				== (bothNagged || diskFires));
			auto storedBits = Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
				.loadTasks()[0].naggedYieldGates.bits;
			assert(storedBits == (bothNagged ? 3 : outputsFire ? 1 : diskFires ? 2 : 0),
				caseName ~ " stored bits " ~ to!string(storedBits));
			bool dispatch = !userEnd || exitCode == 0;
			assert(continuations == (continuation && dispatch ? 1 : 0));
			assert(onYieldContinuations == (onYield && dispatch ? 1 : 0));
			if (userEnd)
				assert(keptQuestions == (dispatch && (continuation || onYield)));
			if (userEnd && statusAtEnd == TaskStatus.completed)
				assert(tasks[1].status == TaskStatus.completed && deliveries == 0);
			else if (exitCode != 0 || failedTurn)
				assert(tasks[1].status == TaskStatus.failed && deliveries == 0);
			else if (continuation || onYield)
				assert(tasks[1].status == TaskStatus.active && deliveries == 0);
			else if (!consumerWaiting)
				assert(tasks[1].status == TaskStatus.completed && deliveries == 0);
			else if (diskFires)
				assert(tasks[1].status == TaskStatus.active && deliveries == 0);
			else if (bothNagged)
				assert(tasks[1].status == TaskStatus.completed && deliveries == 1
					&& scans == 0);
			if (laterHigh || laterMissing)
			{
				import ae.net.asockets : socketManager;
				assert(tasks[1].naggedYieldGates.bits == 0 && deliveries == 1);
				if (laterHigh)
				{
					foreach (attempt; 0 .. 2)
					{
						tasks[1].status = TaskStatus.active;
						runner.resumeTask(1).ignoreResult();
						drainNextTicks();
						agent.session.result();
						agent.session.exit(0);
						socketManager.loop();
						assert(tasks[1].naggedYieldGates.bits == 0);
						assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
							.loadTasks()[0].naggedYieldGates.bits == 0);
					}
					diskEvaluation.usage.totalBytes = 10_485_760;
				}
				else
					outputsPresent = false;
				tasks[1].status = TaskStatus.active;
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();
				agent.session.result();
				agent.session.exit(0);
				socketManager.loop();
				assert(retries == 1);
				assert(tasks[1].naggedYieldGates.bits == (laterHigh ? 2 : 1));
				assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
					.loadTasks()[0].naggedYieldGates.bits == (laterHigh ? 2 : 1));
				return;
			}
			if (secondExit)
			{
				tasks[1].naggedYieldGates = Persistence(buildPath(fixture.root,
					"yield-gates.db"), Durability.fast).loadTasks()[0].naggedYieldGates;
				if (diskFirstThenMissing)
				{
					assert(tasks[1].naggedYieldGates.contains(YieldGate.diskCleanup));
					assert(!tasks[1].naggedYieldGates.contains(YieldGate.outputs));
					outputsPresent = false;
				}
				else
				{
					assert(!shouldRetryYieldGate(tasks[1].naggedYieldGates,
						YieldGateFinding(YieldGate.outputs, "missing report")));
					assert(shouldRetryYieldGate(tasks[1].naggedYieldGates,
						YieldGateFinding(YieldGate.diskCleanup, "disk")));
					assert(!tasks[1].naggedYieldGates.contains(YieldGate.diskCleanup));
				}
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();
				agent.session.result();
				assert(deliveries == 0);
				agent.session.exit(0);
				import ae.net.asockets : socketManager;
				socketManager.loop();
				assert(retries == (highDisk ? 2 : 1));
				assert(deliveries == (highDisk ? 0 : 1));
				if (diskFirstThenMissing)
				{
					assert(scans == 1);
					assert(tasks[1].naggedYieldGates.bits == 3);
				}
			}
			if (!consumerWaiting)
				assert(checks == 0);
		});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertYieldGateRunnerCase(gitEnv, "branch-off", true, true, false, 0,
		false, false, false, branchOff: true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertYieldGateRunnerCase(gitEnv, "outputs-then-branch", false, true, false, 0,
		false, false, false, branchOff: true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertYieldGateRunnerCase(gitEnv, "held-event-at-idle", false, false, false, 0,
		false, false, false, false, false, false, null, false, false, false,
		false, false, false, true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertYieldGateRunnerCase(gitEnv, "unanswered-follow-up", false, false, false, 0,
		false, false, false, false, false, false, null, false, false, false,
		false, false, false, false, true);
}

@("successful reminder turn does not remind a settled subtask again for the same question")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "repeated-answer-reminder", false, false, false, 0,
		false, false, false, unansweredFollowUp: true, repeatReminderTurn: true);
}

@("translated error turns do not send answer reminders to a settled subtask")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "unanswered-follow-up-error", false, false, true, 0,
		false, false, false, false, false, false, null, false, false, false,
		false, false, false, false, true);
}

@("translated error turns preserve an owed question during an accepted continuation")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "unanswered-follow-up-switch-mode", false, false, true, 0,
		true, false, false, false, false, false, null, false, false, false,
		false, false, false, false, true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertYieldGateRunnerCase(gitEnv, "missing", false, true, false, 0, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "retry-fails", false, true, false, 0, false, false, true, true);
	assertYieldGateRunnerCase(gitEnv, "present", true, true, false, 0, false, false, false);
	assertYieldGateRunnerCase(gitEnv, "nonzero", false, true, false, 1, false, false, false);
	assertYieldGateRunnerCase(gitEnv, "failed-turn", false, true, true, 0, false, false, false);
	assertYieldGateRunnerCase(gitEnv, "no-consumer", false, false, false, 0, false, false, false);
	assertYieldGateRunnerCase(gitEnv, "continuation", false, true, false, 0, true, false, false);
	assertYieldGateRunnerCase(gitEnv, "on-yield", false, true, false, 0, false, true, false);
}

@("End dispatches a successor only on a zero exit")
unittest
{
	auto gitEnv = testGitEnvironment();
	import std.conv : to;

	foreach (exitCode; [0, 1])
	{
		auto name = "end-" ~ to!string(exitCode);
		assertYieldGateRunnerCase(gitEnv, name, true, false, false, exitCode,
			false, false, false, userEnd: true);
		assertYieldGateRunnerCase(gitEnv, name ~ "-continuation", true, false, false, exitCode,
			true, false, false, userEnd: true);
		assertYieldGateRunnerCase(gitEnv, name ~ "-on-yield", true, false, false, exitCode,
			false, true, false, userEnd: true);
	}
	assertYieldGateRunnerCase(gitEnv, "end-completed", true, false, false, 1,
		false, false, false, userEnd: true, statusAtEnd: TaskStatus.completed);
}

@("disk cleanup prompt uses the task-visible temporary directory")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "disk-path-isolated", true, true, false, 0,
		false, false, false, highDisk: true, isolateFilesystem: true);
	assertYieldGateRunnerCase(gitEnv, "disk-path-host", true, true, false, 0,
		false, false, false, highDisk: true);
}

@("disk cleanup receives the session's shared temporary attribution")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "disk-overlapping-subtask", true, true, false, 0,
		false, false, false, highDisk: true, overlappingSubtask: true);
}

@("disk cleanup counts a subtask started after session exit during a pending scan")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "disk-deferred-overlapping-subtask", true, true, false, 0,
		false, false, false, highDisk: true, deferredScan: true, overlappingSubtask: true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	// The awaiting parent stays unresolved until the disk promise settles.
	assertYieldGateRunnerCase(gitEnv, "disk-deferred-pass", true, true, false, 0,
		false, false, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "disk-deferred-retry", true, true, false, 0,
		false, false, false, false, true, true);
	// Outputs preempt scanning, then disk remains eligible at the next exit.
	assertYieldGateRunnerCase(gitEnv, "outputs-then-disk", false, true, false, 0,
		false, false, true, false, true);
	assertYieldGateRunnerCase(gitEnv, "no-consumer-high-disk", true, false, false, 0,
		false, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "failed-turn-high-disk", true, true, true, 0,
		false, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "nonzero-high-disk", true, true, false, 1,
		false, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "continuation-high-disk", true, true, false, 0,
		true, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "on-yield-high-disk", true, true, false, 0,
		false, true, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "both-gates-nagged", false, true, false, 0,
		false, false, false, false, true, false, null, false, true);
	assertYieldGateRunnerCase(gitEnv, "disk-then-missing-output", true, true, false, 0,
		false, false, true, false, true, false, null, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "later-disk-growth", true, true, false, 0,
		false, false, false, false, false, false, null, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "later-output-loss", true, true, false, 0,
		false, false, false, false, false, false, null, false, false, false, false, true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	foreach (mode; ["relaunch", "archive", "removal", "stop", "generation", "consumer", "goal-alive"])
		assertYieldGateRunnerCase(gitEnv, "disk-stale-" ~ mode, true, true, false, 0,
			false, false, false, false, true, true, mode);
	assertYieldGateRunnerCase(gitEnv, "disk-stale-generation-rejection", true, true, false, 0,
		false, false, false, false, true, true, "generation-reject", true);
	assertYieldGateRunnerCase(gitEnv, "disk-stop-rejected-late-scan", true, true, false, 0,
		false, false, false, false, true, true, "stop-reject", true);
	assertYieldGateRunnerCase(gitEnv, "disk-scan-rejection", true, true, false, 0,
		false, false, false, false, false, true, null, true);
	assertYieldGateRunnerCase(gitEnv, "disk-retry-submission-failure", true, true, false, 0,
		false, false, false, false, true, true, null, false,
		false, false, false, false, true);
}

unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "disk-setup-failure", true, true, false, 0,
		false, false, false, failDiskSetup: true);
}

/// Avoid process-launch setup while retaining TaskSessionRunner's production
/// session callback wiring and exit handling.
version (unittest) final class FollowUpExitRunner : TaskSessionRunner
{
	private string sharedTmpPath_;

	this(string fixtureRoot, TaskSessionRunnerHost host)
	{
		super(host);
		sharedTmpPath_ = buildPath(fixtureRoot, "shared-tmp");
		mkdirRecurse(sharedTmpPath_);
	}

	override TaskSessionLaunch prepareTaskSessionLaunch(int tid, Agent taskAgent,
		TaskTypeDef* typeDef)
	{
		TaskSessionLaunch launch;
		launch.processLaunch.sandbox.sharedTmpPath = sharedTmpPath_;
		return launch;
	}
}

version (unittest) void configureControllableSessionHost(
	ref TaskSessionRunnerHost host, YieldGateTestAgent agent)
{
	host.agentForTask = (int tid) => cast(Agent) agent;
	host.tryAgentForTask = host.agentForTask;
	host.broadcastTask = (int tid, TranslatedEvent event) {};
	host.publishTaskSnapshot = (int tid) {};
	host.failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {};
	host.failPendingPermissionPromptOnExit = (int tid) {};
	host.abandonToolCalls = (int tid) {};
	host.closeToolCalls = (int tid) {};
	host.openToolCalls = (int tid) {};
	host.cancelExitBackgroundWork = (int tid) {};
	host.resetHistoryWatermarkAfterExit = (int tid) => false;
	host.touchAndPersistLastActive = (int tid) {};
	host.emitTaskReload = (int tid) {};
	host.ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
	host.finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
	host.stopJsonlWatch = (int tid) {};
	host.shuttingDown = () => false;
	host.ingestTranscriptRows = (int tid, const(string)[] rows) {};
	host.startJsonlWatch = (int tid) {};
	host.broadcastHistoryOperations = (int tid) {};
}

version (unittest) private enum RecordedYieldEnd
{
	success, failedTurn, crash, diskError, crashAfterResult, userStop,
}

version (unittest) private enum RecordedSwitch
{
	none, successorReport, rejectedPrompt, restartBeforeSuccessorResult,
}

version (unittest) private struct RecordedYieldProbe
{
	bool restartAfterResult;
	bool interruptBeforeSlot;
	bool observeFirstDiskYield;
	bool restartDuringDiskScan;
	bool restartBeforeExit, restartBeforeYield;
	RecordedSwitch modeSwitch;
	bool missingSwitchTemplate;
	bool blankSwitchFailure;
	bool failedFirstTurn;
	bool deferredFirstFailure, deferredGateFailure, refusedCleanupDelivery;
	bool queuedAsk;
	bool presentedAsk;
	bool askBeforeYield, askAfterYield;
	bool nestedBatch;
	bool settledWithOnYield;
	string diskError = "simulated disk scan failure";
	string stderr;
}

version (unittest) private void assertRecordedYield(YieldGate[] gates, string[] notes,
	string expected, bool restart = false, RecordedYieldEnd ending = RecordedYieldEnd.success,
	RecordedYieldProbe probe = RecordedYieldProbe.init)
{
	import ae.utils.statequeue : StateQueue;
	import std.algorithm : canFind;
	import std.string : strip;
	static import std.file;
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.foundation.testing : drainNextTicks;
	import ae.net.asockets : DisconnectType;
	import ae.net.http.websocket : WebSocketAdapter;
	import cydo.domain.tasks.model : parseTaskStatus, TaskHistoryStartMessage, Watermark;
	import cydo.web.client_hub : ClientHub;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost, StubWebSocketAdapter;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.mcp.payloads : TaskResult;
	import cydo.mcp : McpResult, ToolCallCancellation;
	import cydo.mcp.tools : LaunchedTask, ToolCallEnricher;
	import cydo.protocol : AnswerResult, BatchResultEnvelope, CydoItemEnrichedEvent, TaskReloadMessage, TaskReloadReason;
	import cydo.workflow.tasks.subtask_delivery : parseRecoveredBatchResults;
	import cydo.workflow.tools.backend : RecordingEnricher, WorkflowToolsBackend, WorkflowToolsHost, awaitTestMailboxEvent;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-recorded-yield", (GitMetadataLaunchFixture fixture) {
		enum mainReport = "main report";
		enum nestedReport = "nested child report";
		enum continuedReport = "continuing";
		enum switchReport = "new mode report";
		enum switchQuestion = "question before mode switch";
		enum blankError = `"subtype":" ","is_error":true,"errors":[" ", "\t"]`;
		enum interrupted = "Interrupted before recording the batch slot";
		enum switchPrompt = "Source report: {{ result_text }}";
		enum rejectedPrompt = "Successor prompt rejected";
		auto dbPath = buildPath(fixture.root, "recorded-yield.db");
		auto persistence = Persistence(dbPath, Durability.fast);
		TaskData[int] tasks;
		foreach (tid; 1 .. (probe.queuedAsk || probe.presentedAsk
			|| probe.askBeforeYield || probe.askAfterYield || probe.nestedBatch
			|| probe.modeSwitch == RecordedSwitch.successorReport ? 4 : 3))
		{
			assert(persistence.createTask("local", fixture.linkedCheckout) == tid);
			tasks[tid] = TaskData(tid, "local", fixture.linkedCheckout);
			tasks[tid].status = TaskStatus.active;
		}
		persistence.setStatus(2, "active");
		auto child = 2 in tasks;
		child.taskType = "runner";
		persistence.setTaskType(2, child.taskType);
		child.parentTid = 1;
		child.relationType = "subtask";
		auto outputPath = buildPath(fixture.root, "output.md");
		auto config = new CydoConfig;
		auto parentSend = new Promise!SubmissionOutcome;
		string[] restoredDeliveries;
		WorkflowToolsBackend backend;
		FollowUpExitRunner runner;
		void delegate() wakeFailedChild;
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types:\n  runner:\n    model_class: large\n"
			~ (probe.settledWithOnYield
				? "    on_yield: {task_type: successor, prompt_template: prompts/blank.md}\n" : "")
			~ "    continuations:\n      next:\n        task_type: successor\n"
			~ "        keep_context: true\n        prompt_template: prompts/switch.md\n"
			~ "  successor:\n    model_class: large\n");
		auto defs = buildPath(fixture.root, "defs");
		auto prompts = buildPath(defs, "prompts");
		std.file.write(buildPath(prompts, "switch.md"), switchPrompt);
		string[] childSubmissions;
		auto successorSubmission = new Promise!SubmissionOutcome;
		auto lifecycle = TaskLifecycle(
			getTask: (int tid) => tid in tasks,
			persistStatus: &persistence.setLifecycleStatus,
			publishSnapshot: (int tid) {},
			onTaskTerminal: (int tid) => backend.onTaskTerminal(tid),
		);
		void transition(int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange change)
		{
			lifecycle.transitionTask(tid, from, to, change);
		}
		WorkflowToolsBackend makeBackend()
		{
			return makeTestWorkflowToolsBackend(WorkflowToolsHost(
				getTask: (int tid) => withTestProcessQueue(tid in tasks),
				afterWorkspacesSettled: lookup => resolve().then(lookup),
				tasksShareWorkspace: (int from, int to) => true,
				persistInsertQuestion: &persistence.insertQuestion,
				persistRemindQuestion: &persistence.remindQuestion,
				persistDeleteQuestion: &persistence.deleteQuestion,
				persistAnswerQuestion: &persistence.answerQuestion,
				broadcastTaskUpdate: (int tid) {},
				settleClaim: probe.refusedCleanupDelivery
					? (int tid, TurnClaim claim, SubmissionOutcome outcome) { runner.settleClaim(tid, claim, outcome); }
					: null,
				appendTaskDiagnostic: (int tid, string subject, string body) {},
				settleFailedOutcome: (int tid, string reason, string fallback) =>
					runner.settleFailedOutcome(tid, reason, fallback),
				emitTaskReload: (int tid, TaskReloadReason reason) {},
				persistTaskType: &persistence.setAssignmentTaskType,
				taskTypesForProject: &catalog.getTaskTypesForProject,
				entryPointsForProject: &catalog.getEntryPointsForProject,
				promptSearchPath: (string path) => [defs],
				taskDir: (int tid, string workspace, string projectPath) => fixture.root,
				taskSystemPromptForMessage: (const TaskData* task, TaskTypeDef* def, Nullable!string sourceOverride) {
					if (probe.blankSwitchFailure)
						throw new Exception(" \t");
					return "";
				},
				readPromptFile: (string file, string path, string[string] vars) =>
					vars[file == "prompts/sub_task_waiting_for_answer.md" ? "question" : "message"],
				onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
				sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks, const(ContentBlock)[] broadcast,
					string meta, string nonce, void delegate(TaskData*) commit) {
					assert(tid == 2 && blocks.length == 1);
					childSubmissions ~= blocks[0].text;
					if (probe.modeSwitch == RecordedSwitch.rejectedPrompt)
						return successorSubmission;
					return resolve().then(() {
						if (commit !is null) commit(&tasks[tid]);
						tasks[tid].turns.accept(claim);
						return SubmissionOutcome();
					});
				},
				outputPath: (const TaskData* td) => outputPath,
				taskProducesCommitOutput: (string path, string type) => false,
				transitionTask: (int tid, TaskStatus from, TaskStatus to,
					TaskNotificationChange change) { transition(tid, [from], to, change); },
				transitionTaskFrom: &transition,
				shuttingDown: () => false,
				persistResultText: &persistence.setResultText,
				persistAddTaskDep: &persistence.addTaskDep,
				persistTaskDepResult: &persistence.setTaskDepResult,
				persistRemoveTaskBatch: &persistence.removeTaskBatch,
				loadTaskDeps: &persistence.loadTaskDeps,
				loadQuestions: &persistence.loadQuestions,
				broadcastFocusHint: (int from, int to) {},
				systemKeyword: () => "SYSTEM",
				wakeSession: (int tid, TaskWakeWrite write) {
					if (tid == 2 && child.status == TaskStatus.failed && !probe.nestedBatch)
						wakeFailedChild();
					return resolve().then(() => write(runner.sessionForTask(tid)));
				},
				buildKnownSystemMessageMeta: (KnownSystemMessageKind kind,
					string subject, string[string] vars, string bodyVar) => "{}",
				sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
					string meta, string nonce, void delegate(TaskData*) commit) {
					assert(blocks.length == 1);
					if (tid == 2)
					{
						childSubmissions ~= blocks[0].text;
						if (probe.refusedCleanupDelivery && child.status == TaskStatus.failed)
							return resolve(SubmissionOutcome(new Exception("cleanup delivery refused")));
						if (commit !is null) commit(child);
						child.turns.accept(claim);
						if (child.status == TaskStatus.failed)
							transition(tid, [TaskStatus.failed], TaskStatus.active, TaskNotificationChange.preserve);
						return resolve(SubmissionOutcome());
					}
					assert(tid == 1);
					restoredDeliveries ~= blocks[0].text;
					return parentSend.then((SubmissionOutcome outcome) =>
						receiveForTest(&tasks[tid], claim, outcome,
							runner.sessionForTask(tid) is target && !runner.sessionEnding(tid), commit));
				},
			));
		}
		backend = makeBackend();
		McpResult[] delivered;
		if (probe.nestedBatch)
		{
			tasks[3].parentTid = 2;
			tasks[3].relationType = "subtask";
			persistence.addTaskDep(1, 2, 1, 0);
			persistence.addTaskDep(2, 3, 2, 0);
			backend.rebuildWaits();
		}
		else
			backend.registerBatchAndAwait("1", [LaunchedTask(2)], new ToolCallCancellation)
				.then((McpResult result) { delivered ~= result; }).ignoreResult();

		void queueNestedResult()
		{
			child.turns.observeTurn();
			tasks[3].resultText = nestedReport;
			assert(backend.finalizeCompletedSubTask(3));
			if (ending == RecordedYieldEnd.failedTurn)
				child.turns.closeTurnForTest();
			assert(childSubmissions.length == 0);
		}

		auto agent = new YieldGateTestAgent;
		auto scan = new Promise!DiskEvaluation;
		bool highDisk = gates.canFind(YieldGate.diskCleanup);
		bool deferScan = probe.observeFirstDiskYield || probe.restartDuringDiskScan;
		int scanCount;
		bool outputMissing = gates.canFind(YieldGate.outputs);
		bool branchOff = gates.canFind(YieldGate.worktreeBranch);
		bool answerOwed = gates.length == 0 && ending == RecordedYieldEnd.success
			&& !probe.restartBeforeExit && !probe.restartBeforeYield
			&& !probe.askBeforeYield && !probe.nestedBatch && !deferScan;
		int reminders;
		bool pumpedFirstFailure;
		int gateChecks;
		bool interruptBeforeSlot;
		YieldGate[] refused;
		TurnClaim gateClaim;
		string expectedAtRefusal = mainReport;
		TaskSessionRunnerHost host = TaskSessionRunnerHost(
			getTask: (int tid) => tid in tasks,
			taskTypeCatalog: catalog,
			taskDir: (const TaskData* td) => fixture.root,
			resolveSharedTmpPath: (int tid) => buildPath(fixture.root, "shared-tmp"),
			currentConfig: () => config,
			hasLiveBatchOwner: (int tid) => backend.hasLiveBatchOwner(tid),
			pump: (int tid) {
				if (probe.failedFirstTurn && !pumpedFirstFailure)
				{
					assert(child.status == TaskStatus.active && backend.hasLiveBatchOwner(2));
					pumpedFirstFailure = true;
					auto claimed = backend.pump(tid);
					// Model a nested result arriving after the initial mailbox check.
					if (probe.nestedBatch)
						queueNestedResult();
					return claimed;
				}
				return backend.pump(tid);
			},
			hasPendingChildQuestion: (int tid) => answerOwed || backend.hasPendingChildQuestion(tid),
			failPresentedChildQuestions: (int tid, string reason) =>
				backend.failPresentedChildQuestions(tid, reason),
			spawnContinuation: (int tid) => backend.spawnContinuation(tid),
			spawnOnYieldContinuation: (int tid) { assert(false, "Failed task dispatched on_yield"); },
			sendPendingChildAnswerReminder: (int tid, AgentSession target) {
				if (!answerOwed && !backend.hasPendingChildQuestion(tid))
					return false;
				reminders++;
				child.turns.accept(runner.claimTurn(tid, TurnPurpose.aside));
				return true;
			},
			transitionTaskFrom: &transition,
			persistResultText: (int tid, string text) { persistence.setResultText(tid, text); },
			persistYieldedOutcome: (int tid, string text) { persistence.setYieldedOutcome(tid, text); },
			checkOutputGate: (int tid) {
				gateChecks++;
				return YieldGateFinding(YieldGate.outputs, outputMissing ? "missing report" : null);
			},
			checkWorktreeBranchGate: (int tid) => YieldGateFinding(YieldGate.worktreeBranch,
				branchOff ? "detached HEAD" : null),
			evaluateDiskUsage: (int tid) {
				scanCount++;
				return highDisk || deferScan || ending == RecordedYieldEnd.diskError
					? scan : resolve(DiskEvaluation.init);
			},
			appendTaskDiagnostic: (int tid, string subject, string body) {},

			markYieldGateNagged: (int tid, YieldGate gate) {
				assert(Persistence(dbPath, Durability.fast).loadTasks()[1].resultText == expectedAtRefusal);
				child.naggedYieldGates.mark(gate);
				persistence.setYieldGatesNagged(tid, child.naggedYieldGates);
			},
			requestYieldGateRetry: (int tid, YieldGateFinding finding) {
				refused ~= finding.gate;
				gateClaim = runner.claimTurn(tid, TurnPurpose.gate);
				assert(Persistence(dbPath, Durability.fast).loadTasks()[1].naggedYieldGates.contains(finding.gate));
			},
			sendSystemRestartNudge: (int tid, AgentSession target, TurnClaim claim, bool retryToolCall) {
				assert(tid == 2 && target is agent.session && !retryToolCall);
				child.turns.accept(claim);
				return resolve(SubmissionOutcome());
			},
			finalizeCompletedSubTask: (int tid) => backend.finalizeCompletedSubTask(tid),
			recordChildTerminal: (int tid) {
				if (interruptBeforeSlot)
					throw new Exception(interrupted);
				return backend.recordChildTerminal(tid);
			},
		);
		configureControllableSessionHost(host, agent);
		bool shuttingDown;
		host.shuttingDown = () => shuttingDown;
		StubWebSocketAdapter ws;
		HistoryEventPipeline pipeline;
		if (probe.observeFirstDiskYield)
		{
			auto hub = new ClientHub;
			ws = new StubWebSocketAdapter;
			pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
				getTask: host.getTask,
				resolveTaskHistory: (int tid) => TaskHistoryResolution.noSession(),
				normalizeKnownSystemMessageMeta: (string event, int tid) => event,
				sendToSubscribed: &hub.sendToSubscribed,
				subscribe: &hub.subscribe,
				sendReplaySupplementalState: (WebSocketAdapter socket, int tid) {},
				onHistorySubscribed: (int tid) {},
			));
			hub.add(ws);
			hub.subscribe(ws, 2);
			host.resetHistoryWatermarkAfterExit = (int tid) {
				child.history.reset(Watermark.none());
				hub.unsubscribeAll(tid);
				return false;
			};
			host.emitTaskReload = (int tid) {
				hub.unsubscribeAll(tid);
				hub.broadcast(toJson(TaskReloadMessage(tid: tid, reason: TaskReloadReason.exit)));
			};
		}
		runner = new FollowUpExitRunner(fixture.root, host);
		void spawn()
		{
			child.processQueue = new TaskProcessQueue(
				runner.makeProcessQueueSF(2), ProcessState.Alive);
			runner.spawnTaskSession(2);
		}
		void resumeWithNudge()
		{
			spawn();
			runner.resumeActiveTask(2, false);
			drainNextTicks();
			assert(child.turns.turnOpen);
		}
		wakeFailedChild = &spawn;
		void reload()
		{
			persistence = Persistence(dbPath, Durability.fast);
			auto row = persistence.loadTasks()[1];
			assert(row.tid == 2);
			tasks[2] = TaskData(2, row.workspace, row.projectPath);
			child = 2 in tasks;
			child.taskType = row.taskType;
			child.parentTid = 1;
			child.relationType = "subtask";
			child.status = row.status.parseTaskStatus;
			child.resultText = row.resultText;
			child.naggedYieldGates = row.naggedYieldGates;
			if (row.yielded)
				child.turns.yield();
			backend = makeBackend();
			backend.rebuildWaits();
			runner = new FollowUpExitRunner(fixture.root, host);
		}

		void assertFailedSlot(string summary)
		{
			if (probe.nestedBatch)
			{
				assert(child.turns.busy && !child.turns.turnOpen);
				assert(runner.sessionForTask(2) is agent.session && !agent.session.stdinClosed);
				assert(!child.processQueue.deadPending);
			}
			else
			{
				drainNextTicks();
				assert(child.status == TaskStatus.failed && agent.session.stdinClosed);
			}
			auto db = Persistence(dbPath, Durability.fast);
			assert(db.loadTasks()[1].status == "failed");
			auto outcome = db.loadTaskDeps()[0].results[0].jsonParse!TaskResult;
			assert(outcome.tid == 2 && outcome.status == "error" && outcome.summary == summary);
		}

		void assertNestedSubmission()
		{
			drainNextTicks();
			assert(childSubmissions.length == 1);
			auto results = parseRecoveredBatchResults(childSubmissions[0]);
			assert(results.length == 1 && results[0].tid == 3
				&& results[0].status == "success" && results[0].summary == nestedReport);
			assert(child.status == TaskStatus.active && child.turns.busy);
			assert(runner.sessionForTask(2) is agent.session && !agent.session.stdinClosed);
		}

		void assertCleanupRefusal()
		{
			drainNextTicks();
			assert(child.status == TaskStatus.failed && child.turns.quiescent);
			assert(childSubmissions.length == 1 && agent.session.endModes.length == 1);
			assert(Persistence(dbPath, Durability.fast).loadTaskDeps()[0].results[0]
				.jsonParse!TaskResult.summary == expected);
		}

		McpResult[] probeAnswers;
		void queueAskDuringTurn()
		{
			assert(child.turns.turnOpen);
			backend.handleAsk("3", new RecordingEnricher, "question for child", 2, new ToolCallCancellation)
				.then((McpResult answer) { probeAnswers ~= answer; }).ignoreResult();
			drainNextTicks();
			assert(childSubmissions.length == 0 && !backend.hasPendingChildQuestion(2));
		}

		void assertQuestionPresented()
		{
			drainNextTicks();
			assert(childSubmissions.length == 1 && childSubmissions[0].canFind("question for child"));
			assert(child.turns.turnOpen && backend.hasPendingChildQuestion(2));
		}

		void answerQuestion()
		{
			auto qid = persistence.loadQuestions()[0].qid;
			backend.handleAnswer("2", new RecordingEnricher, qid, "answer").ignoreResult();
			drainNextTicks();
			assert(probeAnswers.length == 1 && !probeAnswers[0].isError);
			backend.onToolCallDelivered("3", probeAnswers[0]);
		}

		spawn();
		if (probe.restartBeforeYield)
		{
			child.turns.observeTurn();
			shuttingDown = true;
			agent.session.exit(0);
			drainNextTicks();
			shuttingDown = false;
			reload();
			assert(!child.turns.yielded && child.resultText.length == 0);
			resumeWithNudge();
			agent.session.result(false, "restarted report");
			assert(child.resultText == expected);
		}
		else if (probe.askBeforeYield)
		{
			child.turns.observeTurn();
			queueAskDuringTurn();
			agent.session.result(false, mainReport);
			assertQuestionPresented();
			answerQuestion();
			agent.session.result(false, "reply turn");
			assert(child.resultText == mainReport);
		}
		else if (probe.nestedBatch && ending == RecordedYieldEnd.success)
		{
			queueNestedResult();
			agent.session.result(false, mainReport);
			assertNestedSubmission();
			assert(child.turns.turnOpen);
			agent.session.result(false, "report after nested batch");
			assert(child.resultText == expected);
		}
		else if (probe.deferredFirstFailure)
		{
			McpResult answer;
			backend.handleAsk("3", null, "question for child", 2, new ToolCallCancellation)
				.then((McpResult result) { answer = result; }).ignoreResult();
			drainNextTicks();
			assert(backend.hasPendingChildQuestion(2));
			auto claim = runner.claimTurn(2, TurnPurpose.mainWork);
			agent.session.result(true, "", `"subtype":"error","is_error":true,"errors":["boom"]`);
			assert(child.status == TaskStatus.active && child.turns.busy && !child.turns.turnOpen);
			runner.settleClaim(2, claim, SubmissionOutcome(new Exception("refused")));
			drainNextTicks();
			assert(answer.isError && answer.text.canFind("boom") && !answer.text.canFind("Agent turn failed"));
			backend.onToolCallDelivered("3", answer);
			assert(agent.session.endModes.length == 1 && child.turns.quiescent);
		}
		else if (probe.settledWithOnYield)
			runner.settleFailedOutcome(2, expected, expected);
		else
			agent.session.result(probe.failedFirstTurn, mainReport);
		if (probe.failedFirstTurn)
		{
			assert(pumpedFirstFailure);
			assertFailedSlot(expected);
			if (probe.refusedCleanupDelivery)
				assertCleanupRefusal();
			else if (probe.nestedBatch)
				assertNestedSubmission();
		}
		if (answerOwed)
		{
			assert(reminders == 1 && !agent.session.stdinClosed && refused.length == 0);
			assert(!Persistence(dbPath, Durability.fast).loadTasks()[1].yielded);
			answerOwed = false;
			agent.session.result(false, "second turn");
		}
		if (probe.restartBeforeExit)
		{
			drainNextTicks();
			assert(agent.session.stdinClosed);
			reload();
			assert(child.turns.yielded && child.resultText == mainReport);
			resumeWithNudge();
			agent.session.result(false, continuedReport);
		}
		if (!probe.nestedBatch || !probe.failedFirstTurn)
			agent.session.exit(probe.failedFirstTurn ? -9 : 0);
		if (probe.settledWithOnYield)
			assert(gateChecks == 0 && scanCount == 0);
		if (highDisk || deferScan || ending == RecordedYieldEnd.diskError)
		{
			assert(refused.length == 0 && delivered.length == 0);
			if (deferScan)
			{
				assert(scanCount == 1);
				auto db = Persistence(dbPath, Durability.fast);
				auto row = db.loadTasks()[1];
				assert(row.yielded && row.resultText == mainReport);
				assert(row.naggedYieldGates.bits == 0 && db.loadTaskDeps()[0].results == [""]);
			}
			if (probe.observeFirstDiskYield)
			{
				assert(ws.sent.length == 1);
				@JSONPartial struct ReloadProbe { string type; int tid; string reason; }
				auto announcement = jsonParse!ReloadProbe(ws.sent[0]);
				assert(announcement.type == "task_reload" && announcement.tid == 2 && announcement.reason == TaskReloadReason.exit);
				pipeline.handleRequestHistory(ws, 2);
				assert(ws.sent.length == 3);
				assert(jsonParse!TaskHistoryStartMessage(ws.sent[1]).tid == 2);
				ws.disconnect("test complete", DisconnectType.requested);
			}
			if (probe.restartDuringDiskScan)
			{
				reload();
				scan = new Promise!DiskEvaluation;
				resumeWithNudge();
				agent.session.result(false, continuedReport);
				agent.session.exit(0);
				assert(scanCount == 2 && restoredDeliveries.length == 0);
				assert(persistence.loadTaskDeps()[0].results == [""]);
			}
			if (ending == RecordedYieldEnd.diskError)
				scan.reject(new Exception(probe.diskError));
			else
			{
				DiskEvaluation evaluation;
				if (highDisk)
					evaluation.usage.totalBytes = config.disk_cleanup_threshold_bytes;
				scan.fulfill(evaluation);
			}
		}
		socketManager.loop();

		foreach (i, gate; gates)
		{
			assert(refused == gates[0 .. i + 1] && delivered.length == 0);
			assert(persistence.loadTaskDeps()[0].results == [""]);
			if (restart)
				reload();
			if (gate == YieldGate.outputs)
				outputMissing = false;
			if (gate == YieldGate.worktreeBranch)
				branchOff = false;
			highDisk = false;
			spawn();
			if (restart)
			{
				gateClaim = null;
				runner.resumeActiveTask(2, false);
				drainNextTicks();
			}
			else
			{
				// Present the Ask before the gate submission in these probes.
				if (probe.presentedAsk)
					assert(child.turns.release(gateClaim));
				else
					child.turns.accept(gateClaim);
				gateClaim = null;
			}
			bool switching = probe.modeSwitch != RecordedSwitch.none;
			bool switchFails = probe.missingSwitchTemplate || probe.blankSwitchFailure;
			if (switching || switchFails)
				child.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.switchMode, "next");
			if (switching)
			{
				// Reject any intermediate row during the assignment change.
				persistence.db.db.exec("CREATE TRIGGER require_atomic_switch AFTER UPDATE ON tasks "
					~ "WHEN OLD.tid = 2 AND OLD.task_type = 'runner' AND OLD.yielded = 1 "
					~ "AND ((NEW.task_type = 'successor') IS NOT (NEW.yielded = 0) "
					~ "OR (NEW.task_type = 'successor') IS NOT (NEW.result_text = '')) "
					~ "BEGIN SELECT RAISE(ABORT, 'partial mode switch'); END;");
			}
			if (probe.missingSwitchTemplate)
				std.file.remove(buildPath(prompts, "switch.md"));
			if (probe.interruptBeforeSlot)
			{
				// Guard both possible intermediate rows, including inside a transaction.
				persistence.db.db.exec("CREATE TRIGGER require_atomic_failure AFTER UPDATE ON tasks "
					~ "WHEN OLD.tid = 2 AND OLD.status = 'active' "
					~ "AND (NEW.status = 'failed') IS NOT (NEW.result_text IS NOT OLD.result_text) "
					~ "BEGIN SELECT RAISE(ABORT, 'partial failure'); END;");
				interruptBeforeSlot = true;
				string caught;
				try agent.session.result(true, notes[i]);
				catch (Exception e) caught = e.msg;
				assert(caught == interrupted, caught);
				interruptBeforeSlot = false;

				auto db = Persistence(dbPath, Durability.fast);
				auto row = db.loadTasks()[1];
				assert(row.yielded && row.status == "failed" && row.resultText == expected);
				assert(db.loadTaskDeps()[0].results == [""]);
				reload();
				backend.pumpRestoredMailboxes();
				socketManager.loop();
				break;
			}
			McpResult[] answers;
			int qid;
			if (probe.queuedAsk || probe.presentedAsk)
			{
				if (probe.queuedAsk)
					child.turns.observeTurn();
				backend.handleAsk("3", null, "question for child", 2, new ToolCallCancellation)
					.then((McpResult answer) { answers ~= answer; }).ignoreResult();
				drainNextTicks();
				qid = persistence.loadQuestions()[0].qid;
				assert(answers.length == 0);
				assert(backend.hasPendingChildQuestion(2) == probe.presentedAsk);
				if (probe.presentedAsk)
					child.turns.accept(runner.claimTurn(2, TurnPurpose.gate));
			}
			if (probe.nestedBatch)
				queueNestedResult();
			if (probe.modeSwitch == RecordedSwitch.successorReport)
			{
				McpResult question;
				awaitTestMailboxEvent(backend, 2).then((McpResult result) { question = result; }).ignoreResult();
				backend.handleAsk("3", new RecordingEnricher, switchQuestion, 2, new ToolCallCancellation)
					.then((McpResult answer) { probeAnswers ~= answer; }).ignoreResult();
				drainNextTicks();
				assert(!question.isError && question.text.canFind(switchQuestion));
				backend.onToolCallDelivered("2", question);
				assert(backend.hasPendingChildQuestion(2));
			}
			if (probe.askAfterYield)
				queueAskDuringTurn();
			if (ending != RecordedYieldEnd.crash)
			{
				bool failedTurn = (ending == RecordedYieldEnd.failedTurn && !switchFails) || switching;
				auto deferred = probe.deferredGateFailure ? runner.claimTurn(2, TurnPurpose.gate) : null;
				if (probe.presentedAsk)
					agent.session.result(true, notes[i], blankError);
				else
					agent.session.result(failedTurn, notes[i]);
				if (deferred !is null)
				{
					assert(child.turns.busy && !child.turns.turnOpen && !child.processQueue.deadPending);
					runner.settleClaim(2, deferred, SubmissionOutcome(new Exception("refused")));
					drainNextTicks();
					assert(child.turns.quiescent && agent.session.endModes.length == 1);
				}
				if (ending == RecordedYieldEnd.failedTurn && !switchFails && !switching)
				{
					assertFailedSlot(expected);
					if (probe.nestedBatch)
					{
						if (probe.refusedCleanupDelivery)
							assertCleanupRefusal();
						else
							assertNestedSubmission();
						break;
					}
				}
				else
				{
					if (notes[i].strip.length)
						expectedAtRefusal ~= recordedYieldNote ~ notes[i];
					auto expectedBeforeExit = switching
						? mainReport ~ recordedYieldNote ~ "first detail\nπ second detail" : expectedAtRefusal;
					assert(child.status == TaskStatus.active && child.resultText == expectedBeforeExit);
					auto beforeExit = Persistence(dbPath, Durability.fast);
					assert(beforeExit.loadTaskDeps()[0].results == [""]);
					assert(beforeExit.loadTasks()[1].resultText == expectedBeforeExit);
				}
			}
			if (probe.queuedAsk || probe.presentedAsk)
			{
				import std.format : format;
				drainNextTicks();
				auto reason = probe.presentedAsk ? "Agent turn failed" : "Session ended while waiting for Ask response";
				assert(answers.length == 1 && answers[0].isError
					&& answers[0].text == format!"Question %d: %s"(qid, reason));
				backend.onToolCallDelivered("3", answers[0]);
				assert(childSubmissions.length == (probe.presentedAsk ? 1 : 0));
			}
			if (probe.askAfterYield)
			{
				assertQuestionPresented();
				agent.session.result(false, "reply turn");
				drainNextTicks();
				assert(reminders == 1 && child.turns.turnOpen);
				assert(child.resultText == expectedAtRefusal);
				answerQuestion();
				agent.session.result(false, "reminder turn");
				assert(child.resultText == expectedAtRefusal);
			}
			if (probe.restartAfterResult)
			{
				drainNextTicks();
				reload();
				if (ending == RecordedYieldEnd.failedTurn)
				{
					assert(child.status == TaskStatus.failed && child.resultText == expected);
					backend.pumpRestoredMailboxes();
					socketManager.loop();
					break;
				}
				assert(child.turns.yielded && child.resultText == expectedAtRefusal);
				resumeWithNudge();
				agent.session.result(false, "");
			}
			if (probe.stderr.length)
				agent.session.stderr(probe.stderr);
			int exitCode;
			drainNextTicks();
			switch (ending)
			{
				case RecordedYieldEnd.crash:
					exitCode = 1;
					break;
				case RecordedYieldEnd.userStop:
					child.wasKilledByUser = true;
					goto case;
				case RecordedYieldEnd.crashAfterResult:
					assert(child.processQueue.deadPending && agent.session.stdinClosed);
					exitCode = -9;
					break;
				default:
					break;
			}
			auto preSwitchReport = child.resultText;
			agent.session.exit(switching ? -9 : exitCode);
			socketManager.loop();
			if (switchFails)
			{
				auto row = Persistence(dbPath, Durability.fast).loadTasks()[1];
				assert(row.taskType == "runner" && row.yielded);
				assert(childSubmissions.length == 0);
			}
			if (switching)
			{
				assert(child.status == TaskStatus.active && backend.hasLiveBatchOwner(2));
				assert(delivered.length == 0 && persistence.loadTaskDeps()[0].results == [""]);
				bool expectsReminder = probe.modeSwitch == RecordedSwitch.successorReport;
				assert(childSubmissions.length == (expectsReminder ? 2 : 1));
				assert(childSubmissions[0].canFind("Source report: " ~ preSwitchReport));
				if (expectsReminder)
					assert(childSubmissions[1].canFind(switchQuestion));
				auto row = Persistence(dbPath, Durability.fast).loadTasks()[1];
				assert(child.taskType == "successor" && !child.turns.yielded && child.resultText == "");
				assert(row.taskType == "successor" && !row.yielded && row.resultText == "");
				assert(row.naggedYieldGates.contains(YieldGate.outputs));
				if (probe.modeSwitch == RecordedSwitch.rejectedPrompt)
				{
					persistence.db.db.exec("CREATE TRIGGER require_atomic_successor_failure AFTER UPDATE ON tasks "
						~ "WHEN OLD.tid = 2 AND OLD.task_type = 'successor' AND OLD.status = 'active' "
						~ "AND (NEW.status = 'failed') IS NOT (NEW.result_text IS NOT OLD.result_text) "
						~ "BEGIN SELECT RAISE(ABORT, 'partial successor failure'); END;");
					successorSubmission.fulfill(SubmissionOutcome(new Exception(rejectedPrompt)));
					socketManager.loop();
					break;
				}
				bool restartSuccessor = probe.modeSwitch == RecordedSwitch.restartBeforeSuccessorResult;
				if (restartSuccessor)
					reload();
				spawn();
				if (restartSuccessor)
					runner.requestDead(2).ignoreResult();
				else
				{
					assert(child.turns.turnOpen && child.turns.turnPurpose == TurnPurpose.mainWork);
					answerQuestion();
					agent.session.result(false, switchReport);
					assert(child.resultText == switchReport);
					assert(Persistence(dbPath, Durability.fast).loadTasks()[1].resultText == switchReport);
				}
				agent.session.exit(0);
				socketManager.loop();
			}
		}

		bool failed = ending != RecordedYieldEnd.success;
		assert(child.status == (probe.nestedBatch && failed && !probe.refusedCleanupDelivery ? TaskStatus.active
			: failed ? TaskStatus.failed : TaskStatus.completed));
		auto stored = persistence.loadTaskDeps()[0].results[0];
		auto outcome = stored.jsonParse!TaskResult;
		assert(outcome.tid == 2 && outcome.status == (failed ? "error" : "success"));
		assert(outcome.summary == expected, outcome.summary);
		assert(persistence.loadTasks()[1].resultText == expected);
		if (probe.nestedBatch || restart || probe.interruptBeforeSlot || probe.restartAfterResult
			|| probe.restartBeforeExit || probe.restartBeforeYield || probe.restartDuringDiskScan
			|| probe.modeSwitch == RecordedSwitch.restartBeforeSuccessorResult)
		{
			assert(restoredDeliveries.length == 1);
			auto results = parseRecoveredBatchResults(restoredDeliveries[0]);
			assert(results.length == 1);
			assert(results[0].tid == 2 && results[0].status == (failed ? "error" : "success")
				&& results[0].summary == expected);
			parentSend.fulfill(SubmissionOutcome());
			socketManager.loop();
		}
		else
		{
			assert(delivered.length == 1 && delivered[0].isError == failed);
			auto envelope = delivered[0].text.jsonParse!BatchResultEnvelope;
			assert(envelope.tasks.length == 1 && envelope.tasks[0].json == stored);
			auto result = envelope.tasks[0].json.jsonParse!TaskResult;
			assert(result.tid == 2 && result.status == (failed ? "error" : "success")
				&& result.summary == expected);
			backend.onToolCallDelivered("1", delivered[0]);
		}
		auto remaining = persistence.loadTaskDeps();
		if (probe.refusedCleanupDelivery)
			assert(remaining.length == 1 && remaining[0].parentTid == 2);
		else
			assert(remaining.length == 0);
		if (probe.queuedAsk)
		{
			final class TestEnricher : ToolCallEnricher
			{
				void enrich(CydoItemEnrichedEvent event) {}
			}

			assert(child.status == TaskStatus.failed && persistence.loadQuestions().length == 0);
			enum question = "follow-up after failure";
			enum reply = "follow-up answer";
			auto failedSession = agent.session;
			McpResult[] answers;
			backend.handleAsk("3", null, question, 2, new ToolCallCancellation)
				.then((McpResult answer) { answers ~= answer; }).ignoreResult();
			drainNextTicks();
			assert(child.status == TaskStatus.active && agent.session !is failedSession);
			assert(runner.sessionForTask(2) is agent.session);
			assert(childSubmissions.length == 1 && childSubmissions[0].canFind(question));
			assert(answers.length == 0 && backend.hasPendingChildQuestion(2));
			auto qid = persistence.loadQuestions()[0].qid;
			backend.handleAnswer("2", new TestEnricher, qid, reply).ignoreResult();
			drainNextTicks();
			assert(answers.length == 1 && !answers[0].isError);
			auto answer = answers[0].text.jsonParse!AnswerResult;
			assert(answer.status == "answered" && answer.tid == 2 && answer.qid == qid
				&& answer.message == reply);
			backend.onToolCallDelivered("3", answers[0]);
			assert(persistence.loadQuestions().length == 0);
		}
	});
}

version (unittest) private enum recordedYieldNote = "\n\nNote added after a pre-yield check: ";

@("answering a queued Ask before yield preserves the main report")
unittest
{
	assertRecordedYield([], [], "main report", false, RecordedYieldEnd.success,
		RecordedYieldProbe(askBeforeYield: true));
}

@("an Ask and answer reminder after yield preserve the gate note")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["wrote output.md"],
		"main report" ~ recordedYieldNote ~ "wrote output.md", false, RecordedYieldEnd.success,
		RecordedYieldProbe(askAfterYield: true));
}

@("a restart nudge before the first yield sets the report")
unittest
{
	assertRecordedYield([], [], "restarted report", false, RecordedYieldEnd.success,
		RecordedYieldProbe(restartBeforeYield: true));
}

@("a turn responding to a nested batch sets the report")
unittest
{
	assertRecordedYield([], [], "report after nested batch", false, RecordedYieldEnd.success,
		RecordedYieldProbe(nestedBatch: true));
}

@("restart backfills an unwritten batch slot from the atomic failure transition")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["gate failed"],
		"main report" ~ recordedYieldNote ~ "first detail\nπ second detail",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(interruptBeforeSlot: true));
}

@("missing keep-context SwitchMode template preserves the original yielded report")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["switching"],
		"main report" ~ recordedYieldNote ~ "switching"
		~ recordedYieldNote ~ "Continuation prompt template not found: prompts/switch.md",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(missingSwitchTemplate: true));
}

@("blank keep-context SwitchMode preparation failure appends the fallback")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["switching"],
		"main report" ~ recordedYieldNote ~ "switching" ~ recordedYieldNote ~ "Mode switch failed",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(blankSwitchFailure: true));
}

@("outputs gate preserves the original report and appends the gate turn")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["wrote output.md"],
		"main report" ~ recordedYieldNote ~ "wrote output.md");
}

@("worktree branch gate preserves the original report and appends the gate turn")
unittest
{
	assertRecordedYield([YieldGate.worktreeBranch], ["restored branch"],
		"main report" ~ recordedYieldNote ~ "restored branch");
}

@("deferred disk gate preserves the original report and appends the gate turn")
unittest
{
	assertRecordedYield([YieldGate.diskCleanup], ["removed temporary files"],
		"main report" ~ recordedYieldNote ~ "removed temporary files");
}

@("an empty gate turn leaves the original report intact")
unittest { assertRecordedYield([YieldGate.outputs], [" \t"], "main report"); }

@("successive yield gates append notes in turn order")
unittest
{
	assertRecordedYield([YieldGate.outputs, YieldGate.worktreeBranch],
		["wrote output.md", "restored branch"],
		"main report" ~ recordedYieldNote ~ "wrote output.md" ~ recordedYieldNote ~ "restored branch");
}

@("a restarted child appends its gate note to the persisted report")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["wrote output.md"],
		"main report" ~ recordedYieldNote ~ "wrote output.md", true);
}

@("a turn after an answer reminder preserves the report before any yield refusal")
unittest { assertRecordedYield([], [], "main report"); }

@("a failing gate turn records an error outcome with the original report")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["writing output failed"],
		"main report" ~ recordedYieldNote ~ "first detail\nπ second detail", false, RecordedYieldEnd.failedTurn);
}

@("a crashed gate turn records an error outcome with the original report")
unittest
{
	assertRecordedYield([YieldGate.outputs], [],
		"main report" ~ recordedYieldNote ~ "Process exited unexpectedly", false, RecordedYieldEnd.crash);
}

@("a disk evaluation failure on the first yield appends an error to the report")
unittest
{
	assertRecordedYield([], [],
		"main report" ~ recordedYieldNote ~ "simulated disk scan failure", false, RecordedYieldEnd.diskError);
}

@("nonzero exit after a successful gate turn appends a process failure note")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["wrote output.md"],
		"main report" ~ recordedYieldNote ~ "wrote output.md"
		~ recordedYieldNote ~ "Process exited unexpectedly", false, RecordedYieldEnd.crashAfterResult);
}

@("explicit user stop keeps the saved gate outcome")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["wrote output.md"],
		"main report" ~ recordedYieldNote ~ "wrote output.md", false, RecordedYieldEnd.userStop);
}


@("a failed gate turn remains failed when its recorded outcome is restored")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["writing output failed"],
		"main report" ~ recordedYieldNote ~ "first detail\nπ second detail",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(restartAfterResult: true));
}

@("a failed gate turn ends a queued Ask and a second Ask revives the child")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["writing output failed"],
		"main report" ~ recordedYieldNote ~ "first detail\nπ second detail",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(queuedAsk: true));
}

@("terminal cleanup delivers a nested batch without closing the failed gate session")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["writing output failed"],
		"main report" ~ recordedYieldNote ~ "first detail\nπ second detail",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(nestedBatch: true));
}

@("a nested batch arriving after the first mailbox check keeps the failed first-yield session open")
unittest
{
	assertRecordedYield([], [], "first detail\nπ second detail",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(failedFirstTurn: true, nestedBatch: true));
}

@("clean exit preserves an independently settled failure with on_yield")
unittest
{
	assertRecordedYield([], [], "independently settled failure", false, RecordedYieldEnd.failedTurn,
		RecordedYieldProbe(settledWithOnYield: true));
}

@("a failed first turn settles before process exit")
unittest
{
	assertRecordedYield([], [], "first detail\nπ second detail",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(failedFirstTurn: true));
}

@("keep-context SwitchMode receives the saved report and yields the successor report")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["switching"], "new mode report",
		false, RecordedYieldEnd.success, RecordedYieldProbe(modeSwitch: RecordedSwitch.successorReport));
}

@("rejection of a committed SwitchMode prompt records failure and summary atomically")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["switching"], "Successor prompt rejected",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(modeSwitch: RecordedSwitch.rejectedPrompt));
}

@("a restarted SwitchMode successor that exits before reporting records an empty summary")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["switching"], "",
		false, RecordedYieldEnd.success, RecordedYieldProbe(modeSwitch: RecordedSwitch.restartBeforeSuccessorResult));
}

@("restarting after each successful gate result preserves both notes")
unittest
{
	assertRecordedYield([YieldGate.outputs, YieldGate.worktreeBranch], ["π output", "branch"],
		"main report" ~ recordedYieldNote ~ "π output" ~ recordedYieldNote ~ "branch",
		true, RecordedYieldEnd.success, RecordedYieldProbe(restartAfterResult: true));
}

@("the first yield is durable while disk evaluation is pending")
unittest
{
	assertRecordedYield([], [], "main report",
		false, RecordedYieldEnd.success, RecordedYieldProbe(observeFirstDiskYield: true));
}

@("restarting during the first disk check preserves the yielded report")
unittest
{
	assertRecordedYield([], [], "main report" ~ recordedYieldNote ~ "continuing",
		false, RecordedYieldEnd.success, RecordedYieldProbe(restartDuringDiskScan: true));
}

@("restarting before the first process exit preserves the yielded report")
unittest
{
	assertRecordedYield([], [], "main report" ~ recordedYieldNote ~ "continuing",
		false, RecordedYieldEnd.success, RecordedYieldProbe(restartBeforeExit: true));
}

@("a blank disk error adds the diagnostic subject to the yielded report")
unittest
{
	assertRecordedYield([], [], "main report" ~ recordedYieldNote ~ "Disk usage evaluation failed",
		false, RecordedYieldEnd.diskError, RecordedYieldProbe(diskError: "   "));
}

@("a nonzero exit with blank stderr adds the unexpected exit diagnostic")
unittest
{
	assertRecordedYield([YieldGate.outputs], [],
		"main report" ~ recordedYieldNote ~ "Process exited unexpectedly",
		false, RecordedYieldEnd.crash, RecordedYieldProbe(stderr: " \t"));
}

@("a blank failed turn reports the same fallback to the batch and a presented Ask")
unittest
{
	assertRecordedYield([YieldGate.outputs], [" \t"], "main report" ~ recordedYieldNote ~ "Agent turn failed",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(presentedAsk: true));
}

@("a deferred failed turn preserves its reason for the presented Ask and batch")
unittest
{
	assertRecordedYield([], [], "boom", false, RecordedYieldEnd.failedTurn,
		RecordedYieldProbe(failedFirstTurn: true, presentedAsk: true, deferredFirstFailure: true));
}

@("a deferred failed gate result settles its batch and presented Ask once")
unittest
{
	assertRecordedYield([YieldGate.outputs], [" \t"], "main report" ~ recordedYieldNote ~ "Agent turn failed",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(presentedAsk: true, deferredGateFailure: true));
}

@("a refused delivery from terminal cleanup settles the owed gate result once")
unittest
{
	// Terminal cleanup fails unpresented Asks before it pumps.
	// A completed nested batch can still be claimed during that cleanup.
	assertRecordedYield([YieldGate.outputs], [""], "main report" ~ recordedYieldNote ~ "first detail\nπ second detail",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(nestedBatch: true, refusedCleanupDelivery: true));
}

@("a delivery claimed by the idle policy cannot settle the same failed turn twice")
unittest
{
	assertRecordedYield([], [], "first detail\nπ second detail", false, RecordedYieldEnd.failedTurn,
		RecordedYieldProbe(failedFirstTurn: true, nestedBatch: true, refusedCleanupDelivery: true));
}

// Drive the production completion and exit handlers with a controllable session.
version (unittest) void finishFollowUpSession(scope ref const(ScopedEnv) gitEnv, TaskData* child, TaskSessionRunnerHost host,
	bool failed = false, bool onYield = false, string text = "done")
{
	import ae.net.asockets : socketManager;

	withGitMetadataLaunchFixture(gitEnv, "cydo-follow-up-exit",
		(GitMetadataLaunchFixture fixture) {
			auto yaml = "task_types:\n  " ~ child.taskType ~ ":\n    model_class: large\n";
			if (onYield)
				yaml ~= "    on_yield:\n      task_type: next\n      prompt_template: prompts/blank.md\n"
					~ "  next:\n    model_class: large\n";
			host.taskTypeCatalog = gitMetadataTaskCatalog(fixture, yaml);
			auto agent = new YieldGateTestAgent;
			configureControllableSessionHost(host, agent);
			if (host.persistResultText is null)
				host.persistResultText = (int tid, string resultText) {};
			host.pump = (int tid) => false;

			assert(child.status == TaskStatus.active);
			auto originalProjectPath = child.projectPath;
			child.projectPath = fixture.linkedCheckout;
			scope(exit) child.projectPath = originalProjectPath;
			auto runner = new FollowUpExitRunner(fixture.root, host);
			child.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(child.tid));
			runner.resumeTask(child.tid).ignoreResult();
			drainNextTicks();
			auto awaitingAnswer = host.hasPendingChildQuestion(child.tid);
			agent.session.result(failed, text);
			drainNextTicks();
			if (failed || !awaitingAnswer)
				assert(agent.session.stdinClosed);
			if (awaitingAnswer && !failed)
			{
				assert(child.status == TaskStatus.active);
				assert(!child.processQueue.deadPending);
				runner.requestDead(child.tid).ignoreResult();
			}
			else
			{
				assert(child.status == (onYield ? TaskStatus.active : TaskStatus.completed));
				assert(child.processQueue.deadPending);
			}
			agent.session.exit(0);
			socketManager.loop();
			assert(child.status == (onYield ? TaskStatus.active : TaskStatus.completed));
			assert(!child.processQueue.deadPending && !child.processQueue.alivePending);
			assert(runner.sessionForTask(child.tid) is null);
		});
}

@("completed follow-up session exit records terminal state and removes the session")
unittest
{
	import std.algorithm : canFind;

	auto gitEnv = testGitEnvironment();

	auto child = TaskData(2, "local", "");
	child.taskType = "runner";
	child.parentTid = 1;
	child.relationType = "subtask";
	child.status = TaskStatus.active;
	int recordCalls;
	finishFollowUpSession(gitEnv, &child, TaskSessionRunnerHost(
		getTask: (int tid) => tid == 2 ? &child : null,
		hasLiveBatchOwner: (int tid) => false,
		hasPendingChildQuestion: (int tid) => false,
		sendPendingChildAnswerReminder: (int tid, AgentSession target) => false,
		recordChildTerminal: (int tid) {
			assert(tid == 2);
			recordCalls++;
			return false;
		},
		transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to,
			TaskNotificationChange notification) {
			assert(tid == 2 && from.canFind(child.status));
			child.status = to;
		},
	));
	assert(recordCalls == 1);
}

unittest
{
	import cydo.workflow.history.native_history : DriverHistoryTestAgent;

	auto runner = new TaskSessionRunner(TaskSessionRunnerHost.init);
	auto agent = new DriverHistoryTestAgent();
	auto profile = NativeHistoryProfile(agent.driver, "/unused-profile");
	auto resolution = runner.resolveHistoryAccess(agent, profile,
		"driver-session", "test-agent", agent.nativeHistoryRule);
	auto access = resolution.requireAccess();
	assert(access.isDriverServed);
	assert(access.agent is agent);
	assert(access.profile == profile);
	assert(access.sessionId == "driver-session");
}

version (unittest) private final class DeferredExitTestSession : AgentSession
{
	Promise!void setModel(ModelChange change) { assert(false, "Live model changes are unsupported"); }
	import cydo.agent.session : AgentSubmissionReceipt, MessageSource;
	import cydo.protocol : ContentBlock;

	bool running = true;
	string failureAtExit;
	TranslatedEvent reportAtExit;
	void delegate(TranslatedEvent) emit;
	void delegate(int) exitCallback;
	void delegate(string) nativeSessionStarted;

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content,
		string correlationId, bool isContextBootstrap, string nativeSubmissionUuid,
		MessageSource source) { assert(false, "unexpected submission"); }
	void invalidatePendingSubmittedMessages() {}
	@property bool supportsImages() const { return false; }
	void interrupt() { assert(false, "unexpected interrupt"); }

	bool kill() { assert(false, "unexpected stop"); }
	void end(EndMode mode) { beginEnding(EndingCause.requested); }
	private SessionEnding ending_;
	@property void onReaped(void delegate() callback) {}
	@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }
	void beginEnding(EndingCause cause)
	{
		running = false;
		if (ending_.begin(cause))
			ending_.notify("test ending");
	}

	void exit(int status)
	{
		beginEnding(EndingCause.exited);
		exitCallback(status);
	}
	@property bool canKill() const { return false; }
	@property string killScope() const { return "test process"; }
	@property void onNativeSessionStarted(void delegate(string) callback) { nativeSessionStarted = callback; }
	@property void onOutput(void delegate(TranslatedEvent) callback) { emit = callback; }
	Nullable!ExecFailure execFailureAtExit;
	@property string startupFailure() { return failureAtExit; }
	@property TranslatedEvent startupFailureReport() { return reportAtExit; }
	Nullable!MemoryKill memoryKillAtExit;
	bool nativeSessionResumableAtExit;
	@property bool nativeSessionResumable() { return nativeSessionResumableAtExit; }
	@property Nullable!MemoryKill memoryKill() { return memoryKillAtExit; }
	@property Nullable!ExecFailure execFailure() { return execFailureAtExit; }
	@property void onStderr(void delegate(string) callback) {}
	@property void onExit(void delegate(int) callback) { exitCallback = callback; }
	@property void onToolCallsAbandoned(void delegate() callback) {}
	@property bool toolCallsSurviveStdinClose() { return false; }
	@property bool inputClosed() { return !running; }
	@property bool alive() { return running; }
	@property const(BackgroundWork)[] backgroundWork() { return null; }
}

version (unittest) private final class DeferredExitTestAgent : ClaudeCodeAgent
{
	DeferredExitTestSession[] sessions;
	string resumeId;
	string createFailure;

	override string executableName(string[string] env) { return "/bin/true"; }

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config)
	{
		resumeId = resumeSessionId;
		if (createFailure.length > 0)
			throw new Exception(createFailure);
		auto session = new DeferredExitTestSession;
		sessions ~= session;
		return session;
	}
}

version (unittest) private void testStartupFailureAtExit(string resumeId, TaskStatus initialStatus,
	bool failDuringCreate = false, bool exitBeforeGrant = false, string deadOrder = null,
	bool transportRecovery = false, bool missingCredential = false,
	Nullable!ExecFailure execFailureAtExit = Nullable!ExecFailure.init,
	string startupFailure = "The CyDo MCP server failed to connect.",
	bool stoppedByUser = false, string expectedExecMessage = null,
	TranslatedEvent startupReport = TranslatedEvent.init, bool deferredReset = false)
{
	import core.stdc.errno : ENOENT;
	import core.stdc.string : strerror;
	import std.algorithm : canFind, startsWith;
	import std.file : rmdirRecurse;
	import std.string : fromStringz;
	import std.uuid : randomUUID;


	import ae.sys.data : Data;
	import ae.net.asockets : DisconnectType;
	import ae.net.http.websocket : WebSocketAdapter;
	import cydo.web.client_hub : ClientHub;
	import cydo.domain.tasks.history_operations : HistoryOperations;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.domain.tasks.model : TaskHistoryEndMessage, TaskHistoryStartMessage, Watermark, parseRawTaskEnvelope;
	import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity, TaskReloadMessage, TaskReloadReason, TranslatedEventHead;
	import cydo.workflow.history.pipeline : HistoryBroadcastPlan, HistoryEventPipeline, HistoryEventPipelineHost, StubWebSocketAdapter;

	auto scratch = TestDir("tr");
	auto root = buildPath(scratch.path, "cydo-startup-failure");
	auto workspace = buildPath(root, "workspace");
	mkdirRecurse(workspace);
	scope (exit) rmdirRecurse(root);
	auto fixture = GitMetadataLaunchFixture(root: root, workspaceRoot: workspace);
	auto catalog = gitMetadataTaskCatalog(fixture,
		"task_types:\n  runner:\n    model_class: large\n");
	TaskData[int] tasks;
	tasks[1] = TaskData(1, "local", "");
	auto task = &tasks[1];
	task.taskType = "runner";
	task.agentName = "claude";
	task.agentSessionId = resumeId;
	task.status = initialStatus;
	auto sandbox = unrestrictedLaunchTestSandbox();
	sandbox.env["PATH"] = "/usr/bin:/bin";
	auto credentialPath = buildPath(fixture.root, "missing-credential");
	if (missingCredential)
		sandbox.env["ANTHROPIC_API_KEY"] = `{{ read_file("` ~ credentialPath ~ `") }}`;
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		sandbox, "", fixture.workspaceRoot);
	string failure = startupFailure;
	bool genericExit = stoppedByUser || (execFailureAtExit.isNull && startupFailure.length == 0);
	scope (exit) runner.cleanupTaskLaunch(task);

	auto agent = new DeferredExitTestAgent;
	if (failDuringCreate)
		agent.createFailure = failure;
	string[] publications;
	auto lifecycle = TaskLifecycle(
		getTask: runner.host_.getTask,
		persistStatus: (int tid, string status, string resultText) {
			publications ~= status == "failed" ? "status:failed:" ~ resultText : "status:" ~ status;
		},
		publishSnapshot: (int tid) {
			publications ~= "snapshot:" ~ cast(string) task.status
				~ ":" ~ task.error ~ ":" ~ task.resultText;
		},
	);
	TaskStatus[] terminalOutcomes;
	auto hub = new ClientHub;
	auto ws = new StubWebSocketAdapter;
	scope(exit) ws.disconnect("test complete", DisconnectType.requested);
	hub.add(ws);
	hub.subscribe(ws, 1);
	int startupHistoryResets;
	int historyUnsubscriptions;
	int historyReloads;
	task.history.reset(Watermark.none());
	auto historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: runner.host_.getTask,
		planBroadcast: (int tid, TranslatedEvent event) => HistoryBroadcastPlan.init,
		sendToSubscribed: &hub.sendToSubscribed,
		subscribe: &hub.subscribe,
		resolveTaskHistory: (int tid) => TaskHistoryResolution.noSession(),
		normalizeKnownSystemMessageMeta: (string event, int tid) => event,
		sendReplaySupplementalState: (WebSocketAdapter ws, int tid) {},
		onHistorySubscribed: (int tid) {},
		makeTaskDiagnosticEventJson: (string subject, string body) =>
			toJson(TaskDiagnosticEvent("cydo/task_diagnostic",
				TaskDiagnosticSeverity.error, subject, body)),
	));
	with (runner.host_)
	{
		agentForTask = (int tid) => agent;
		tryAgentForTask = agentForTask;
		shuttingDown = () => false;
		publishTaskSnapshot = lifecycle.publishSnapshot;
		broadcastTask = (int tid, TranslatedEvent event) {
			if (translatedEventAs!TranslatedEventHead(event.translated).type == "turn/result")
				historyPipeline.appendAndBroadcastTaskEvent(tid, event);
		};
		hasPendingChildQuestion = (int tid) => false;
		sendPendingChildAnswerReminder = (int tid, AgentSession target) => false;
		hasLiveBatchOwner = (int tid) => false;
		touchAndPersistLastActive = (int tid) {};
		ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
		finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
		ingestTranscriptRows = (int tid, const(string)[] rows) {};
		stopJsonlWatch = (int tid) {};
		failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {};
		failPendingPermissionPromptOnExit = (int tid) {};
		cancelExitBackgroundWork = (int tid) {};
		resetHistoryWatermarkOnly = (int tid) {
			startupHistoryResets++;
			task.history.reset(deferredReset ? Watermark.atBytes(42) : Watermark.none());
			return false;
		};
		resetHistoryWatermarkAfterExit = (int tid) {
			task.history.reset(Watermark.none());
			return false;
		};
		persistResultText = (int tid, string result) { publications ~= "result:" ~ result; };
		transitionTask = &lifecycle.transitionTask;
		transitionTaskFrom = &lifecycle.transitionTask;
		appendTaskDiagnostic = &historyPipeline.appendTaskDiagnostic;

		unsubscribeTaskHistorySubscribers = (int tid) { historyUnsubscriptions++; hub.unsubscribeAll(tid); };
		recordChildTerminal = (int tid) {
			terminalOutcomes ~= task.status;
			return true;
		};
		emitTaskReload = (int tid) {
			historyReloads++;
			hub.broadcast(toJson(TaskReloadMessage(tid: tid, reason: TaskReloadReason.exit)));
		};
	}

	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1),
		ProcessState.Dead);
	void runLaunchTick()
	{
		auto handlers = &__traits(getMember, socketManager, "nextTickHandlers");
		assert(handlers.length);
		handlers.drain();
	}

	if (failDuringCreate || missingCredential)
	{
		Exception[] rejections;
		void requestWake()
		{
			runner.resumeTask(1).then(() { assert(false, "launch unexpectedly succeeded"); },
				(Exception e) { rejections ~= e; }).ignoreResult();
		}
		requestWake();
		int deadGrants;
		if (deadOrder.length)
		{
			if (deadOrder == "staged")
				while (publications.length == 0)
					runLaunchTick();
			runner.requestDead(1, { ++deadGrants; }).ignoreResult();
			requestWake();
		}
		drainNextTicks();
		assert(rejections.length == (deadOrder.length ? 2 : 1));
		assert(deadGrants == (deadOrder.length ? 1 : 0));
		if (missingCredential)
		{
			assert(rejections[0].msg.startsWith("sandbox.env.ANTHROPIC_API_KEY: "), rejections[0].msg);
			assert(rejections[0].msg.canFind(credentialPath), rejections[0].msg);
			failure = rejections[0].msg;
		}
		if (deadOrder == "same tick")
			assert(cast(SessionSubmissionCancelled) rejections[0]);
		else
			assert(cast(TaskWakeFailed) rejections[0] && rejections[0].msg == failure);
		if (deadOrder.length)
			assert(cast(TaskWakeFailed) rejections[1] && rejections[1].msg == failure);
		assert(!task.processQueue.alivePending && !task.processQueue.deadPending);
		assert(runner.sessionForTask(1) is null);
		assert(agent.sessions.length == 0);
	}
	else
	{
		auto wake = runner.resumeTask(1);
		Exception rejected;
		wake.except((Exception e) { rejected = e; }).ignoreResult();
		if (exitBeforeGrant)
		{
			while (!agent.sessions.length)
				runLaunchTick();
			assert(task.processQueue.alivePending);
		}
		else
			drainNextTicks();
		assert(agent.sessions.length == 1 && agent.resumeId == resumeId);
		assert(task.status == (initialStatus == TaskStatus.pending
			? TaskStatus.active : initialStatus));
		publications.length = 0;
		auto session = agent.sessions[0];
		session.failureAtExit = startupFailure;
		session.reportAtExit = startupReport;
		session.execFailureAtExit = execFailureAtExit;
		task.sessionKilled = stoppedByUser;
		task.history.reset(Watermark.atBytes(42));
		auto generation = task.history.generation;
		if (!exitBeforeGrant)
		{
			session.beginEnding(EndingCause.lost);
			assert(task.ending);
		}
		if (transportRecovery)
		{
			drainNextTicks();
			assert(task.processQueue.deadPending && task.killPromise !is null);
		}
		session.exit(execFailureAtExit.isNull && startupFailure.length > 0 ? 1 : 127);
		assert(!task.ending);
		drainNextTicks();
		assert(task.history.generation > generation);
		assert(task.history.watermark == (deferredReset ? Watermark.atBytes(42) : Watermark.none()));
		assert(startupHistoryResets == (genericExit ? 0 : 1));
		assert(historyUnsubscriptions == (genericExit ? 0 : 1));
		if (genericExit)
			failure = stoppedByUser ? null : "Process exited unexpectedly";
		else if (!execFailureAtExit.isNull)
			failure = expectedExecMessage;
		if (exitBeforeGrant)
			assert(cast(SessionSubmissionCancelled) rejected);
		else
			assert(rejected is null);
	}

	assert(task.status == TaskStatus.failed);
	assert(task.error == failure && task.resultText == failure);
	string[] expectedPublications;
	if (!failDuringCreate && !missingCredential)
	{
		auto startedStatus = initialStatus == TaskStatus.pending ? TaskStatus.active : initialStatus;
		expectedPublications ~= "snapshot:" ~ cast(string) startedStatus ~ "::";
	}
	expectedPublications ~= initialStatus == TaskStatus.failed
		? "result:" ~ failure : "status:failed:" ~ failure;
	expectedPublications ~= "snapshot:failed:" ~ failure ~ ":" ~ failure;
	assert(publications == expectedPublications);
	assert(terminalOutcomes == [TaskStatus.failed]);
	assert(historyReloads == 1 && historyUnsubscriptions == (genericExit ? 0 : 1));
	assert(ws.sent.length == 1);
	assert(jsonParse!TaskReloadMessage(ws.sent[0]).reason == TaskReloadReason.exit);
	if (genericExit)
	{
		assert(task.history.length == 0);
		return;
	}
	historyPipeline.handleRequestHistory(ws, 1);
	assert(ws.sent.length == 4);
	assert(jsonParse!TaskHistoryStartMessage(ws.sent[1]).type == "task_history_start");
	assert(jsonParse!TaskHistoryEndMessage(ws.sent[3]).type == "task_history_end");
	assert(parseRawTaskEnvelope(ws.sent[2]).event ==
		parseRawTaskEnvelope(cast(string) task.history[0].toGC()).event);
	assert(task.history.length == 1);
	auto replayEvent = parseRawTaskEnvelope(cast(string) task.history[0].toGC()).event;
	if (startupReport.translated.length)
	{
		assert(replayEvent == startupReport.translated);
		assert(task.history.rawAt(0) == startupReport.raw);
		return;
	}
	static struct Diagnostic
	{
		string type;
		string severity;
		string subject;
		string body;
	}
	auto diagnostic = jsonParse!Diagnostic(replayEvent);
	assert(diagnostic.type == "cydo/task_diagnostic");
	assert(diagnostic.severity == TaskDiagnosticSeverity.error);
	if (failDuringCreate || missingCredential)
	{
		assert(diagnostic.subject == "Failed to resume session");
		assert(diagnostic.body.canFind(failure));
		assert(!diagnostic.body.canFind("npm install"));
	}
	else if (!execFailureAtExit.isNull)
	{
		auto execFailure = execFailureAtExit.get;
		assert(diagnostic.subject == "Failed to resume session");
		assert(diagnostic.body.canFind("`" ~ execFailure.executable ~ "`"));
		assert(diagnostic.body.canFind("CYDO_CLAUDE_BIN"));
		if (execFailure.errorNumber == ENOENT)
		{
			assert(diagnostic.body.canFind("npm install -g @anthropic-ai/claude-code"));
			assert(diagnostic.body.canFind("on `PATH`") == !execFailure.executable.canFind('/'));
		}
		else
		{
			assert(diagnostic.body.canFind(strerror(execFailure.errorNumber).fromStringz));
			assert(diagnostic.body.canFind("`EACCES`"));
			assert(!diagnostic.body.canFind("npm install"));
		}
	}
	else
		assert(diagnostic.subject == "Agent startup failed" && diagnostic.body == markdownLiteral(failure));
}

@("Runner retains a startup refusal in the new history generation")
unittest
{
	auto report = TranslatedEvent(
		`{"type":"turn/result","startup_failure_reason":"proxy_invalid"}`,
		`{"type":"result","startup_failure_reason":"proxy_invalid"}`);
	testStartupFailureAtExit(null, TaskStatus.pending,
		startupFailure: "Claude refused to start (proxy_invalid): Invalid proxy URL",
		startupReport: report);
}

@("Runner reloads subscribed history after synchronous resume setup fails")
unittest
{
	testStartupFailureAtExit("existing-session", TaskStatus.active,
		failDuringCreate: true, deferredReset: true);
}

@("Runner reloads subscribed history after a deferred failed-resume reset")
unittest
{
	import core.stdc.errno : ENOENT;

	testStartupFailureAtExit("existing-session", TaskStatus.active,
		execFailureAtExit: Nullable!ExecFailure(ExecFailure("custom-claude", ENOENT)),
		startupFailure: null, expectedExecMessage: "Failed to execute `custom-claude`: No such file or directory",
		deferredReset: true);
}

@("Runner persists a typed startup failure from a fresh session")
unittest
{
	testStartupFailureAtExit(null, TaskStatus.pending);
	testStartupFailureAtExit(null, TaskStatus.pending, false, true);
	testStartupFailureAtExit(null, TaskStatus.pending, false, false, null, true);
}

@("Runner persists a typed startup failure from a resumed session")
unittest
{
	foreach (status; [TaskStatus.active, TaskStatus.alive, TaskStatus.waiting,
		TaskStatus.completed, TaskStatus.failed])
		testStartupFailureAtExit("existing-session", status);
}

@("Runner suggests installing a missing CLI on fresh launch and resume")
unittest
{
	import core.stdc.errno : ENOENT;

	auto failure = Nullable!ExecFailure(ExecFailure("custom-claude", ENOENT));
	enum expected = "Failed to execute `custom-claude`: No such file or directory";
	testStartupFailureAtExit(null, TaskStatus.pending,
		execFailureAtExit: failure, startupFailure: null, expectedExecMessage: expected);
	foreach (status; [TaskStatus.active, TaskStatus.alive, TaskStatus.waiting,
		TaskStatus.completed, TaskStatus.failed])
		testStartupFailureAtExit("existing-session", status,
			execFailureAtExit: failure, startupFailure: null, expectedExecMessage: expected);
}

@("Runner prioritizes an absolute missing CLI over a concurrent readiness failure")
unittest
{
	import core.stdc.errno : ENOENT;

	testStartupFailureAtExit("existing-session", TaskStatus.active,
		execFailureAtExit: Nullable!ExecFailure(ExecFailure("/missing/custom-claude", ENOENT)),
		startupFailure: "App server did not become ready.",
		expectedExecMessage: "Failed to execute `/missing/custom-claude`: No such file or directory");
}

@("Runner reports permission denied without an install hint")
unittest
{
	import core.stdc.errno : EACCES;

	testStartupFailureAtExit(null, TaskStatus.pending,
		execFailureAtExit: Nullable!ExecFailure(ExecFailure("/opt/custom-claude", EACCES)),
		startupFailure: null,
		expectedExecMessage: "Failed to execute `/opt/custom-claude`: Permission denied");
}

@("Runner treats exit 127 without a startup failure as a generic process exit")
unittest
{
	testStartupFailureAtExit(null, TaskStatus.pending, startupFailure: null);
}

@("Runner suppresses the install hint when the user stops a failing launch")
unittest
{
	import core.stdc.errno : ENOENT;

	testStartupFailureAtExit(null, TaskStatus.pending,
		execFailureAtExit: Nullable!ExecFailure(ExecFailure("custom-claude", ENOENT)),
		startupFailure: null, stoppedByUser: true);
}

@("Exec errno names render a mapped errno and a numeric fallback")
unittest
{
	import core.stdc.errno : EACCES;

	assert(execErrnoName(EACCES) == "EACCES");
	assert(execErrnoName(12345) == "errno 12345");
}

@("Runner reports a missing sandbox credential as a launch failure")
unittest
{
	testStartupFailureAtExit("existing-session", TaskStatus.failed,
		false, false, null, false, true);
}

@("Runner publishes synchronous session creation failures")
unittest
{
	testStartupFailureAtExit(null, TaskStatus.pending, true);
	testStartupFailureAtExit("existing-session", TaskStatus.failed, true);
	foreach (order; ["same tick", "staged"])
		testStartupFailureAtExit(null, TaskStatus.pending, true, false, order);
}

unittest
{
	import std.conv : to;
	import std.file : rmdirRecurse, tempDir;
	import std.process : thisProcessID;

	import cydo.domain.tasks.model : Watermark;

	auto scratch = TestDir("tr");
	auto root = buildPath(scratch.path, "cydo-resume-before-exit");
	auto workspace = buildPath(root, "workspace");
	mkdirRecurse(workspace);
	scope (exit) rmdirRecurse(root);
	auto fixture = GitMetadataLaunchFixture(root: root, workspaceRoot: workspace);
	auto catalog = gitMetadataTaskCatalog(fixture,
		"task_types:\n  runner:\n    model_class: large\n");
	TaskData[int] tasks;
	tasks[1] = TaskData(1, "local", "");
	auto task = &tasks[1];
	task.taskType = "runner";
	task.agentName = "claude";
	task.agentSessionId = "existing-session";
	task.status = TaskStatus.alive;
	task.naggedYieldGates.mark(YieldGate.diskCleanup);
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", workspace);
	scope (exit) runner.cleanupTaskLaunch(task);
	auto agent = new DeferredExitTestAgent;
	with (runner.host_)
	{
		agentForTask = (int tid) => agent;
		tryAgentForTask = agentForTask;
		shuttingDown = () => false;
		publishTaskSnapshot = (int tid) {};
		broadcastTask = (int tid, TranslatedEvent event) {};
		hasLiveBatchOwner = (int tid) => true;
		finalizeCompletedSubTask = (int tid) {
			transitionTaskFrom(tid, [TaskStatus.alive], TaskStatus.completed, TaskNotificationChange.preserve);
			return true;
		};
		persistYieldedOutcome = (int tid, string result) {};
		checkOutputGate = (int tid) => YieldGateFinding(YieldGate.outputs, null);
		checkWorktreeBranchGate = (int tid) => YieldGateFinding(YieldGate.worktreeBranch);
		hasPendingChildQuestion = (int tid) => false;
		sendPendingChildAnswerReminder = (int tid, AgentSession target) => false;
		pump = (int tid) => false;
		touchAndPersistLastActive = (int tid) {};
		ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
		finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
		broadcastHistoryOperations = (int tid) {};
		ingestTranscriptRows = (int tid, const(string)[] rows) {};
		startJsonlWatch = (int tid) {};
		stopJsonlWatch = (int tid) {};
		failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {};
		failPendingPermissionPromptOnExit = (int tid) {};
		cancelExitBackgroundWork = (int tid) {};
		resetHistoryWatermarkAfterExit = (int tid) {
			task.history.reset(Watermark.init);
			return false;
		};
		persistResultText = (int tid, string result) {};
		transitionTaskFrom = (int tid, TaskStatus[] expectedFrom, TaskStatus status,
			TaskNotificationChange notification) { task.status = status; };
		recordChildTerminal = (int tid) => true;
		emitTaskReload = (int tid) {};
	}
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1),
		ProcessState.Dead);
	runner.resumeTask(1).ignoreResult();
	drainNextTicks();
	assert(agent.sessions.length == 1);
	auto retiring = agent.sessions[0];

	retiring.emit(TranslatedEvent(
		`{"type":"turn/result","subtype":"success","result":"done"}`, null));
	drainNextTicks();
	assert(!runner.taskAlive(1) && runner.sessionForTask(1) is retiring);
	auto submissionGeneration = task.history.generation;
	task.inFlightUiNonceLineage["queued"] = task.history.lineage;
	bool resumed;
	runner.resumeTask(1)
		.then(() { resumed = true; }, (Exception e) { assert(false, e.msg); })
		.ignoreResult();
	drainNextTicks();
	assert(!resumed && agent.sessions.length == 1);

	retiring.exit(0);
	drainNextTicks();
	assert(task.history.generation > submissionGeneration);
	assert("queued" in task.inFlightUiNonceLineage);
	assert(task.status == TaskStatus.completed);
	assert(resumed && agent.sessions.length == 2);
	assert(runner.sessionForTask(1) is agent.sessions[1] && runner.taskAlive(1));
}

@("History ownership follows the mapped session through native confirmation and exit")
unittest
{
	enum tid = 1;
	auto scratch = TestDir("tr");
	auto workspace = buildPath(scratch.path, "workspace");
	mkdirRecurse(workspace);
	auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: workspace);
	auto catalog = gitMetadataTaskCatalog(fixture,
		"task_types:\n  runner:\n    model_class: large\n");
	TaskData[int] tasks;
	tasks[tid] = TaskData(tid, "local", "");
	auto task = &tasks[tid];
	task.taskType = "runner";
	task.agentName = "claude";
	task.agentSessionId = "existing-session";
	task.status = TaskStatus.completed;
	auto agent = new DeferredExitTestAgent;
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", workspace);
	scope(exit) runner.cleanupTaskLaunch(task);
	with (runner.host_)
	{
		agentForTask = (int) => agent;
		shuttingDown = () => false;
		publishTaskSnapshot = (int) {};
		broadcastTask = (int, TranslatedEvent) {};
		hasPendingChildQuestion = (int) => false;
		hasLiveBatchOwner = (int) => false;
		touchAndPersistLastActive = (int) {};
		ensureHistoryLoadedForExit = (int) => Nullable!TaskHistoryResolution.init;
		finalReconcileJsonlIfPresent = (int, Nullable!TaskHistoryResolution) {};
		startJsonlWatch = (int) {};
		stopJsonlWatch = (int) {};
		failSessionQuestionsOnExit = (int, bool) {};
		failPendingPermissionPromptOnExit = (int) {};
		cancelExitBackgroundWork = (int) {};
		resetHistoryWatermarkAfterExit = (int) => true;
		recordChildTerminal = (int) => true;
	}
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid));

	assert(runner.historyOwner(tid) == HistoryOwner.none);
	runner.resumeTask(tid).except((Exception e) { assert(false, e.msg); }).ignoreResult();
	drainNextTicks();
	assert(agent.sessions.length == 1);
	auto session = agent.sessions[0];
	assert(runner.historyOwner(tid) == HistoryOwner.unbound);

	session.nativeSessionStarted(task.agentSessionId);
	assert(runner.historyOwner(tid) == HistoryOwner.bound);

	runner.requestDead(tid).ignoreResult();
	drainNextTicks();
	assert(!session.alive && task.processQueue.deadPending);
	assert(runner.historyOwner(tid) == HistoryOwner.bound);
	session.exit(0);
	drainNextTicks();
	assert(!task.processQueue.deadPending);
	assert(runner.historyOwner(tid) == HistoryOwner.none);
}

@("Task exit reports malformed history ahead of a mirrored row and removes the session")
unittest
{
	import std.exception : collectException;
	import std.file : write;
	import std.stdio : File;

	import ae.utils.statequeue : StateQueue;
	import cydo.domain.tasks.model : Watermark;
	import cydo.workflow.history.jsonl_tracker : JsonlTracker;

	auto gitEnv = testGitEnvironment();
	foreach (malformed, diagnostic; [
		`{"type":"user","uuid":"bad","isSidechain":"true"}`:
			"expected boolean, got string [line 1, field isSidechain]",
		`{"type":"queue-operation","uuid":"bad","operation":"enqueue","content":12}`:
			"expected string, got number. Claude queue content must be a string [line 1, field content]",
	])
		withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-malformed-exit-history",
			(GitMetadataLaunchFixture fixture) {
				auto catalog = gitMetadataTaskCatalog(fixture,
					"task_types:\n  runner:\n    model_class: large\n");
				TaskData[int] tasks;
				tasks[1] = TaskData(1, "local", "");
				auto task = &tasks[1];
				task.taskType = "runner";
				task.agentName = "claude";
				task.agentSessionId = "existing-session";
				task.status = TaskStatus.alive;
				task.history.reset(Watermark.none());
				auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
					unrestrictedLaunchTestSandbox(), "", fixture.workspaceRoot);
				scope (exit) runner.cleanupTaskLaunch(task);

				auto agent = new DeferredExitTestAgent;
				auto path = buildPath(fixture.root, "history.jsonl");
				JsonlTracker tracker;
				tracker.getTask = runner.host_.getTask;
				tracker.historyGeneration = (int tid) => task.history.generation;
				tracker.resolveLiveHistoryWatch = (int tid) {
					auto context = LiveHistoryContext(agent, task.launch.nativeHistoryProfile,
						task.agentSessionId, true);
					return LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(context, path));
				};
				string[] received;
				tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) {
					received ~= row;
				};
				int[] stoppedWatches;
				with (runner.host_)
				{
					agentForTask = (int tid) => agent;
					tryAgentForTask = agentForTask;
					shuttingDown = () => false;
					publishTaskSnapshot = (int tid) {};
					broadcastTask = (int tid, TranslatedEvent event) {};
					hasPendingChildQuestion = (int tid) => false;
					sendPendingChildAnswerReminder = (int tid, AgentSession target) => false;
					failPendingPermissionPromptOnExit = (int tid) {};
					touchAndPersistLastActive = (int tid) {};
					ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution(
						TaskHistoryResolution.access(HistoryAccess(agent,
							task.launch.nativeHistoryProfile, task.agentSessionId, path)));
					finalReconcileJsonlIfPresent = &tracker.finalReconcileJsonlIfPresent;
					stopJsonlWatch = (int tid) {
						tracker.stopJsonlWatch(tid);
						stoppedWatches ~= tid;
					};
				}

				task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1),
					ProcessState.Dead);
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();
				assert(agent.sessions.length == 1);
				auto session = agent.sessions[0];
				assert(runner.sessionForTask(1) is session);
				assert(stoppedWatches.length == 0);

				write(path, "");
				tracker.startJsonlWatch(1);
				enum row = `{"type":"mode","mode":"normal","uuid":"prior","sessionId":"existing-session"}`;
				File(path, "a").write(malformed ~ "\n" ~ row ~ "\n");
				tracker.ingestMirrorRows(1, [row]);
				assert(received == [row]);
				runner.endTask(1);
				drainNextTicks();
				auto error = collectException(session.exit(0));
				assert(error !is null, "malformed history must propagate through the exit callback");
				assert(error.msg == "Claude history " ~ path
					~ " (uuid bad): " ~ diagnostic, error.msg);
				assert(stoppedWatches == [1]);
				assert(runner.sessionForTask(1) is null);
				tracker.ingestMirrorRows(1, [row]);
				assert(received == [row]);
			});
}

version (unittest) private final class UnattachedExitTestCodexAgent : CodexAgent
{
	void delegate(int) confirmedExit;
	int launchCount;

	override string executableName(string[string] env) { return "/bin/true"; }

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config)
	{
		import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest;

		++launchCount;
		auto session = makeUnattachedCodexSessionForTest(tid, config, confirmedExit);
		__traits(getMember, session, "startupOutstanding_") = true;
		return session;
	}
}

version (unittest) private enum CodexExitScenario { startup, ready, kill }

version (unittest) private void assertCodexTaskExit(CodexExitScenario scenario)
{
	import std.algorithm : canFind;

	import ae.utils.statequeue : StateQueue;
	import cydo.agent.drivers.codex : readyCodexSessionForTest;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.domain.tasks.model : Watermark;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-codex-exit", (GitMetadataLaunchFixture fixture) {
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types:\n  runner:\n    model_class: large\n");
		auto agent = new UnattachedExitTestCodexAgent;
		TaskData[int] tasks;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", fixture.workspaceRoot, driver: AgentDriver.codex);
		int failedStatusWrites;
		auto lifecycle = TaskLifecycle(
			getTask: runner.host_.getTask,
			persistStatus: (int tid, string status, string result) {
				if (status == cast(string) TaskStatus.failed)
					++failedStatusWrites;
			},
			publishSnapshot: (int tid) {},
		);
		int startupResets;
		int exitResets;
		int terminalCalls;
		string[] diagnosticSubjects;
		string[] diagnosticBodies;
		int[] exitCodes;
		with (runner.host_)
		{
			agentForTask = (int tid) => agent;
			applyTaskTransition = &lifecycle.applyTransition;
			persistResultText = (int tid, string result) {};
			tryAgentForTask = agentForTask;
			shuttingDown = () => false;
			publishTaskSnapshot = (int tid) {};
			broadcastTask = (int tid, TranslatedEvent event) {
				import std.json : parseJSON;
				auto fields = parseJSON(event.translated);
				if (fields["type"].str == ProcessExitEvent.init.type)
					exitCodes ~= cast(int) fields["code"].integer;
			};
			setAgentSessionId = (int tid, string id) {};
			startJsonlWatch = (int tid) {};
			hasLiveBatchOwner = (int tid) => false;
			hasPendingChildQuestion = (int tid) => false;
			sendPendingChildAnswerReminder = (int tid, AgentSession target) => false;
			pump = (int tid) => false;
			touchAndPersistLastActive = (int tid) {};
			ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
			finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
			broadcastHistoryOperations = (int tid) {};
			ingestTranscriptRows = (int tid, const(string)[] rows) {};
			stopJsonlWatch = (int tid) {};
			failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {};
			failPendingPermissionPromptOnExit = (int tid) {};
			cancelExitBackgroundWork = (int tid) {};
			resetHistoryWatermarkOnly = (int tid) {
				++startupResets;
				tasks[tid].history.reset(Watermark.init);
				return false;
			};
			resetHistoryWatermarkAfterExit = (int tid) {
				++exitResets;
				tasks[tid].history.reset(Watermark.init);
				return false;
			};
			emitTaskReload = (int tid) {};
			transitionTaskFrom = &lifecycle.transitionTask;
			recordChildTerminal = (int tid) { ++terminalCalls; return true; };
			appendTaskDiagnostic = (int tid, string subject, string body) {
				diagnosticSubjects ~= subject;
				diagnosticBodies ~= body;
			};

			unsubscribeTaskHistorySubscribers = (int tid) {};
		}

		enum tid = 1;
		tasks[tid] = TaskData(tid, "local", "");
		auto task = &tasks[tid];
		task.history.reset(Watermark.none());
		task.taskType = "runner";
		task.agentName = "codex";
		task.status = TaskStatus.alive;
		task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid));
		runner.resumeTask(tid).ignoreResult();
		scope (exit) runner.cleanupTaskLaunch(task);
		drainNextTicks();

		auto session = cast(CodexSession) runner.sessionForTask(tid);
		assert(agent.launchCount == 1 && session !is null);
		if (scenario != CodexExitScenario.startup)
			readyCodexSessionForTest(session);
		drainNextTicks();

		bool killing = scenario == CodexExitScenario.kill;
		bool stopped;
		if (killing)
		{
			task.wasKilledByUser = true;
			runner.waitForTaskExit(tid, null)
				.then(() { stopped = true; }, (Exception e) { assert(false, e.msg); })
				.ignoreResult();
			runner.killTask(tid);
			drainNextTicks();
			assert(task.killPromise !is null && !stopped);
		}
		agent.confirmedExit(killing ? -9 : 143);
		drainNextTicksAndDueTimers();
		assert(stopped == killing);
		assert(agent.launchCount == 1 && runner.sessionForTask(tid) is null);
		assert(!task.processQueue.deadPending && !task.processQueue.alivePending);
		assert(task.killPromise is null);
		assert(task.status == TaskStatus.failed);
		assert(terminalCalls == 1);
		assert(exitCodes == [killing ? -9 : 143]);

		if (scenario == CodexExitScenario.startup)
		{
			assert(failedStatusWrites == 1);
			assert(diagnosticSubjects == ["Agent startup failed"]);
			assert(diagnosticBodies.length == 1 && diagnosticBodies[0].canFind("143"));
			assert(markdownLiteral(task.resultText) == diagnosticBodies[0]);
			assert(startupResets == 1 && exitResets == 0);
		}
		else
		{
			assert(diagnosticSubjects.length == 0);
			assert(startupResets == 0);
			assert(task.resultText == (killing ? "" : "Process exited unexpectedly"));
		}
	});
}

@("unowned Codex exit 143 before thread readiness records one startup failure")
unittest { assertCodexTaskExit(CodexExitScenario.startup); }

@("unowned Codex exit 143 after thread readiness fails without relaunching")
unittest { assertCodexTaskExit(CodexExitScenario.ready); }

@("killing a Codex task settles its stop without a failure note")
unittest { assertCodexTaskExit(CodexExitScenario.kill); }

@("busy undo exit preserves history and a rejected Codex revert preserves a settled failure")
unittest
{
	import std.conv : to;
	import std.file : rmdirRecurse, tempDir;
	import std.process : thisProcessID;

	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.domain.tasks.model : Watermark;
	import cydo.workflow.tasks.mutations : rejectBusyCodexRevertForTest;
	import ae.sys.data : Data;
	import ae.net.asockets : ConnectionState, DisconnectType;
	import cydo.web.client_hub : ClientHub;
	import cydo.workflow.history.pipeline : StubWebSocketAdapter;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto scratch = TestDir("tr");
	auto root = buildPath(scratch.path, "cydo-undo-stop-exit");
	auto workspace = buildPath(root, "workspace");
	mkdirRecurse(workspace);
	scope (exit) rmdirRecurse(root);
	auto fixture = GitMetadataLaunchFixture(root: root, workspaceRoot: workspace);
	auto catalog = gitMetadataTaskCatalog(fixture,
		"task_types:\n  runner:\n    model_class: large\n");

	void exercise(Agent agent, bool settledFailure = false)
	{
		TaskData[int] tasks;
		tasks[1] = TaskData(1, "local", "");
		auto task = &tasks[1];
		task.history.reset(Watermark.none());
		task.taskType = "runner";
		task.agentName = agent.driver.to!string;
		task.status = TaskStatus.alive;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", workspace, driver: agent.driver);
		scope (exit) runner.cleanupTaskLaunch(task);
		string persistedStatus, persistedResult;
		auto lifecycle = TaskLifecycle(
			getTask: (int tid) => tid in tasks,
			persistStatus: (int tid, string status, string result) {
				persistedStatus = status;
				persistedResult = result;
			},
		);
		int watermarkOnlyResets;
		int fullHistoryResets;
		int reloads;
		int[] exitCodes;
		auto hub = new ClientHub;
		auto ws = new StubWebSocketAdapter;
		scope(exit)
			if (ws.state == ConnectionState.connected)
				ws.disconnect("test complete", DisconnectType.requested);
		hub.add(ws);
		hub.subscribe(ws, 1);
		with (runner.host_)
		{
			agentForTask = (int tid) => agent;
			applyTaskTransition = &lifecycle.applyTransition;
			persistResultText = (int tid, string result) { persistedResult = result; };
			tryAgentForTask = agentForTask;
			shuttingDown = () => false;
			publishTaskSnapshot = (int tid) {};
			broadcastTask = (int tid, TranslatedEvent event) {
				import std.json : parseJSON;
				auto fields = parseJSON(event.translated);
				if (fields["type"].str == ProcessExitEvent.init.type)
					exitCodes ~= cast(int) fields["code"].integer;
			};
			hasPendingChildQuestion = (int tid) => false;
			sendPendingChildAnswerReminder = (int tid, AgentSession target) => false;
			pump = (int tid) => false;
			touchAndPersistLastActive = (int tid) {};
			ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
			finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
			broadcastHistoryOperations = (int tid) {};
			ingestTranscriptRows = (int tid, const(string)[] rows) {};
			stopJsonlWatch = (int tid) {};
			failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {};
			failPendingPermissionPromptOnExit = (int tid) {};
			cancelExitBackgroundWork = (int tid) {};
			resetHistoryWatermarkOnly = (int tid) {
				++watermarkOnlyResets;
				task.history.reset(Watermark.init);
				return false;
			};
			resetHistoryWatermarkAfterExit = (int tid) {
				++fullHistoryResets;
				task.history.reset(Watermark.init);
				return false;
			};
			unsubscribeTaskHistorySubscribers = &hub.unsubscribeAll;
			emitTaskReload = (int tid) { ++reloads; };
		}
		task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1),
			ProcessState.Dead);
		runner.resumeTask(1).ignoreResult();
		drainNextTicks();
		auto session = runner.sessionForTask(1);
		assert(session !is null && session.alive);
		auto generation = task.history.generation;
		task.undoStopInProgress = true;
		enum failure = "independently settled child failure";
		if (settledFailure)
		{
			task.resultText = failure;
			lifecycle.applyTransition(1, [TaskStatus.alive], TaskStatus.failed,
				TaskNotificationChange.preserve);
			assert(!task.lastTurnFailed);
		}

		bool stopped;
		runner.requestDead(1, null, EndMode.cancelTurn)
			.then(() { stopped = true; }, (Exception e) { assert(false, e.msg); })
			.ignoreResult();
		drainNextTicks();
		assert(!stopped);
		if (auto claude = cast(DeferredExitTestSession) session)
		{
			assert(claude.inputClosed);
			claude.exit(0);
		}
		else
		{
			assert(session.inputClosed, "undo must end the Codex route");
			(cast(UnattachedExitTestCodexAgent) agent).confirmedExit(0);
		}
		drainNextTicksAndDueTimers();

		assert(stopped && runner.sessionForTask(1) is null,
			"The runner must handle the session exit and settle the stop");
		assert(reloads == 0 && fullHistoryResets == 0,
			"Undo owns the post-stop history reload");
		if (agent.driver == AgentDriver.claude)
		{
			assert(watermarkOnlyResets == 0 && task.history.generation == generation);
			hub.sendToSubscribed(1, Data("subscription probe"));
			assert(ws.sent.length == 1, "The old subscription must survive until undo finalization");
		}
		else
		{
			assert(watermarkOnlyResets == 0 && task.history.generation == generation,
				"Codex busy undo must preserve history until the revert settles");
			if (settledFailure)
			{
				assert(exitCodes == [0] && !task.lastTurnFailed);
				assert(task.status == TaskStatus.failed && task.applyCodexUndoStopStatus !is null);
				task.history.noteLiveNativeTurn("turn-before-revert");
				rejectBusyCodexRevertForTest(task);
				assert(task.history.generation == generation + 1);
				assert(task.history.liveNativeTurnIds.length == 0);
				assert(task.status == TaskStatus.failed && task.resultText == failure);
				assert(persistedStatus == "failed" && persistedResult == failure);
			}
		}
	}

	exercise(new DeferredExitTestAgent);
	exercise(new UnattachedExitTestCodexAgent);
	exercise(new UnattachedExitTestCodexAgent, true);
}

unittest
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;
	import std.exception : collectException;
	import std.file : write;

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-unsandboxed-verdict",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  chat: {model_class: large}\n"
				~ "  worker: {model_class: large}\n"
				~ "user_entry_points:\n"
				~ "  chat: {description: Chat, prompt_template: prompts/blank.md}\n");
			auto types = catalog.getTaskTypesForProject(fixture.linkedCheckout);
			auto agent = new LinkedWorktreeSandboxTestAgent();
			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].agentName = "claude";
			tasks[1].taskType = "worker";
			auto workspace = unrestrictedLaunchTestSandbox();
			workspace.unsandboxed_command_execution = SetInfo!string(`{{ "maybe" }}`);
			auto invalid = gitMetadataTestRunner(&tasks, catalog, fixture,
				workspace, "", fixture.linkedCheckout);
			auto error = collectException(invalid.prepareTaskSessionLaunch(1, agent,
				types.byName("worker")));
			assert(error && error.msg.canFind("workspaces['local'].sandbox"));
			assert(!exists(buildPath(fixture.root, "shared-tmp")));
			assert(!exists(buildPath(fixture.root, "tasks", "task")));
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.no);

			auto operation = invalid.prepareOperationSessionLaunch(1, agent, types.byName("worker"));
			assert(operation.processLaunch.nativeHistoryProfile.root.length > 0);
			assert(operation.processLaunch.workDir == fixture.linkedCheckout);
			assert(!operation.sessionConfig.includeTools.canFind("UnsandboxedCommand"));
			assert(tasks[1].launch.nativeHistoryProfile.root.length == 0);
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.no);
			launchSandbox.cleanup(operation.processLaunch.sandbox);

			auto defaultRunner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout);
			auto worker = defaultRunner.prepareTaskSessionLaunch(1, agent, types.byName("worker"));
			assert(!worker.sessionConfig.includeTools.canFind("UnsandboxedCommand"));
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.no);

			tasks[1].taskType = "chat";
			auto chat = defaultRunner.prepareTaskSessionLaunch(1, agent, types.byName("chat"));
			assert(!chat.sessionConfig.includeTools.canFind("UnsandboxedCommand"));
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.no);

			tasks[1].taskType = "worker";
			auto fakeBwrap = buildPath(fixture.root, "bwrap");
			write(fakeBwrap, "");
			auto bwrapCandidates = Nullable!(string[])([fakeBwrap]);
			workspace.isolate_processes = SetInfo!bool(true);
			workspace.unsandboxed_command_execution = SetInfo!string("ask");
			auto overrideRunner = gitMetadataTestRunner(&tasks, catalog, fixture,
				workspace, "", fixture.linkedCheckout, bwrapCandidates: bwrapCandidates);
			auto optedIn = overrideRunner.prepareTaskSessionLaunch(1, agent, types.byName("worker"));
			assert(optedIn.sessionConfig.includeTools.canFind("UnsandboxedCommand"));
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.ask);

			workspace.isolate_filesystem = SetInfo!bool(true);
			workspace.allow_privileged_task_overrides = SetInfo!bool(true);
			workspace.unsandboxed_command_execution = SetInfo!string("yes");
			auto trustedRunner = gitMetadataTestRunner(&tasks, catalog, fixture,
				workspace, "", fixture.linkedCheckout, bwrapCandidates: bwrapCandidates);
			auto trusted = trustedRunner.prepareTaskSessionLaunch(1, agent, types.byName("worker"));
			launchSandbox.cleanup(trusted.processLaunch.sandbox);
			assert(trusted.sessionConfig.includeTools.canFind("UnsandboxedCommand"));
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.yes);

			tasks[1].overrides.isolate_filesystem = false;
			tasks[1].overrides.isolate_processes = false;
			auto unrestricted = trustedRunner.prepareTaskSessionLaunch(1, agent, types.byName("worker"));
			assert(!unrestricted.sessionConfig.includeTools.canFind("UnsandboxedCommand"));
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.no);
		});
}

@("Recovery observer surfaces an exception from its rejection handler")
unittest
{
	import std.exception : collectException;

	auto task = TaskData(1, "local", "/tmp/cydo-recovery-observer");
	task.status = TaskStatus.active;
	auto failure = new Exception("failed to persist recovery transition");
	auto runner = new TaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) {
			assert(tid == 1);
			return &task;
		},
		publishTaskSnapshot: (int tid) {},
		transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to,
			TaskNotificationChange change) {
			assert(tid == 1 && to == TaskStatus.waiting);
			throw failure;
		},
	));
	task.processQueue = new TaskProcessQueue(delegate Promise!ProcessState(ProcessState state) {
		assert(state == ProcessState.Alive);
		return reject!(ProcessState, Exception)(new TaskWakeFailed(new Exception("resume rejected")));
	});
	runner.resumeActiveTask(1, true);
	assert(collectException(drainNextTicks()) is failure);
}

@("Runner installation and launch finalization exceptions escape")
unittest
{
	import ae.utils.statequeue : StateQueue;
	import std.exception : collectException;

	enum Site { activate, publish, publishAfterDead, finalizeAfterDead }
	auto gitEnv = testGitEnvironment();
	foreach (site; [Site.activate, Site.publish, Site.publishAfterDead, Site.finalizeAfterDead])
		withGitMetadataLaunchFixture(gitEnv, "cydo-installation-failure",
			(GitMetadataLaunchFixture fixture) {
				auto catalog = gitMetadataTaskCatalog(fixture,
					"task_types:\n  runner:\n    model_class: large\n");
				TaskData[int] tasks;
				tasks[1] = TaskData(1, "local", "");
				auto task = &tasks[1];
				task.taskType = "runner";
				task.agentName = "claude";
				// Installing a session activates a pending task, and only
				// publishes the others.
				auto initialStatus = site == Site.activate
					? TaskStatus.pending : TaskStatus.active;
				task.status = initialStatus;
				auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
					unrestrictedLaunchTestSandbox(), "", fixture.workspaceRoot);
				scope (exit) runner.cleanupTaskLaunch(task);

				auto agent = new DeferredExitTestAgent;
				auto failure = new Exception("unexpected launch transition exception");
				bool failsDuringFinalization = site == Site.finalizeAfterDead;
				if (failsDuringFinalization)
					agent.createFailure = "session creation failed";
				int terminalCalls, activateCalls, publishCalls, failedTransitions;
				with (runner.host_)
				{
					agentForTask = (int tid) => agent;
					shuttingDown = () => false;
					openToolCalls = (int tid) {};
					transitionTask = (int tid, TaskStatus from, TaskStatus to,
						TaskNotificationChange notification) {
						activateCalls++;
						throw failure;
					};
					publishTaskSnapshot = (int tid) {
						publishCalls++;
						if (site == Site.publish || site == Site.publishAfterDead)
							throw failure;
					};
					persistResultText = (int tid, string result) {
						assert(false, "Unexpected separate result write");
					};
					resetHistoryWatermarkOnly = (int tid) => false;
					unsubscribeTaskHistorySubscribers = (int tid) {};
					emitTaskReload = (int tid) {};
					transitionTaskFrom = (int tid, TaskStatus[] from, TaskStatus to,
						TaskNotificationChange notification) {
						assert(failsDuringFinalization && to == TaskStatus.failed);
						assert(task.resultText == agent.createFailure);
						failedTransitions++;
						throw failure;
					};
					appendTaskDiagnostic = (int tid, string subject, string body) {};

					recordChildTerminal = (int tid) {
						terminalCalls++;
						return true;
					};
				}

				auto transition = runner.makeProcessQueueSF(1);
				if (site == Site.publishAfterDead || failsDuringFinalization)
				{
					auto stopping = new Promise!ProcessState;
					task.processQueue = new TaskProcessQueue(
						(ProcessState goal) => goal == ProcessState.Dead
							? stopping : transition(goal), ProcessState.Alive);
					task.processQueue.requestDead().ignoreResult();
					drainNextTicks();
					runner.resumeTask(1).ignoreResult();
					drainNextTicks();
					assert(agent.sessions.length == 0);
					stopping.fulfill(ProcessState.Dead);
				}
				else
				{
					task.processQueue = new TaskProcessQueue(transition, ProcessState.Dead);
					runner.resumeTask(1).ignoreResult();
				}
				assert(collectException(drainNextTicks()) is failure);
				assert(activateCalls == (site == Site.activate ? 1 : 0));
				assert(publishCalls == (site == Site.publish || site == Site.publishAfterDead ? 1 : 0));
				assert(failedTransitions == (failsDuringFinalization ? 1 : 0));
				assert(task.status == initialStatus && terminalCalls == 0);
				if (failsDuringFinalization)
					assert(agent.sessions.length == 0 && runner.sessionForTask(1) is null);
				else
					assert(agent.sessions.length == 1 && runner.sessionForTask(1) is agent.sessions[0]);
			});
}

unittest
{
	import ae.utils.json : jsonParse;
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentConfig;

	alias Verdict = UnsandboxedCommandExecution;
	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto inherited = TaskTypeDef(name: "worker");
	config.sandbox.unsandboxed_command_execution = SetInfo!string("yes");
	auto overrides = jsonParse!TaskOverrides(`{"unsandboxed_command_execution":"ask"}`);
	auto tightened = resolveTaskSandboxPolicy(config, "claude", "", inherited, overrides, false);
	assert(tightened.verdict == Verdict.ask && !tightened.loosens);

	config.sandbox.unsandboxed_command_execution = SetInfo!string("ask");
	overrides.unsandboxed_command_execution = "yes";
	auto blocked = resolveTaskSandboxPolicy(config, "claude", "", inherited, overrides, false);
	assert(blocked.verdict == Verdict.ask && blocked.loosens);
	assert(blocked.loosenedFields == ["unsandboxed_command_execution"]);

	config.sandbox.unsandboxed_command_execution = SetInfo!string("no");
	config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	auto allowed = resolveTaskSandboxPolicy(config, "claude", "", inherited, overrides, false);
	assert(allowed.verdict == Verdict.yes && allowed.loosens);
}

unittest
{
	import ae.utils.json : jsonParse;
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentConfig;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto inherited = TaskTypeDef(name: "worker", read_only: true);
	auto overrides = jsonParse!TaskOverrides(`{"read_only":false}`);
	auto writable = resolveTaskSandboxPolicy(config, "claude", "", inherited, overrides, false);
	assert(!writable.readOnly && writable.loosens);
	assert(writable.loosenedFields == ["read_only"]);

	overrides = jsonParse!TaskOverrides(`{"isolate_environment":false}`);
	auto unisolated = resolveTaskSandboxPolicy(config, "claude", "", inherited, overrides, false);
	assert(unisolated.readOnly && unisolated.loosens);
	assert(unisolated.loosenedFields == ["isolate_environment"]);
}

unittest // Only launches that render developer prompts check the stored role template.
{
	import ae.utils.json : jsonParse;
	import configy.attributes : SetInfo;
	import std.file : mkdirRecurse, write;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-task-override-template-gate", (GitMetadataLaunchFixture fixture) {
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types:\n  worker: {model_class: large}\n");
		auto systemPrompts = buildPath(fixture.root, "defs", "system_prompts");
		mkdirRecurse(systemPrompts);
		write(buildPath(systemPrompts, "master.md"), "{{ role_prompt }}");
		auto type = catalog.getTaskTypesForProject(fixture.linkedCheckout).byName("worker");
		TaskData[int] tasks;
		tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
		auto td = &tasks[1];
		td.agentName = "claude";
		td.taskType = "worker";
		auto agent = new LinkedWorktreeSandboxTestAgent();
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture, unrestrictedLaunchTestSandbox(),
			"", fixture.linkedCheckout);
		auto config = runner.host_.currentConfig();

		td.overrides.system_prompt_template = "Role override";
		runner.host_.agentForTask = (int tid) => agent;
		runner.host_.shuttingDown = () => false;
		import std.exception : collectException;
		auto refusal = collectException!PrivilegedTaskOverrideRefusal(runner.preflightRetryableTaskLaunch(1));
		assert(refusal && refusal.msg.canFind("System prompt template")
			&& refusal.msg.canFind("sandbox.allow_privileged_task_overrides"));
		assert(td.status == TaskStatus.pending && td.overrides.system_prompt_template.get == "Role override");

		auto operation = runner.prepareOperationSessionLaunch(1, agent, type);
		assert(operation.sessionConfig.appendSystemPrompt is null);
		launchSandbox.cleanup(operation.processLaunch.sandbox);

		config.workspaces[0].sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		auto launch = runner.prepareTaskSessionLaunch(1, agent, type);
		assert(launch.sessionConfig.appendSystemPrompt.canFind("Role override"));
		launchSandbox.cleanup(launch.processLaunch.sandbox);
		td.launch = ProcessLaunch.init;

		td.firstSubmissionAccepted = true;
		td.agentSessionId = "previous-session";
		td.overrides = jsonParse!TaskOverrides(`{"prompt_template":"First message override"}`);
		config.workspaces[0].sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
		auto resumed = runner.prepareTaskSessionLaunch(1, agent, type);
		scope (exit) launchSandbox.cleanup(resumed.processLaunch.sandbox);
		assert(td.overrides.prompt_template.get == "First message override");
	});
}

unittest
{
	import configy.attributes : SetInfo;
	import std.exception : collectException;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-task-override-isolation", (GitMetadataLaunchFixture fixture) {
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types:\n  worker: {model_class: large}\n");
		auto type = catalog.getTaskTypesForProject(fixture.linkedCheckout).byName("worker");
		TaskData[int] tasks;
		tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
		tasks[1].agentName = "claude";
		tasks[1].taskType = "worker";
		auto agent = new LinkedWorktreeSandboxTestAgent();
		auto sandbox = unrestrictedLaunchTestSandbox();
		sandbox.isolate_environment = SetInfo!bool(true);
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture, sandbox, "",
			fixture.linkedCheckout);
		auto baseline = runner.prepareTaskSessionLaunch(1, agent, type);
		assert(baseline.processLaunch.sandbox.isolate_environment);
		launchSandbox.cleanup(baseline.processLaunch.sandbox);
		tasks[1].launch = ProcessLaunch.init;

		tasks[1].agentSessionId = "previous-session";
		tasks[1].overrides.isolate_environment = false;
		auto failure = collectException(runner.prepareTaskSessionLaunch(1, agent, type));
		assert(failure && failure.msg == "Environment isolation requires "
			~ "sandbox.allow_privileged_task_overrides for agent 'claude' / workspace 'local'. "
			~ "Reset the override or enable the setting.");
		assert(!tasks[1].overrides.isolate_environment.get);

		auto operation = runner.prepareOperationSessionLaunch(1, agent, type);
		assert(!operation.processLaunch.sandbox.isolate_environment);
		launchSandbox.cleanup(operation.processLaunch.sandbox);

		sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		runner = gitMetadataTestRunner(&tasks, catalog, fixture, sandbox, "", fixture.linkedCheckout);
		auto launched = runner.prepareTaskSessionLaunch(1, agent, type);
		assert(!launched.processLaunch.sandbox.isolate_environment);
		auto context = runner.taskNativeHistoryContext(&tasks[1]);
		auto history = resolveNativeHistoryContext(*runner.host_.currentConfig(), agent, context, runner.host_.currentAgentScopeHost(), runner.host_.runtimeBase);
		assert(!history.sandbox.isolate_environment);
		assert(history.profile == launched.processLaunch.nativeHistoryProfile);
	});
}

unittest
{
	import configy.attributes : SetInfo;
	import std.exception : collectException;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-task-override-shared-worktree", (GitMetadataLaunchFixture fixture) {
		auto checkout = buildPath(fixture.workspaceRoot, "managed");
		assert(execute(["git", "-C", fixture.primaryRepo, "worktree", "add", "--detach",
			checkout]).status == 0);
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types:\n  reader: {read_only: true}\n  writer: {}\n");
		auto types = catalog.getTaskTypesForProject(fixture.linkedCheckout);
		TaskData[int] tasks;
		tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
		tasks[1].agentName = "claude";
		tasks[1].taskType = "reader";
		auto sandbox = unrestrictedLaunchTestSandbox();
		sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture, sandbox, checkout, checkout);
		auto agent = new LinkedWorktreeSandboxTestAgent();
		tasks[1].overrides.read_only = false;
		tasks[1].worktreeTid = 2;
		auto failure = collectException(runner.prepareTaskSessionLaunch(1, agent, types.byName("reader")));
		assert(failure && failure.msg.canFind("shared worktree"));
		auto operationFailure = collectException(
			runner.prepareOperationSessionLaunch(1, agent, types.byName("reader")));
		assert(operationFailure && operationFailure.msg == failure.msg);

		tasks[1].worktreeTid = 1;
		auto owned = runner.prepareTaskSessionLaunch(1, agent, types.byName("reader"));
		assert(owned.processLaunch.sandbox.paths.exact(checkout).get.effectiveMode == PathMode.rw);
		auto forkFailure = collectException(runner.forkDestinationReadOnly(&tasks[1]));
		assert(forkFailure && forkFailure.msg == failure.msg);

		tasks[1].worktreeTid = 0;
		auto absent = runner.prepareTaskSessionLaunch(1, agent, types.byName("reader"));
		assert(absent.processLaunch.sandbox.paths.exact(fixture.linkedCheckout).get.effectiveMode == PathMode.rw);

		tasks[1].taskType = "writer";
		tasks[1].overrides.read_only = true;
		tasks[1].worktreeTid = 2;
		auto tightened = runner.prepareTaskSessionLaunch(1, agent, types.byName("writer"));
		assert(tightened.processLaunch.sandbox.paths.exact(checkout).get.effectiveMode == PathMode.ro);
		tasks[1].worktreeTid = 1;
		auto ownedTightened = runner.prepareTaskSessionLaunch(1, agent, types.byName("writer"));
		assert(ownedTightened.processLaunch.sandbox.paths.exact(checkout).get.effectiveMode == PathMode.rw);
	});
}

unittest
{
	import cydo.runtime.config : ModelSpecFields;
	import std.exception : collectException;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-task-override-model", (GitMetadataLaunchFixture fixture) {
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types:\n  worker: {model_class: '{{ workspace }}'}\n");
		TaskData[int] tasks;
		tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
		auto td = &tasks[1];
		td.agentName = "claude";
		td.taskType = "worker";
		auto agent = new LinkedWorktreeSandboxTestAgent();
		agent.setModelAliases([
			"local": ModelSpec(ModelSpecFields("inherited-model")),
			"custom": ModelSpec(ModelSpecFields("selected-model", "high")),
		]);
		auto sandbox = unrestrictedLaunchTestSandbox();
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture, sandbox, "",
			fixture.linkedCheckout, agentForTask: (int) => agent);
		assert(runner.resolveTaskModel(td).model == "inherited-model");

		td.overrides.model_class = "custom";
		assert(runner.resolveTaskModel(td) == ModelSpec(ModelSpecFields("selected-model", "high")));
		td.overrides.effort = "low";
		assert(runner.resolveTaskModel(td) == ModelSpec(ModelSpecFields("selected-model", "low")));

		td.taskType = "removed-type";
		td.overrides.allow_native_subagents = true;
		auto config = runner.host_.currentConfig();
		size_t configLookups;
		runner.host_.currentConfig = () {
			configLookups++;
			return config;
		};
		auto operation = runner.prepareOperationSessionLaunch(1, agent, null);
		scope (exit) launchSandbox.cleanup(operation.processLaunch.sandbox);
		assert(configLookups == 1);
		assert(operation.sessionConfig.model == "selected-model");
		assert(operation.sessionConfig.effort == "low");
		assert(operation.sessionConfig.allowNativeSubagents);
		td.taskType = "worker";

		auto copilot = new CopilotAgent;
		td.agentName = "copilot";
		auto copilotRunner = gitMetadataTestRunner(&tasks, catalog, fixture, sandbox, "",
			fixture.linkedCheckout, driver: AgentDriver.copilot, agentForTask: (int) => copilot);
		auto type = catalog.getTaskTypesForProject(fixture.linkedCheckout).byName("worker");
		auto failure = collectException(copilotRunner.prepareTaskSessionLaunch(1, copilot, type));
		assert(failure && failure.msg.canFind("copilot") && failure.msg.canFind("does not support model effort"));
	});
}

unittest // A historical task's usage profile is cached even if its workspace disappears.
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-usage-profile-cache", (GitMetadataLaunchFixture fixture) {
		auto catalog = gitMetadataTaskCatalog(fixture, "task_types: {worker: {}}");
		TaskData[int] tasks;
		tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
		tasks[1].agentName = "claude";
		tasks[1].taskType = "worker";
		auto agent = new LinkedWorktreeSandboxTestAgent;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout);
		auto config = runner.host_.currentConfig();
		runner.host_.usageProfileForSession = (int tid) => string.init;
		runner.host_.tryAgentForTask = (int tid) => agent;
		size_t lookups;
		runner.host_.currentConfig = () {
			lookups++;
			return config;
		};
		auto profile = runner.usageProfileForTask(1);
		assert(profile == buildPath(fixture.root, "claude-profile") && lookups == 1);

		config.workspaces = [];
		assert(runner.usageProfileForTask(1) == profile && lookups == 1);

		runner.invalidateUsageProfiles();
		assert(runner.usageProfileForTask(1) is null && lookups == 2);
		assert(runner.usageProfileForTask(1) is null && lookups == 2);
	});
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.workflow.tasks.subtask_delivery : SubtaskResultDelivery, SubtaskResultDeliveryHost;

	TaskData task = TaskData(1, "local", "/tmp");
	task.status = TaskStatus.active;
	int nudges;
	void delegate() nudgeTick;
	SubtaskResultDelivery delivery;
	auto runner = new TaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => &task,
		shuttingDown: () => false,
		hasLiveBatchOwner: (int tid) => false,
		pump: (int tid) => false,
		publishTaskSnapshot: (int tid) {},
		sendSystemRestartNudge: (int tid, AgentSession target, TurnClaim claim, bool retry) {
			++nudges;
			return delivery.sendSystemRestartNudge(tid, target, claim, retry);
		},
	));
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Dead);

	Exception rejected;
	void expectRejection(Promise!void wake)
	{
		rejected = null;
		wake.then(() { assert(false, "wake unexpectedly succeeded"); },
			(Exception e) { rejected = e; }).ignoreResult();
	}
	expectRejection(runner.resumeTask(1));
	runner.requestDead(1).ignoreResult();
	drainNextTicks();
	assert(cast(SessionSubmissionCancelled) rejected);

	runner.resumeActiveTask(1, true);
	runner.requestDead(1).ignoreResult();
	drainNextTicks();
	assert(nudges == 0 && task.status == TaskStatus.active && task.turns.quiescent);

	runner.forkSourceOperations_[1] = null;
	expectRejection(runner.resumeTask(1));
	drainNextTicks();
	assert(cast(TaskWakeFailed) rejected && task.status == TaskStatus.active);
	runner.forkSourceOperations_.remove(1);

	auto session = new YieldGateTestSession;
	runner.sessions_[1] = session;
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Alive);
	AgentSession bound;
	runner.wakeSession(1, (AgentSession target) {
		bound = target;
		return resolve();
	}).ignoreResult();
	drainNextTicks();
	assert(bound is session);

	expectRejection(runner.wakeSession(1, delegate Promise!void(AgentSession target) {
		throw new Exception("grant failed");
	}));
	drainNextTicks();
	assert(rejected !is null && rejected.msg == "grant failed");
	runner.wakeSession(1, (AgentSession target) {
		assert(target is session);
		return resolve();
	}).ignoreResult();
	drainNextTicks();
	assert(!task.processQueue.alivePending && !task.processQueue.deadPending);

	delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		getTask: (int tid) => &task,
		taskAlive: &runner.taskAlive,
		canWrite: &runner.canWrite,
		onNextTick: (void delegate() callback) { nudgeTick = callback; },
		sendKnownSystemMessage: (int, AgentSession, TurnClaim, KnownSystemMessageKind, string) {
			assert(0, "A nudge must skip a session that started ending before its write");
			return resolve(SubmissionOutcome());
		},
	));
	runner.resumeActiveTask(1, true);
	drainNextTicks();
	assert(nudges == 1 && nudgeTick !is null && task.turns.busy && !task.turns.turnOpen);

	task.ending = true;
	nudgeTick();
	drainNextTicks();
	assert(task.turns.quiescent && task.status == TaskStatus.active);
}

version (unittest) package(cydo) void withShutdownTestSession(
	void delegate(TaskSessionRunner) test)
{
	auto gitEnv = testGitEnvironment();
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-app-shutdown", "claude", "CYDO_CLAUDE_BIN",
		new ClaudeCodeAgent, false, (runner, tasks, lifecycle) {
			test(runner);
			assert(*lifecycle == ["open", "close"]);
		}, shuttingDown: true);
}

version (unittest) private final class MemoryExitFixture
{
	import cydo.runtime.config.memory : MemorySize;
	import cydo.runtime.launch.types : AgentMemoryScope;

	TaskData[int] tasks;
	TaskSessionRunner runner;
	DeferredExitTestAgent agent;
	bool shuttingDown;
	bool pendingQuestion;
	MemoryKillNotice[] nudges;
	string[] terminalResults;
	string[] diagnostics;

	this(string root, TaskStatus status, string nativeId = "existing-session")
	{
		auto fixture = GitMetadataLaunchFixture(root: root, workspaceRoot: root);
		auto catalog = gitMetadataTaskCatalog(fixture, "task_types:\n  runner:\n    model_class: large\n");
		agent = new DeferredExitTestAgent;
		runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", root);
		with (runner.host_)
		{
			agentForTask = (int tid) => agent;
			tryAgentForTask = agentForTask;
			shuttingDown = () => this.shuttingDown;
			publishTaskSnapshot = (int tid) {};
			broadcastTask = (int tid, TranslatedEvent event) {};
			hasLiveBatchOwner = (int tid) => true;
			hasRestoredWork = (int tid) => false;
			hasPendingChildQuestion = (int tid) => pendingQuestion;
			sendPendingChildAnswerReminder = (int tid, AgentSession target) => false;
			pump = (int tid) => false;
			unparkMailbox = (int tid) {};
			touchAndPersistLastActive = (int tid) {};
			ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
			finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
			ingestTranscriptRows = (int tid, const(string)[] rows) {};
			stopJsonlWatch = (int tid) {};
			failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {
				if (!plannedContinuation)
					pendingQuestion = false;
			};
			failPendingPermissionPromptOnExit = (int tid) {};
			cancelExitBackgroundWork = (int tid) {};
			resetHistoryWatermarkAfterExit = (int tid) => false;
			resetHistoryWatermarkOnly = (int tid) => false;
			unsubscribeTaskHistorySubscribers = (int tid) {};
			persistResultText = (int tid, string result) {};
			transitionTask = (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange change) {
				assert(tasks[tid].status == from);
				tasks[tid].status = to;
			};
			transitionTaskFrom = (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange change) {
				import std.algorithm : canFind;
				assert(from.canFind(tasks[tid].status));
				tasks[tid].status = to;
			};
			recordChildTerminal = (int tid) {
				terminalResults ~= tasks[tid].resultText;
				return true;
			};
			appendTaskDiagnostic = (int tid, string subject, string body) {
				diagnostics ~= subject ~ "\n" ~ body;
			};
			emitTaskReload = (int tid) {};
			sendMemoryKillResume = (int tid, AgentSession target, TurnClaim claim, MemoryKillNotice notice) {
				assert(target is runner.sessionForTask(tid));
				nudges ~= notice;
				tasks[tid].turns.accept(claim);
				return resolve(SubmissionOutcome());
			};
		}
		addTask(1, status, nativeId);
	}

	void addTask(int tid, TaskStatus status, string nativeId = "existing-session")
	{
		tasks[tid] = TaskData(tid, "local", "");
		auto task = &tasks[tid];
		task.taskType = "runner";
		task.agentName = "claude";
		task.agentSessionId = nativeId;
		task.status = status;
		task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Dead);
		runner.resumeTask(tid).ignoreResult();
		drainNextTicks();
		assert(runner.sessionForTask(tid) !is null);
	}

	@property TaskData* task() { return 1 in tasks; }

	void exit(bool attributed = true, int tid = 1, bool nativeSessionConfirmed = true)
	{
		auto task = &tasks[tid];
		auto session = cast(DeferredExitTestSession) runner.sessionForTask(tid);
		assert(session !is null);
		session.nativeSessionResumableAtExit = nativeSessionConfirmed;
		if (attributed)
		{
			AgentMemoryScope memoryScope;
			memoryScope.limits.max = MemorySize.fromString("1G");
			task.launch.sandbox.memoryScope = memoryScope;
			session.memoryKillAtExit = MemoryKill(MemoryKiller.kernelTaskLimit, 1);
		}
		session.exit(-9);
		drainNextTicks();
	}
}

@("An eager native ID binds live history and is persisted only after confirmation")
unittest
{
	auto scratch = TestDir("provisional-native");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "");
	auto session = fixture.agent.sessions[0];
	enum nativeId = "provisional-native-id";
	string[] persisted;
	fixture.runner.host_.startJsonlWatch = (int tid) {};
	fixture.runner.host_.setAgentSessionId = (int tid, string id) { persisted ~= id; };

	session.nativeSessionStarted(nativeId);
	assert(fixture.task.agentSessionId.length == 0 && persisted.length == 0);
	assert(fixture.runner.historyOwner(1) == HistoryOwner.bound);
	assert(fixture.runner.resolveTaskHistory(1).requireUnavailable().sessionId == nativeId);

	session.nativeSessionResumableAtExit = true;
	session.emit(TranslatedEvent(`{"type":"session/init"}`, null));
	assert(fixture.task.agentSessionId == nativeId && persisted == [nativeId]);
	session.emit(TranslatedEvent(`{"type":"session/init"}`, null));
	assert(persisted == [nativeId]);
}

@("An active task resumes for its first three memory kills and reports failure to its parent on the fourth")
unittest
{
	import std.algorithm : canFind;
	auto scratch = TestDir("memory-exit");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	fixture.pendingQuestion = true;
	foreach (attempt; 1 .. 4)
	{
		fixture.exit();
		assert(fixture.task.status == TaskStatus.active);
		assert(fixture.agent.sessions.length == attempt + 1);
		assert(fixture.task.memoryKillResumes == attempt);
		assert(fixture.nudges.length == attempt);
		assert(fixture.nudges[$ - 1] == MemoryKillNotice(MemoryKill(MemoryKiller.kernelTaskLimit, 1), "1G", attempt));
		assert(fixture.pendingQuestion && fixture.terminalResults.length == 0);
	}
	fixture.exit();
	assert(fixture.task.status == TaskStatus.failed && fixture.agent.sessions.length == 4);
	assert(fixture.nudges.length == 3 && !fixture.pendingQuestion);
	auto error = fixture.task.error;
	assert(error.canFind("kernel OOM killer") && error.canFind("automatic resume limit of 3 reached"), error);
	assert(fixture.terminalResults == [error] && fixture.task.resultText == error);
	assert(fixture.diagnostics == ["Agent killed for memory\n" ~ error]);
}

@("A confirmed idle task can recover from startup errors caused by memory kills during resume")
unittest
{
	import std.algorithm : canFind;
	auto scratch = TestDir("memory-exit");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.alive);
	fixture.exit();
	foreach (attempt; 2 .. 4)
	{
		fixture.agent.sessions[$ - 1].failureAtExit = "Resume handshake disconnected";
		fixture.exit(nativeSessionConfirmed: false);
		assert(fixture.task.status == TaskStatus.alive && fixture.task.memoryKillResumes == attempt);
		assert(fixture.agent.sessions.length == attempt + 1 && fixture.nudges.length == 0);
		assert(fixture.agent.resumeId == fixture.task.agentSessionId);
		assert(fixture.terminalResults.length == 0 && fixture.diagnostics.length == attempt);
		assert(fixture.diagnostics[$ - 1].canFind("resumed automatically (" ~ attempt.to!string ~ " of 3)"));
	}

	fixture.agent.sessions[$ - 1].failureAtExit = "Resume handshake disconnected";
	fixture.exit(nativeSessionConfirmed: false);
	assert(fixture.task.status == TaskStatus.failed && fixture.task.memoryKillResumes == 3);
	assert(fixture.agent.sessions.length == 4 && fixture.nudges.length == 0);
	assert(fixture.task.error.canFind("kernel OOM killer") && fixture.task.error.canFind("automatic resume limit of 3 reached"));
	assert(fixture.terminalResults == [fixture.task.error] && fixture.diagnostics.length == 4);
	assert(fixture.diagnostics[$ - 1] == "Agent killed for memory\n" ~ fixture.task.error);
}

@("Replacing a memory-killed session retries parked delivery in normal turn order")
unittest
{
	import cydo.domain.storage.persistence : PersistedBatch, QuestionRecord;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.mcp.payloads : TaskResult;
	import cydo.workflow.tools.backend : WorkflowToolsHost;

	import std.algorithm : canFind;

	foreach (mode; ["unparked", "parked", "replacement refuses", "active turn"])
	{
		auto scratch = TestDir("memory-exit");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.waiting);
		auto runner = fixture.runner;
		auto original = runner.sessionForTask(1);
		fixture.tasks[2] = TaskData(2, "local", "");
		fixture.tasks[2].status = TaskStatus.completed;
		enum report = "queued child report";
		string[] attempts;
		string[] refusals;
		bool delivered;
		auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: (int tid) => tid in fixture.tasks,
			loadTaskDeps: () => [PersistedBatch(1, 1, [2], [toJson(TaskResult(summary: report))])],
			loadQuestions: () => cast(QuestionRecord[]) null,
			shuttingDown: () => false,
			wakeSession: (int tid, TaskWakeWrite write) => runner.wakeSession(tid, write),
			broadcastTaskUpdate: (int tid) {},
			appendAndBroadcastRecoveryDeliveryDiagnostic: (int tid, string subject, string error) {
				assert(tid == 1);
				refusals ~= error;
			},
			broadcastFocusHint: (int from, int to) {},
			persistRemoveTaskBatch: (ulong batchId) { assert(batchId == 1); },
			systemKeyword: () => "SYSTEM",
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
				string[string] vars, string bodyVar) => "{}",
			sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim,
				const(ContentBlock)[] blocks, string meta, string nonce, void delegate(TaskData*) commit) {
				assert(tid == 1 && target is runner.sessionForTask(tid));
				assert(blocks.length == 1 && nonce == "batch:1" && blocks[0].text.canFind(report));
				auto isOriginal = target is original;
				auto label = isOriginal ? "original" : "replacement";
				attempts ~= label;
				if (isOriginal || mode == "replacement refuses")
					return resolve(SubmissionOutcome(new Exception(label ~ " refused")));
				delivered = true;
				commit(fixture.task);
				fixture.task.turns.accept(claim);
				return resolve(SubmissionOutcome());
			},
		));
		backend.rebuildWaits();
		runner.host_.hasRestoredWork = &backend.hasRestoredWork;
		runner.host_.pump = &backend.pump;
		runner.host_.unparkMailbox = &backend.unparkMailbox;
		if (mode != "unparked")
		{
			assert(backend.pump(1));
			drainNextTicks();
			assert(attempts == ["original"] && refusals == ["original refused"]);
			assert(!backend.pump(1), "Original refusal must park the mailbox");
		}
		assert(backend.hasRestoredWork(1) && !delivered);

		if (mode == "active turn")
		{
			auto userClaim = runner.claimTurn(1, TurnPurpose.mainWork);
			runner.wakeSession(1, (AgentSession target) {
				assert(target is original);
				fixture.task.turns.accept(userClaim);
				return resolve();
			}).ignoreResult();
			drainNextTicks();
			fixture.agent.sessions[0].emit(TranslatedEvent(`{"type":"turn/working"}`, null));
			assert(fixture.task.status == TaskStatus.active && fixture.task.turns.busy);
		}

		fixture.exit();
		assert(fixture.task.memoryKillResumes == 1 && fixture.agent.sessions.length == 2);
		if (mode == "active turn")
		{
			assert(fixture.nudges.length == 1 && fixture.task.turns.busy);
			assert(attempts == ["original"] && !delivered);
			runner.host_.startJsonlWatch = (int tid) {};
			runner.host_.broadcastHistoryOperations = (int tid) {};
			fixture.agent.sessions[1].emit(TranslatedEvent(`{"type":"turn/result","result":"Recovered"}`, null));
			drainNextTicks();
		}
		else
			assert(fixture.nudges.length == 0 && fixture.diagnostics.length == 1);
		assert(attempts == (mode == "unparked" ? ["replacement"] : ["original", "replacement"]));
		if (mode == "replacement refuses")
		{
			assert(!delivered && backend.hasRestoredWork(1));
			assert(refusals == ["original refused", "replacement refused"]);
			assert(!backend.pump(1), "Replacement refusal must park the mailbox again");
		}
		else
			assert(delivered && !backend.hasRestoredWork(1));
	}
}

@("A failed wake after a memory kill does not report a successful relaunch")
unittest
{
	import std.algorithm : canFind;
	auto scratch = TestDir("memory-exit");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.alive);
	fixture.agent.createFailure = "replacement launch failed";
	fixture.exit();
	assert(fixture.task.status == TaskStatus.failed && fixture.agent.sessions.length == 1);
	assert(fixture.terminalResults == ["replacement launch failed"]);
	assert(fixture.diagnostics.length == 1);
	assert(fixture.diagnostics[0].canFind("Failed to resume session"));
	assert(!fixture.diagnostics[0].canFind("resumed automatically"));
}

@("Memory evidence preserves existing outcomes on requested, startup, and settled exits")
unittest
{
	foreach (mode; ["killed", "requested", "undo", "shutdown", "startup", "completed", "failed"])
	{
		auto initial = mode == "completed" ? TaskStatus.completed
			: mode == "failed" ? TaskStatus.failed : TaskStatus.active;
		auto scratch = TestDir("memory-exit");
		auto nativeId = mode == "startup" ? "" : "existing-session";
		auto ordinary = new MemoryExitFixture(scratch.sub("ordinary"), initial, nativeId);
		auto attributed = new MemoryExitFixture(scratch.sub("attributed"), initial, nativeId);
		foreach (fixture; [ordinary, attributed])
		{
			fixture.task.sessionKilled = mode == "killed";
			fixture.task.exitRequested = mode == "requested";
			fixture.task.undoStopInProgress = mode == "undo";
			fixture.shuttingDown = mode == "shutdown";
			if (mode == "startup")
				fixture.agent.sessions[0].failureAtExit = "Agent could not start";
			fixture.exit(fixture is attributed, nativeSessionConfirmed: mode != "startup");
			assert(fixture.agent.sessions.length == 1 && fixture.nudges.length == 0, mode);
			assert(fixture.task.memoryKillResumes == 0, mode);
		}
		assert(attributed.task.status == ordinary.task.status, mode);
		assert(attributed.task.error == ordinary.task.error, mode);
		assert(attributed.task.resultText == ordinary.task.resultText, mode);
		assert(attributed.terminalResults == ordinary.terminalResults, mode);
		assert(attributed.diagnostics == ordinary.diagnostics, mode);
	}
}

@("An exit without memory evidence retains the unexpected-exit failure")
unittest
{
	auto scratch = TestDir("memory-exit");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	fixture.exit(false);
	assert(fixture.task.status == TaskStatus.failed);
	assert(fixture.terminalResults == ["Process exited unexpectedly"]);
	assert(fixture.task.error == "Process exited unexpectedly" && fixture.nudges.length == 0);
}


@("An attributed exit before native init fails without spending a memory recovery attempt")
unittest
{
	foreach (nativeId; ["", "provisional-native-id"])
	{
		auto scratch = TestDir("memory-exit");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "");
		fixture.task.agentSessionId = nativeId;
		fixture.exit(nativeSessionConfirmed: nativeId.length == 0);
		assert(fixture.task.status == TaskStatus.failed && fixture.task.memoryKillResumes == 0);
		assert(fixture.agent.sessions.length == 1 && fixture.nudges.length == 0);
		assert(fixture.terminalResults == ["Process exited unexpectedly"]);
	}
}

@("Two tasks consume independent memory recovery budgets")
unittest
{
	auto scratch = TestDir("memory-exit");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	fixture.addTask(2, TaskStatus.active);

	fixture.exit();
	fixture.exit();
	fixture.exit(tid: 2);
	assert(fixture.tasks[1].memoryKillResumes == 2 && fixture.tasks[2].memoryKillResumes == 1);
	assert(fixture.nudges[0].attempt == 1 && fixture.nudges[1].attempt == 2
		&& fixture.nudges[2].attempt == 1);
	assert(fixture.tasks[1].status == TaskStatus.active && fixture.tasks[2].status == TaskStatus.active);
	assert(fixture.terminalResults.length == 0);
}
