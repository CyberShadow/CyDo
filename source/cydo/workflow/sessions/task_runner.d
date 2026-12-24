module cydo.workflow.sessions.task_runner;

import std.traits : FieldNameTuple;
version (unittest) import cydo.foundation.platform.process : ProcessSpec;
version (unittest) import cydo.runtime.launch.sandbox_renderer : childEnvironmentForTest,
	commandPrefixForTest;
version (unittest) import cydo.runtime.launch.types : LaunchIsolation, LinuxLaunchRecipe, testLaunch, testLaunchVariant;
import cydo.workflow.workspace.project_repos : ProjectRepoResolution, probeProjectRepo;
import cydo.workflow.worktree_lock : AdmissionOrigin, LockTaskState, WorktreeLock,
	WorktreeLockHost, WorktreeLockObserver, lockKey, writesWorktree;
version (unittest) import cydo.workflow.worktree_lock : UnpublishedCatalog;
version (unittest) import cydo.domain.tasks.model : ConditionWaitState;
import cydo.agent.session : ToolAdmissionRequest, ToolAdmissionSession;
version (unittest) import cydo.agent.session : ToolAdmission, ToolAdmissionCancellation;
version (unittest) import cydo.workflow.sessions.condition_waits : ConditionWaitsHost;
version (unittest) import std.typecons : nullable;
import cydo.protocol : ItemResultEvent;
import core.time : MonoTime;

import cydo.domain.tasks.model : CatalogObserver, HistoryLeaseKind, OwnHistoryLease, TaskTable, TurnLedger;
import cydo.domain.tasks.history_operations : HistoryOperation, NativeSessionState;
import cydo.foundation.platform.process : EnvironmentEntry;

version (unittest) import cydo.agent.resolver : resolveTaskAgentName, testTaskAgent;

version (unittest) import cydo.domain.tasks.model : receiveForTest, withTestProcessQueue;

version (unittest) import cydo.foundation.testing : ScopedEnv, initTestRepo, repositoryTestPath, checkedTestGit, testGitEnvironment, TestDir;


import std.traits : EnumMembers;
import std.conv : to;
import std.algorithm : all, canFind;
import std.file : exists, isFile, mkdirRecurse, tempDir;
import std.exception : enforce;
import std.path : buildPath, dirName, isAbsolute;
import std.stdio : File;
import std.logger : infof, tracef, warningf;
import std.typecons : Nullable, Rebindable, rebindable;

import ae.net.asockets : onNextTick, socketManager;
import cydo.foundation.platform.features : Feature, Platform, currentPlatform, requireFeature;
import cydo.foundation.json : isOwnedJson, OwnedJSONFragment, JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise, reject, resolve;
import ae.utils.promise.concurrency : threadAsync;

import cydo.agent.contract : ActionState, ActionSupport, HistoryTarget, Agent, DriverHistory, DriverHistoryLaunch, DriverHistoryLockPolicy, NativeTitleAgent, SessionConfig;
import cydo.workflow.sessions.condition_waits : ConditionWaits, WakeOrigin;
import cydo.workflow.sessions.capabilities : taskCapabilities;
import cydo.protocol : LiveModelStatus, TaskLiveModel;
import cydo.protocol : TaskActionRefusals, TaskResourceKind, TaskStatus;
import cydo.agent.process : ExecFailure;
public import cydo.agent.process : SandboxedCommandResult;
import cydo.agent.resolver : TaskAgent, TaskAgentName, TaskAgentState, TaskAgentUnavailable, PrivilegedTaskOverrideRefusal, privilegedTaskOverrideError, resolveAllowPrivilegedTaskOverrides,
	checkedAgentExecutable, resolveUnsandboxedCommandExecution;
import cydo.agent.session : unsupportedImageInput, InputState, AgentDialog, AgentDialogOutcome, AgentDialogSession, ResourceSessionCallbacks, AbortedToolCallCorrection, AgentSession, ReturnCause, McpStatusSession, NativeHistoryMutationSession, DeferredToolCallsSession, EndingCause, SessionEnding, EndMode,
	AgentSubmissionReceipt, BackgroundWork, MessageSource, ModelChange, PermissionPromptSession, SessionStartSuperseded, SessionSubmissionCancelled, SubmissionOutcome, ReportedStartFailure, TaskWakeFailed, ToolPermissionRequest, LiveSwitchSession, NativeModelRefusal;
import cydo.mcp.tool_descriptions : RenderedCydoToolsOptions,
	ToolDescriptionViolation, buildCydoSessionTools, buildRenderedCydoToolsList,
	checkToolDescriptionViolations;
import cydo.protocol : SessionInitEvent, SessionMetadataEvent, TaskReloadReason, TurnEndReason, translatedEventHead;
import cydo.domain.usage.model_keys : usageModelKey;
import cydo.protocol : ContentBlock, ItemDeltaEvent, ItemStartedEvent, ProcessExitEvent,
	ProcessStderrEvent, TaskDiagnosticEvent, TaskDiagnosticSeverity, TaskOverrides, TranslatedEvent,
	markdownLiteral, translatedEventAs;
import cydo.domain.usage.plan_usage : PlanUsageReport, PlanUsageSource, driverSupportsPlanUsage;
import cydo.runtime.config : AgentDriver, CydoConfig, ModelSpec, ModelSpecFields, PathMode, SandboxConfig, UnsandboxedCommandExecution,
	driverSupportsEffort, opencodeModelSeparator, parseUnsandboxedCommandExecution, validateOpenCodeModelEffort;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.sandbox_materialization : taskTmpAgentPath, taskTmpHostPath;
import cydo.runtime.launch.types : RuntimeDirBase, AgentSandboxConfig, AgentScopeHost, NativeHistoryProfile,
	MemoryKill, MemoryKiller, NativeHistoryRule, ProcessLaunch, LaunchLease, TaskIsolationOverrides;
import launchSandbox = cydo.runtime.launch.sandbox;
import cydo.workflow.history.native_history : ConfiguredNativeHistoryContext, PreparedNativeHistoryEnv, ResolvedNativeHistoryContext, resolveNativeHistoryContext;
version (unittest) import cydo.workflow.history.native_history : prepareHistoryIndexForTest;
import cydo.agent.contract : HistoryAccess, LiveHistoryContext, LiveHistoryWatchResolution, LiveHistoryWatchResolutionKind, LiveHistoryWatchTarget, TaskHistoryResolution, TaskHistoryResolutionKind, UnavailableHistory, UnavailableHistoryKind;
import cydo.agent.drivers.claude : ClaudeCodeSession;
import cydo.agent.drivers.pi.session : PiSession;
import cydo.agent.drivers.copilot : CopilotSession, CopilotSubagentHistoryRefused, copilotHistoryCompactionRefusal;
import cydo.agent.drivers.codex : CodexAgent, CodexForkSourceOwner, CodexSession;
import cydo.domain.tasks.model : failureNote, ConditionWaitSpec, NativeUndoState, PendingContinuation, ProcessState, TaskProcessQueue, TaskWakeWrite, TurnClaim, TurnPurpose, TurnResult, submitThroughWake, TaskData, ownerTid, runStateFromOwnerHost, resourceIdentity, statusFilePromptVar, worktreePathForTaskDir;
import cydo.agent.contract : InterruptedToolCallRepair, ResourceDiscovery, ShutdownToolResultRepair, TaskResource;
import cydo.agent.session : ImageInputCapability, LiveTurnSession, NativeRunHost, NativeRunView, NativeRunWatch, NativeTitleSource;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt,
	PermissionSettings, ToolCallRuling;
import cydo.domain.policy.unsandboxed_command : effectiveUnsandboxedCommandExecution,
	evaluateUnsandboxedCommandExecution, restrictivenessRank;
import cydo.workflow.sessions.yield_gates : EndGate, GateContext, GateFinding, appendYieldNote, checkYieldGates,
	checkDiskCleanupGate, diskCleanupVars, diskCleanupWarranted, DiskCleanupTrigger, shouldRetryYieldGate, evaluateOutputGate,
	YieldProbeInput, YieldGitProbes;
import cydo.runtime.storage.disk_usage : DiskScanInput, SharedTmpBaseline, snapshotSharedTmp;
import cydo.workflow.sessions.disk_usage : DiskEvaluation, DiskUsageHost, buildDiskScanInput, measureDiskUsageAsync;
import cydo.workflow.sessions.daily_disk_cleanup : DailyDiskCleanup, DailyDiskCleanupClock;
import cydo.workflow.sessions.shared_tmp_runs : SharedTmpExclusivity, SharedTmpRuns;
import cydo.domain.tasks.yield_gate : diskCleanupGate, outputsGate, worktreeBranchGate;
import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.domain.tasks.audience : TaskAudience, taskAudience;
import cydo.workflow.sessions.yield_probes : makeYieldProbeJob;
import cydo.workflow.workspace.worktree : linkCheckoutFiles;
import cydo.workflow.workspace.worktree_allocator : createWorktreeUnavailableReason;
import cydo.domain.task_types.definition : DiskCleanupConfig, OutputType, TaskTypeDef, formatCompactSingletonToolSummary, singletonsOfferedTo,
	isInteractive, loadTaskTypeSystemPrompt, byName, applyTaskOverrides, hasTaskSystemPrompt, copyTaskTypeDefinition, resolveModelClass, waitUntilAllowed, promptTemplateSource;
import cydo.workflow.history.jsonl_tracker : ClaudeLaunchBaseline;
import cydo.workflow.history.jsonl_store : repairInterruptedToolCallFile;

version (unittest) import std.exception : assertThrown;
version (unittest) import std.format : format;
version (unittest) import std.array : join;
version (unittest) import std.exception : collectException;
version (unittest) import cydo.foundation.testing : drainNextTicks;
version (unittest) import std.process : execute;
version (unittest) import std.string : strip;
version (unittest) import cydo.agent.drivers.claude : ClaudeCodeAgent;
version (unittest) import cydo.agent.drivers.copilot : CopilotAgent;

package(cydo):

alias GitMetadataSource = void delegate(ref SandboxPaths paths, string checkoutPath,
	PathAccess access, SandboxPathOrigin origin);

version (unittest) private GitMetadataSource inlineGitMetadataSource()
{
	return (ref SandboxPaths paths, string checkoutPath, PathAccess access, SandboxPathOrigin origin) {
		launchSandbox.grantGitMetadata(paths, checkoutPath, access, origin);
	};
}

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
	string verdictSource;
	bool loosens;
}

const(BackgroundWork)[] observedBackgroundWork(AgentSession session)
{
	assert(session.backgroundWorkObservable);
	return session.backgroundWork;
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

TaskSandboxPolicy resolveTaskSandboxPolicy(const ref CydoConfig config, string agentName,
	string workspaceName, const TaskTypeDef inherited, const TaskOverrides overrides,
	bool interactive, string* errorField = null, Platform platform = currentPlatform)
{
	TaskSandboxPolicy result;
	result.mount = taskMountPolicy(inherited, overrides);
	enum isolationFeatures = [Feature.isolateFilesystem, Feature.isolateProcesses, Feature.isolateEnvironment];
	static foreach (index, field; ["isolate_filesystem", "isolate_processes", "isolate_environment"])
	{
		if (!__traits(getMember, result.isolation, field).isNull
			&& __traits(getMember, result.isolation, field).get)
		{
			try
				requireFeature(isolationFeatures[index], "Task override." ~ field, platform);
			catch (Exception e)
			{
				if (errorField !is null)
					*errorField = field;
				throw e;
			}
		}
	}

	auto taskTypeSource = "task type '" ~ inherited.name ~ "'";
	result.verdictSource = taskTypeSource ~ ".unsandboxed_command_execution";
	result.verdict = evaluateUnsandboxedCommandExecution(inherited.unsandboxed_command_execution,
		taskTypeSource, inherited.name, interactive);
	string source;
	auto setting = resolveUnsandboxedCommandExecution(config, agentName, workspaceName, source);
	if (setting.set)
	{
		result.verdict = evaluateUnsandboxedCommandExecution(setting.value, source,
			inherited.name, interactive, to!string(result.verdict));
		result.verdictSource = source ~ ".unsandboxed_command_execution";
	}
	if (!overrides.unsandboxed_command_execution.isNull)
	{
		UnsandboxedCommandExecution requested;
		try
		{
			requested = parseUnsandboxedCommandExecution(
				overrides.unsandboxed_command_execution.get, "Task override");
			if (requested != UnsandboxedCommandExecution.no)
				requireFeature(Feature.unsandboxedCommand, "Task override.unsandboxed_command_execution", platform);
		}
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
		{
			result.verdict = requested;
			result.verdictSource = "Task override.unsandboxed_command_execution";
		}
	}
	result.loosens = result.loosenedFields.length > 0;
	return result;
}

TaskSandboxPolicy resolveCheckedTaskSandboxPolicy(const ref CydoConfig config, const TaskData* task,
	TaskAgentName taskAgent, const TaskTypeDef inherited, const TaskOverrides overrides, bool interactive,
	bool rendersDeveloperPrompt, string* errorField = null, Platform platform = currentPlatform)
{
	try
		validateTaskReadOnly(inherited.read_only, overrides.read_only, task.hasWorktree, task.ownsWorktree);
	catch (Exception e)
	{
		if (errorField !is null)
			*errorField = "read_only";
		throw e;
	}
	auto agentName = taskAgent.require();
	auto policy = resolveTaskSandboxPolicy(config, agentName, task.workspace,
		inherited, overrides, interactive, errorField, platform);
	TaskOverrides renderedOverrides;
	if (rendersDeveloperPrompt)
		renderedOverrides.system_prompt_template = overrides.system_prompt_template;
	auto error = privilegedTaskOverrideError(renderedOverrides, taskAgent.stored, task.workspace,
		resolveAllowPrivilegedTaskOverrides(config, agentName, task.workspace), policy.loosenedFields, errorField: errorField);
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
	if (ev.turnActivity == TranslatedEvent.TurnActivity.notification)
		return false;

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
	auto notification = TranslatedEvent(
		`{"type":"item/started","item_id":"child","item_type":"tool_use"}`, null);
	notification.turnActivity = TranslatedEvent.TurnActivity.notification;
	assert(!isAssistantTurnWork(notification));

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

@JSONPartial private struct TurnResultProbe
{
	@JSONOptional bool is_error;
	@JSONOptional TurnEndReason end_reason;
}

unittest
{
	assert(translatedEventAs!TurnResultProbe(
		`{"type":"turn/result","subtype":"error","is_error":true,"result":"limit"}`).is_error);
	assert(!translatedEventAs!TurnResultProbe(`{"type":"turn/result","subtype":"success","result":"ok"}`).is_error);
	assert(!translatedEventAs!TurnResultProbe(`{"type":"turn/result"}`).is_error);
}

enum HistoryOwner { none, unbound, bound }

struct OwnedNativeSession
{
	NativeHistoryProfile profile;
	string sessionId;
}

struct TaskSessionLaunch
{
	ProcessLaunch processLaunch;
	SessionConfig sessionConfig;
	bool allowPrivilegedTaskOverrides;
	LaunchLease lease;
}

bool undoRequiresHistoryChild(const ref TaskData task, AgentSession session)
{
	auto native = cast(NativeHistoryMutationSession) session;
	return native is null || !native.nativeHistoryIdle || native.preservesPreUndoHistory
		|| task.nativeUndoBlocksDelivery;
}

enum TaskAction
{
	send, interrupt, stop, resume, fork, undo, edit_message, edit_raw_event,
	unsend, send_now, draft, configure, respond, approve_retry, manage, promote, ask_target, background_tool_call,
	file_revert, archive, overrides,
	mcp_status, mcp_reconnect, mcp_toggle, disk_cleanup,
}

TaskAction undoAction(bool revertConversation, bool revertFiles) pure
{
	return revertFiles && !revertConversation ? TaskAction.file_revert : TaskAction.undo;
}

enum Gate
{
	paused, sleeping, archived, archiving, archiveRunningWork, workflowStart,
	historySourceBusy, firstSubmission, launchPrerequisites, resumeSessionId, agentSessionId,
	nativeUndoBusy, nativeUndoPending, historyLease, liveHistoryOwner,
	startingDraft, writableSession, nativeUndoDelivery, diskCleanupBusy, cleanupTreeKilled, stopEnding,
}

private template gateRow(gates...)
{
	static immutable Gate[] gateRow = [gates];
	static foreach (i; 1 .. gates.length)
		static assert(gates[i - 1] < gates[i], "Admission gates must follow global precedence");
}

/// Task-wide browser command preconditions belong here. Handlers validate
/// their target, re-admit through admitTaskAction after awaiting a change,
/// and assert conditions guaranteed by admission.
private immutable(Gate)[] gatesFor(TaskAction action, bool virtualTask) pure
{
	alias G = Gate;
	final switch (action)
	{
	case TaskAction.send:
		return gateRow!(G.paused, G.archived, G.archiving, G.workflowStart, G.historySourceBusy, G.launchPrerequisites, G.nativeUndoDelivery);
	case TaskAction.interrupt:
		return virtualTask ? gateRow!(G.paused) : gateRow!(G.paused, G.writableSession);
	case TaskAction.stop:
		return gateRow!(G.paused, G.stopEnding);
	case TaskAction.resume:
		return gateRow!(G.paused, G.sleeping, G.archived, G.archiving, G.workflowStart, G.historySourceBusy, G.firstSubmission, G.launchPrerequisites, G.resumeSessionId);
	case TaskAction.fork:
		return virtualTask ? gateRow!(G.paused, G.nativeUndoPending)
			: gateRow!(G.paused, G.agentSessionId, G.nativeUndoPending);
	case TaskAction.undo, TaskAction.file_revert:
		return virtualTask ? gateRow!(G.paused, G.sleeping, G.nativeUndoBusy, G.nativeUndoPending, G.historyLease)
			: gateRow!(G.paused, G.sleeping, G.agentSessionId, G.nativeUndoBusy, G.nativeUndoPending, G.historyLease);
	case TaskAction.edit_message, TaskAction.edit_raw_event:
		return gateRow!(G.paused, G.sleeping, G.agentSessionId, G.historyLease, G.liveHistoryOwner);
	case TaskAction.send_now:
		return gateRow!(G.paused, G.workflowStart, G.writableSession);
	case TaskAction.unsend, TaskAction.background_tool_call,
		TaskAction.mcp_status, TaskAction.mcp_reconnect, TaskAction.mcp_toggle:
		return gateRow!(G.paused, G.writableSession);
	case TaskAction.disk_cleanup:
		return gateRow!(G.paused, G.sleeping, G.archived, G.archiving, G.workflowStart, G.historySourceBusy, G.firstSubmission,
			G.launchPrerequisites, G.nativeUndoDelivery, G.diskCleanupBusy, G.cleanupTreeKilled);
	case TaskAction.approve_retry:
		return gateRow!(G.paused, G.workflowStart, G.writableSession, G.nativeUndoDelivery);
	case TaskAction.archive:
		return gateRow!(G.paused, G.archiving, G.archiveRunningWork);
	case TaskAction.overrides:
		return gateRow!(G.paused, G.workflowStart, G.startingDraft);
	case TaskAction.configure:
		return gateRow!(G.workflowStart, G.startingDraft);
	case TaskAction.draft, TaskAction.respond, TaskAction.manage, TaskAction.promote, TaskAction.ask_target:
		return [];
	}
}

struct UserGate
{
	string archiveRunningRefusal;
	bool paused;
	bool ownPause;
	bool archived;
	bool archiving;
	bool sleeping;
	bool pendingWait;
	bool writableSessionAlive;
	bool historyOwned;
	bool historyMutations;
	bool workflowStartPending;
	bool startingDraft;
	bool virtualTask;
	bool hasAgentSessionId;
	NativeUndoState nativeUndoState;
	bool nativeHistoryMutation;
	bool historySourceBusy;
	bool firstSubmissionAccepted;
	bool diskCleanupBusy;
	bool treeKilled;
	bool ending;
	bool resumeNeedsSessionId;

	private Nullable!TaskRefusal pauseRefusal(TaskAction action) const pure
	{
		if (paused
			&& !(action == TaskAction.stop && (sleeping || pendingWait)))
			return Nullable!TaskRefusal(TaskRefusal(TaskRefusal.Kind.paused, ownPause: ownPause));
		return Nullable!TaskRefusal.init;
	}

	Nullable!TaskRefusal sendHistoryRefusal() const pure
	{
		auto refusal = historySourceRefusal();
		return refusal.isNull ? nativeUndoDeliveryBlock(nativeUndoState) : refusal;
	}

	private Nullable!TaskRefusal historySourceRefusal() const pure
	{
		return historySourceBusy ? sessionRefusal(TaskRefusal.Session.historySourceBusy) : Nullable!TaskRefusal.init;
	}

	Nullable!TaskRefusal archivedRefusal() const pure
	{
		return archived ? Nullable!TaskRefusal(TaskRefusal(TaskRefusal.Kind.archived)) : Nullable!TaskRefusal.init;
	}

	private Nullable!TaskRefusal workflowStartRefusal() const pure
	{
		return workflowStartPending
			? Nullable!TaskRefusal(TaskRefusal(TaskRefusal.Kind.destination, "This task hasn't started yet"))
			: Nullable!TaskRefusal.init;
	}

	Nullable!TaskRefusal outboxRefusal() const pure
	{
		auto refusal = archivedRefusal();
		if (refusal.isNull)
			refusal = pauseRefusal(TaskAction.send);
		if (refusal.isNull)
			refusal = workflowStartRefusal();
		return refusal.isNull ? sendHistoryRefusal() : refusal;
	}

}

enum noSavedSessionToResume = "This task has no saved session to resume";

enum importableTaskCommandRefusal = "Import this session before using task commands";

struct TaskRefusal
{
	enum Kind
	{
		importable, unsupported, unavailableAgent, poolUnassigned, paused, archived,
		archiving, resourceState, session, launch, retryableLaunch, destination,
	}

	enum Session
	{
		sleeping, noAgentSessionId, historyOwned, historyLease, startingDraft, noWritableSession, archiveRunningWork,
		nativeUndoInProgress, undoInProgress,
		historySourceBusy, nativeUndoDelivery, nativeUndoUnverified,
		resumeBeforeFirstSubmission, resumeWithoutSessionId, diskCleanupBusy, cleanupTreeKilled, stopEnding,
	}
	Kind kind;
	string reason;
	TaskAgentState agentState;
	ActionState state;
	Session session;
	bool ownPause;
}

string refusalText(const TaskRefusal refusal, TaskAction action, bool virtualTask)
{
	final switch (refusal.kind)
	{
		case TaskRefusal.Kind.importable, TaskRefusal.Kind.unavailableAgent,
			TaskRefusal.Kind.launch, TaskRefusal.Kind.retryableLaunch, TaskRefusal.Kind.destination:
			return refusal.reason;
		case TaskRefusal.Kind.unsupported:
			string noun;
			final switch (action)
			{
				case TaskAction.send: noun = "sending messages"; break;
				case TaskAction.interrupt: noun = "interrupting turns"; break;
				case TaskAction.stop: noun = "ending sessions"; break;
				case TaskAction.resume: noun = "resuming sessions"; break;
				case TaskAction.fork: noun = "forking"; break;
				case TaskAction.undo: noun = "undo"; break;
				case TaskAction.file_revert: noun = "reverting files"; break;
				case TaskAction.edit_message: noun = "editing messages"; break;
				case TaskAction.edit_raw_event: noun = "editing raw events"; break;
				case TaskAction.send_now: noun = "sending queued messages now"; break;
				case TaskAction.unsend: noun = "un-sending messages"; break;
				case TaskAction.draft: noun = "drafts"; break;
				case TaskAction.configure: noun = "task settings"; break;
				case TaskAction.overrides: noun = "task settings"; break;
				case TaskAction.respond: noun = "answering prompts"; break;
				case TaskAction.approve_retry: noun = "approving denied tool calls"; break;
				case TaskAction.manage: noun = "managing tasks"; break;
				case TaskAction.archive: noun = "archiving"; break;
				case TaskAction.promote: noun = "importing sessions"; break;
				case TaskAction.ask_target: noun = "questions from other tasks"; break;
				case TaskAction.mcp_status: noun = "checking MCP server status"; break;
				case TaskAction.mcp_reconnect: noun = "reconnecting MCP servers"; break;
				case TaskAction.mcp_toggle: noun = "enabling or disabling MCP servers"; break;
				case TaskAction.disk_cleanup: noun = "requesting disk cleanup"; break;
				case TaskAction.background_tool_call: noun = "moving tool calls to the background"; break;
			}
			return (virtualTask ? "This kind of task does not support "
				: "This agent does not support ") ~ noun;
		case TaskRefusal.Kind.poolUnassigned:
			return "The agent is assigned when the first message is sent";
		case TaskRefusal.Kind.paused:
			return virtualTask && !refusal.ownPause ? "The owning task is paused" : "Task is paused";
		case TaskRefusal.Kind.archived:
			return "Task is archived";
		case TaskRefusal.Kind.archiving:
			return action == TaskAction.archive ? "Archive or unarchive is in progress" : "Task is being archived";
		case TaskRefusal.Kind.resourceState:
			final switch (refusal.state)
			{
				case ActionState.unsupported, ActionState.available: assert(0);
				case ActionState.ownerStopped: return "The owning session is not running";
				case ActionState.routeDetached: return "The owning session is not tracking this task";
				case ActionState.routeInputClosed: return "The owning session cannot accept input now";
				case ActionState.notRunning: return "This task is not running";
				case ActionState.running: return "Wait for this task's turn to finish";
				case ActionState.endPending: return "This task is already ending";
			}
		case TaskRefusal.Kind.session:
			final switch (refusal.session)
			{
				case TaskRefusal.Session.archiveRunningWork: return refusal.reason;
				case TaskRefusal.Session.sleeping:
					switch (action)
					{
					case TaskAction.resume: return "Use Wake to end the wait";
					case TaskAction.undo, TaskAction.file_revert: return "Wake or end the wait before undoing";
					case TaskAction.disk_cleanup: return "Wake or end the wait before requesting disk cleanup";
					case TaskAction.edit_message, TaskAction.edit_raw_event:
						return "Wake or end the wait before editing";
					default: return "Wake or end the wait first";
					}
				case TaskRefusal.Session.nativeUndoInProgress: return "Native undo is already in progress";
				case TaskRefusal.Session.undoInProgress: return "An undo is already in progress";
				case TaskRefusal.Session.noAgentSessionId: return "Task has no agent session ID";
				case TaskRefusal.Session.historyLease: return "Fork or undo is in progress";
				case TaskRefusal.Session.startingDraft: return "The task is starting";
				case TaskRefusal.Session.historyOwned: return "Stop the session before editing messages";
				case TaskRefusal.Session.noWritableSession: return "The session is not running";
				case TaskRefusal.Session.historySourceBusy:
					return action == TaskAction.resume ? "Wait for the history operation before resuming this session"
						: "Wait for the history operation before sending a message";
				case TaskRefusal.Session.nativeUndoDelivery: return "Native undo is in progress";
				case TaskRefusal.Session.nativeUndoUnverified: return "The agent may already have changed or lost history; sends are blocked only in this running CyDo process";
				case TaskRefusal.Session.resumeBeforeFirstSubmission: return "Send a message to start this task";
				case TaskRefusal.Session.resumeWithoutSessionId: return noSavedSessionToResume;
				case TaskRefusal.Session.diskCleanupBusy: return "Task is busy";
				case TaskRefusal.Session.cleanupTreeKilled: return "Task was killed";
				case TaskRefusal.Session.stopEnding: return "The session is already ending";
			}
	}
}

private Nullable!TaskRefusal sessionRefusal(TaskRefusal.Session session) pure
{
	return Nullable!TaskRefusal(TaskRefusal(TaskRefusal.Kind.session, session: session));
}

Nullable!TaskRefusal nativeUndoDeliveryBlock(NativeUndoState state) pure
{
	if (state == NativeUndoState.idle)
		return Nullable!TaskRefusal.init;
	return Nullable!TaskRefusal(TaskRefusal(TaskRefusal.Kind.session,
		session: state == NativeUndoState.unverified ? TaskRefusal.Session.nativeUndoUnverified
			: TaskRefusal.Session.nativeUndoDelivery));
}

struct TaskActionDecision
{
	TaskAction action;
	Nullable!TaskRefusal refusal;
	bool admitted() const => refusal.isNull;
	Agent agent;
	TaskAgentName agentName;
	int launchTid;
	NativeHistoryProfile sourceProfile;
	bool inPlace;
	HistoryOperationLaunchContext destination;
	bool fileRevert;
}

struct TaskAdmission
{
	private Nullable!TaskRefusal[TaskAction.max + 1] actionRefusals;
	private Agent agent;
	private Agent configuredAgent;
	private TaskAgentName agentName;
	private int launchTid;
	private NativeHistoryProfile sourceProfile;
	// Both actions share one captured destination. Copying a launch plan for
	// every action would put the full table on the MCP fiber stack.
	private HistoryOperationLaunchContext child;
	private bool inPlace;
	private bool userOverlayApplied;
	private Nullable!TaskRefusal launchRefusal;

	TaskActionDecision decide(TaskAction action)
	{
		auto refusal = actionRefusals[action];
		if (!userOverlayApplied && refusal.isNull && !launchRefusal.isNull
			&& gatesFor(action, false).canFind(Gate.launchPrerequisites)
			&& (action != TaskAction.resume || launchRefusal.get.kind == TaskRefusal.Kind.launch))
			refusal = launchRefusal;
		auto decision = TaskActionDecision(action, refusal, agent, agentName, launchTid, sourceProfile);
		if (decision.admitted)
		{
			const undo = action == TaskAction.undo || action == TaskAction.file_revert;
			if (undo)
			{
				decision.inPlace = inPlace;
				decision.fileRevert = actionRefusals[TaskAction.file_revert].isNull;
			}
			if (action == TaskAction.fork || (undo && !inPlace))
				decision.destination = child;
		}
		return decision;
	}

	void forUser(UserGate gate) pure
	{
		assert(!userOverlayApplied);
		userOverlayApplied = true;
		foreach (action; EnumMembers!TaskAction)
		{
			auto intrinsic = actionRefusals[action];
			if (!intrinsic.isNull && intrinsic.get.kind <= TaskRefusal.Kind.poolUnassigned)
				continue;

			foreach (kind; gatesFor(action, gate.virtualTask))
			{
				if (kind > Gate.archiveRunningWork && !intrinsic.isNull
					&& intrinsic.get.kind == TaskRefusal.Kind.resourceState)
					break;
				auto refusal = gateRefusal(kind, action, gate, intrinsic.isNull);
				if (!refusal.isNull)
				{
					actionRefusals[action] = refusal;
					break;
				}
			}
		}
	}

	private Nullable!TaskRefusal gateRefusal(Gate kind, TaskAction action, ref const UserGate gate,
		bool intrinsicallyAdmitted) const pure
	{
		alias S = TaskRefusal.Session;
		alias K = TaskRefusal.Kind;
		final switch (kind)
		{
		case Gate.paused:
			return gate.pauseRefusal(action);
		case Gate.sleeping:
			if (gate.sleeping) return sessionRefusal(S.sleeping);
			break;
		case Gate.archived:
			return gate.archivedRefusal();
		case Gate.archiving:
			if (gate.archiving) return Nullable!TaskRefusal(TaskRefusal(K.archiving));
			break;
		case Gate.archiveRunningWork:
			if (gate.archiveRunningRefusal.length)
				return Nullable!TaskRefusal(TaskRefusal(K.session, gate.archiveRunningRefusal, session: S.archiveRunningWork));
			break;
		case Gate.historySourceBusy:
			return gate.historySourceRefusal();
		case Gate.firstSubmission:
			if (!gate.firstSubmissionAccepted) return sessionRefusal(S.resumeBeforeFirstSubmission);
			break;
		case Gate.launchPrerequisites:
			return launchRefusal;
		case Gate.resumeSessionId:
			if (intrinsicallyAdmitted && gate.resumeNeedsSessionId && !gate.hasAgentSessionId)
				return sessionRefusal(S.resumeWithoutSessionId);
			break;
		case Gate.agentSessionId:
			if (!gate.hasAgentSessionId) return sessionRefusal(S.noAgentSessionId);
			break;
		case Gate.nativeUndoBusy:
			if (gate.nativeUndoState == NativeUndoState.backingUp || gate.nativeUndoState == NativeUndoState.inFlight)
				return sessionRefusal(S.nativeUndoInProgress);
			break;
		case Gate.nativeUndoPending:
			if (gate.nativeUndoState != NativeUndoState.idle && gate.nativeHistoryMutation)
				return sessionRefusal(S.undoInProgress);
			break;
		case Gate.historyLease:
			if (gate.historyMutations) return sessionRefusal(S.historyLease);
			break;
		case Gate.liveHistoryOwner:
			if (gate.historyOwned) return sessionRefusal(S.historyOwned);
			break;
		case Gate.workflowStart:
			return gate.workflowStartRefusal();
		case Gate.startingDraft:
			if (gate.startingDraft) return sessionRefusal(S.startingDraft);
			break;
		case Gate.writableSession:
			if (!gate.writableSessionAlive) return sessionRefusal(S.noWritableSession);
			break;
		case Gate.nativeUndoDelivery:
			return nativeUndoDeliveryBlock(gate.nativeUndoState);
		case Gate.diskCleanupBusy:
			if (gate.diskCleanupBusy) return sessionRefusal(S.diskCleanupBusy);
			break;
		case Gate.cleanupTreeKilled:
			if (gate.treeKilled) return sessionRefusal(S.cleanupTreeKilled);
			break;
		case Gate.stopEnding:
			if (gate.ending && !gate.sleeping) return sessionRefusal(S.stopEnding);
			break;
		}
		return Nullable!TaskRefusal.init;
	}

	// Kill uses the Stop row up to, but excluding, the final closing gate.
	static assert(gatesFor(TaskAction.stop, false)[$ - 1] == Gate.stopEnding);
	bool killDecision() const
	{
		auto refusal = actionRefusals[TaskAction.stop];
		return refusal.isNull || (refusal.get.kind == TaskRefusal.Kind.session
			&& refusal.get.session == TaskRefusal.Session.stopEnding);
	}

	Agent displayAgent() => configuredAgent;
	Agent runtimeAgent() => agent;

	TaskActionRefusals refusals(string function(const TaskRefusal, TaskAction, bool) text, bool virtualTask)
	{
		TaskActionRefusals result;
		static foreach (name; __traits(allMembers, TaskAction))
		{{
			enum action = __traits(getMember, TaskAction, name);
			auto refusal = actionRefusals[action];
			if (!refusal.isNull)
				__traits(getMember, result, name) = Nullable!string(text(refusal.get, action, virtualTask));
		}}
		return result;
	}
}

struct HistoryOperationLaunchContext
{
	ResolvedNativeHistoryContext history;
	PermissionSettings permissions;
	TaskAgentName agentName;
	HistoryLaunchPlan launch;
}

// The history and launch members contain handles and guard their data below.
static foreach (field; FieldNameTuple!HistoryOperationLaunchContext)
	static if (field != "history" && field != "launch")
		static assert(isOwnedJson!(typeof(__traits(getMember, HistoryOperationLaunchContext, field))));

struct HistorySourceLaunch
{
	ResolvedNativeHistoryContext history;
	SessionConfig sessionConfig;
	string workDir;
	string executable;

	LaunchLease prepareProcessLaunch(lazy string prefixTempDir = tempDir())
	{
		return launchSandbox.prepareProcessLaunch(history.sandbox, history.rule,
			history.profile, workDir, executable, prefixTempDir);
	}
}

static foreach (field; FieldNameTuple!HistorySourceLaunch)
	static if (field != "history")
		static assert(isOwnedJson!(typeof(__traits(getMember, HistorySourceLaunch, field))));

/// Configuration is fixed at admission. Only the operation's own paths are
/// supplied later when its task row exists.
struct HistoryLaunchPlan
{
	HistorySourceLaunch source;
	string repoPath;
	string worktreePath;
	string[] worktreeLinks;
	string memoryDir;
	string delegate(int) taskDir;
	bool allowPrivilegedTaskOverrides;
}

static foreach (field; FieldNameTuple!HistoryLaunchPlan)
	static if (field != "source" && field != "taskDir")
		static assert(isOwnedJson!(typeof(__traits(getMember, HistoryLaunchPlan, field))));

struct NativeHistorySource
{
	Nullable!HistorySourceLaunch live;
	HistoryLaunchPlan cold;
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

package(cydo) enum agentExitWhilePausedDiagnostic = "Agent process exited while paused; handled on Unpause";

private struct Interruption
{
	Nullable!MemoryKillNotice memoryKill;
	const(PendingContinuation)* continuation;
}

struct LaunchGitProbes
{
	string[] checkouts;
	launchSandbox.GitMetadata[] metadata;

	void grant(ref SandboxPaths paths, string path, PathAccess access, SandboxPathOrigin origin)
	{
		foreach (i, checkout; checkouts)
		{
			if (checkout == path)
			{
				launchSandbox.grantGitMetadata(paths, metadata[i], access, origin);
				return;
			}
		}
		throw new Exception("Task checkout changed while its launch was being prepared: " ~ path);
	}
}

static foreach (field; FieldNameTuple!LaunchGitProbes)
	static if (field != "metadata")
		static assert(isOwnedJson!(typeof(__traits(getMember, LaunchGitProbes, field))));
// The metadata array is guarded by GitMetadata and its owned probes.

struct TaskSessionRunnerHost
{
	ProjectRepoResolution delegate(string projectPath) projectRepo;
	TaskActionRefusals delegate(ref TaskData) actionRefusals;
	Promise!LaunchGitProbes delegate(LaunchGitProbes delegate()) runLaunchProbe;
	void delegate(int, AgentDialogSession) attachAgentDialogs;
	RuntimeDirBase runtimeBase;
	Nullable!(string[]) bwrapCandidates;
	void delegate(int, PlanUsageSource, string, AgentDriver) usageSessionStarted;
	void delegate(int) usageSessionEnded;
	void delegate(int, string) observeUsageEvent;
	void delegate(int, PlanUsageReport) observeUsageReport;
	void delegate(int, string) observeUsageRejection;
	TaskData* delegate(int tid) getTask;
	string delegate(const TaskData* td) taskDir;
	string delegate(int) delegate(const TaskData* td) captureTaskDir;
	string delegate(const TaskData* td) outputPath;
	string delegate(const TaskData* td) effectiveCwd;
	string delegate(const TaskData* td) worktreePath;
	CydoConfig* delegate() currentConfig;
	const(PreparedNativeHistoryEnv)* delegate() currentNativeHistoryEnv;
	Nullable!AgentScopeHost delegate() currentAgentScopeHost;
	string delegate() pauseUnavailableReason;
	void delegate(int, bool) persistTaskPaused;
	PermissionSettings delegate(const TaskData*) permissionSettings;
	string delegate(const TaskData*) taskCreationRefusal;
	string delegate(string projectPath) taskTypeLoadRefusal;
	void delegate(string projectPath, string taskType,
		ToolDescriptionViolation[] violations) reportMcpToolDescriptionLimit;
	string delegate(int tid) resolveSharedTmpPath;
	string delegate(int tid) inspectionSharedTmpPath;
	string delegate() mcpSocketPath;
	Agent delegate(int tid) agentForTask;
	TaskAgent delegate(const TaskData*) taskAgent;
	void delegate(int tid, string agentSessionId) setAgentSessionId;
	void delegate(string sessionId) nativeSessionOwnershipChanged;
	void delegate(int tid, TranslatedEvent ev) broadcastTask;
	void delegate(int tid, TranslatedEvent ev) appendTaskEvent;
	bool delegate(int owner, ref ResourceDiscovery discovery) discoverResource;
	int[] delegate(int owner) resourceTids;
	void delegate(int tid, NativeRunView view) applyNativeRun;
	void delegate(int tid) resourceHistoryStale;
	void delegate(int owner, TaskResource resource, string[] rows) appendResourceRows;
	void delegate(int owner) deliverResourceRuns;
	void delegate(int owner) releaseResourceRuns;
	void delegate(int tid, TranslatedEvent event) appendResourceEvent;
	void delegate(int owner) resourceOwnerBindingChanged;
	void delegate(int tid) mcpStatusChanged;
	void delegate(int tid, string subject, string body,
		TaskDiagnosticSeverity severity = TaskDiagnosticSeverity.error) appendTaskDiagnostic;
	void delegate(int tid) catalogChanged;
	void delegate(int tid, bool classifyOnly) liveModelReady;
	void delegate(int tid, bool held) historyLeaseChanged;
	void delegate(int tid, Exception failure) taskLaunchFailed;
	void delegate(int tid) taskStopRequested;
	/// Every user End and Kill drops the wait notice the task still owes.
	void delegate(int tid) dropOwedWaitNotice;
	void delegate(int tid, AgentSession session, ReturnCause cause) sessionEnded;
	void delegate(int tid) pauseAvailabilityChanged;
	void delegate(int tid) publishPauseChange;
	void delegate(int tid) onTaskTurnCompletedAlive;
	bool delegate(int tid) pump;
	bool delegate(int tid) pumpEndSubmission;
	void delegate(int tid) unparkMailbox;
	bool delegate(int tid) hasLiveBatchOwner;
	bool delegate(int tid) hasPendingChildQuestion;
	void delegate(int tid, string reason) failPresentedChildQuestions;
	bool delegate(int tid, AgentSession target) sendPendingChildAnswerReminder;
	void delegate(int tid, AgentSession target, const(BackgroundWork)[] running) sendBackgroundWorkReminder;
	Promise!YieldGitProbes delegate(YieldProbeInput, YieldGitProbes delegate()) runYieldProbe;
	Promise!DiskEvaluation delegate(int tid, immutable(SharedTmpBaseline) baseline) evaluateDiskUsage;
	Promise!SubmissionOutcome delegate(int tid, AgentSession owner, string[string] vars) sendScheduledDiskCleanup;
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
	ToolCallRuling delegate(int tid, string toolName, JSONFragment input, bool dangerous) decidePreToolUse;
	bool delegate(int tid, string toolUseId) permissionPromptQueued;
	/// The CLI cancelled a `can_use_tool` request it is no longer waiting on.
	void delegate(int tid, string toolUseId) withdrawToolPermissionPrompt;
	/// Reset the watermark and reload task history on subscribed clients.
	void delegate(int tid) resetHistoryWatermarkAfterExit;
	void delegate(int tid) forgetClaudePromptVerdict;
	void delegate(int tid) touchAndPersistLastActive;
	void delegate(int tid, TaskStatus expectedFrom, TaskStatus to,
		TaskNotificationChange notification) transitionTask;
	void delegate(int tid, TaskStatus[] expectedFrom, TaskStatus to,
		TaskNotificationChange notification) transitionTaskFrom;
	void delegate(int tid, TaskStatus[] expectedFrom, TaskStatus to,
		TaskNotificationChange notification) applyTaskTransition;
	void delegate(int tid, string resultText) persistResultText;
	void delegate(int tid, string failureText) persistFailureText;
	void delegate(int tid, string resultText) persistYieldedOutcome;
	void delegate(int tid, string gate) markYieldGateNagged;
	void delegate(int tid, GateFinding finding) requestYieldGateRetry;
	void delegate(int tid) spawnContinuation;
	void delegate(int tid) spawnOnYieldContinuation;
	void delegate(int tid, const(string)[] rows) ingestTranscriptRows;
	void delegate(int tid, string uuid, string rawLine) acknowledgeNativeSubmission;
	void delegate(int tid, string uuid, string rawLine) completeNativeSubmission;
	void delegate(int tid, ClaudeLaunchBaseline baseline) startClaudeFeed;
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
	void delegate(int tid) publishUndoTurnChange;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim, bool retryToolCall) sendSystemRestartNudge;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim, MemoryKillNotice notice) sendMemoryKillResume;
	ConditionWaits delegate() conditionWaits;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim, string body) sendConditionWaitWake;
	int[] delegate() snapshotTaskIds;
	void delegate(int tid) abandonTreeWork;
	bool delegate(const TaskData* td) isSingletonTask;
	bool delegate(int tid) hasOutstandingWork;
	bool delegate(int tid) awaitsUserAnswer;
	bool delegate(int tid, AgentSession target) breakWaitCycles;
	void delegate(int tid, string title) nativeTitleObserved;
	bool delegate() shuttingDown;
	string delegate(string relativePath, string projectPath, string[string] vars) readPromptFile;
	TaskTypeCatalog taskTypeCatalog;
}

package(cydo) struct LiveHistoryBinding
{
	AgentSession owner;
	Agent agent;
	NativeHistoryProfile profile;
	string sessionId;
	bool resuming;
	string agentName;
	// Prompt override authorization for this native session was resolved at launch.
	bool allowPrivilegedTaskOverrides;
	bool manualClaudeCompaction;
	bool nativePersisted;
}

private struct LiveUsageBinding
{
	string agentName;
	AgentDriver driver;
	string model;
}

private enum LaunchOwnership { task, operation }

/// Owns the current-profile launch and private real CodexSession used to
/// resume a stopped source thread solely for one native fork. It is never a
/// normal task session or a live-history binding.
/// Owns the launch for a private native history operation.
abstract class NativeHistorySourceOperation
{
private:
	LaunchLease lease_;
	string driverName_;
	void delegate() releasedHandler_;
	void delegate() closingHandler_;
	Promise!void closed_;
	bool closedByUser_;

protected:
	bool released_;

	void notifyClosing()
	{
		if (closingHandler_)
			closingHandler_();
	}

	void release()
	{
		if (released_)
			return;
		released_ = true;
		if (lease_ !is null)
			lease_.release();
		if (releasedHandler_)
			releasedHandler_();
		if (closed_ !is null)
		{
			auto p = closed_;
			closed_ = null;
			p.fulfill();
		}
	}

public:
	this(ProcessLaunch launch, string driverName)
	{
		driverName_ = driverName;
	}

	void activate(void delegate() releasedHandler, void delegate() closingHandler)
	{
		enforce(releasedHandler_ is null,
			driverName_ ~ " fork source operation was activated more than once");
		releasedHandler_ = releasedHandler;
		closingHandler_ = closingHandler;
	}

	string wakeRefusal() const
	{
		return driverName_ ~ " fork source operation is in progress";
	}

	@property bool closedByUser() const { return closedByUser_; }

	void closeByUser()
	{
		closedByUser_ = true;
		closeStdin();
	}

	@property Promise!void closed()
	{
		if (released_)
			return resolve();
		if (closed_ is null)
			closed_ = new Promise!void;
		return closed_;
	}

	@property abstract bool acceptsClose() const;

	abstract void closeStdin(EndMode mode = EndMode.finishTurn);
}

/// Resumes the source thread privately for a Codex native history operation.
final class CodexForkSourceOperation : NativeHistorySourceOperation
{
private:
	CodexForkSourceOwner owner_;

public:
	this(ProcessLaunch launch)
	{
		super(launch, "Codex");
	}

	void attachOwner(CodexForkSourceOwner owner)
	{
		enforce(owner_ is null,
			"Codex fork source operation already has an owner");
		enforce(owner !is null,
			"Codex fork source operation requires an owner");
		owner_ = owner;
		owner_.onClosing = &notifyClosing;
		owner_.onClosed = &release;
	}

	@property Promise!CodexSession routeReady()
	{
		enforce(owner_ !is null, "Codex fork source operation has no owner yet");
		return owner_.routeReady;
	}

	@property override bool acceptsClose() const { return !released_ && (owner_ is null || owner_.acceptsClose); }

	override void closeStdin(EndMode mode = EndMode.finishTurn)
	{
		if (released_)
			return;
		if (owner_ !is null)
			owner_.closeStdin(mode);
		else
			release();
	}
}

version (unittest) private immutable emptyNativeHistoryEnv = PreparedNativeHistoryEnv.init;

version (unittest) package(cydo) TaskSessionRunnerHost withTestAdmissionDefaults(TaskSessionRunnerHost host)
{
	if (host.catalogChanged is null)
		host.catalogChanged = (int tid) {};
	if (host.agentForTask is null && host.getTask !is null && host.taskAgent !is null)
	{
		auto getTask = host.getTask;
		auto taskAgent = host.taskAgent;
		host.agentForTask = (int tid) => taskAgent(getTask(tid)).require();
	}
	if (host.runYieldProbe is null)
		host.runYieldProbe = (YieldProbeInput, YieldGitProbes delegate() job) => resolve(job());
	if (host.projectRepo is null)
		host.projectRepo = path => path.length ? probeProjectRepo(path) : ProjectRepoResolution("", false);
	if (host.runLaunchProbe is null)
		host.runLaunchProbe = (LaunchGitProbes delegate() job) => resolve(job());
	if (host.currentNativeHistoryEnv is null)
		host.currentNativeHistoryEnv = () => &emptyNativeHistoryEnv;
	if (host.currentAgentScopeHost is null)
		host.currentAgentScopeHost = () => Nullable!AgentScopeHost.init;
	if (host.taskCreationRefusal is null)
		host.taskCreationRefusal = (const TaskData*) => null;
	if (host.taskTypeLoadRefusal is null)
		host.taskTypeLoadRefusal = (string) => null;
	if (host.permissionSettings is null)
		host.permissionSettings = (const TaskData*) => PermissionSettings.init;
	if (host.catalogChanged is null)
		host.catalogChanged = (int tid) {};
	if (host.shuttingDown is null)
		host.shuttingDown = () => false;
	if (host.resourceTids is null)
		host.resourceTids = delegate int[](int) { return null; };
	if (host.persistFailureText is null)
		host.persistFailureText = (int tid, string failureText) {};
	if (host.appendTaskEvent is null)
		host.appendTaskEvent = host.broadcastTask;
	return host;
}

version (unittest) package(cydo) TaskSessionRunner makeTestTaskSessionRunner(TaskSessionRunnerHost host)
{
	if (host.abandonTreeWork is null)
		host.abandonTreeWork = (int tid) {};
	if (host.failPendingPermissionPromptOnExit is null)
		host.failPendingPermissionPromptOnExit = (int tid) {};
	return new TaskSessionRunner(withTestAdmissionDefaults(host));
}

struct ResourceRouteLease
{
	int owner;
	int tid;
	AgentSession ownerSession;
	AgentSession route;
}

class TaskSessionRunner
{
	package(cydo) struct PendingExit
	{
		ulong token;
		ulong lineage;
		TaskStatus status;
		int exitCode;
		SharedTmpRuns.Run sharedTmpRun;
	}

	version (unittest) package(cydo) void delegate(int, TranslatedEvent) outputEnteredForTest;
	package(cydo) TaskSessionRunnerHost host_;
	private string[][int] shutdownParkedCalls_;
	package(cydo) struct ModelRefusal
	{
		ModelSpec selection;
		string reason;
		bool effortUnsupported;
	}

	package(cydo) struct LiveModelState
	{
		LiveModelStatus phase;
		string reason;
		bool effortUnsupported;
		Nullable!ModelRefusal refusal;
		Nullable!TaskOverrides revert;
		TaskOverrides appliedOverrides;
		bool dirty;
		bool due;
		bool opening;
		NativeModelRefusal nativeRefusal;
		Nullable!ModelSpec settledFor;
	}

	static assert(isOwnedJson!LiveModelState);

	package(cydo) struct SessionBinding
	{
		AgentSession session;
		Agent agent;
		NativeHistoryProfile profile;
		SessionConfig sessionConfig;
		bool[TaskResource] reportedUnmappedResourceViolations;
		Object resourceDiagnosticScope;
		Promise!void startup;
		bool promptSubmitted;
		bool provisionalWake;
		LiveModelState liveModel;
		bool readOnly;
	}
	private SessionBinding[int] sessions_;
	private DailyDiskCleanup dailyDiskCleanup_;
	private LiveUsageBinding[int] liveUsageBindings_;
	package(cydo) SharedTmpRuns sharedTmpRuns_;
	private final class RunHostBinding
	{
		NativeRunHost host;
		NativeRunWatch[int] watches;

		this(NativeRunHost host) { this.host = host; }

		void cancel()
		{
			foreach (watch; watches)
				watch.cancel();
		}
	}

	private RunHostBinding[int] runHosts_;

	private AgentSession[int][int] resourceSessions_;
	private Rebindable!(immutable(SharedTmpBaseline))[int] sharedTmpBaselines_;
	private ulong nextIncarnation_;
	private LiveHistoryBinding[int] liveHistoryBindings_;
	private NativeHistorySourceOperation[int] forkSourceOperations_;
	private Promise!void sessionDrain_;
	private Promise!LaunchGitProbes[string] probesInFlight_;
	private ulong nextGateToken_;
	private PendingExit[int] pendingExits_;
	private WorktreeLock worktreeLock_;
	private void delegate(int, string) failQueuedDelivery_;
	private ulong[int] unadmittedTurns_;

	void installWorktreeLock(void delegate(int, string) failQueuedDelivery)
	{
		assert(worktreeLock_ is null);
		failQueuedDelivery_ = failQueuedDelivery;
		worktreeLock_ = new WorktreeLock(WorktreeLockHost(
			state: &lockTaskState,
			tasksForKey: (int key) {
				int[] matches;
				foreach (tid; host_.snapshotTaskIds())
					if (auto task = host_.getTask(tid))
						if (lockKey(task) == key)
							matches ~= tid;
				return matches;
			},
			onNextTick: (void delegate() callback) { onNextTick(socketManager, callback); },
			queueChanged: host_.catalogChanged,
			unadmitted: (int tid, int key, int holder, string cause) {
				auto task = requireTask(tid, "Unadmitted task must exist");
				const generation = task.turns.generation;
				if (auto reported = tid in unadmittedTurns_)
					if (*reported == generation)
						return;
				unadmittedTurns_[tid] = generation;
				infof("worktree-lock unadmitted tid=%d k=%d holder=%d cause=%s", tid, key, holder, cause);
			},
		));
		host_.conditionWaits().bindWorktreeLock(worktreeLock_, &scheduleWorktreeSweep);
	}

	@property WorktreeLock worktreeLock() { return worktreeLock_; }

	/// Install the lock with the notifications app.d wires for it.
	version (unittest) private void installTestWorktreeLock(ref TaskTable tasks)
	{
		host_.catalogChanged = &scheduleWorktreeSweep;
		installWorktreeLock((int tid, string reason) {});
		tasks.bindObserver(observeWorktrees(new UnpublishedCatalog));
	}

	/// Every change to a task reaches this. An idle task in a worktree that
	/// nobody holds or waits for has nothing to settle.
	void scheduleWorktreeSweep(int tid)
	{
		if (worktreeLock_ is null)
			return;
		if (auto task = host_.getTask(tid))
		{
			const key = lockKey(task);
			if (worktreeLock_.tracks(key) || (key && working(task)))
				worktreeLock_.schedule(key);
		}
	}

	CatalogObserver observeWorktrees(CatalogObserver next)
	{
		return new WorktreeLockObserver(&scheduleWorktreeSweep, next);
	}

	void admitWorktree(int tid, AdmissionOrigin origin, void delegate() grant, void delegate() cancel)
	{
		if (worktreeLock_ is null)
			grant();
		else
			worktreeLock_.acquire(tid, origin, grant, cancel);
	}

	Promise!SubmissionOutcome admitInitialStart(int tid, lazy Promise!SubmissionOutcome submit)
	{
		auto result = new Promise!SubmissionOutcome;
		admitWorktree(tid, AdmissionOrigin.singleton, {
			resolve().then(() => submit).then((SubmissionOutcome outcome) { result.fulfill(outcome); },
				(Exception error) { result.reject(error); }).ignoreResult();
		}, { result.fulfill(SubmissionOutcome(new SessionSubmissionCancelled("Task start cancelled"))); });
		return result;
	}

	void cancelWorktreeAdmission(int tid, string reason)
	{
		if (worktreeLock_ !is null)
			worktreeLock_.cancel(tid, reason);
	}

	void markArchiveQueued(int tid, bool archived)
	{
		auto task = requireTask(tid, "Archive requires a task");
		task.archiving = true;
		task.archivingTo = archived;
	}

	void updateArchiveState(TaskData* task, bool archived, bool archiving)
	{
		task.archived = archived;
		task.archiving = archiving;
		task.archivingTo = archived;
		if (worktreeLock_ is null)
			return;
		if (archived && archiving)
			cancelWorktreeAdmission(task.tid, "archive");
		else if (archived)
			failQueuedDelivery_(task.tid, "Task was archived");
		else
			host_.pump(task.tid);
	}

	/// Whether the task has work in progress or may start more without a new
	/// admission. Each input marks the task as changed when it changes.
	private bool working(TaskData* task)
	{
		if (task.turns.busy || task.status == TaskStatus.sleeping
			|| (host_.conditionWaits !is null && host_.conditionWaits().commandRetiring(task.tid))
			|| task.tid in endScans_
			|| (task.tid in pendingExits_ && !worktreeLock_.queued(task.tid, AdmissionOrigin.exitChecks)))
			return true;
		auto session = sessionForTask(task.tid);
		return session !is null && (task.pendingContinuation !is null
			|| (session.backgroundWorkObservable && observedBackgroundWork(session).length != 0));
	}

	private LockTaskState lockTaskState(int tid)
	{
		auto task = host_.getTask(tid);
		if (task is null)
			return LockTaskState.init;
		return LockTaskState(
			key: lockKey(task),
			writer: taskWritesWorktree(task),
			pausedUnmapped: task.paused && sessionForTask(tid) is null,
			waitingCarrier: task.turns.waitingLockCarrier,
			admittedCall: task.turns.admittedTool,
			working: working(task),
			pendingClose: task.processQueue !is null && task.sessionEndPending && !exitKeepsStatus(task.status),
			cause: task.turns.continuedWork ? "continued" : task.turns.userOwned ? "user" : "native",
			waitStartedAt: task.conditionWait.isNull ? 0 : task.conditionWait.get.startedAt,
		);
	}

	private Promise!void admitNativeTool(int tid, int callerTid, AgentSession owner, ToolAdmissionRequest request)
	{
		string caller = to!string(callerTid);
		if (request.nativeResourceId.length)
		{
			caller = null;
			foreach (resourceTid; host_.resourceTids(tid))
			{
				auto resource = requireTask(resourceTid, "Indexed resource requires a task").resource;
				if (resource.id == request.nativeResourceId)
				{
					caller = to!string(resourceTid);
					break;
				}
			}
		}
		auto result = new Promise!void;
		auto requestedAt = MonoTime.currTime;
		bool pinned, denied;
		void deny()
		{
			denied = true;
			infof("tool-gate tid=%s owner=%d item=%s denied waited_ms=%d held_ms=0",
				caller, tid, request.toolUseId, (MonoTime.currTime - requestedAt).total!"msecs");
			result.reject(new SessionSubmissionCancelled("Tool permission was cancelled"));
		}
		bool canAdmit()
		{
			if (host_.shuttingDown() || !canWrite(tid, owner))
				return false;
			auto task = requireTask(tid, "Native tool owner must exist");
			return !task.treeKilled && !task.turns.interrupting;
		}
		if (!canAdmit())
		{
			deny();
			return result;
		}
		if (request.cancellation !is null)
			request.cancellation.canSend = &canAdmit;
		admitWorktree(tid, AdmissionOrigin.toolGate, {
			if (!canAdmit())
			{
				deny();
				return;
			}
			requireTask(tid, "Native tool owner must exist").admitLockTool(request.toolUseId, caller);
			pinned = true;
			infof("tool-gate tid=%s owner=%d item=%s admitted waited_ms=%d held_ms=0",
				caller, tid, request.toolUseId, (MonoTime.currTime - requestedAt).total!"msecs");
			result.fulfill();
		}, &deny);
		if (!pinned && !denied)
			infof("tool-gate tid=%s owner=%d item=%s held waited_ms=0 held_ms=0", caller, tid, request.toolUseId);
		if (request.cancellation !is null)
			request.cancellation.onCancel = {
				if (pinned)
					requireTask(tid, "Native tool owner must exist").settleLockTool(request.toolUseId);
				else
					worktreeLock_.cancel(tid, "permission-withdrawn", &deny);
			};
		return result;
	}

	private void observeWorktreeOutput(TaskData* task, TranslatedEvent event, bool assistantWork)
	{
		if (worktreeLock_ is null)
			return;
		switch (translatedEventHead(event.translated).type)
		{
			case "item/started":
				auto item = translatedEventAs!ItemStartedEvent(event.translated);
				if (item.item_type == "tool_use" && item.tool_server == "cydo"
					&& !item.is_replay && !item.is_synthetic)
					task.observeLockAnnouncement(item.item_id, item.name);
				break;
			case "turn/stop":
				task.observeLockStepStop();
				break;
			case "item/result":
				task.settleLockTool(translatedEventAs!ItemResultEvent(event.translated).item_id);
				break;
			default: break;
		}
		if (assistantWork && !event.toolStartRequiresAdmission)
			task.observeLockWork();
	}
	/// The seeded mailbox explorer drives the real observation and admission
	/// paths with fake sessions, without launching an agent process.
	version (unittest) package(cydo) void observeTestOutput(int tid, TranslatedEvent event)
	{
		observeWorktreeOutput(requireTask(tid, "Observed task must exist"), event,
			isAssistantTurnWork(event));
	}

	version (unittest) package(cydo) void installTestToolAdmission(int tid, ToolAdmissionSession session)
	{
		session.onToolAdmission = request => admitNativeTool(tid, tid, session, request);
	}
	private struct EndScan { ulong token; void delegate() ready; }
	package(cydo) EndScan[int] endScans_;

	private void pauseAvailabilityChanged(int tid)
	{
		scheduleWorktreeSweep(tid);
		if (host_.pauseAvailabilityChanged)
			host_.pauseAvailabilityChanged(tid);
	}

	private TaskProcessQueue observeProcessQueue(TaskData* task)
	{
		auto queue = task.processQueue;
		if (host_.pauseAvailabilityChanged || worktreeLock_ !is null)
		{
			auto tid = task.tid;
			queue.observePendingChanges(() => pauseAvailabilityChanged(tid));
		}
		return queue;
	}

	version (unittest) package(cydo) bool hasPendingExit(int tid)
	{
		return (tid in pendingExits_) !is null;
	}

	version (unittest) package(cydo) void seedCleanPendingExitForTest(int tid, string sharedTmpPath)
	{
		auto task = requireTask(tid, "Pending exit task must exist");
		assert(sessionForTask(tid) is null && host_.hasLiveBatchOwner(tid));
		auto run = sharedTmpRuns_.start(sharedTmpPath, tid, (int) => 0);
		sharedTmpRuns_.markExited(run);
		beginPendingExit(tid, PendingExit(++nextGateToken_,
			task.history.lineage, task.status, 0, run));
	}

	private void beginPendingExit(int tid, PendingExit exit)
	{
		assert(tid !in pendingExits_);
		pendingExits_[tid] = exit;
		pauseAvailabilityChanged(tid);
		host_.catalogChanged(tid);
	}

	private void removePendingExit(int tid)
	{
		assert(tid in pendingExits_);
		pendingExits_.remove(tid);
		pauseAvailabilityChanged(tid);
		host_.catalogChanged(tid);
	}

	void discardPendingExit(int tid)
	{
		if (auto pending = tid in pendingExits_)
		{
			sharedTmpRuns_.finish(pending.sharedTmpRun);
			removePendingExit(tid);
		}
	}

	void settlePendingExit(int tid)
	{
		auto pending = tid in pendingExits_;
		if (pending is null)
			return;
		auto exitCode = pending.exitCode;
		discardPendingExit(tid);
		finishTaskExit(tid, exitCode, null);
	}

	this(TaskSessionRunnerHost host)
	{
		assert(host.currentNativeHistoryEnv !is null, "Task session runner requires currentNativeHistoryEnv");
		assert(host.taskCreationRefusal !is null, "Task session runner requires taskCreationRefusal");
		assert(host.permissionSettings !is null, "Task session runner requires permissionSettings");
		assert(host.resourceTids !is null, "Task session runner requires resourceTids");
		host_ = host;
		if (host_.evaluateDiskUsage is null)
			host_.evaluateDiskUsage = (tid, baseline) => measureDiskUsageAsync(diskScanInput(tid, baseline));
		if (host_.runYieldProbe is null)
			host_.runYieldProbe = (YieldProbeInput, YieldGitProbes delegate() job) => threadAsync(job);
		if (host_.runLaunchProbe is null)
			host_.runLaunchProbe = (LaunchGitProbes delegate() job) => threadAsync(job);
		version (unittest)
		{
			if (host_.hasOutstandingWork is null)
				host_.hasOutstandingWork = (int) => false;
			if (host_.awaitsUserAnswer is null)
				host_.awaitsUserAnswer = (int) => false;
			if (host_.breakWaitCycles is null)
				host_.breakWaitCycles = (int, AgentSession) => false;
			if (host_.nativeTitleObserved is null)
				host_.nativeTitleObserved = (int, string) {};
			if (host_.dropOwedWaitNotice is null)
				host_.dropOwedWaitNotice = (int) {};
		}
		assert(host_.nativeTitleObserved !is null, "Task session runner requires nativeTitleObserved");
		assert(host_.dropOwedWaitNotice !is null, "Task session runner requires dropOwedWaitNotice");
	}

	private void completeIdleSubtask(TaskData* task)
	{
		assert(task.relationType == "subtask" && task.turns.quiescent);
		host_.persistResultText(task.tid, task.resultText);
		host_.transitionTaskFrom(task.tid,
			[TaskStatus.active, TaskStatus.alive, TaskStatus.waiting],
			TaskStatus.completed, TaskNotificationChange.preserve);
	}

	private bool exitStillAwaited(int tid, PendingExit pending)
	{
		auto task = host_.getTask(tid);
		return task !is null
			&& task.history.lineage == pending.lineage
			&& task.status == pending.status
			&& !task.archived && !task.sessionKilled && !task.treeKilled
			&& sessionForTask(tid) is null && !task.processQueue.alivePending
			&& host_.hasLiveBatchOwner(tid);
	}

	// Persist the outcome and the marker that opens the gate window together.
	private void beginYieldWindow(TaskData* task)
	{
		if (task.turns.yielded)
			return;
		host_.persistYieldedOutcome(task.tid, task.resultText);
		task.yieldTurn();
	}

	private bool inYieldGateWindow(const TaskData* task)
	{
		return task.turns.yielded && host_.hasLiveBatchOwner(task.tid);
	}

	void settleFailedOutcome(int tid, string reason, string fallback)
	{
		auto task = requireTask(tid, "Settled outcome task must exist");
		assert(!task.paused, "A paused task cannot settle a failed turn or submission");
		task.recordFailure(reason, fallback);
		host_.transitionTaskFrom(tid,
			[TaskStatus.pending, TaskStatus.active, TaskStatus.alive, TaskStatus.waiting,
				TaskStatus.completed, TaskStatus.sleeping], TaskStatus.failed, TaskNotificationChange.preserve);
		host_.recordChildTerminal(tid);
	}

	private enum failedTurnSubject = "Agent turn failed";
	private enum unexpectedExitSubject = "Process exited unexpectedly";

	private static string turnFailureReason(string translated, TurnEndReason endReason)
	{
		import std.array : join;

		@JSONPartial struct ErrorDetails
		{
			@JSONOptional string subtype;
			@JSONOptional string[] errors;
		}

		auto details = translatedEventAs!ErrorDetails(translated);
		string termination;
		final switch (endReason)
		{
		case TurnEndReason.unspecified:
		case TurnEndReason.completed: break;
		case TurnEndReason.interrupted: termination = "Interrupted"; break;
		case TurnEndReason.hook_stopped: termination = "Stopped by hook"; break;
		case TurnEndReason.context_limit: termination = "Context limit reached"; break;
		case TurnEndReason.max_turns: termination = "Turn limit reached"; break;
		case TurnEndReason.auto_mode_stopped: termination = "Stopped by auto mode"; break;
		}
		return failureNote(details.errors.join("\n"),
			failureNote(termination, failureNote(details.subtype, failedTurnSubject)));
	}

	private static string memoryKillLimitError(MemoryKillNotice notice)
	{
		return notice.reason() ~ "; automatic resume limit of "
			~ maxMemoryKillResumes.to!string ~ " reached";
	}

	private void refuseYield(int tid, GateFinding finding)
	{
		auto owner = sessionForTask(tid);
		admitWorktree(tid, AdmissionOrigin.gateRetry, {
			auto task = host_.getTask(tid);
			if (task is null || task.treeKilled || task.archived || host_.shuttingDown()
				|| (owner !is null && !canWrite(tid, owner)))
				return;
			host_.markYieldGateNagged(tid, finding.gate);
			host_.requestYieldGateRetry(tid, finding);
		}, () {});
	}

	version (unittest) package(cydo) void retryTestYieldGate(int tid)
	{
		refuseYield(tid, GateFinding.init);
	}

	private void removeEndScan(int tid)
	{
		if (endScans_.remove(tid))
			host_.catalogChanged(tid);
	}

	bool endChecksQueued(int tid)
	{
		return worktreeLock_ !is null && worktreeLock_.queued(tid, AdmissionOrigin.endChecks);
	}

	private void runEndGates(int tid)
	{
		auto task = requireTask(tid, "End gates require a live task");
		if (worktreeLock_ !is null && worktreeLock_.queued(tid, AdmissionOrigin.gateRetry))
			return;
		if (!task.firstSubmissionAccepted || task.turns.failed || task.nativeUndoBlocksDelivery)
			return endTask(tid);
		if (auto scan = tid in endScans_)
		{
			if (auto ready = scan.ready)
			{
				scan.ready = null;
				ready();
			}
			return;
		}
		if (endChecksQueued(tid))
			return;
		auto session = sessionForTask(tid);
		bool queued;
		admitWorktree(tid, AdmissionOrigin.endChecks, {
			if (sessionForTask(tid) !is session || !task.turns.quiescent
				|| sessionEnding(tid) || task.treeKilled || task.archived || host_.shuttingDown())
				return;
			if (queued && host_.pumpEndSubmission !is null && host_.pumpEndSubmission(tid))
				return;
			if (!host_.pump(tid))
				startEndGates(task);
		}, () {});
		queued = endChecksQueued(tid);
	}

	private void startEndGates(TaskData* task)
	{
		const tid = task.tid;
		const token = ++nextGateToken_;
		const incarnation = task.sessionIncarnation;
		endScans_[tid] = EndScan(token);
		host_.catalogChanged(tid);
		bool stillCurrent()
		{
			auto scan = tid in endScans_;
			auto current = host_.getTask(tid);
			if (scan !is null && scan.token == token)
			{
				if (current !is null && current.sessionIncarnation == incarnation
					&& !current.archived && !current.sessionKilled
					&& !current.treeKilled && !current.turns.turnOpen && !sessionEnding(tid))
					return true;
				removeEndScan(tid);
			}
			tracef("Discarding stale End gate evaluation for tid=%d token=%s", tid, token);
			return false;
		}
		void acceptResult(void delegate() ready)
		{
			if (!stillCurrent())
				return;
			endScans_[tid].ready = {
				if (stillCurrent())
					ready();
			};
			resettleIdle(tid);
		}
		assert(task.launch !is null, "End gates run for a task with a live launch");
		auto sharedTmpPath = task.launch.sandbox.sharedTmpPath;
		auto context = GateContext(tid, task.launch.sandbox.isolate_filesystem, sharedTmpBaseline(tid),
			() => sharedTmpRuns_.current(sharedTmpPath, tid));
		runYieldGates(endGates(), context, &acceptResult, () => removeEndScan(tid),
			() => endTask(tid), (Exception e, string subject) {
			failGateEvaluation(tid, e, subject);
			endTask(tid);
		});
	}

	private EndGate[] endGates()
	{
		return [
			EndGate([outputsGate, worktreeBranchGate], &evaluateCoreGate, "Pre-yield check failed", true),
			EndGate([diskCleanupGate], &evaluateDiskCleanupGate, "Disk usage evaluation failed"),
		];
	}

	private Promise!(Nullable!GateFinding) evaluateCoreGate(GateContext context)
	{
		auto input = yieldProbeInput(context.tid);
		return host_.runYieldProbe(input, makeYieldProbeJob(input))
			.then((YieldGitProbes probes) => checkYieldGates(input, probes));
	}

	private Promise!(Nullable!GateFinding) evaluateDiskCleanupGate(GateContext context)
	{
		auto task = requireTask(context.tid, "Yield gates require an existing task");
		auto config = diskCleanupConfig(task);
		if (!config.on_exit)
			return resolve(Nullable!GateFinding.init);
		auto threshold = config.threshold_bytes;
		auto paths = diskDisplayPaths(task, context.isolateFilesystem);
		auto sharedTmpRun = context.sharedTmpRun();
		return host_.evaluateDiskUsage(context.tid, context.baseline)
			.then((DiskEvaluation evaluation) => checkDiskCleanupGate(evaluation, threshold,
				paths.taskDir, paths.temporaryDir, paths.sharedTmpDir, paths.hostTemporaryDir,
				sharedTmpRun.observedExclusivity));
	}

	package(cydo) void runYieldGates(EndGate[] gates, GateContext context,
		void delegate(void delegate() ready) acceptResult,
		void delegate() finishChecks,
		void delegate() pass, void delegate(Exception, string) fail)
	{
		auto tid = context.tid;
		assert(!requireTask(tid, "Yield gates require an existing task").paused,
			"Paused task must not run yield gates");
		void runFrom(size_t index)
		{
			if (index == gates.length)
			{
				finishChecks();
				pass();
				return;
			}
			auto gate = gates[index];
			if (!gate.alwaysRuns
				&& gate.ids.all!(id => host_.getTask(tid).naggedYieldGates.contains(id)))
				return runFrom(index + 1);
			void failed(Exception e)
			{
				acceptResult({
					finishChecks();
					fail(e, gate.failureSubject);
				});
			}
			Promise!(Nullable!GateFinding) pending;
			try
				pending = gate.evaluate(context);
			catch (Exception e)
				pending = reject!(Nullable!GateFinding)(e);
			pending.then((Nullable!GateFinding finding) {
				acceptResult({
					if (shouldRetryYieldGate(host_.getTask(tid).naggedYieldGates, finding))
					{
						finishChecks();
						refuseYield(tid, finding.get);
					}
					else
						runFrom(index + 1);
				});
			}, &failed).except(&failFast).ignoreResult();
		}
		runFrom(0);
	}

	void refreshDailyDiskCleanup()
	{
		auto schedules = host_.taskTypeCatalog.loadedDiskCleanupSchedules();
		void due(string[] times)
		{
			dailyDiskCleanupDue(times, schedules);
		}
		if (dailyDiskCleanup_ is null)
			dailyDiskCleanup_ = new DailyDiskCleanup(DailyDiskCleanupClock.local(), &due);
		dailyDiskCleanup_.refresh(schedules.times(), &due);
	}

	private bool dailyDiskCleanupEligible(TaskData* task, AgentSession owner)
	{
		return !host_.shuttingDown() && task.firstSubmissionAccepted && !task.archived && !task.archiving && !task.paused
			&& !task.treeKilled && !task.sessionKilled && !task.turns.endRequested
			&& !task.hasPendingWait && !task.exitRequested
			&& (task.parentTid == 0 || host_.isSingletonTask(task))
			&& (task.status == TaskStatus.alive || task.status == TaskStatus.active || task.status == TaskStatus.waiting)
			&& canWrite(task.tid, owner);
	}

	private void dailyDiskCleanupDue(string[] times, TaskTypeCatalog.DiskCleanupSchedules schedules)
	{
		foreach (tid; sessions_.keys)
		{
			auto task = requireTask(tid, "Mapped task must exist");
			auto owner = sessionForTask(tid);
			if (dailyDiskCleanupEligible(task, owner) && times.canFind(schedules.time(task.projectPath, task.taskType)))
				scanScheduledDiskUsage(tid, owner);
		}
	}

	private void scanScheduledDiskUsage(int tid, AgentSession owner)
	{
		void scanFailed(Exception error)
		{
			if (host_.getTask(tid) !is null && !host_.shuttingDown())
				host_.appendTaskDiagnostic(tid, "Scheduled disk usage check failed", error.msg,
					TaskDiagnosticSeverity.warning);
		}
		void sendFailed(Exception error)
		{
			if (host_.getTask(tid) !is null && !host_.shuttingDown())
				host_.appendTaskDiagnostic(tid, "Failed to request scheduled disk cleanup", error.msg,
					TaskDiagnosticSeverity.warning);
		}
		Promise!DiskEvaluation scan;
		try
			scan = host_.evaluateDiskUsage(tid, sharedTmpBaseline(tid));
		catch (Exception error)
			return scanFailed(error);
		scan.then((DiskEvaluation evaluation) {
			auto task = host_.getTask(tid);
			if (task is null || !dailyDiskCleanupEligible(task, owner)
				|| !diskCleanupWarranted(evaluation, diskCleanupConfig(task).threshold_bytes))
				return resolve();
			admitWorktree(tid, AdmissionOrigin.diskCleanup, {
				auto current = host_.getTask(tid);
				if (current is null || !dailyDiskCleanupEligible(current, owner)
					|| !diskCleanupWarranted(evaluation, diskCleanupConfig(current).threshold_bytes))
					return;
				string[string] vars;
				try
				{
					auto paths = diskDisplayPaths(tid);
					vars = diskCleanupVars(evaluation, DiskCleanupTrigger.scheduled, paths.taskDir,
						paths.temporaryDir, paths.sharedTmpDir, paths.hostTemporaryDir, liveSharedTmpExclusivity(tid));
				}
				catch (Exception error)
				{
					sendFailed(error);
					return;
				}
				host_.sendScheduledDiskCleanup(tid, owner, vars).then((SubmissionOutcome outcome) {
					if (outcome.rejection !is null)
						sendFailed(outcome.rejection);
				}).except(&failFast).ignoreResult();
			}, () {});
			return resolve();
		}, (Exception error) {
			scanFailed(error);
			return resolve();
		}).except(&failFast).ignoreResult();
	}

	version (unittest) package(cydo) void runScheduledDiskCleanupForTest(int tid)
	{
		scanScheduledDiskUsage(tid, sessionForTask(tid));
	}

	struct DiskDisplayPaths
	{
		string taskDir;
		string temporaryDir;
		string sharedTmpDir;
		string hostTemporaryDir;
	}

	DiskDisplayPaths diskDisplayPaths(TaskData* task, bool isolateFilesystem)
	{
		auto sharedTmpPath = host_.resolveSharedTmpPath(task.tid);
		return DiskDisplayPaths(host_.taskDir(task),
			taskTmpAgentPath(sharedTmpPath, task.tid, isolateFilesystem),
			isolateFilesystem ? "/tmp" : sharedTmpPath,
			taskTmpHostPath(sharedTmpPath, task.tid));
	}

	DiskDisplayPaths diskDisplayPaths(int tid)
	{
		auto task = requireTask(tid, "Disk display paths require an existing task");
		assert(task.launch !is null, "Disk display paths are read for a task with a live launch");
		return diskDisplayPaths(task, task.launch.sandbox.isolate_filesystem);
	}

	private void failGateEvaluation(int tid, Exception e, string subject)
	{
		auto task = host_.getTask(tid);
		settleFailedOutcome(tid, e.msg, subject);
		host_.appendTaskDiagnostic(tid, subject, task.failureText);
	}

	private void finishTaskExit(int tid, int exitCode, string stderr)
	{
		auto current = host_.getTask(tid);
		bool deliveredPendingSubTask = false;
		bool statusWasAlreadyTarget = false;
		if (!exitKeepsStatus(current.status) && exitCode == 0 && !current.sessionKilled
			&& !current.turns.failed && host_.hasLiveBatchOwner(tid))
			deliveredPendingSubTask = host_.finalizeCompletedSubTask(tid);
		else
		{
			statusWasAlreadyTarget = applyStoppedTaskStatus(tid, current, exitCode, stderr,
				host_.transitionTaskFrom);
			if (statusWasAlreadyTarget || current.status != TaskStatus.completed)
				deliveredPendingSubTask = host_.recordChildTerminal(tid);
		}

		current = host_.getTask(tid);
		if (current is null)
			return;

		if (!deliveredPendingSubTask && statusWasAlreadyTarget)
			host_.catalogChanged(tid);
	}

	bool canWrite(int tid, AgentSession target)
	{
		return target !is null && sessionForTask(tid) is target
			&& writableBinding(*requireTask(tid, "Mapped task must exist"), target);
	}

	static bool writableBinding(ref TaskData task, AgentSession session)
	{
		return session !is null && !task.sessionEndPending && !session.inputClosed;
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
		return task.sessionEndPending;
	}

	Promise!void wakeSession(int tid, TaskWakeWrite write,
		void delegate(Exception) onRejected = null, AgentSession owner = null, bool userReopen = false)
	{
		auto task = host_.getTask(tid);
		if (task is null)
		{
			auto error = new TaskWakeFailed(new Exception("Task not found"));
			if (onRejected !is null)
				onRejected(error);
			return reject!(void, Exception)(error);
		}
		auto queue = observeProcessQueue(task);
		const generation = task.treeKillGeneration;
		Promise!void refuse(Exception error)
		{
			if (onRejected !is null)
				onRejected(error);
			return reject!(void, Exception)(error);
		}
		if (task.treeKilled && !userReopen)
			return refuse(new SessionSubmissionCancelled("Task was killed"));

		Promise!void grant()
		{
			auto current = host_.getTask(tid);
			if (current is null)
				throw new TaskWakeFailed(new Exception("Task not found"));
			if (current.treeKillGeneration != generation)
				throw new SessionStartSuperseded("Task was killed");
			if (owner !is null && !canWrite(tid, owner))
				throw new SessionSubmissionCancelled("End gate lost its session");
			auto session = sessionForTask(tid);
			assert(session !is null);
			if (current.treeKilled)
			{
				if (!userReopen || !canWrite(tid, session))
					throw new SessionSubmissionCancelled("Task was killed");
				current.treeKilled = false;
				current.pendingContinuation = null;
				host_.openToolCalls(tid);
			}
			return write(session);
		}

		if (queue.taskDeleted)
			return refuse(new TaskWakeFailed(new Exception("Task not found")));
		return queue.requestAlive(&grant, onRejected, owner !is null,
			userReopen ? Nullable!ulong(generation) : Nullable!ulong.init);
	}

	Promise!void startTask(int tid, void delegate() onGrant = null, bool userReopen = false,
		bool allowSleeping = false)
	{
		Promise!void awaitStartup(AgentSession session)
		{
			if (session.publishedInputState != InputState.starting)
				return resolve();
			auto binding = &sessions_[tid];
			if (binding.startup is null)
				binding.startup = new Promise!void;
			return binding.startup;
		}

		auto task = requireTask(tid, "Start requires an existing task");
		enforce(allowSleeping || task.status != TaskStatus.sleeping, "Use Wake to end the wait");
		if (!task.treeKilled)
			if (auto session = writableSession(tid))
				return awaitStartup(session);
		return wakeSession(tid, (AgentSession session) {
			auto startup = awaitStartup(session);
			if (onGrant !is null)
				onGrant();
			return startup;
		}, userReopen: userReopen);
	}

	private static string startupExitReason(AgentSession session, string stderr)
	{
		auto failure = session.execFailure;
		return failure.isNull ? failureNote(session.startupFailure, failureNote(stderr, "Session exited during startup"))
			: execFailureMessage(failure.get);
	}

	private static bool exitWasRequested(const ref TaskData task)
	{
		return task.sessionKilled || task.exitRequested || task.undoStopInProgress;
	}

	private void publishMappedSessionHistoryOperations(int tid, AgentSession session)
	{
		if (session !is null && sessionForTask(tid) is session &&
			host_.broadcastHistoryOperations !is null && !host_.shuttingDown())
		{
			const copilot = cast(CopilotSession) session !is null;
			if (cast(NativeHistoryMutationSession) session !is null)
				host_.catalogChanged(tid);
			if (copilot)
				markCopilotChildInputChanged(tid);
			host_.broadcastHistoryOperations(tid);
		}
	}

	private void codexOwnerKilled(int tid, AgentSession session)
	{
		auto current = host_.getTask(tid);
		if (sessionForTask(tid) is session)
		{
			current.sessionKilled = true;
			if (!host_.shuttingDown())
				pauseAvailabilityChanged(tid);
		}
	}

	Promise!void requestDead(int tid, void delegate() granted = null,
		EndMode mode = EndMode.finishTurn, bool intentional = true, bool userEnd = false)
	{
		return requestDeadImpl(tid, granted, mode, intentional, userEnd);
	}

	Promise!void requestDead(int tid, Promise!void delegate() granted,
		EndMode mode = EndMode.finishTurn, bool intentional = true, bool userEnd = false)
	{
		return requestDeadImpl(tid, granted, mode, intentional, userEnd);
	}

	private Promise!void requestDeadImpl(Grant)(int tid, Grant granted,
		EndMode mode, bool intentional, bool userEnd)
	{
		auto task = requireTask(tid, "Task must exist when requesting exit");
		auto session = sessionForTask(tid);
		if (session !is null)
			task.exitRequested |= intentional;
		return queueDead(task, session, granted, true,
			TaskProcessQueue.DeadIntent(mode, userEnd, unexpected: !intentional));
	}

	Promise!void waitForTaskExit(int tid, void delegate() granted)
	{
		auto task = requireTask(tid, "Task must exist when waiting for exit");
		return queueDead(task, sessionForTask(tid), granted, false, TaskProcessQueue.DeadIntent.init);
	}

	private Promise!void queueDead(Grant)(TaskData* task, AgentSession session, Grant granted,
		bool supersedes, TaskProcessQueue.DeadIntent intent)
	{
		const wasEnding = sessionEnding(task.tid);
		// A requested Dead ends the writable session that owns the idle wait.
		task.setIdleWaitingOnCydo(false);
		auto pending = observeProcessQueue(task).requestDead(granted, supersedes, intent, task.sessionIncarnation);
		if (worktreeLock_ !is null && supersedes)
			worktreeLock_.cancelHeldTools(task.tid, "session-ending");
		if (!wasEnding)
		{
			// A pending Dead barrier masks readiness before the exit grant.
			if (session !is null && !task.sessionKilled)
				host_.catalogChanged(task.tid);
			publishMappedSessionHistoryOperations(task.tid, session);
		}
		return pending;
	}

	private Object coldResourceDiagnosticScope_;

	bool noteUnmappedResourceViolation(int owner, TaskResource resource)
	{
		auto binding = owner in sessions_;
		if (binding is null)
			return true;
		if (resource in binding.reportedUnmappedResourceViolations)
			return false;
		binding.reportedUnmappedResourceViolations[resource] = true;
		return true;
	}

	Object resourceDiagnosticScope(int owner, TaskResource resource)
	{
		auto binding = owner in sessions_;
		if (binding is null)
		{
			if (coldResourceDiagnosticScope_ is null)
				coldResourceDiagnosticScope_ = new Object;
			return coldResourceDiagnosticScope_;
		}
		if (resource in binding.reportedUnmappedResourceViolations)
			return null;
		if (binding.resourceDiagnosticScope is null)
			binding.resourceDiagnosticScope = new Object;
		return binding.resourceDiagnosticScope;
	}

	SessionBinding* sessionBinding(int tid)
	{
		return tid in sessions_;
	}

	int[] liveModelTaskIds()
	{
		import std.algorithm : sort;

		auto ids = sessions_.keys;
		ids.sort;
		return ids;
	}

	version (unittest) Nullable!TaskLiveModel liveModelView(int tid)
	{
		Nullable!TaskLiveModel view;
		snapshotSession(tid, &view);
		return view;
	}

	bool liveModelHoldsOutbox(int tid)
	{
		auto binding = sessionBinding(tid);
		return binding !is null && (binding.liveModel.due || binding.liveModel.phase == LiveModelStatus.applying);
	}

	bool modelApplied(int tid, AgentSession owner, ModelSpec pair)
	{
		auto binding = sessionBinding(tid);
		if (binding is null || binding.session !is owner)
			return false;
		binding.sessionConfig.model = pair.model;
		binding.sessionConfig.effort = pair.effort;
		return true;
	}

	final AgentSession sessionForTask(int tid) => snapshotSession(tid, null);

	final AgentSession snapshotSession(int tid, Nullable!TaskLiveModel* liveModel)
	{
		auto binding = sessionBinding(tid);
		auto session = binding is null ? null : binding.session;
		if (liveModel !is null)
		{
			if (session !is null && session.alive && !binding.liveModel.opening)
			{
				auto state = &binding.liveModel;
				auto model = binding.sessionConfig.model;
				auto effort = binding.sessionConfig.effort;
				*liveModel = TaskLiveModel(model.length ? model : "", effort.length ? effort : "",
					state.due ? LiveModelStatus.applying : state.phase, state.due ? null : state.reason,
					!state.due && state.effortUnsupported, state.due ? Nullable!TaskOverrides.init : state.revert);
			}
			else
				liveModel.nullify();
		}
		return session;
	}

	final void recordPromptSubmission(int tid, AgentSession owner)
	{
		auto binding = sessionBinding(tid);
		assert(binding !is null && binding.session is owner);
		binding.promptSubmitted = true;
	}

	private static AgentDriver resourceDriver(TaskResourceKind kind)
	{
		final switch (kind)
		{
		case TaskResourceKind.claude_subagent, TaskResourceKind.claude_pre_undo:
			return AgentDriver.claude;
		case TaskResourceKind.codex_thread:
			return AgentDriver.codex;
		case TaskResourceKind.copilot_subagent:
			return AgentDriver.copilot;
		case TaskResourceKind.agy_subagent:
			return AgentDriver.agy;
		case TaskResourceKind.opencode_session:
			return AgentDriver.opencode;
		case TaskResourceKind.whole_session:
			assert(0, "Whole sessions have no resource driver");
		}
	}

	package(cydo) static string resourceKindSubject(TaskResourceKind kind)
	{
		final switch (kind)
		{
		case TaskResourceKind.claude_subagent:
			return "Claude subagent";
		case TaskResourceKind.claude_pre_undo:
			return "Claude pre-undo";
		case TaskResourceKind.codex_thread:
			return "Codex child thread";
		case TaskResourceKind.copilot_subagent:
			return "Copilot subagent";
		case TaskResourceKind.agy_subagent:
			return "Antigravity subagent";
		case TaskResourceKind.opencode_session:
			return "OpenCode subagent";
		case TaskResourceKind.whole_session:
			assert(0, "Whole sessions have no resource subject");
		}
	}

	final Agent taskAgent(int tid, Agent* configured = null, const(SessionBinding)** resolvedBinding = null)
	{
		auto task = host_.getTask is null ? null : host_.getTask(tid);
		if (task !is null && task.resource.isVirtual)
		{
			auto agent = taskAgent(ownerTid(*task, host_.getTask), configured, resolvedBinding);
			return agent !is null && agent.driver == resourceDriver(task.resource.kind) ? agent : null;
		}
		auto binding = sessionBinding(tid);
		if (resolvedBinding !is null)
			*resolvedBinding = binding;
		if (binding !is null && configured is null)
			return cast(Agent) binding.agent;
		auto agent = host_.taskAgent(host_.getTask(tid)).agent;
		if (configured !is null)
			*configured = agent;
		return binding is null ? agent : cast(Agent) binding.agent;
	}

	final Agent launchAgent(int tid)
	{
		enforce(sessionBinding(tid) is null, "Cannot launch while a task session is mapped");
		return host_.taskAgent(requireTask(tid, "Task does not exist")).require();
	}

	ResolvedNativeHistoryContext resolveHistoryChildDestination(ref TaskData task,
		Agent configured, const ref NativeHistoryProfile source)
	{
		enforce(configured !is null, "History child destination requires a configured agent");
		enforce(configured.driver == source.driver,
			"History children cannot convert between native history drivers");
		if (source.root.length == 0)
		{
			if (task.hasWorktree)
				forkDestinationReadOnly(&task);
			return ResolvedNativeHistoryContext(configured);
		}
		auto context = forkDestinationHistoryContext(&task);
		auto profile = host_.currentNativeHistoryEnv().resolve(*host_.currentConfig(), configured, context);
		enforce(profile.sameHistory(source), "History children cannot move between native history profiles");
		return ResolvedNativeHistoryContext(configured, profile: profile);
	}

	NativeSessionState nativeHistoryState(ref TaskData task)
	{
		auto owner = task.resource.isVirtual ? ownerTid(task, host_.getTask) : task.tid;
		auto mapped = sessionForTask(owner);
		auto route = task.resource.isVirtual ? resourceSessionForTask(task) : null;
		return nativeHistoryState(task, mapped, route);
	}

	private NativeSessionState nativeHistoryState(ref TaskData task, AgentSession mapped, AgentSession route)
	{
		const ownerAlive = mapped !is null && mapped.alive;
		// Native history remains owned by a closing binding until it unmaps.
		if (cast(NativeHistoryMutationSession) mapped !is null
			&& (!ownerAlive || mapped.inputClosed || (!task.resource.isVirtual && !writableBinding(task, mapped))))
			return NativeSessionState.liveBusy;
		if (task.resource.kind == TaskResourceKind.codex_thread)
			return ownerAlive && !task.isRunning(false) && route !is null
				? NativeSessionState.liveReady : NativeSessionState.liveBusy;
		if (task.resource.isVirtual && !ownerAlive)
			return NativeSessionState.dead;
		auto session = task.resource.isVirtual ? route : writableBinding(task, mapped) ? mapped : null;
		if (task.resource.isVirtual && session is null)
			return NativeSessionState.liveBusy;
		if (auto claude = cast(ClaudeCodeSession) session)
			return claude.canRewindConversation
				? NativeSessionState.liveReady : NativeSessionState.liveBusy;
		if (task.nativeUndoBlocksDelivery || nativeHistorySourceOperationInProgress(task.tid))
			return NativeSessionState.liveBusy;
		if (auto copilot = cast(CopilotSession) session)
			return copilot.nativeHistoryBoundaryIdle ? NativeSessionState.liveReady : NativeSessionState.liveBusy;
		if (auto native = cast(NativeHistoryMutationSession) session)
		{
			if (!native.nativeHistoryIdle)
				return NativeSessionState.liveBusy;
			return native.nativeHistoryTreeIdle
				? NativeSessionState.liveReady : NativeSessionState.liveSubtreeBusy;
		}
		return NativeSessionState.dead;
	}

	TaskAdmission admitTaskForUser(ref TaskData task, UserGate gate, OwnHistoryLease own = OwnHistoryLease.none)
	{
		AgentSession session;
		auto admission = admitTask(task, &session);
		const writable = writableBinding(task, session);
		const joining = task.treeKilled ? task.currentUserWakePending : task.processQueue !is null && task.processQueue.alivePending;
		const driver = admission.runtimeAgent is null ? AgentDriver.init : admission.runtimeAgent.driver;
		gate.sleeping = task.status == TaskStatus.sleeping;
		gate.pendingWait = task.hasPendingWait;
		gate.writableSessionAlive = writable && session.alive;
		gate.historyOwned = session !is null;
		assert(own != OwnHistoryLease.mutation || task.historyMutations > 0);
		assert(own != OwnHistoryLease.preview || task.historyOperations > task.historyMutations);
		gate.historyMutations = task.historyMutations > (own == OwnHistoryLease.mutation);
		gate.workflowStartPending = task.workflowStartPending;
		gate.startingDraft = !task.firstSubmissionAccepted && (task.outbox.length || session !is null);
		gate.virtualTask = task.resource.isVirtual;
		gate.nativeHistoryMutation = driver == AgentDriver.codex || driver == AgentDriver.copilot || driver == AgentDriver.agy;
		gate.hasAgentSessionId = task.agentSessionId.length != 0;
		gate.firstSubmissionAccepted = task.firstSubmissionAccepted;
		gate.diskCleanupBusy = task.turns.busy || task.ending || task.turns.endRequested
			|| task.tid in pendingExits_ || task.tid in endScans_;
		gate.treeKilled = task.treeKilled;
		gate.ending = task.ending || (task.processQueue !is null && task.processQueue.deadPending);
		gate.resumeNeedsSessionId = (task.treeKilled || !writable) && !joining;
		admission.forUser(gate);
		return admission;
	}

	TaskActionDecision admitOutboxSend(ref TaskData task)
	{
		return admitTask(task, null, false).decide(TaskAction.send);
	}

	/// Decides config and binding eligibility. A handler can still refuse
	/// request targets or late execution failures. Re-admit after an await and assert
	/// conditions guaranteed by admission. Intrinsic checks cover config and launch
	/// failures. A send refused for an unavailable alias records a launch
	/// failure if the task had no live process. At an asynchronous launch or copy boundary,
	/// recheck typed alias availability and, for a fork handoff, workspace eligibility.
	TaskAdmission admitTask(ref TaskData task, AgentSession* mappedTaskSession = null,
		bool checkRetryableLaunch = true)
	{
		import cydo.workflow.history.operations : nativeHistoryReadinessRefusal, servedNativeHistoryMode, supportsMessageEditing, supportsRawEventEditing;

		auto launchTask = task.resource.isVirtual
			? host_.getTask(ownerTid(task, host_.getTask)) : &task;
		auto selected = host_.taskAgent(launchTask);
		auto binding = sessionBinding(launchTask.tid);
		auto agent = binding is null ? selected.agent : cast(Agent) binding.agent;
		if (task.resource.isVirtual && agent !is null && agent.driver != resourceDriver(task.resource.kind))
			agent = null;
		auto mappedSession = binding is null ? null : cast(AgentSession) binding.session;
		if (mappedTaskSession !is null)
			*mappedTaskSession = task.resource.isVirtual ? sessionForTask(task.tid) : mappedSession;
		const alive = mappedSession !is null && mappedSession.alive;
		auto route = task.resource.isVirtual ? resourceSessionForTask(task) : null;
		const childDeliveryBlocked = task.resource.kind == TaskResourceKind.copilot_subagent
			&& copilotOwnerBlocksChildDelivery(*launchTask, mappedSession);
		auto claude = cast(ClaudeCodeSession) mappedSession;
		auto support = taskCapabilities(task, agent, alive, route !is null,
			route !is null && routeInputOpen(launchTask.tid, task.tid, route),
			mappedSession !is null && mappedSession.inputClosed,
			claude !is null && !claude.supportsSendNow);
		const poolUnassigned = !task.resource.isVirtual
			&& selected.name.state == TaskAgentState.unallocatedPool && task.status != TaskStatus.importable;
		if (poolUnassigned)
			support.send = support.draft = support.configure = support.manage = ActionState.available;
		support.approve_retry = task.resource.isVirtual ? ActionState.unsupported : support.respond;

		auto copilot = cast(CopilotSession) mappedSession;
		const compacting = copilot !is null && copilot.manualCompactionInProgress;
		const subagentHistoryBusy = !task.resource.isVirtual && copilot !is null && copilot.subagentHistoryBusy;
		if (compacting || subagentHistoryBusy)
		{
			support.fork = support.undo = ActionState.unsupported;
		}

		string forkReadiness, undoReadiness;
		if (agent !is null && (support.fork == ActionState.available || support.undo == ActionState.available))
		{
			const readiness = nativeHistoryState(task, mappedSession, route);
			const historyMode = servedNativeHistoryMode(task);
			forkReadiness = nativeHistoryReadinessRefusal(agent.driver, readiness, historyMode, HistoryOperation.fork);
			undoReadiness = nativeHistoryReadinessRefusal(agent.driver, readiness, historyMode, HistoryOperation.undo);
		}

		NativeHistoryProfile source;
		string sourceFailure;
		if (support.fork == ActionState.available || support.undo == ActionState.available || support.edit_message == ActionState.available || support.edit_raw_event == ActionState.available)
		{
			try
				source = historySourceProfile(launchTask.tid, launchTask, agent, binding);
			catch (Exception e)
				sourceFailure = e.msg;
		}

		bool inPlace = selected.name.state == TaskAgentState.configured
			&& support.undo == ActionState.available && binding !is null
			&& (task.resource.isVirtual
				? !undoRequiresHistoryChild(task, route)
				: cast(NativeHistoryMutationSession) binding.session !is null
					&& !undoRequiresHistoryChild(task, writableSession(task.tid)));
		HistoryOperationLaunchContext child;
		string destinationFailure = sourceFailure;
		if (selected.name.state == TaskAgentState.configured && destinationFailure.length == 0
			&& (support.fork == ActionState.available || (support.undo == ActionState.available && !inPlace)))
		{
			try
			{
				auto destination = resolveHistoryChildDestination(*launchTask, selected.require(), source);
				destinationFailure = host_.taskCreationRefusal(launchTask);
				if (destinationFailure is null)
					child = HistoryOperationLaunchContext(destination, host_.permissionSettings(launchTask), selected.name);
			}
			catch (Exception e)
				destinationFailure = e.msg;
		}

		const needsLaunch = !task.resource.isVirtual
			&& (support.send == ActionState.available || support.resume == ActionState.available)
			&& (!alive || task.treeKilled || !writableBinding(task, mappedSession));
		const launchFailure = needsLaunch || support.approve_retry == ActionState.available
			? host_.taskCreationRefusal(launchTask) : null;

		Nullable!TaskRefusal launchRefusal;
		if (needsLaunch)
		{
			if (launchFailure.length)
				launchRefusal = TaskRefusal(TaskRefusal.Kind.launch, launchFailure);
			else if (auto reason = host_.taskTypeLoadRefusal(launchTask.projectPath))
				launchRefusal = TaskRefusal(TaskRefusal.Kind.launch, reason);
			else if (checkRetryableLaunch)
				if (auto reason = retryableLaunchRefusal(*launchTask))
					launchRefusal = TaskRefusal(TaskRefusal.Kind.retryableLaunch, reason);
		}

		Nullable!TaskRefusal refusalFor(TaskAction action, ActionState state)
		{
			auto refuse(TaskRefusal.Kind kind, string reason = null,
				TaskAgentState state = TaskAgentState.init)
			{
				return Nullable!TaskRefusal(TaskRefusal(kind, reason, state));
			}

			if (task.status == TaskStatus.importable && action != TaskAction.promote)
				return refuse(TaskRefusal.Kind.importable, importableTaskCommandRefusal);

			if (childDeliveryBlocked && action == TaskAction.send)
				return refuse(TaskRefusal.Kind.destination, "Wait for the owner history operation before sending a message");

			const undo = action == TaskAction.undo || action == TaskAction.file_revert;
			if (subagentHistoryBusy && (action == TaskAction.undo || action == TaskAction.fork))
				return refuse(TaskRefusal.Kind.destination, CopilotSubagentHistoryRefused.reason);

			if (compacting && (action == TaskAction.undo || action == TaskAction.fork))
				return refuse(TaskRefusal.Kind.destination, copilotHistoryCompactionRefusal);

			enum family = [TaskAction.send, TaskAction.respond, TaskAction.approve_retry, TaskAction.ask_target,
				TaskAction.resume, TaskAction.unsend, TaskAction.send_now, TaskAction.background_tool_call, TaskAction.fork,
				TaskAction.undo, TaskAction.file_revert, TaskAction.edit_message, TaskAction.edit_raw_event,
				TaskAction.mcp_status, TaskAction.mcp_reconnect, TaskAction.mcp_toggle, TaskAction.disk_cleanup];
			enum poolAllowed = [TaskAction.send, TaskAction.draft, TaskAction.configure,
				TaskAction.manage, TaskAction.ask_target, TaskAction.archive, TaskAction.overrides];
			if (poolUnassigned && !poolAllowed.canFind(action))
				return refuse(TaskRefusal.Kind.poolUnassigned);
			if (state == ActionState.unsupported && (agent !is null || !family.canFind(action)))
				return refuse(TaskRefusal.Kind.unsupported);
			if (family.canFind(action) && (selected.name.state == TaskAgentState.unconfigured
				|| selected.name.state == TaskAgentState.boundPool))
				return refuse(TaskRefusal.Kind.unavailableAgent, selected.name.unavailable, selected.name.state);
			if (state == ActionState.unsupported
				|| (action == TaskAction.edit_message && !supportsMessageEditing(agent))
				|| (action == TaskAction.edit_raw_event && !supportsRawEventEditing(agent)))
				return refuse(TaskRefusal.Kind.unsupported);
			if (state != ActionState.available)
				return Nullable!TaskRefusal(TaskRefusal(TaskRefusal.Kind.resourceState, state: state));

			if (action == TaskAction.fork && forkReadiness.length)
				return refuse(TaskRefusal.Kind.destination, forkReadiness);
			if (undo && undoReadiness.length)
				return refuse(TaskRefusal.Kind.destination, undoReadiness);

			if (launchFailure.length && action == TaskAction.approve_retry)
				return refuse(TaskRefusal.Kind.launch, launchFailure);

			if ((action == TaskAction.edit_message || action == TaskAction.edit_raw_event) && sourceFailure.length)
				return refuse(TaskRefusal.Kind.destination, "Edit failed: " ~ sourceFailure);

			if (action == TaskAction.fork || (undo && !inPlace))
			{
				auto subject = action == TaskAction.fork ? "Fork failed: " : "Undo failed: ";
				if (destinationFailure.length)
					return refuse(TaskRefusal.Kind.destination, subject ~ destinationFailure);
			}
			return Nullable!TaskRefusal.init;
		}

		TaskAdmission admission;
		admission.agent = agent;
		admission.configuredAgent = selected.agent;
		admission.agentName = selected.name;
		admission.launchTid = launchTask.tid;
		admission.sourceProfile = source;
		admission.child = child;
		admission.inPlace = inPlace;
		admission.launchRefusal = launchRefusal;
		if (task.hasPendingWait || task.status == TaskStatus.sleeping)
			support.stop = ActionState.available;
		static foreach (name; __traits(allMembers, ActionSupport))
			admission.actionRefusals[__traits(getMember, TaskAction, name)] =
				refusalFor(__traits(getMember, TaskAction, name), __traits(getMember, support, name));
		admission.actionRefusals[TaskAction.archive] = refusalFor(TaskAction.archive, support.manage);
		admission.actionRefusals[TaskAction.overrides] = refusalFor(TaskAction.overrides, support.configure);
		admission.actionRefusals[TaskAction.disk_cleanup] = refusalFor(TaskAction.disk_cleanup,
			task.resource.isVirtual || selected.name.state != TaskAgentState.configured
				? ActionState.unsupported : support.send);
		return admission;
	}

	final PermissionSettings taskPermissionSettings(int tid)
	{
		auto binding = sessionBinding(tid);
		assert(binding !is null, "Tool permission requires a mapped task session");
		return binding.sessionConfig.permissions;
	}

	bool taskAlive(int tid)
	{
		auto session = sessionForTask(tid);
		return session !is null && session.alive;
	}

	/// A mapped session owns history until it is unmapped at exit. Work that
	/// outlives the mapping, such as a pending exit settlement, holds no history
	/// and keys on the lineage.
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

	package(cydo) LiveHistoryBinding* liveHistoryBinding(int tid, AgentSession owner)
	{
		auto binding = tid in liveHistoryBindings_;
		return binding !is null && binding.owner is owner ? binding : null;
	}

	package(cydo) string confirmedNativeSessionId(int tid)
	{
		auto binding = tid in liveHistoryBindings_;
		return binding !is null && binding.nativePersisted ? binding.sessionId : null;
	}

	string usageAgentForTask(int tid)
	{
		auto td = host_.getTask(tid);
		if (td !is null && td.resource.isVirtual)
			return usageAgentForTask(ownerTid(*td, host_.getTask));
		if (tid in sessions_)
		{
			auto live = tid in liveUsageBindings_;
			return live is null ? null : live.agentName;
		}
		auto selected = host_.taskAgent(td);
		auto agent = selected.agent;
		if (selected.name.state != TaskAgentState.configured || !driverSupportsPlanUsage(agent.driver))
			return null;
		return selected.name.configured;
	}

	string usageModelForTask(int tid)
	{
		auto td = host_.getTask(tid);
		if (td !is null && td.resource.isVirtual)
			return usageModelForTask(ownerTid(*td, host_.getTask));
		if (usageAgentForTask(tid).length == 0)
			return null;
		if (auto live = tid in liveUsageBindings_)
			return usageModelKey(live.driver, live.model).get(null);
		assert(tid !in sessions_, "Live usage agent has no launch binding");
		auto model = stoppedLaunchModel(td);
		return model.isNull ? null : usageModelKey(host_.taskAgent(td).agent.driver, model.get).get(null);
	}

	private Nullable!string stoppedLaunchModel(const TaskData* task)
	{
		try
			return Nullable!string(launchModelSpec(task).model);
		catch (Exception)
		{
			// A model resolution error belongs to the task's launch, not its snapshot.
			return typeof(return).init;
		}
	}

	version (unittest) package(cydo) void mapTestSession(int tid, AgentSession session, Agent agent = null,
		NativeHistoryProfile profile = NativeHistoryProfile.init, SessionConfig sessionConfig = SessionConfig.init,
		TaskOverrides appliedOverrides = TaskOverrides.init, bool readOnly = false)
	{
		mapSession(tid, SessionBinding(session, agent, profile, sessionConfig,
			readOnly: readOnly, liveModel: LiveModelState(appliedOverrides: appliedOverrides)));
	}

	version (unittest) package(cydo) void unmapTestSession(int tid)
	{
		unmapSession(tid);
	}

	private void mapSession(int tid, SessionBinding binding)
	{
		if (auto previous = tid in sessions_)
			detachSessionCallbacks(previous.session);
		auto session = binding.session;
		auto live = cast(LiveSwitchSession) session;
		binding.liveModel.opening = live !is null;
		sessions_[tid] = binding;
		session.onModelChangeReady = () => queueLiveModelReconcile(tid);
		bool ownerInputClosed = session.inputClosed;
		session.onPublishedStateChanged = () {
			auto binding = tid in sessions_;
			if (binding is null || binding.session !is session)
				return;
			auto task = host_.getTask(tid);
			if (task is null)
				return;
			const started = !task.sessionEndPending
				&& session.publishedInputState != InputState.starting && !session.inputClosed;
			host_.catalogChanged(tid);
			if (ownerInputClosed != session.inputClosed)
			{
				ownerInputClosed = session.inputClosed;
				foreach (child; host_.resourceTids(tid))
				{
					const kind = requireTask(child, "Resource requires a task").resource.kind;
					if (kind == TaskResourceKind.claude_subagent || runStateFromOwnerHost(kind))
						host_.catalogChanged(child);
				}
			}
			if (started && binding.startup !is null)
			{
				auto startup = binding.startup;
				binding.startup = null;
				startup.fulfill();
			}
		};
		if (auto copilot = cast(CopilotSession) session)
			copilot.onHistoryAdmissionChanged = () => host_.catalogChanged(tid);
		if (auto mcp = cast(McpStatusSession) session)
			mcp.onMcpStatusChanged = () {
				auto binding = tid in sessions_;
				if (binding !is null && binding.session is session
					&& host_.mcpStatusChanged !is null && !host_.shuttingDown())
					host_.mcpStatusChanged(tid);
			};
		if (live !is null)
			live.onOpenedModel = (ModelSpec pair, NativeModelRefusal refusal) {
				auto current = sessionBinding(tid);
				assert(current !is null && current.session is session);
				current.sessionConfig.model = pair.model;
				current.sessionConfig.effort = pair.effort;
				current.liveModel.opening = false;
				if (refusal.reason.length)
					current.liveModel.nativeRefusal = refusal;
				current.liveModel.settledFor.nullify();
				host_.catalogChanged(tid);
				if (host_.liveModelReady is null)
					return;
				host_.liveModelReady(tid, true);
				queueLiveModelReconcile(tid);
			};
		if (!host_.shuttingDown())
			host_.catalogChanged(tid);
	}

	private static void detachSessionCallbacks(AgentSession session)
	{
		if (auto live = cast(LiveSwitchSession) session)
			live.onOpenedModel = null;
		session.onModelChangeReady = null;
		session.onPublishedStateChanged = null;
		if (auto copilot = cast(CopilotSession) session)
			copilot.onHistoryAdmissionChanged = null;
		if (auto mcp = cast(McpStatusSession) session)
			mcp.onMcpStatusChanged = null;
	}

	private void queueLiveModelReconcile(int tid)
	{
		auto binding = sessionBinding(tid);
		if (!host_.liveModelReady || binding is null)
			return;
		if (binding.liveModel.phase != LiveModelStatus.waiting || binding.liveModel.due)
			return;
		auto owner = binding.session;
		if (!owner.modelChangeReady)
			return;
		binding.liveModel.due = true;
		host_.catalogChanged(tid);
		onNextTick(socketManager, {
			auto current = sessionBinding(tid);
			if (current is null || current.session !is owner || !current.liveModel.due)
				return;
			host_.liveModelReady(tid, false);
		});
	}

	private void unmapSession(int tid)
	{
		detachSessionCallbacks(sessions_[tid].session);
		sessions_.remove(tid);
		liveUsageBindings_.remove(tid);
		scheduleWorktreeSweep(tid);
		if (!host_.shuttingDown() && host_.getTask(tid) !is null)
			host_.catalogChanged(tid);
	}

	private void removeSession(int tid, bool resourcesReleased = false)
	{
		scope(exit) completeSessionDrain();
		auto binding = sessions_[tid];
		auto task = host_.getTask(tid);
		const publish = !host_.shuttingDown() && task !is null;
		auto previous = publish && host_.actionRefusals !is null
			? host_.actionRefusals(*task) : TaskActionRefusals.init;
		removeLiveHistoryBinding(tid);
		if (task !is null)
		{
			const capability = binding.session.imageInputCapability;
			if (capability.kind != ImageInputCapability.Kind.unknown)
				updateRecordedImageRefusal(task, binding, capability);
			if (task.nativeIdOnStartOwner is binding.session)
				task.nativeIdOnStartOwner = null;
		}
		unmapSession(tid);
		if (publish && host_.mcpStatusChanged !is null)
			host_.mcpStatusChanged(tid);
		if (binding.provisionalWake && task !is null && task.status == TaskStatus.sleeping)
			host_.conditionWaits().abandonWake(tid);
		if (!resourcesReleased)
			releaseSessionResources(tid);
		pauseAvailabilityChanged(tid);
		host_.closeToolCalls(tid);
		if (host_.usageSessionEnded !is null)
			host_.usageSessionEnded(tid);
		if (!publish)
			return;
		if (host_.resourceOwnerBindingChanged !is null)
			host_.resourceOwnerBindingChanged(tid);
		bool changed = host_.actionRefusals !is null && previous != host_.actionRefusals(*task);
		if (changed || cast(NativeHistoryMutationSession) binding.session !is null
			|| cast(ClaudeCodeSession) binding.session !is null)
			host_.broadcastHistoryOperations(tid);
	}

	version (unittest)
	void bindResourceTestOwner(int tid, AgentSession session, Agent agent, NativeHistoryProfile profile)
	{
		withTestProcessQueue(host_.getTask(tid));
		mapSession(tid, SessionBinding(session, agent, profile));
		bindRunHost(tid, session.resourceRunHost);
		session.onExit = (int) { removeSession(tid); };
	}

	version (unittest)
	void installResourceTestOwner(int tid, AgentSession session, Agent agent, NativeHistoryProfile profile,
		SessionConfig sessionConfig = SessionConfig.init)
	{
		prepareHistoryIndexForTest(agent, profile);
		TaskSessionLaunch launch;
		launch.processLaunch = testLaunch(profile: profile).launch;
		launch.sessionConfig = sessionConfig;
		auto sharedTmpRun = sharedTmpRuns_.start(launch.processLaunch.sandbox.sharedTmpPath, tid, (int) => 0);
		scope (failure) sharedTmpRuns_.finish(sharedTmpRun);
		installTaskSession(tid, StartedTaskSession(session, agent, launch, sharedTmpRun: sharedTmpRun,
			claudeBaseline: claudeLaunchBaseline(agent, profile, null)));
	}

	private void bindRunHost(int owner, NativeRunHost host)
	{
		if (host is null)
			return;
		if (auto previous = owner in runHosts_)
		{
			if (previous.host is host)
				return;
			previous.cancel();
		}
		auto binding = new RunHostBinding(host);
		runHosts_[owner] = binding;
		foreach (tid; host_.resourceTids(owner))
		{
			auto task = requireTask(tid, "Native run association requires a row");
			if (runStateFromOwnerHost(task.resource.kind))
				associateResource(owner, task, binding);
		}
	}

	void associateResource(int owner, int tid)
	{
		if (auto binding = owner in runHosts_)
			associateResource(owner, requireTask(tid, "Native run association requires a row"), *binding);
	}

	private void associateResource(int owner, const TaskData* task, RunHostBinding binding)
	{
		auto tid = task.tid;
		assert(runStateFromOwnerHost(task.resource.kind) && tid !in binding.watches);
		bool registered;
		auto watch = binding.host.watch(task.resource.id, (NativeRunView view) {
			auto current = runHosts_.get(owner, null);
			if (view.hostGone)
			{
				binding.watches.remove(tid);
				if (!binding.watches.length && current is binding)
					runHosts_.remove(owner);
				if (!registered)
					view = NativeRunView.init;
			}
			if ((current is null || current is binding) && !host_.shuttingDown())
				host_.applyNativeRun(tid, view);
		});
		if (watch)
		{
			binding.watches[tid] = watch;
			registered = true;
		}
	}

	void taskDeleted(ref TaskData task)
	{
		auto tid = task.tid;
		assert(host_.conditionWaits is null || !host_.conditionWaits().commandRetiring(tid),
			"A task with a retiring condition command cannot be deleted");
		cancelWorktreeAdmission(tid, "delete");
		unadmittedTurns_.remove(tid);
		if (!task.resource.isVirtual)
		{
			if (auto binding = tid in runHosts_)
			{
				binding.cancel();
				runHosts_.remove(tid);
			}
			return;
		}
		if (runStateFromOwnerHost(task.resource.kind))
			if (auto binding = ownerTid(task, host_.getTask) in runHosts_)
				if (auto watch = tid in binding.watches)
				{
					watch.cancel();
					binding.watches.remove(tid);
				}
	}

	Promise!void interruptResource(int tid)
	{
		auto task = requireTask(tid, "Native run interrupt requires a child task");
		assert(runStateFromOwnerHost(task.resource.kind) && task.isRunning(false));
		return runHosts_[ownerTid(*task, host_.getTask)].host.interruptThread(task.resource.id);
	}

	Promise!void endResource(int tid)
	{
		import cydo.agent.session : NativeResourceEndHost;
		auto task = requireTask(tid, "Native resource End requires a child task");
		assert(task.resource.kind == TaskResourceKind.copilot_subagent);
		auto host = cast(NativeResourceEndHost) runHosts_[ownerTid(*task, host_.getTask)].host;
		assert(host !is null);
		return host.endResource(task.resource.id).then(() => notifyOutboxStop(tid));
	}

	private void releaseSessionResources(int owner)
	{
		bool shuttingDown = host_.shuttingDown();
		if (!shuttingDown && host_.releaseResourceRuns !is null)
			host_.releaseResourceRuns(owner);
		if (auto routes = owner in resourceSessions_)
		{
			foreach (route; (*routes).values)
				route.end(EndMode.finishTurn);
			auto remaining = (*routes).keys;
			foreach (route; (*routes).values)
				route.onPublishedStateChanged = null;
			resourceSessions_.remove(owner);
			if (!shuttingDown)
				foreach (tid; remaining)
				{
					host_.failPendingPermissionPromptOnExit(tid);
					host_.catalogChanged(tid);
				}
		}
	}

	AgentSession resourceSessionForTask(ref TaskData task)
	{
		auto routes = ownerTid(task, host_.getTask) in resourceSessions_;
		return routes is null ? null : (*routes).get(task.tid, null);
	}

	private bool copilotOwnerBlocksChildDelivery(const ref TaskData owner, AgentSession ownerSession)
	{
		auto copilot = cast(CopilotSession) ownerSession;
		return owner.historyOperations > 0 || owner.nativeUndoBlocksDelivery
			|| (copilot !is null && copilot.manualCompactionInProgress);
	}

	private void markCopilotChildInputChanged(int owner)
	{
		foreach (tid; host_.resourceTids(owner))
		{
			auto task = requireTask(tid, "Indexed resource requires a task");
			if (task.resource.kind == TaskResourceKind.copilot_subagent)
				host_.catalogChanged(tid);
		}
	}

	private bool routeInputOpen(int owner, int tid, const AgentSession route)
	{
		auto session = sessionForTask(owner);
		auto task = requireTask(owner, "Resource route requires an owner");
		auto routes = owner in resourceSessions_;
		auto child = requireTask(tid, "Resource route requires a child task");
		return session !is null && session.alive && !session.inputClosed
			&& !task.ending && !task.turns.endRequested
			&& (child.resource.kind != TaskResourceKind.copilot_subagent
				|| !copilotOwnerBlocksChildDelivery(*task, session))
			&& routes !is null && (*routes).get(tid, null) is route
			&& !(*routes)[tid].inputClosed;
	}

	Nullable!ResourceRouteLease writableResourceRoute(ref TaskData task)
	{
		auto owner = ownerTid(task, host_.getTask);
		auto route = resourceSessionForTask(task);
		if (route is null || !routeInputOpen(owner, task.tid, route))
			return Nullable!ResourceRouteLease.init;
		return Nullable!ResourceRouteLease(ResourceRouteLease(owner, task.tid, sessionForTask(owner), route));
	}

	bool isWritable(const ResourceRouteLease lease)
	{
		return sessionForTask(lease.owner) is lease.ownerSession
			&& routeInputOpen(lease.owner, lease.tid, lease.route);
	}

	private void publishInputDependentRoute(int owner, int tid)
	{
		auto task = requireTask(tid, "Attached route requires a task");
		auto binding = sessionBinding(owner);
		auto agent = cast(Agent) binding.agent;
		if (agent.driver == resourceDriver(task.resource.kind)
			&& taskCapabilities(*task, agent, true, true, true)
				!= taskCapabilities(*task, agent, true, true, false, binding.session.inputClosed))
			host_.catalogChanged(tid);
	}

	bool attachResourceRoute(int owner, int tid)
	{
		auto ownerSession = sessionForTask(owner);
		if (ownerSession is null)
			return false;
		if (auto routes = owner in resourceSessions_)
			if (tid in *routes)
				return false;
		auto task = requireTask(tid, "Resource route requires an existing task");
		auto route = ownerSession.attachResource(resourceIdentity(*task, owner, host_.getTask));
		if (route is null)
			return false;
		registerResourceSession(owner, tid, route);
		return true;
	}

	void registerResourceSession(int owner, int tid, AgentSession route)
	{
		auto owningSession = sessionForTask(owner);
		assert(owningSession !is null && route !is null);
		auto task = requireTask(tid, "Resource route requires an existing task");
		assert(task.resource.isVirtual && ownerTid(*task, host_.getTask) == owner);
		auto routes = &resourceSessions_.require(owner);
		assert(tid !in *routes);
		(*routes)[tid] = route;
		bool isCurrentRoute()
		{
			auto currentRoutes = owner in resourceSessions_;
			return currentRoutes !is null && (*currentRoutes).get(tid, null) is route;
		}

		bool acceptsEvents()
		{
			return sessionForTask(owner) is owningSession && isCurrentRoute() && !host_.shuttingDown();
		}

		route.onPublishedStateChanged = () {
			if (acceptsEvents())
				host_.catalogChanged(tid);
		};
		if (host_.broadcastHistoryOperations !is null)
			if (auto native = cast(NativeHistoryMutationSession) route)
				native.onNativeHistoryIdleChanged = () {
					if (acceptsEvents())
						host_.broadcastHistoryOperations(tid);
				};

		string reportedTurn;
		route.onOutput = (TranslatedEvent event) {
			auto turn = reportedTurn;
			reportedTurn = null;
			if (acceptsEvents())
			{
				if (worktreeLock_ !is null && translatedEventHead(event.translated).type == "item/result")
					requireTask(owner, "Native tool owner must exist")
						.settleLockTool(translatedEventAs!ItemResultEvent(event.translated).item_id);
				host_.appendResourceEvent(tid, event);
				// A reset between a turn's report and its first event, or one its delivery starts, must not lose the turn.
				if (turn.length)
					requireTask(tid, "Live native turn requires its route's task").history.noteLiveNativeTurn(turn);
			}
		};
		if (worktreeLock_ !is null)
			if (auto gate = cast(ToolAdmissionSession) route)
				gate.onToolAdmission = request => admitNativeTool(owner, tid, owningSession, request);
		// The turns a route starts are live in its own task's history.
		if (auto live = cast(LiveTurnSession) route)
			live.onLiveTurn = (string id) {
				auto current = requireTask(tid, "Live native turn requires its route's task");
				enforce(tid in resourceSessions_[owner] && resourceSessions_[owner][tid] is route,
					"Live native turn callback does not own the resource route");
				current.history.noteLiveNativeTurn(id);
				reportedTurn = id;
			};
		route.onResourceHistoryStale = () {
			if (acceptsEvents())
				host_.resourceHistoryStale(tid);
		};
		route.onResourceDiscovered = (ref ResourceDiscovery discovery) =>
			acceptsEvents() && host_.discoverResource(owner, discovery);
		route.onEnding = (EndingCause, string) {
			if (acceptsEvents())
				publishInputDependentRoute(owner, tid);
		};
		if (auto codex = cast(CodexSession) route)
			codex.permissionPromptQueued = (string toolUseId) =>
				host_.permissionPromptQueued(tid, toolUseId);
		if (auto perm = cast(PermissionPromptSession) route)
		{
			perm.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation escalation) {
				assert(isCurrentRoute() && sessionForTask(owner) is owningSession);
				return host_.decideToolPermission(tid, prompt, escalation);
			};
			perm.onPreToolUse = (ToolPermissionRequest req) {
				assert(isCurrentRoute() && sessionForTask(owner) is owningSession);
				return host_.decidePreToolUse(tid, req.toolName, req.input, req.dangerous);
			};
			perm.onToolPermissionRequestWithdrawn = (string id) {
				if (isCurrentRoute())
					host_.withdrawToolPermissionPrompt(tid, id);
			};
		}
		route.onExit = (int) {
			if (isCurrentRoute())
			{
				route.onPublishedStateChanged = null;
				resourceSessions_[owner].remove(tid);
				if (!host_.shuttingDown())
				{
					host_.failPendingPermissionPromptOnExit(tid);
					host_.catalogChanged(tid);
				}
			}
		};
		host_.catalogChanged(tid);
	}

	bool nativeHistorySourceOperationInProgress(int tid)
	{
		return (tid in forkSourceOperations_) !is null;
	}

	NativeHistorySource captureNativeHistorySource(int tid,
		const ref HistoryAccess source, HistoryOperationLaunchContext destination, GitMetadataSource gitMetadata)
	{
		auto sourceAgent = cast(Agent) source.agent;
		destination.history.agent = sourceAgent;
		if (auto binding = tid in sessions_)
		{
			auto launch = requireLiveHistoryLaunch(tid, source);
			auto sandbox = launch.copyPreProfileSandbox();
			return NativeHistorySource(Nullable!HistorySourceLaunch(HistorySourceLaunch(ResolvedNativeHistoryContext(
				sourceAgent, sandbox, launch.nativeHistoryRule, source.profile),
				binding.sessionConfig, launch.workDir, launch.requestedExecutable)));
		}
		auto td = requireTask(tid, "Codex history source requires an existing task");
		UnsandboxedCommandExecution verdict;
		auto plan = planTaskSessionLaunch(td, TaskAgent(destination.agentName, sourceAgent), inheritedTaskTypeDef(td),
			gitMetadata,
			LaunchOwnership.operation, Nullable!string.init, &destination, verdict);
		return NativeHistorySource(cold: plan);
	}

	package(cydo) void registerForkSourceOperation(int tid, NativeHistorySourceOperation operation)
	{
		assert(tid !in forkSourceOperations_);
		forkSourceOperations_[tid] = operation;
		operation.activate(() {
			auto mapped = tid in forkSourceOperations_;
			if (mapped !is null && *mapped is operation)
			{
				forkSourceOperations_.remove(tid);
				pauseAvailabilityChanged(tid);
				host_.broadcastHistoryOperations(tid);
				completeSessionDrain();
			}
		}, () => pauseAvailabilityChanged(tid));
		pauseAvailabilityChanged(tid);
		host_.broadcastHistoryOperations(tid);
	}

	CodexForkSourceOperation openCodexForkSourceOperation(int tid,
		const ref HistoryAccess source, NativeHistorySource captured)
	{
		auto codex = cast(CodexAgent) cast(Agent) source.agent;
		auto sessionId = source.sessionId;
		return openNativeHistorySourceOperation!CodexForkSourceOperation(tid, source, captured,
			"Codex", codex !is null && source.profile.driver == AgentDriver.codex,
			(ProcessLaunch launch) => new CodexForkSourceOperation(launch),
			(CodexForkSourceOperation operation, TaskSessionLaunch launch) {
				operation.attachOwner(codex.openForkSourceOwner(tid, sessionId,
					launch.processLaunch, launch.sessionConfig));
			});
	}

	Operation openNativeHistorySourceOperation(Operation)(int tid, const ref HistoryAccess source,
		NativeHistorySource captured, string driverName, bool matchesDriver,
		Operation function(ProcessLaunch) create, void delegate(Operation, TaskSessionLaunch) attach)
		if (is(Operation : NativeHistorySourceOperation))
	{
		auto prefix = driverName ~ " fork source operation";
		auto td = requireTask(tid, prefix ~ " requires an existing task");
		assert(!td.paused, "Paused task must not open a fork source operation");
		auto sourceAgent = cast(Agent) source.agent;
		enforce(matchesDriver, prefix ~ " requires " ~ driverName ~ " history access");
		enforce(source.sessionId == td.agentSessionId,
			prefix ~ " must use the task's exact session ID");

		enforce(tid !in forkSourceOperations_,
			prefix ~ " is already active for this task");

		TaskSessionLaunch launch;
		Operation operation;
		try
		{
			enforce(sessionBinding(tid) is null, driverName ~ " history source reopen requires an unmapped task");
			const capturedHistory = captured.live.isNull ? captured.cold.source.history : captured.live.get.history;
			enforce(capturedHistory.agent is sourceAgent && capturedHistory.profile == source.profile,
				prefix ~ " requires its admitted source context");
			auto context = captured.live.isNull ? materializeLaunchPaths(td, captured.cold) : captured.live.get;
			auto lease = context.prepareProcessLaunch();
			launch = TaskSessionLaunch(lease.launch, context.sessionConfig, lease: lease);
			enforce(launch.processLaunch.nativeHistoryProfile == source.profile,
				prefix ~ " launch must use the captured source profile");
			operation = create(launch.processLaunch);
			operation.lease_ = launch.lease;
			registerForkSourceOperation(tid, operation);
			attach(operation, launch);
			return operation;
		}
		catch (Exception e)
		{
			if (operation !is null)
				operation.closeStdin();
			else if (launch.lease !is null)
				launch.lease.release();
			throw e;
		}
	}

	enum KillAction { none, killProcess, terminateStartup, settleDrainingExit, settlePendingExit, closeForkSource, failWithoutProcess, cancelQueuedWake }

	struct KillPlan
	{
		KillAction action;
		bool clearsPause;
		@property bool any() const { return action != KillAction.none || clearsPause; }
	}

	KillPlan killPlan(int tid, bool stopSupported)
	{
		auto task = requireTask(tid, "Kill eligibility requires an existing task");
		return killPlan(task, sessionForTask(tid), stopSupported);
	}

	private KillPlan killPlan(TaskData* task, AgentSession session, bool stopSupported, bool subtree = false)
	{
		if (task.resource.isVirtual)
			return KillPlan.init;

		const tid = task.tid;
		const cancelWake = task.currentUserWakePending || (worktreeLock_ !is null && worktreeLock_.queued(tid))
			? KillAction.cancelQueuedWake : KillAction.none;
		if (session !is null)
		{
			const held = session.frozen;
			if (task.paused && !held)
			{
				// Shutdown thaws the session so it can exit, while Pause persists for restart.
				assert(host_.shuttingDown(), "A mapped paused task must hold session reads");
				return KillPlan.init;
			}
			if (held)
				return KillPlan(KillAction.killProcess, task.paused);
			if (task.sessionKilled)
				return KillPlan(cancelWake);
			if (!stopSupported && !task.hasPendingWait && task.status != TaskStatus.sleeping)
				return KillPlan(cancelWake);
			if (session.canKill)
				return KillPlan(KillAction.killProcess);
			if (canWrite(tid, session))
				return KillPlan(KillAction.terminateStartup);
			if (task.hasPendingWait || task.status == TaskStatus.sleeping)
				return KillPlan(KillAction.settleDrainingExit);
			return KillPlan(cancelWake);
		}

		if (tid in pendingExits_)
			return KillPlan(KillAction.settlePendingExit, task.paused);
		if (task.status == TaskStatus.sleeping || task.hasPendingWait || (subtree && pauseStatus(task.status)))
			return KillPlan(KillAction.failWithoutProcess, task.paused);
		if (auto operation = tid in forkSourceOperations_)
			return KillPlan((*operation).acceptsClose ? KillAction.closeForkSource : cancelWake, task.paused);
		if (pauseStatus(task.status) && !task.processQueue.deadPending)
			return KillPlan(KillAction.failWithoutProcess, task.paused);
		return KillPlan(cancelWake, task.paused);
	}

	version (unittest) bool taskCanKill(int tid)
	{
		string killScope;
		return taskCanKill(tid, killScope, true);
	}

	bool taskCanKill(int tid, out string killScope, bool stopSupported)
	{
		auto task = requireTask(tid, "Kill eligibility requires an existing task");
		auto session = sessionForTask(tid);
		auto plan = killPlan(task, session, stopSupported);
		if (plan.action == KillAction.killProcess)
			killScope = session.killScope;
		return plan.any;
	}

	TaskHistoryResolution resolveTaskHistory(int tid)
	{
		auto td = requireTask(tid,
			"Task history resolution requires an existing task");
		auto target = HistoryTarget(td.resource.kind, td.resource.id);
		if (target.isSession)
			return resolveHistoryTarget(tid, target);

		auto owner = ownerTid(*td, host_.getTask);
		auto ownerAgent = taskAgent(owner);
		import cydo.agent.contract : ResourceRunState;

		TaskHistoryResolution resolution;
		try
			resolution = td.resourceRunState == ResourceRunState.missing
			|| td.resourceMarkerAbsent
			|| (target.kind != TaskResourceKind.claude_pre_undo
				&& (ownerAgent is null || ownerAgent.driver != resourceDriver(target.kind)))
			? TaskHistoryResolution.missingResource(sessionId: nativeSessionIdForOwnership(*host_.getTask(owner)))
			: td.needsRewindDiscovery() || ownerAgent is null || ownerAgent.driver != resourceDriver(target.kind)
				? TaskHistoryResolution.unavailableResourceLookup("Claude rewind history is unavailable")
				: resolveHistoryTarget(owner, target, td.resourceHistoryByteLimit);
		catch (Exception error)
			resolution = TaskHistoryResolution.unavailableResourceLookup(error.msg);
		resolution.resourceOwnerAgent = ownerAgent;
		resolution.resourceOwnerSession = sessionForTask(owner);
		if (target.kind == TaskResourceKind.claude_pre_undo)
			resolution.resourceOwnerHistoryLineage = host_.getTask(owner).history.lineage;
		return resolution;
	}

	private NativeHistoryProfile historySourceProfile(int tid, const TaskData* task, Agent agent,
		const(SessionBinding)* binding = null)
	{
		if (auto live = tid in liveHistoryBindings_)
			return (*live).profile;
		if (binding !is null)
		{
			return binding.profile.root.length == 0
				? NativeHistoryProfile((cast(Agent) binding.agent).driver, null) : binding.profile;
		}
		if (task.agentSessionId.length == 0)
			return NativeHistoryProfile(agent.driver, null);
		auto context = taskNativeHistoryContext(task);
		return host_.currentNativeHistoryEnv().resolve(*host_.currentConfig(), agent, context);
	}

	private struct NativeSessionLocation
	{
		Agent agent;
		OwnedNativeSession ownership;
		NativeHistoryRule rule;
		string agentName;
	}

	private Nullable!NativeSessionLocation locateNativeSession(int tid, out TaskHistoryResolution unresolved,
		scope bool delegate(AgentDriver) matchesDriver = null)
	{
		auto td = requireTask(tid, "Native session location requires an existing task");
		if (auto binding = tid in liveHistoryBindings_)
		{
			auto owner = tid in sessions_;
			enforce(owner !is null && owner.session is (*binding).owner,
				"Live history binding does not match the mapped session owner");
			if (matchesDriver !is null && !matchesDriver(binding.profile.driver))
				return Nullable!NativeSessionLocation.init;
			return Nullable!NativeSessionLocation(NativeSessionLocation(binding.agent,
				OwnedNativeSession(binding.profile, binding.sessionId),
				binding.agent.nativeHistoryRule, td.agentName));
		}

		if (td.agentSessionId.length == 0)
			return Nullable!NativeSessionLocation.init;

		if (auto binding = sessionBinding(tid))
		{
			auto agent = cast(Agent) binding.agent;
			if (matchesDriver !is null && !matchesDriver(agent.driver))
				return Nullable!NativeSessionLocation.init;
			return Nullable!NativeSessionLocation(NativeSessionLocation(agent,
				OwnedNativeSession(historySourceProfile(tid, td, agent, binding), td.agentSessionId),
				agent.nativeHistoryRule, td.agentName));
		}

		auto agent = host_.taskAgent(td).agent;
		if (agent is null)
		{
			unresolved = TaskHistoryResolution.orphanAgent(td.agentName, td.agentSessionId);
			return Nullable!NativeSessionLocation.init;
		}

		if (matchesDriver !is null && !matchesDriver(agent.driver))
			return Nullable!NativeSessionLocation.init;

		NativeHistoryProfile profile;
		try
		{
			profile = historySourceProfile(tid, td, agent);
		}
		catch (Exception e)
		{
			unresolved = TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.context, td.agentName, td.agentSessionId,
				e.msg, NativeHistoryRule.init, NativeHistoryProfile.init));
			return Nullable!NativeSessionLocation.init;
		}
		return Nullable!NativeSessionLocation(NativeSessionLocation(agent,
			OwnedNativeSession(profile, td.agentSessionId), agent.nativeHistoryRule, td.agentName));
	}

	/// The identity used for ownership, before resolving a saved session's profile.
	string nativeSessionIdForOwnership(ref const TaskData td)
	{
		if (auto binding = td.tid in liveHistoryBindings_)
			return binding.sessionId;
		return td.agentSessionId;
	}

	/// The live binding or the saved session resolved as for resume, independent of file existence.
	/// Null when the task has no matching session or its saved context cannot be resolved.
	Nullable!OwnedNativeSession ownedNativeSession(int tid, scope bool delegate(AgentDriver) matchesDriver = null)
	{
		TaskHistoryResolution unresolved;
		auto location = locateNativeSession(tid, unresolved, matchesDriver);
		return location.isNull ? Nullable!OwnedNativeSession.init
			: Nullable!OwnedNativeSession(location.get.ownership);
	}

	private TaskHistoryResolution resolveHistoryTarget(int tid, HistoryTarget target, Nullable!ulong byteLimit = Nullable!ulong.init)
	{
		TaskHistoryResolution unresolved;
		auto location = locateNativeSession(tid, unresolved, target.isSession ? null
			: (AgentDriver driver) => driver == resourceDriver(target.kind));
		if (location.isNull)
			return !target.isSession && unresolved.kind == TaskHistoryResolutionKind.noSession
				? TaskHistoryResolution.missingResource() : unresolved;
		auto found = location.get;
		return resolveHistoryAccess(found.agent, found.ownership.profile,
			found.ownership.sessionId, found.agentName, found.rule, target, byteLimit);
	}

	LiveHistoryWatchResolution resolveLiveHistoryWatch(int tid)
	{
		auto binding = tid in liveHistoryBindings_;
		if (binding is null)
			return LiveHistoryWatchResolution.noLiveBinding();
		auto owner = tid in sessions_;
		enforce(owner !is null && owner.session is (*binding).owner,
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
		enforce(owner !is null && owner.session is (*binding).owner,
			"Live history launch binding does not match the mapped session owner");
		enforce(access.profile == (*binding).profile
			&& access.sessionId == (*binding).sessionId,
			"Live history access does not match its live binding");
		enforce(td.launch !is null && td.launch.nativeHistoryProfile == (*binding).profile,
			"Live history launch does not match its binding profile");
		return td.launch;
	}

private:
	TaskHistoryResolution resolveHistoryAccess(Agent agent,
		const ref NativeHistoryProfile profile, string sessionId,
		string agentName, NativeHistoryRule rule, HistoryTarget target = HistoryTarget.init,
		Nullable!ulong byteLimit = Nullable!ulong.init)
	{
		if (auto driver = HistoryAccess.driverServingHistory(agent))
			return TaskHistoryResolution.access(HistoryAccess.driverServed(driver,
				profile, sessionId, target));
		import core.stdc.errno : ENOENT, ENOTDIR;
		import std.file : FileException, attrIsFile, getAttributes, getSize;
		import std.stdio : StdioException;

		TaskHistoryResolution unavailablePath(string detail)
		{
			return TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.profilePath, agentName, sessionId, detail, rule, profile));
		}

		TaskHistoryResolution probeFailure(uint error, string detail)
		{
			if (error == ENOENT || error == ENOTDIR)
				return target.isSession ? unavailablePath("The derived history file does not exist")
					: TaskHistoryResolution.missingResource(profile, sessionId);
			return unavailablePath(detail);
		}

		auto path = agent.historyPath(sessionId, profile, target);
		if (!target.isSession && target.kind != TaskResourceKind.claude_pre_undo && path.length == 0)
			return TaskHistoryResolution.missingResource(profile, sessionId);
		if (!isAbsolute(path))
			return unavailablePath("The derived history path is unavailable");
		try
		{
			if (!byteLimit.isNull && getSize(path) <= byteLimit.get)
				return unavailablePath("The transcript no longer reaches the discovered rewind marker");
			if (byteLimit.isNull && !attrIsFile(getAttributes(path)))
				return unavailablePath("The derived history path is not a regular file");
			if (target.isSession)
				auto file = File(path, "r");
		}
		catch (FileException error)
			return probeFailure(error.errno, error.msg);
		catch (StdioException error)
			return probeFailure(error.errno, error.msg);
		auto access = HistoryAccess(agent, profile, sessionId, path, target);
		access.byteLimit = byteLimit;
		return TaskHistoryResolution.access(access);
	}

public:

	Promise!DriverHistory loadDriverHistory(int tid, HistoryAccess access)
	{
		return withHistoryReadLaunch!DriverHistory(tid, access,
			(int owner, Promise!DriverHistoryLaunch delegate() obtainLaunch) {
				return access.historyDriver.loadHistory(access.sessionId, access.profile,
					() {
						if (access.target.kind != TaskResourceKind.copilot_subagent)
							if (auto routes = owner in resourceSessions_)
								if (auto route = tid in *routes)
									return *route;
						return sessionForTask(owner);
					}, () {
						auto td = host_.getTask(tid);
						return td is null ? null : td.history.liveNativeTurnIds;
					}, obtainLaunch, access.target);
			});
	}

	Promise!(OwnedJSONFragment[]) loadOpencodeUndoRecords(int tid, HistoryAccess access, AgentSession owner)
	{
		import cydo.agent.drivers.opencode : OpencodeAgent;

		auto agent = cast(OpencodeAgent) access.agent;
		assert(agent !is null);
		return withHistoryReadLaunch!(OwnedJSONFragment[])(tid, access,
			(int, Promise!DriverHistoryLaunch delegate() obtainLaunch) =>
				agent.readUndoRecords(access.sessionId, access.target, access.profile, owner, obtainLaunch));
	}

	private Promise!T withHistoryReadLaunch(T)(int tid, HistoryAccess access,
		Promise!T delegate(int owner, Promise!DriverHistoryLaunch delegate() obtainLaunch) read)
	{
		// A passive read owns its launch until the worker has exited.
		const owner = access.target.isSession ? tid
			: ownerTid(*requireTask(tid, "Virtual history requires an existing task"), host_.getTask);
		DriverHistoryLaunch ownedLaunch;
		LaunchLease ownedLease;
		LaunchLease[] sharedLeases;
		bool obtaining;
		auto history = read(owner, () {
			// A driver may ask again after a live owner exits and need a
			// fresh launch for the stopped task.
			assert(!obtaining, "A history read cannot obtain launches concurrently");
			if (ownedLaunch !is null)
				return resolve(ownedLaunch);
			obtaining = true;
			return probeLaunchGitMetadata(owner).then((LaunchGitProbes probes) {
				obtaining = false;
				auto td = host_.getTask(owner);
				enforce(td !is null, "Task not found");
				if (td.launch !is null)
				{
					auto lease = td.launch.hold();
					sharedLeases ~= lease;
					return new DriverHistoryLaunch(owner, DriverHistoryLockPolicy.wait,
						lease.launch, sessions_[owner].sessionConfig);
				}

				auto launch = buildTaskSessionLaunch(owner, TaskAgent(host_.taskAgent(td).name, access.agent),
					inheritedTaskTypeDef(td), &probes.grant,
					LaunchOwnership.operation, access.previewWorkspace, usesModel: false);
				ownedLease = launch.lease;
				ownedLaunch = new DriverHistoryLaunch(owner, DriverHistoryLockPolicy.wait,
					launch.processLaunch, launch.sessionConfig);
				return ownedLaunch;
			}, delegate DriverHistoryLaunch(Exception error) {
				obtaining = false;
				throw error;
			});
		});
		void release()
		{
			foreach (lease; sharedLeases)
				lease.release();
			if (ownedLease !is null)
				ownedLease.release();
		}
		history.then((T) { release(); }, (Exception) { release(); }).ignoreResult();
		return history;
	}

	/// Session exits can be deferred beyond the process registry drain.
	Promise!void whenSessionOwnersDrained()
	{
		if (sessions_.length == 0 && forkSourceOperations_.length == 0)
			return resolve();
		if (sessionDrain_ is null)
			sessionDrain_ = new Promise!void;
		return sessionDrain_;
	}

	private void completeSessionDrain()
	{
		if (sessionDrain_ !is null && sessions_.length == 0 && forkSourceOperations_.length == 0)
		{
			auto drained = sessionDrain_;
			sessionDrain_ = null;
			drained.fulfill();
		}
	}

	void captureShutdownParkedCalls(string[][int] calls)
	{
		shutdownParkedCalls_ = calls;
	}

	static void refuseTaskWakesOnShutdown(ref TaskTable tasks)
	{
		foreach (ref task; tasks)
			if (auto queue = task.processQueue)
				queue.refuseWakesOnShutdown();
	}

	void shutdownSessions()
	{
		if (dailyDiskCleanup_ !is null)
			dailyDiskCleanup_.stop();
		if (worktreeLock_ !is null)
			foreach (tid; host_.snapshotTaskIds())
				cancelWorktreeAdmission(tid, "shutdown");
		NativeHistorySourceOperation[] operationSnapshot;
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
				requestDead(tid, mode: EndMode.terminate).ignoreResult();
		}
	}

	void interruptTask(int tid)
	{
		if (auto session = writableSession(tid))
		{
			if (worktreeLock_ !is null)
				worktreeLock_.cancelHeldTools(tid, "interrupt");
			// A request the interrupted turn already emitted may still arrive.
			requireTask(tid, "Interrupt requires a live task").interruptTurn();
			session.interrupt();
		}
	}

	/// Fence queued writes and upgrade a provisional close without creating a second barrier.
	private void requestSleepTermination(TaskData* task)
	{
		auto intent = TaskProcessQueue.DeadIntent(EndMode.terminate);
		if (task.processQueue.mergePendingDeadIntent(task.sessionIncarnation, intent, supersedes: true))
			task.exitRequested = true;
		else
			requestDead(task.tid, mode: EndMode.terminate).ignoreResult();
	}

	private void notifyOutboxStop(int tid)
	{
		if (host_.taskStopRequested !is null)
			host_.taskStopRequested(tid);
	}

	/// Plain End waits for settlement. A repeated End starts closing.
	void requestTaskEnd(int tid)
	{
		auto task = requireTask(tid, "End requires a live task");
		host_.dropOwedWaitNotice(tid);
		if (task.status == TaskStatus.sleeping)
		{
			cancelWorktreeAdmission(tid, "end");
			auto session = sessionForTask(tid);
			if (session !is null)
				task.exitRequested = true;
			notifyOutboxStop(tid);
			if (session !is null || task.processQueue.alivePending)
				requestSleepTermination(task);
			if (session !is null)
				endSessionToolCalls(tid, session);
			if (task.paused)
				setTaskPaused(task, false);
			completeEndedConditionWait(task);
			if (task.killPromise !is null)
				session.end(EndMode.terminate);
			return;
		}
		if (task.hasPendingWait)
		{
			if (sessionForTask(tid) !is null)
				task.exitRequested = true;
			notifyOutboxStop(tid);
			cancelWorktreeAdmission(tid, "end");
			requestDead(tid, userEnd: true).ignoreResult();
			if (task.paused)
				if (auto reason = unpauseTask(tid))
					host_.appendTaskDiagnostic(tid, "Failed to unpause for End", reason);
			return;
		}
		if (host_.shuttingDown() || task.turns.endRequested)
		{
			cancelWorktreeAdmission(tid, "end");
			endTask(tid);
			return;
		}

		auto queue = task.processQueue;
		auto session = writableSession(tid);
		if (session is null)
		{
			notifyOutboxStop(tid);
			if (sessionForTask(tid) is null)
				cancelWorktreeAdmission(tid, "end");
			else if (queue.mergePendingDeadIntent(task.sessionIncarnation,
				TaskProcessQueue.DeadIntent(EndMode.finishTurn, true)))
				task.exitRequested = true;
			if (queue.supersedeQueuedUserWakes() && !queue.alivePending)
				queue.requestDead(supersedes: false).ignoreResult();
			return;
		}

		task.requestTurnEnd();
		notifyOutboxStop(tid);
		queue.supersedeQueuedUserWakes();
		if (auto dialogs = cast(AgentDialogSession) session)
			dialogs.cancelDialogsForEnd();
		if (auto routes = tid in resourceSessions_)
			foreach (child; (*routes).keys)
				publishInputDependentRoute(tid, child);
		host_.catalogChanged(tid);
		if (task.turns.quiescent)
			settleIdle(tid);
	}

	private void completeEndedConditionWait(TaskData* task)
	{
		const tid = task.tid;
		task.dropPendingWait();
		host_.persistResultText(tid, task.resultText);
		host_.transitionTaskFrom(tid, [TaskStatus.active, TaskStatus.alive, TaskStatus.sleeping],
			TaskStatus.completed, TaskNotificationChange.preserve);
		host_.recordChildTerminal(tid);
	}

	void endTask(int tid)
	{
		auto task = requireTask(tid, "End requires an existing task");
		if (auto session = sessionForTask(tid))
		{
			if (task.processQueue.mergePendingDeadIntent(task.sessionIncarnation,
				TaskProcessQueue.DeadIntent(EndMode.finishTurn, true)))
				task.exitRequested = true;
			else if (!task.ending && !session.inputClosed)
			{
				requestDead(tid, userEnd: true).ignoreResult();
				return;
			}
			task.processQueue.supersedeQueuedWakes();
		}
		else if (task.processQueue.alivePending)
			requestDead(tid, userEnd: true).ignoreResult();
	}

	private static bool pauseStatus(TaskStatus status)
	{
		return status == TaskStatus.active || status == TaskStatus.alive || status == TaskStatus.waiting;
	}

	package(cydo) void recordImageRefusal(int tid, const ImageInputCapability capability)
	{
		auto task = requireTask(tid, "Image refusal requires an existing task");
		updateRecordedImageRefusal(task, sessions_[tid], capability);
	}

	private static void updateRecordedImageRefusal(TaskData* task, const ref SessionBinding binding,
		const ImageInputCapability capability)
	{
		assert(capability.kind != ImageInputCapability.Kind.unknown);
		alias Record = typeof(task.recordedImageRefusal);
		task.recordedImageRefusal = capability.kind == ImageInputCapability.Kind.refused
			? Record(capability.reason, binding.sessionConfig.agentName, capability.refusingModel)
			: Record.init;
	}

	string imageInputRefusal(ref TaskData task, AgentSession liveSession)
	{
		if (task.resource.isVirtual)
		{
			if (auto route = resourceSessionForTask(task))
			{
				const capability = route.imageInputCapability;
				if (capability.kind != ImageInputCapability.Kind.unknown)
					return capability.reason;
			}
			auto agent = taskAgent(task.tid);
			return agent is null ? null : agent.imageInputRefusal(task.resource.kind);
		}
		if (liveSession !is null)
		{
			const capability = liveSession.imageInputCapability;
			if (capability.kind != ImageInputCapability.Kind.unknown)
				return capability.reason;
		}
		auto selected = host_.taskAgent(&task);
		if (selected.name.state == TaskAgentState.unallocatedPool || selected.agent is null)
			return null;
		if (auto reason = selected.agent.imageInputRefusal(task.resource.kind))
			return reason;
		const recorded = task.recordedImageRefusal;
		if (recorded.reason.length && recorded.agentName == task.agentName)
		{
			if (recorded.refusingModel.isNull)
				return recorded.reason;
			const model = stoppedLaunchModel(&task);
			if (!model.isNull && model.get.length && model.get == recorded.refusingModel.get)
				return recorded.reason;
		}
		return null;
	}

	string pauseUnavailable(const TaskData* task, string hostReason)
	{
		auto tid = task.tid;
		if (task.resource.isVirtual)
			return "Pause the owning task";
		if (task.status == TaskStatus.sleeping)
			return sessionForTask(tid) is null && (task.processQueue is null || !task.processQueue.alivePending)
				? null : "Task is starting";
		if (!pauseStatus(task.status))
			return "Task is not in flight";
		auto session = sessionForTask(tid);
		if (task.ending || task.turns.endRequested || tid in pendingExits_
			|| (task.processQueue !is null && task.processQueue.deadPending)
			|| (session !is null && session.inputClosed))
			return "Task is ending";
		if (task.undoStopInProgress || (task.nativeUndoState == NativeUndoState.inFlight
			|| task.nativeUndoState == NativeUndoState.backingUp))
			return "Undo is in progress";
		if (task.historyOperations > 0)
			return "Fork or undo is in progress";
		// Virtual history mutations lease the resource and use the owner's transport.
		foreach (resourceTid; host_.resourceTids(tid))
		{
			auto resource = requireTask(resourceTid, "Indexed resource requires a task");
			if (resource.historyOperations > 0)
				return "Fork or undo is in progress";
		}
		if (nativeHistorySourceOperationInProgress(tid))
			return "Fork source operation is in progress";
		if (task.turns.submissionPending
			|| (session is null && task.processQueue !is null && task.processQueue.alivePending))
			return "Task is starting";
		if (session is null)
			return null;
		return hostReason is null ? session.pauseUnavailable : hostReason;
	}

	void delegate() beginHistoryOperation(int tid, HistoryLeaseKind kind)
	{
		auto task = requireTask(tid, "History operation requires an existing task");
		auto owner = ownerTid(*task, host_.getTask);
		assert(!requireTask(owner, "History operation owner requires a task").paused,
			"Paused task must not start a history mutation");
		void onChanged(int changedTid)
		{
			if (host_.historyLeaseChanged)
				host_.historyLeaseChanged(changedTid, task.historyOperations > 0);
			host_.catalogChanged(changedTid);
			if (changedTid != owner)
				pauseAvailabilityChanged(owner);
			else if (cast(CopilotSession) sessionForTask(owner) !is null)
				markCopilotChildInputChanged(owner);
		}
		task.acquireHistoryOperation(kind, &onChanged);

		bool released;
		return {
			if (released)
				return;
			released = true;
			if (auto current = host_.getTask(tid))
				current.releaseHistoryOperation(kind, &onChanged);
		};
	}

	private void setTaskPaused(TaskData* task, bool paused)
	{
		host_.persistTaskPaused(task.tid, paused);
		task.paused = paused;
	}

	private void publishPauseChange(int tid)
	{
		if (host_.publishPauseChange !is null)
			host_.publishPauseChange(tid);
		else
			host_.catalogChanged(tid);
	}

	string pauseTask(int tid)
	{
		auto task = requireTask(tid, "Task must exist to pause");
		if (task.paused)
			return null;
		if (auto reason = pauseUnavailable(task, host_.pauseUnavailableReason()))
			return reason;
		auto session = sessionForTask(tid);
		setTaskPaused(task, true);
		try
		{
			if (session !is null)
				session.setFrozen(true);
			else if (task.status == TaskStatus.sleeping)
				host_.conditionWaits().suspend(tid);
		}
		catch (Exception e)
		{
			setTaskPaused(task, false);
			return e.msg;
		}
		publishPauseChange(tid);
		publishMappedSessionHistoryOperations(tid, session);
		return null;
	}

	string unpauseTask(int tid)
	{
		auto task = requireTask(tid, "Task must exist to unpause");
		if (!task.paused)
			return null;
		auto session = sessionForTask(tid);
		assert(session is null || session.frozen);
		try
		{
			if (session !is null)
				session.setFrozen(false);
		}
		catch (Exception e)
			return e.msg;
		setTaskPaused(task, false);
		publishPauseChange(tid);
		publishMappedSessionHistoryOperations(tid, session);
		if (session is null)
		{
			if (worktreeLock_ !is null && worktreeLock_.queued(tid))
				return null;
			if (task.status == TaskStatus.sleeping)
				host_.conditionWaits().schedule(tid);
			else if (pauseStatus(task.status))
				resumeInterruptedTask(tid, Interruption.init);
			host_.pump(tid);
		}
		else if (!session.inputClosed)
		{
			// A reaped session's held output and exit still have to drain.
			if (task.turns.quiescent)
				settleIdle(tid);
			else
				host_.pump(tid);
		}
		return null;
	}

	string[] killTaskTree(int root, bool delegate(int tid) stopSupported)
	{
		int[][int] children;
		foreach (tid; host_.snapshotTaskIds())
			children[requireTask(tid, "Task tree member must exist").parentTid] ~= tid;

		int[] members;
		bool[int] visited;
		void walk(int tid)
		{
			assert(tid !in visited, "Task tree revisits a member");
			visited[tid] = true;
			members ~= tid;
			if (auto descendants = tid in children)
				foreach (child; *descendants)
					walk(child);
		}
		walk(root);

		foreach (tid; members)
			requireTask(tid, "Task tree member must exist").fenceTree();
		foreach (tid; members)
		{
			cancelWorktreeAdmission(tid, "kill");
			endSessionToolCalls(tid, sessionForTask(tid));
			host_.abandonTreeWork(tid);
		}

		string[] errors;
		foreach (tid; members)
		{
			auto task = requireTask(tid, "Task tree member must exist");
			host_.dropOwedWaitNotice(tid);
			auto session = sessionForTask(tid);
			auto plan = killPlan(task, session, stopSupported(tid), subtree: true);
			if (plan.any)
			{
				if (auto error = executeKill(task, session, plan, subtree: true))
					errors ~= error;
			}
			else if (session is null && !task.resource.isVirtual)
				notifyOutboxStop(tid);
		}
		return errors;
	}

	string killTask(int tid, bool stopSupported)
	{
		auto task = requireTask(tid, "Task must exist to kill");
		host_.dropOwedWaitNotice(tid);
		auto session = sessionForTask(tid);
		return executeKill(task, session, killPlan(task, session, stopSupported));
	}

	private string executeKill(TaskData* task, AgentSession session, KillPlan plan, bool subtree = false)
	{
		const tid = task.tid;
		assert(plan.any, "Kill requires an admitted Kill action");
		const held = session !is null && session.frozen;
		if (plan.action == KillAction.killProcess)
		{
			try
				session.signalScopeKill();
			catch (Exception e)
				return e.msg;
		}
		const droppedLockAction = worktreeLock_ !is null && worktreeLock_.queued(tid);
		cancelWorktreeAdmission(tid, "kill");
		if (plan.clearsPause)
			setTaskPaused(task, false);
		final switch (plan.action)
		{
		case KillAction.killProcess, KillAction.terminateStartup, KillAction.settleDrainingExit:
			const killProcess = plan.action == KillAction.killProcess;
			const armedWait = task.hasPendingWait || task.status == TaskStatus.sleeping;
			task.wasKilledByUser = true;
			task.sessionKilled = true;
			notifyOutboxStop(tid);
			const sleeping = task.status == TaskStatus.sleeping;
			if (sleeping)
			{
				requestSleepTermination(task);
				endSessionToolCalls(tid, session);
				settleFailedOutcome(tid, "Killed by the user", "Task killed");
			}
			else
				requestDead(tid, mode: plan.action == KillAction.terminateStartup ? EndMode.terminate : EndMode.finishTurn).ignoreResult();
			if (killProcess)
			{
				auto effective = session.kill();
				assert(effective || held || armedWait);
			}
			if (sleeping && task.killPromise !is null)
				session.end(EndMode.terminate);
			if (!subtree && !sleeping)
				endSessionToolCalls(tid, session);
			break;
		case KillAction.settlePendingExit:
			notifyOutboxStop(tid);
			requestDead(tid).ignoreResult();
			settlePendingExit(tid);
			break;
		case KillAction.closeForkSource:
			task.processQueue.supersedeQueuedWakes();
			forkSourceOperations_[tid].closeByUser();
			notifyOutboxStop(tid);
			break;
		case KillAction.failWithoutProcess:
			task.dropPendingWait();
			notifyOutboxStop(tid);
			if (auto operation = tid in forkSourceOperations_)
				(*operation).closeStdin();
			requestDead(tid).ignoreResult();
			settleFailedOutcome(tid, "Killed by the user", "Task killed");
			break;
		case KillAction.cancelQueuedWake:
			if (droppedLockAction && session is null
				&& (task.status == TaskStatus.completed || task.status == TaskStatus.failed))
				failQueuedDelivery_(tid, "Task was killed before it received the question");
			if (session is null)
			{
				requestDead(tid).ignoreResult();
				notifyOutboxStop(tid);
			}
			else
				task.processQueue.supersedeQueuedWakes();
			break;
		case KillAction.none:
			break;
		}
		if (host_.getTask(tid) !is null)
		{
			if (plan.clearsPause)
				publishPauseChange(tid);
			else
				host_.catalogChanged(tid);
		}
		return null;
	}

	/// Settle prompts and close the call gate while this session still owns the task.
	private void endSessionToolCalls(int tid, AgentSession session)
	{
		auto mapped = tid in sessions_;
		if (mapped is null || mapped.session !is session)
			return;
		if (worktreeLock_ !is null)
			worktreeLock_.cancelHeldTools(tid, "session-ending");
		host_.failPendingPermissionPromptOnExit(tid);
		host_.closeToolCalls(tid);
	}

	private void endSession(int tid, AgentSession session, EndMode mode)
	{
		session.end(mode);
		if (!session.toolCallsSurviveStdinClose && cast(DeferredToolCallsSession) session is null)
			endSessionToolCalls(tid, session);
	}

	TaskSessionLaunch prepareTaskSessionLaunch(int tid, TaskAgent taskAgent,
		const(TaskTypeDef)* typeDef, GitMetadataSource gitMetadata)
	{
		return buildTaskSessionLaunch(tid, taskAgent, typeDef, gitMetadata,
			LaunchOwnership.task);
	}

	version (unittest) TaskSessionLaunch prepareTaskSessionLaunch(int tid, Agent agent, const(TaskTypeDef)* def)
	{
		return prepareTaskSessionLaunch(tid, testTaskAgent(host_.getTask(tid).agentName, agent), def, inlineGitMetadataSource());
	}

	version (unittest) TaskSessionLaunch prepareOperationSessionLaunch(int tid, Agent agent, const(TaskTypeDef)* def)
	{
		return prepareOperationSessionLaunch(tid, testTaskAgent(host_.getTask(tid).agentName, agent), def);
	}

	/// Build a current-config launch for a one-shot operation without assigning
	/// it to TaskData.launch. The operation caller owns sandbox cleanup.
	version (unittest) TaskSessionLaunch prepareOperationSessionLaunch(int tid, TaskAgent taskAgent,
		const(TaskTypeDef)* typeDef)
	{
		return buildTaskSessionLaunch(tid, taskAgent, typeDef,
			inlineGitMetadataSource(),
			LaunchOwnership.operation);
	}

	void captureHistoryOperationLaunch(int tid, const ref HistoryAccess source,
		ref HistoryOperationLaunchContext destination, bool child, GitMetadataSource gitMetadata)
	{
		auto td = requireTask(tid, "History operation requires an existing task");
		UnsandboxedCommandExecution verdict;
		auto context = destination;
		if (!child)
			context.history.agent = cast(Agent) source.agent;
		destination.launch = planTaskSessionLaunch(td,
			TaskAgent(context.agentName, context.history.agent), inheritedTaskTypeDef(td),
			gitMetadata,
			LaunchOwnership.operation, Nullable!string.init, &context, verdict, child);
	}

	TaskSessionLaunch prepareHistoryOperationLaunch(int tid,
		HistoryOperationLaunchContext destination)
	{
		enforce(sessionBinding(tid) is null, "History operation launch requires an unmapped task");
		auto td = requireTask(tid, "History operation requires an existing task");
		enforce(td.launch is null, "Operation launch requires TaskData.launch to have been cleared");
		if (destination.launch.source.history.agent.driver == AgentDriver.codex)
		{
			auto catalog = host_.taskTypeCatalog;
			const audience = taskAudience(td, id => host_.getTask(id),
				catalog.getTaskTypesForProject(td.projectPath),
				catalog.getEntryPointsForProject(td.projectPath),
				catalog.singletonsForProject(td.projectPath));
			destination.launch.source.sessionConfig.agenticWaitGuidance = agenticWaitGuidance(td.projectPath, audience);
		}
		auto context = materializeLaunchPaths(td, destination.launch);
		auto lease = context.prepareProcessLaunch();
		return TaskSessionLaunch(lease.launch, context.sessionConfig, lease: lease);
	}

	/// Use the live session's launch while one runs, else a launch built from
	/// the current configuration for this one command.
	Promise!LaunchLease acquireOperationLaunch(int tid, lazy string prefixTempDir = tempDir())
	{
		try
		{
			auto prefix = prefixTempDir;
			auto td = requireTask(tid, "Task not found");
			enforce(td.status != TaskStatus.importable, "The task is importable");
			if (td.launch !is null)
				return resolve(td.launch.hold());

			return probeLaunchGitMetadata(tid).then((LaunchGitProbes probes) {
				auto current = host_.getTask(tid);
				enforce(current !is null, "Task not found");
				if (current.launch !is null)
					return current.launch.hold();
				auto launch = buildTaskSessionLaunch(tid, host_.taskAgent(current), inheritedTaskTypeDef(current),
					&probes.grant, LaunchOwnership.operation, prefixTempDir: prefix);
				return launch.lease;
			});
		}
		catch (Exception error)
			return reject!LaunchLease(error);
	}

	/// Use the live session's launch while one runs, else a launch built from
	/// the current configuration for this one command.
	Promise!SandboxedCommandResult runInTaskSandbox(int tid, string[] command, immutable(ubyte)[] input = null)
	{
		return runSandboxedCommand(tid, command, tempDir(), input);
	}

	private Promise!SandboxedCommandResult runSandboxedCommand(int tid, string[] command,
		lazy string prefixTempDir, immutable(ubyte)[] input = null)
	{
		import cydo.agent.process : collectCommandOutput;
		import cydo.runtime.launch.invocation : SpawnInvocation, TaskSpawnOptions;

		return acquireOperationLaunch(tid, prefixTempDir).then((LaunchLease op) {
			auto launch = op.launch;
			auto invocation = SpawnInvocation.forTask(launch, command,
				TaskSpawnOptions(reportBwrapChild: false, scoped: false));
			return collectCommandOutput(invocation, input).then((SandboxedCommandResult result) {
				op.release();
				return resolve(result);
			}, (Exception error) {
				op.release();
				return reject!SandboxedCommandResult(error);
			});
		});
	}

	private TaskSessionLaunch buildTaskSessionLaunch(int tid, TaskAgent selected,
		const(TaskTypeDef)* typeDef, GitMetadataSource gitMetadata, LaunchOwnership ownership, Nullable!string previewWorkspace = Nullable!string.init,
		HistoryOperationLaunchContext* destination = null,
		lazy string prefixTempDir = tempDir(), bool usesModel = true)
	{
		auto td = requireTask(tid,
			"Task must exist before preparing session launch");
		if (ownership == LaunchOwnership.operation)
			enforce(td.launch is null,
				"Operation launch requires TaskData.launch to have been cleared");

		UnsandboxedCommandExecution verdict;
		auto plan = planTaskSessionLaunch(td, selected, typeDef, gitMetadata, ownership,
			previewWorkspace, destination, verdict, usesModel: usesModel);
		auto context = materializeLaunchPaths(td, plan);
		auto lease = context.prepareProcessLaunch(prefixTempDir);
		auto processLaunch = lease.launch;
		if (ownership == LaunchOwnership.task)
		{
			td.installLaunch(lease);
			td.unsandboxedCommandExecution = verdict;
		}
		return TaskSessionLaunch(processLaunch, context.sessionConfig, plan.allowPrivilegedTaskOverrides,
			ownership == LaunchOwnership.operation ? lease : null);
	}

	private string agenticWaitGuidance(string projectPath, TaskAudience audience)
	{
		import std.string : strip;

		if (audience != TaskAudience.agentic)
			return null;
		auto guidance = promptTemplateSource(host_.taskTypeCatalog.promptSearchPath(projectPath),
			"prompts/codex_agentic_waits.md").strip();
		return guidance.length > 0 ? guidance : null;
	}

	private HistoryLaunchPlan planTaskSessionLaunch(const TaskData* td, TaskAgent selected,
		const(TaskTypeDef)* typeDef, GitMetadataSource gitMetadata, LaunchOwnership ownership, Nullable!string previewWorkspace,
		HistoryOperationLaunchContext* destination, out UnsandboxedCommandExecution verdict,
		bool historyChild = false, bool usesModel = true)
	{
		auto taskAgent = selected.require();
		SessionConfig sessionConfig;
		auto taskTypes = host_.taskTypeCatalog.getTaskTypesForProject(td.projectPath);
		auto entryPoints = host_.taskTypeCatalog.getEntryPointsForProject(td.projectPath);
		bool interactive = taskTypes.isInteractive(entryPoints, td.taskType);
		assert(td.status != TaskStatus.importable || !previewWorkspace.isNull,
			"Importable driver history requires an explicit preview workspace");
		auto workspace = previewWorkspace.isNull ? td.workspace : previewWorkspace.get;
		auto inherited = typeDef is null ? TaskTypeDef.init : copyTaskTypeDefinition(*typeDef);
		inherited.name = td.taskType;
		TaskMountPolicy mount;
		verdict = UnsandboxedCommandExecution.no;
		string verdictSource;
		const rendersDeveloperPrompt = ownership == LaunchOwnership.task && taskAgent.supportsDeveloperPrompt;
		if (ownership == LaunchOwnership.task)
		{
			auto policy = resolveCheckedTaskSandboxPolicy(*host_.currentConfig(), td, selected.name,
				inherited, td.overrides, interactive, rendersDeveloperPrompt);
			verdict = policy.verdict;
			verdictSource = policy.verdictSource;
			mount = policy.mount;
		}
		else
			mount = resolveTaskMountPolicy(inherited, td.overrides, td.hasWorktree, td.ownsWorktree && !historyChild);
		auto patched = applyTaskOverrides(inherited, td.overrides);
		if (patched.allow_native_subagents)
		{
			enforce(patched.creatable_tasks.length == 0,
				"Native subagents require a task type that cannot create tasks");
			sessionConfig.allowNativeSubagents = true;
		}
		auto projectSingletons = host_.taskTypeCatalog.singletonsForProject(td.projectPath);
		auto singletons = singletonsOfferedTo(taskTypes, entryPoints, projectSingletons, td.taskType);
		auto singletonsSummary = formatCompactSingletonToolSummary(singletons);
		if (usesModel)
		{
			auto spec = launchModelSpec(td.workspace, selected.name.configured, taskAgent, typeDef, td.overrides);
			sessionConfig.model = spec.model;
			sessionConfig.effort = spec.effort;
		}
		// History children get their audience when their task row is materialized.
		if (!historyChild)
		{
			const audience = taskAudience(td, id => host_.getTask(id), taskTypes, entryPoints, projectSingletons);
			if (taskAgent.driver == AgentDriver.codex)
				sessionConfig.agenticWaitGuidance = agenticWaitGuidance(td.projectPath, audience);
			if (rendersDeveloperPrompt && hasTaskSystemPrompt(typeDef, td.overrides.system_prompt_template))
			{
				auto outputFile = host_.outputPath(td);
				auto statusFile = statusFilePromptVar(patched, audience == TaskAudience.userFacing,
					audience == TaskAudience.singleton, outputFile);
				sessionConfig.appendSystemPrompt = loadTaskTypeSystemPrompt(patched, taskTypes,
					td.taskType, host_.taskTypeCatalog.promptSearchPath(td.projectPath),
					audience,
					host_.currentConfig().suggestions, outputFile,
					extraVars: ["tid": td.tid.to!string], singletons: singletons,
					sourceOverride: td.overrides.system_prompt_template, statusFile: statusFile);
			}
		}
		sessionConfig.mcpSocketPath = host_.mcpSocketPath();

		auto repo = repoOf(td);
		auto workDir = repo.repoPath.length > 0 ? repo.repoPath : null;

		auto taskCwd = host_.effectiveCwd(td);
		auto chdir = taskCwd.length > 0 ? taskCwd : workDir;

		bool readOnly = mount.readOnly;
		auto context = ConfiguredNativeHistoryContext(selected.name.configured, workspace, workDir, readOnly,
			mount.isolation);
		auto nativeHistoryContext = resolveNativeHistoryContext(*host_.currentConfig(), taskAgent, context,
			host_.currentAgentScopeHost(), host_.runtimeBase, host_.currentNativeHistoryEnv());
		if (destination !is null && destination.history.profile.root.length > 0)
			enforce(nativeHistoryContext.profile == destination.history.profile,
				"Native history profile changed before launch planning");
		enforce(nativeHistoryContext.agent.driver == taskAgent.driver,
			"Configured native history Agent does not match the task Agent driver");
		auto sandbox = nativeHistoryContext.sandbox;
		auto executable = checkedAgentExecutable(taskAgent, sandbox);
		verdict = effectiveUnsandboxedCommandExecution(verdict,
			sandbox.isolate_filesystem, sandbox.isolate_processes, verdictSource);
		sandbox.bwrapCandidates = host_.bwrapCandidates;
		if (destination !is null)
			sandbox.env = sandbox.env.dup;

		if (td.hasWorktree && workDir.length > 0)
		{
			sandbox.paths.require(workDir, PathAccess.ro,
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, workDir,
					"base checkout"));
			sandbox.paths.restrictExactToReadOnly(workDir,
				SandboxPathOrigin(SandboxPathOriginKind.exactReadOnly, workDir,
					"base checkout"));
		}

		if (workDir.length > 0 && (repo.isGitCheckout || td.hasWorktree))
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
				gitMetadata(sandbox.paths, workDir,
					pathAccessFor(workDirView.get.effectiveMode),
					SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, workDir,
						"checkout Git metadata"));
		}

		string wtPath;
		string[] checkoutLinks;
		if (td.hasWorktree && workDir.length > 0)
		{
			// An owned worktree lives in the always-writable task directory.
			// Launching again must preserve that write access.
			wtPath = host_.worktreePath(td);
			enforce(wtPath.length > 0, "Worktree path must not be empty for worktree task");
			checkoutLinks = worktreeLinks(td);
			bool worktreeReadOnly = readOnly && (!td.ownsWorktree || historyChild);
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
			gitMetadata(sandbox.paths, wtPath,
				pathAccessFor(wtView.get.effectiveMode),
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, wtPath,
					"active worktree Git metadata"));
		}

		auto reachesWorktree = host_.taskTypeCatalog.reachesWorktreeFor(td.projectPath);
		if (workDir.length > 0 && (repo.isGitCheckout || td.hasWorktree)
			&& td.taskType in reachesWorktree && reachesWorktree[td.taskType])
			gitMetadata(sandbox.paths, workDir, PathAccess.alwaysRw,
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, workDir,
					"worktree-reachable checkout Git metadata"));

		version (Posix)
		{
			auto mcpSocketPath = host_.mcpSocketPath();
			if (mcpSocketPath.length > 0)
				sandbox.paths.require(mcpSocketPath, PathAccess.ro,
					SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, mcpSocketPath,
						"MCP socket"));
		}

		string memoryDir;
		if (workDir.length > 0)
		{
			memoryDir = buildPath(workDir, ".cydo", "memory");
			sandbox.paths.require(memoryDir, PathAccess.alwaysRw,
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, memoryDir,
					"canonical memory"));
		}

		sessionConfig.workspace = context.workspaceName;
		sessionConfig.workDir = chdir !is null ? chdir : "";
		RenderedCydoToolsOptions renderedToolOptions;
		renderedToolOptions.includeBash = taskAgent.needsBash();
		renderedToolOptions.includeUnsandboxedCommand = verdict != UnsandboxedCommandExecution.no;
		renderedToolOptions.includeCreateWorktree = !historyChild
			&& createWorktreeUnavailableReason(td, repo.isGitCheckout, taskTypes) is null;
		renderedToolOptions.includeWaitUntil = !historyChild && waitUntilAllowed(taskTypes, entryPoints,
			host_.taskTypeCatalog.singletonsForProject(td.projectPath), td.taskType);
		auto sessionTools = buildCydoSessionTools(taskTypes, entryPoints,
			td.taskType, singletonsSummary, renderedToolOptions);
		sessionConfig.toolPlaceholders = sessionTools.placeholders;
		sessionConfig.includeTools = sessionTools.includeTools;
		sessionConfig.allowScheduledWakeups = interactive;

		sessionConfig.permissions = destination is null
			? host_.permissionSettings(td)
			: destination.permissions;

		host_.reportMcpToolDescriptionLimit(td.projectPath, td.taskType,
			checkToolDescriptionViolations(td.taskType, buildRenderedCydoToolsList(sessionTools)));
		sessionConfig.agentName = selected.name.stored;

		// Codex embeds the role in the user message after manual compaction.
		// Its live session must keep the policy under which it was launched.
		const allowPrivilegedTaskOverrides = ownership == LaunchOwnership.task && taskAgent.driver == AgentDriver.codex
			&& resolveAllowPrivilegedTaskOverrides(*host_.currentConfig(), selected.name.require(), td.workspace);
		nativeHistoryContext.sandbox = sandbox;
		auto source = HistorySourceLaunch(nativeHistoryContext, sessionConfig, chdir, executable);
		auto taskDir = host_.captureTaskDir is null ? null : host_.captureTaskDir(td);
		return HistoryLaunchPlan(source, workDir, wtPath, checkoutLinks, memoryDir, taskDir, allowPrivilegedTaskOverrides);
	}

	private HistorySourceLaunch materializeLaunchPaths(const TaskData* td, HistoryLaunchPlan plan)
	{
		auto launch = plan.source;
		auto sandbox = &launch.history.sandbox;
		auto tdDir = plan.taskDir is null ? host_.taskDir(td) : plan.taskDir(td.tid);
		mkdirRecurse(tdDir);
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

		if (plan.worktreePath.length > 0)
			linkCheckoutFiles(plan.repoPath, plan.worktreePath, plan.worktreeLinks);
		if (plan.memoryDir.length > 0)
			mkdirRecurse(plan.memoryDir);
		sandbox.sharedTmpPath = host_.resolveSharedTmpPath(td.tid);
		auto taskTmpPath = launchSandbox.taskTmpHostPath(sandbox.sharedTmpPath, td.tid);
		version (Windows)
			launchSandbox.makePrivateDirectory(taskTmpPath);
		else
			mkdirRecurse(taskTmpPath);
		import cydo.foundation.platform.process : setProcessEnvironment;

		auto agentTmpPath = launchSandbox.taskTmpAgentPath(
			sandbox.sharedTmpPath, td.tid, sandbox.isolate_filesystem);
		sandbox.env = sandbox.env.dup;
		setProcessEnvironment(sandbox.env, "TMPDIR", agentTmpPath);
		version (Windows)
		{
			setProcessEnvironment(sandbox.env, "TMP", agentTmpPath);
			setProcessEnvironment(sandbox.env, "TEMP", agentTmpPath);
		}
		launch.sessionConfig.tasksDir = tasksRoot;
		return launch;
	}

	/// Find the checkout the worktree was forked from, skipping ancestors
	/// that share the same worktree.
	private string worktreeForkBasePath(const TaskData* td)
	{
		string forkPath;
		int current = td.parentTid;
		while (current > 0)
		{
			auto ancestor = host_.getTask(current);
			if (ancestor is null)
				break;
			if (td.worktreeTid > 0 && ancestor.worktreeTid == td.worktreeTid)
			{
				current = ancestor.parentTid;
				continue;
			}
			if (ancestor.hasWorktree && ancestor.worktreeTid != td.worktreeTid)
				forkPath = host_.worktreePath(ancestor);
			else
				forkPath = ancestor.projectPath;
			break;
		}
		return forkPath.length == 0 ? td.projectPath : forkPath;
	}

	DiskScanInput diskScanInput(int tid, immutable(SharedTmpBaseline) baseline, bool optionalRoots = false)
	{
		import std.algorithm : any;

		auto td = requireTask(tid, "Disk scan requires an existing task");
		auto taskDir = host_.taskDir(td);
		auto worktreePath = worktreePathForTaskDir(taskDir);
		bool hostsWorktree = (td.ownsWorktree
			|| (td.parentTid == 0 && host_.snapshotTaskIds().any!(id =>
				requireTask(id, "Worktree scan task must exist").worktreeTid == tid)))
			&& exists(worktreePath);
		return buildDiskScanInput(tid, DiskUsageHost(
			taskDir: (int taskTid) => taskDir,
			sharedTmpPath: optionalRoots ? host_.inspectionSharedTmpPath : host_.resolveSharedTmpPath,
			sharedTmpBaseline: (int taskTid) => baseline,
			hostsWorktree: (int taskTid) => hostsWorktree,
			worktreePath: (int taskTid) => worktreePath,
			forkBasePath: (int taskTid) => worktreeForkBasePath(td),
			forkRepository: (int taskTid) => repoOf(td).repoPath,
		), optionalRoots);
	}

	DiskScanInput inspectionScanInput(int tid)
	{
		auto baseline = sessionForTask(tid) is null ? null : sharedTmpBaseline(tid);
		return diskScanInput(tid, baseline, true);
	}

	Nullable!SharedTmpExclusivity liveSharedTmpExclusivity(int tid)
	{
		return sessionForTask(tid) is null
			? Nullable!SharedTmpExclusivity.init
			: Nullable!SharedTmpExclusivity(sharedTmpRuns_.exclusivity(host_.inspectionSharedTmpPath(tid), tid));
	}

	package(cydo) YieldProbeInput yieldProbeInput(int tid)
	{
		import std.algorithm : canFind;

		auto task = requireTask(tid, "Yield gates require an existing task");
		auto input = YieldProbeInput(nagged: task.naggedYieldGates, worktreeTid: task.worktreeTid,
			hasWorktree: task.hasWorktree);
		if (!input.nagged.contains(outputsGate))
		{
			if (auto typeDef = inheritedTaskTypeDef(task))
				input.outputs = typeDef.output_type.idup;
			if (input.outputs.canFind(OutputType.report))
				input.reportPath = host_.outputPath(task);
			if (input.hasWorktree && (input.outputs.canFind(OutputType.worktree)
				|| input.outputs.canFind(OutputType.commit)))
			{
				input.worktreePath = host_.worktreePath(task);
				input.forkBasePath = worktreeForkBasePath(task);
			}
		}
		if (input.hasWorktree && !input.nagged.contains(worktreeBranchGate))
		{
			input.readOnly = taskReadOnly(task);
			if (!input.readOnly && input.worktreePath.length == 0)
				input.worktreePath = host_.worktreePath(task);
		}
		return input;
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
		Nullable!ClaudeLaunchBaseline claudeBaseline;
		bool readOnly;
	}

	version (unittest) package(cydo) void spawnTaskSession(int tid)
	{
		installTaskSession(tid, startTaskSession(tid, inlineGitMetadataSource()));
	}

	private TaskData* requireTaskForStart(int tid)
	{
		auto td = requireTask(tid, "Task must exist before spawning session");
		assert(!td.paused, "Paused task must not start a session");
		assert(td.taskType.length > 0,
			"Task must have a task_type before spawning session");
		return td;
	}

	private static Nullable!ClaudeLaunchBaseline claudeLaunchBaseline(Agent agent,
		const ref NativeHistoryProfile profile, string resumeId)
	{
		if (agent.driver != AgentDriver.claude)
			return Nullable!ClaudeLaunchBaseline.init;
		return Nullable!ClaudeLaunchBaseline(resumeId.length
			? ClaudeLaunchBaseline.read(agent.historyPath(resumeId, profile))
			: ClaudeLaunchBaseline.fresh());
	}

	private StartedTaskSession startTaskSession(int tid, GitMetadataSource gitMetadata)
	{
		auto td = requireTaskForStart(tid);
		auto selected = host_.taskAgent(td);
		auto taskAgent = selected.require();
		auto resume = admitTask(*td).decide(TaskAction.resume);
		if (!resume.admitted)
		{
			auto refusal = resume.refusal.get;
			if (refusal.kind == TaskRefusal.Kind.unavailableAgent)
				throw new TaskAgentUnavailable(refusal.agentState, refusal.reason);
			if (refusal.kind == TaskRefusal.Kind.launch)
				throw new Exception(refusal.reason);
		}
		assert(resume.admitted,
			"Task must support resume before spawning its session");
		auto typeDef = inheritedTaskTypeDef(td);
		const readOnly = effectiveReadOnly(typeDef is null ? TaskTypeDef.init : *typeDef, td.overrides);
		scope (failure) releaseTaskLaunch(td);
		auto launch = prepareTaskSessionLaunch(tid, selected, typeDef, gitMetadata);
		td = requireTask(tid, "Task disappeared before session creation");
		discardPendingExit(tid);
		td.wasKilledByUser = false;
		td.sessionKilled = false;
		td.exitRequested = false;
		td.hadTurnResult = false;
		td.resetTurnOutcome();
		td.ending = false;
		td.clearLastSessionStatus();
		td.turnWorkingTs = 0;
		td.compactionReminder.sessionEnded();
		auto resumeSessionId = td.agentSessionId;
		// The shared directory and TMPDIR exist, and the agent cannot write yet.
		auto sharedBaseline = snapshotSharedTmp(launch.processLaunch.sandbox.sharedTmpPath);
		auto sharedTmpRun = sharedTmpRuns_.start(launch.processLaunch.sandbox.sharedTmpPath, tid,
			(int taskTid) {
				auto task = host_.getTask(taskTid);
				return task is null ? 0 : task.parentTid;
			});
		scope (failure) sharedTmpRuns_.finish(sharedTmpRun);
		auto claudeBaseline = claudeLaunchBaseline(taskAgent,
			launch.processLaunch.nativeHistoryProfile, resumeSessionId);
		auto session = taskAgent.createSession(tid, resumeSessionId,
			launch.processLaunch, launch.sessionConfig);
		auto configPath = taskAgent.lastMcpConfigPath;
		if (configPath.length)
			launch.processLaunch.artifacts.adopt(configPath);
		if (cast(NativeTitleAgent) taskAgent !is null && cast(NativeTitleSource) session is null)
		{
			session.end(EndMode.terminate);
			validateSessionCapabilities(taskAgent, session);
		}
		return StartedTaskSession(session, taskAgent, launch, resumeSessionId,
			rebindable(sharedBaseline), sharedTmpRun, claudeBaseline, readOnly);
	}

	private static void validateSessionCapabilities(Agent taskAgent, AgentSession session)
	{
		if (cast(NativeTitleAgent) taskAgent !is null)
			enforce(cast(NativeTitleSource) session !is null,
				"A native-title agent created a session without a native title source");
	}

	version (unittest) package(cydo) void installControllableSession(int tid, AgentSession session,
		Agent agent, NativeHistoryProfile profile, string resumeId, bool readOnly = false)
	{
		prepareHistoryIndexForTest(agent, profile);
		auto launch = TaskSessionLaunch(testLaunch(profile: profile).launch, SessionConfig.init);
		auto sharedTmpRun = sharedTmpRuns_.start(launch.processLaunch.sandbox.sharedTmpPath, tid, (int) => 0);
		scope (failure) sharedTmpRuns_.finish(sharedTmpRun);
		installTaskSession(tid, StartedTaskSession(session, agent, launch, resumeId, sharedTmpRun: sharedTmpRun,
			claudeBaseline: claudeLaunchBaseline(agent, profile, resumeId),
			readOnly: readOnly));
	}

	private void publishNativeSessionOwnershipChange(string sessionId)
	{
		if (host_.nativeSessionOwnershipChanged !is null && !host_.shuttingDown())
			host_.nativeSessionOwnershipChanged(sessionId);
	}

	private void removeLiveHistoryBinding(int tid)
	{
		if (auto binding = tid in liveHistoryBindings_)
		{
			auto sessionId = binding.sessionId;
			liveHistoryBindings_.remove(tid);
			publishNativeSessionOwnershipChange(sessionId);
		}
	}

	private void recordConfirmedNativeSession(int tid, TaskData* current, string sessionId)
	{
		if (!current.firstSubmissionAccepted)
		{
			if (auto binding = tid in liveHistoryBindings_)
			{
				assert(binding.sessionId == sessionId);
				binding.nativePersisted = true;
			}
			return;
		}
		current.nativeIdOnStartOwner = null;
		if (current.agentSessionId.length > 0)
			enforce(current.agentSessionId == sessionId,
				"Resumed native session ID does not match the persisted task ID");
		else
		{
			current.agentSessionId = sessionId;
			host_.setAgentSessionId(tid, sessionId);
			publishNativeSessionOwnershipChange(sessionId);
		}
	}

	package(cydo) void confirmNativeSessionFromHistory(int tid, string sessionId)
	{
		auto binding = tid in liveHistoryBindings_;
		if (binding is null || binding.sessionId != sessionId)
			return;
		recordConfirmedNativeSession(tid, requireTask(tid, "Native history task must exist"), sessionId);
	}

	private void installTaskSession(int tid, StartedTaskSession started, bool provisionalWake = false)
	{
		auto td = requireTask(tid, "Task must exist before installing session");
		auto session = started.session;
		auto taskAgent = started.agent;
		validateSessionCapabilities(taskAgent, session);
		auto launch = started.launch;
		auto resumeSessionId = started.resumeSessionId;
		auto claudeBaseline = started.claudeBaseline;
		if (auto binding = tid in liveHistoryBindings_)
		{
			auto previous = tid in sessions_;
			if (previous is null || (*binding).owner is previous.session)
				removeLiveHistoryBinding(tid);
		}
		if (tid in sessions_)
			releaseSessionResources(tid);
		liveUsageBindings_.remove(tid);
		if (cast(PlanUsageSource) session !is null)
			liveUsageBindings_[tid] = LiveUsageBinding(td.agentName, taskAgent.driver, launch.sessionConfig.model);
		mapSession(tid, SessionBinding(session, taskAgent, launch.processLaunch.nativeHistoryProfile,
			launch.sessionConfig, provisionalWake: provisionalWake, readOnly: started.readOnly,
			liveModel: LiveModelState(appliedOverrides: td.overrides)));
		bindRunHost(tid, session.resourceRunHost);
		if (host_.resourceOwnerBindingChanged !is null && !host_.shuttingDown())
			host_.resourceOwnerBindingChanged(tid);
		sharedTmpBaselines_[tid] = started.sharedBaseline;
		const incarnation = td.sessionIncarnation = ++nextIncarnation_;
		if (!td.treeKilled)
			host_.openToolCalls(tid);

		session.onNativeSessionStarted = (string sessionId) {
			enforce(sessionId.length > 0,
				"Native session lifecycle callback returned an empty session ID");
			auto current = host_.getTask(tid);
			if (current is null)
				return;
			auto mapped = tid in sessions_;
			enforce(mapped !is null && mapped.session is session,
				"Native session lifecycle callback does not own the mapped session");
			const wasBound = current.agentBound;
			if (current.agentSessionId.length > 0)
				enforce(current.agentSessionId == sessionId,
					"Resumed native session ID does not match the persisted task ID");
			enforce(launch.processLaunch.nativeHistoryProfile.driver == taskAgent.driver,
				"Native session launch profile does not match the launch Agent");
			liveHistoryBindings_[tid] = LiveHistoryBinding(session, taskAgent,
				launch.processLaunch.nativeHistoryProfile, sessionId, resumeSessionId.length > 0,
				launch.sessionConfig.agentName, launch.allowPrivilegedTaskOverrides);
			if (current.nativeIdOnStartOwner is session)
				recordConfirmedNativeSession(tid, current, sessionId);
			else
				publishNativeSessionOwnershipChange(sessionId);
			if (taskAgent.driver == AgentDriver.claude || cast(NativeHistoryMutationSession) session !is null)
				publishMappedSessionHistoryOperations(tid, session);
			if (!host_.shuttingDown())
			{
				if (!wasBound)
					host_.catalogChanged(tid);
				if (taskAgent.driver == AgentDriver.claude)
				{
					assert(!claudeBaseline.isNull);
					host_.startClaudeFeed(tid, claudeBaseline.get);
					claudeBaseline.nullify();
				}
				else
					host_.startJsonlWatch(tid);
				if (host_.resourceOwnerBindingChanged !is null)
					host_.resourceOwnerBindingChanged(tid);
			}
		};
		session.onResourceDiscovered = (ref ResourceDiscovery discovery) =>
			sessionForTask(tid) is session && !host_.shuttingDown()
				&& host_.discoverResource(tid, discovery);
		session.onResourceRows = (TaskResource resource, string[] rows) {
			if (sessionForTask(tid) is session && !host_.shuttingDown())
				host_.appendResourceRows(tid, resource, rows);
		};

		session.onNativeSessionPersisted = (string sessionId) {
			auto current = host_.getTask(tid);
			if (current is null)
				return;
			auto mapped = tid in sessions_;
			enforce(mapped !is null && mapped.session is session,
				"Native session persistence callback does not own the mapped session");
			recordConfirmedNativeSession(tid, current, sessionId);
		};

		void noteLiveTurn(string id)
		{
			auto current = host_.getTask(tid);
			if (current is null)
				return;
			auto mapped = tid in sessions_;
			enforce(mapped !is null && mapped.session is session,
				"Live native turn callback does not own the mapped session");
			current.history.noteLiveNativeTurn(id);
		}
		if (auto codex = cast(CodexSession) session)
		{
			codex.onLiveTurn = &noteLiveTurn;
			codex.permissionPromptQueued = (string toolUseId) =>
				host_.permissionPromptQueued(tid, toolUseId);
		}
		if (auto copilot = cast(CopilotSession) session)
			copilot.onLiveHistoryEvent = &noteLiveTurn;

		session.onOutput = (TranslatedEvent ev) {
			auto stored = tid in sessions_;
			if (stored is null || stored.session !is session)
				return;
			version (unittest)
				if (outputEnteredForTest)
					outputEnteredForTest(tid, ev);
			if (host_.shuttingDown())
				return;
			const assistantWork = isAssistantTurnWork(ev);
			if (auto task = host_.getTask(tid))
				observeWorktreeOutput(task, ev, assistantWork);
			const turnResult = taskAgent.isTurnResult(ev.translated);
			if (auto task = host_.getTask(tid))
				assert(!task.paused || (!assistantWork && !turnResult),
					"A paused session's output is held until release");
			if (host_.observeUsageEvent !is null)
				host_.observeUsageEvent(tid, ev.translated);
			host_.broadcastTask(tid, ev);
			if (auto binding = tid in liveUsageBindings_)
			{
				string model;
				switch (translatedEventHead(ev.translated).type)
				{
					case "session/init": model = translatedEventAs!SessionInitEvent(ev.translated).model; break;
					case "session/metadata": model = translatedEventAs!SessionMetadataEvent(ev.translated).model; break;
					default: model = ev.turnUsageModel; break;
				}
				if (model.length && model != binding.model)
				{
					binding.model = model;
					host_.catalogChanged(tid);
				}
			}

			auto current = host_.getTask(tid);
			if (current is null)
			{
				host_.stopJsonlWatch(tid);
				endSessionToolCalls(tid, session);
				removeSession(tid);
				return;
			}

			if (stored.provisionalWake && current.status != TaskStatus.sleeping)
				return;
			if (!sessionEnding(tid) && assistantWork)
				assistantTurnWorkObserved(tid, current);

			if (!turnResult)
				return;
			if (auto binding = liveHistoryBinding(tid, session))
				binding.manualClaudeCompaction = false;
			if (host_.deliverResourceRuns !is null)
				host_.deliverResourceRuns(tid);

			current = host_.getTask(tid);
			if (current is null)
			{
				host_.stopJsonlWatch(tid);
				endSessionToolCalls(tid, session);
				removeSession(tid);
				return;
			}

			current.hadTurnResult = true;
			host_.touchAndPersistLastActive(tid);

			if (!host_.shuttingDown())
				host_.startJsonlWatch(tid);
			if (!host_.shuttingDown() && taskAgent.driver != AgentDriver.codex)
				host_.broadcastHistoryOperations(tid);

			current = host_.getTask(tid);
			if (current is null)
			{
				host_.stopJsonlWatch(tid);
				endSessionToolCalls(tid, session);
				removeSession(tid);
				return;
			}

			auto purpose = current.turns.resultPurpose;
			auto turnText = taskAgent.extractResultText(ev.translated);
			// A delivered question retains its existing error and close semantics.
			bool preservesOutcome = purpose == TurnPurpose.aside && !current.turns.resultHadQuestionDelivery;
			auto outcome = translatedEventAs!TurnResultProbe(ev.translated);
			bool interrupted = outcome.end_reason == TurnEndReason.interrupted;
			if (interrupted && current.turns.turnOpen)
				current.compactionReminder.interrupted(current.turns.generation);
			bool failed = !preservesOutcome && !interrupted && outcome.is_error;
			bool hasOnYield = taskHasOnYield(current);
			bool batchWaiting = host_.hasLiveBatchOwner(tid);
			bool awaited = batchWaiting && current.pendingContinuation is null && !hasOnYield;
			auto failureReason = failed
				? turnFailureReason(ev.translated, outcome.end_reason) : null;
			bool failedYield = inYieldGateWindow(current) && failed && awaited;
			bool wasBusy = current.turns.busy;
			removeEndScan(tid);
			current.recordTurnResult(TurnResult(failureReason, failedYield, batchWaiting),
				interrupted);
			if (wasBusy && current.turns.quiescent)
				host_.catalogChanged(tid);
			if (current.status == TaskStatus.failed)
			{
				if (current.turns.quiescent)
					settleIdle(tid);
				else if (!sessionEnding(tid))
					host_.catalogChanged(tid);
				return;
			}
			final switch (purpose)
			{
			case TurnPurpose.aside:
				break;
			case TurnPurpose.gate:
				current.resultText = appendYieldNote(current.resultText, turnText);
				host_.persistResultText(tid, current.resultText);
				break;
			case TurnPurpose.mainWork:
			case TurnPurpose.userWork:
				current.resultText = turnText;
				if (current.turns.yielded)
					host_.persistResultText(tid, current.resultText);
				break;
			}

			if (failedYield)
			{
				// Terminal cleanup fails unpresented Asks with the child-ended notice.
				// Presented questions get the turn failure reason first.
				if (host_.hasPendingChildQuestion(tid))
					host_.failPresentedChildQuestions(tid, failureReason);
				settleFailedOutcome(tid, failureReason, failedTurnSubject);
			}

			// A pending claim settles with this result.
			if (current.turns.busy)
			{
				host_.catalogChanged(tid);
				return;
			}
			settleIdle(tid);
		};
		if (worktreeLock_ !is null)
			if (auto gate = cast(ToolAdmissionSession) session)
			gate.onToolAdmission = request => admitNativeTool(tid, tid, session, request);

		session.onHeldReaped = {
			auto task = host_.getTask(tid);
			if (task is null || sessionForTask(tid) !is session || host_.shuttingDown())
				return;
			assert(task.paused && session.frozen);
			auto notice = TaskDiagnosticEvent(severity: TaskDiagnosticSeverity.info,
				subject: agentExitWhilePausedDiagnostic);
			host_.broadcastTask(tid, TranslatedEvent(toJson(notice), null));
		};
		session.onEnding = (EndingCause cause, string reason) {
			auto stored = tid in sessions_;
			if (stored is null || stored.session !is session)
				return;
			auto current = host_.getTask(tid);
			if (current is null)
				return;
			current.ending = true;
			if (auto routes = tid in resourceSessions_)
				foreach (child; (*routes).keys)
					publishInputDependentRoute(tid, child);
			current.setIdleWaitingOnCydo(false);
			infof("Session ending: tid=%d: %s", tid, reason);
			final switch (cause)
			{
			case EndingCause.requested:
				assert(current.processQueue.deadPending);
				break;
			case EndingCause.lost:
				if (!current.processQueue.deadPending)
					observeProcessQueue(current).requeueWakesAfterTransportLoss(current.sessionIncarnation, !current.paused);
				break;
			case EndingCause.startupFailed:
				if (!current.processQueue.mergePendingDeadIntent(current.sessionIncarnation,
					TaskProcessQueue.DeadIntent(EndMode.cancelTurn)))
					requestDead(tid, mode: EndMode.cancelTurn, intentional: false).ignoreResult();
				break;
			case EndingCause.exited:
				if (!current.processQueue.deadPending)
					requestDead(tid, mode: EndMode.cancelTurn, intentional: false).ignoreResult();
				break;
			}
			if (cause != EndingCause.requested && !current.wasKilledByUser)
				endSessionToolCalls(tid, session);
			publishMappedSessionHistoryOperations(tid, session);
			host_.catalogChanged(tid);
		};

		if (auto deferredTools = cast(DeferredToolCallsSession) session)
			deferredTools.onToolCallsClosed = () => endSessionToolCalls(tid, session);

		session.onToolCallsAbandoned = () {
			auto stored = tid in sessions_;
			if (stored !is null && stored.session is session)
				host_.abandonToolCalls(tid);
		};

		string lastStderr;

		bool showProcessText(string line)
		{
			auto stored = tid in sessions_;
			if (stored is null || stored.session !is session || host_.shuttingDown())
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

		if (auto native = cast(NativeHistoryMutationSession) session)
		{
			native.onNativeHistoryIdleChanged = () => publishMappedSessionHistoryOperations(tid, session);
			if (host_.publishUndoTurnChange)
				native.onNativeUndoScopeChanged = () {
					auto stored = tid in sessions_;
					if (stored !is null && stored.session is session && !host_.shuttingDown())
						host_.publishUndoTurnChange(tid);
				};
		}
		if (auto codex = cast(CodexSession) session)
		{
			codex.onSharedKill = () => codexOwnerKilled(tid, session);
			codex.onStartupWait = (string line) { showProcessText(line); };
		}
		if (cast(NativeHistoryMutationSession) session !is null && resumeSessionId.length > 0)
			publishMappedSessionHistoryOperations(tid, session);
		if (auto source = cast(PlanUsageSource) session)
		{
			if (host_.observeUsageReport !is null)
				source.onPlanUsage = (PlanUsageReport report) {
					auto stored = tid in sessions_;
					if (stored !is null && stored.session is session && !host_.shuttingDown())
						host_.observeUsageReport(tid, report);
				};
			if (host_.observeUsageRejection !is null)
				source.onPlanUsageRejected = (string reason) {
					auto stored = tid in sessions_;
					if (stored !is null && stored.session is session && !host_.shuttingDown())
						host_.observeUsageRejection(tid, reason);
				};
			if (host_.usageSessionStarted !is null)
				host_.usageSessionStarted(tid, source, td.agentName, taskAgent.driver);
		}
		if (auto source = cast(NativeTitleSource) session)
			source.onNativeTitle = (string title) {
				if (sessionForTask(tid) is session && !host_.shuttingDown())
					host_.nativeTitleObserved(tid, title);
			};
		if (auto perm = cast(PermissionPromptSession) session)
		{
			perm.onToolPermissionRequest = (PermissionPrompt prompt,
				PermissionEscalation escalation) =>
				host_.decideToolPermission(tid, prompt, escalation);
			perm.onPreToolUse = (ToolPermissionRequest req) =>
				host_.decidePreToolUse(tid, req.toolName, req.input, req.dangerous);
			perm.onToolPermissionRequestWithdrawn = (string toolUseId) =>
				host_.withdrawToolPermissionPrompt(tid, toolUseId);
		}
		if (auto claude = cast(ClaudeCodeSession) session)
		{
			claude.onIdleOperationsChanged = () => publishMappedSessionHistoryOperations(tid, session);
			claude.onSubmissionQueued = (string uuid, string rawLine) {
				auto stored = tid in sessions_;
				if (stored is null || stored.session !is session)
					return;
				if (host_.shuttingDown())
					return;
				host_.acknowledgeNativeSubmission(tid, uuid, rawLine);
			};
			claude.onSubmissionCompleted = (string uuid, string rawLine) {
				auto stored = tid in sessions_;
				if (stored is null || stored.session !is session)
					return;
				if (host_.shuttingDown())
					return;
				host_.completeNativeSubmission(tid, uuid, rawLine);
			};
			claude.onTranscriptRows = (const(string)[] rows) {
				auto stored = tid in sessions_;
				if (stored is null || stored.session !is session)
					return;
				if (host_.shuttingDown())
					return;
				host_.ingestTranscriptRows(tid, rows);
			};
		}

		if (auto pi = cast(PiSession) session)
			pi.onIdleChanged = () => publishMappedSessionHistoryOperations(tid, session);
		if (auto dialogs = cast(AgentDialogSession) session)
			if (host_.attachAgentDialogs)
				host_.attachAgentDialogs(tid, dialogs);

		auto sharedTmpRun = started.sharedTmpRun;
		session.onExit = (int exitCode) {
			sharedTmpRuns_.markExited(sharedTmpRun);
			bool exitPending;
			scope (exit)
				if (!exitPending)
					sharedTmpRuns_.finish(sharedTmpRun);
			auto stored = tid in sessions_;
			if (stored is null || stored.session !is session)
				return;
			const provisional = stored.provisionalWake;
			const exiting = host_.getTask(tid);
			const requested = exiting !is null && exitWasRequested(*exiting);
			auto startup = stored.startup;
			auto cause = ReturnCause(ReturnCause.Kind.agentStopped);
			scope (success)
			{
				if (!host_.shuttingDown() && host_.getTask(tid) !is null && host_.sessionEnded !is null)
					host_.sessionEnded(tid, session, cause);
				if (startup !is null)
				{
					auto reason = startupExitReason(session, lastStderr);
					auto reported = cause.recorded ? new ReportedStartFailure(reason) : null;
					startup.reject(requested
						? new SessionStartSuperseded(reason)
						: new SessionSubmissionCancelled(reason, reported));
				}
			}
			scope (exit)
				if (tid !in sessions_)
					sharedTmpBaselines_.remove(tid);
			if (auto binding = tid in liveHistoryBindings_)
				enforce((*binding).owner is session,
					"Exiting session does not own its live history binding");
			auto current = host_.getTask(tid);
			// WaitUntil has its own exit handling. A SwitchMode or Handoff
			// belongs to this session unless the exit path consumes it.
			auto continuation = current is null || current.hasPendingWait ? null : current.pendingContinuation;
			scope (exit)
				if (continuation !is null)
					if (auto task = host_.getTask(tid))
						if (task.pendingContinuation is continuation)
							task.pendingContinuation = null;
			removeEndScan(tid);
			if (current !is null)
			{
				if (current.detachTurn())
				{
					host_.touchAndPersistLastActive(tid);
					if (current.turns.quiescent)
						host_.catalogChanged(tid);
				}
				current.turnWorkingTs = 0;
				current.compactionReminder.sessionEnded();
				current.ending = false;
			}
			void reconcileExitHistory()
			{
				if (HistoryAccess.driverServingHistory(taskAgent) !is null)
					return;
				scope(failure)
				{
					host_.stopJsonlWatch(tid);
					removeSession(tid, resourcesReleased: true);
				}
				auto historyResolution = host_.ensureHistoryLoadedForExit(tid);
				host_.finalReconcileJsonlIfPresent(tid, historyResolution);
			}

			releaseSessionResources(tid);
			bool shuttingDown = host_.shuttingDown();
			auto stderr = exitCode != 0 ? lastStderr : null;
			const userEnd = current !is null
				&& current.processQueue.deadIntentFor(current.sessionIncarnation).userEnd;
			const endedWait = userEnd && !current.sessionKilled && !current.treeKilled && current.hasPendingWait;
			if (shuttingDown || current is null)
			{
				if (current !is null)
					reconcileExitHistory();
				host_.stopJsonlWatch(tid);
				if (current !is null)
					repairShutdownToolResultsOnExit(tid, current);
				removeSession(tid, resourcesReleased: true);
				if (current !is null)
				{
					releaseTaskLaunch(current);
					if (endedWait)
						completeEndedConditionWait(current);
					else if (!provisional && (current.sessionKilled || (current.treeKilled && !current.paused)))
						finishTaskExit(tid, exitCode, stderr);
					settleProcessExit(tid, current);
				}
				return;
			}

			bool killed = current.sessionKilled;
			bool explicitExit = exitWasRequested(*current);
			auto execFailure = session.execFailure;
			auto startupFailure = session.startupFailure;
			enum startupSubject = "Agent startup failed";
			endSessionToolCalls(tid, session);

			bool failedStartup = (!execFailure.isNull || startupFailure.length > 0) && !explicitExit;

			if (provisional)
			{
				reconcileExitHistory();
				host_.stopJsonlWatch(tid);
				removeSession(tid, resourcesReleased: true);
				releaseTaskLaunch(current);
				host_.failSessionQuestionsOnExit(tid, false);
				host_.resetHistoryWatermarkAfterExit(tid);
				if (failedStartup)
				{
					if (!execFailure.isNull)
						publishLaunchFailure(tid, "Failed to resume session", buildExecFailureBody(tid, execFailure.get, taskAgent));
					else
						publishLaunchFailure(tid, startupSubject, markdownLiteral(failureNote(startupFailure, startupSubject)));
					cause = ReturnCause(ReturnCause.Kind.launchFailed, null, true);
				}
				current.clearSubmissionCorrelationState();
				settleProcessExit(tid, current);
				return;
			}

			tracef("onExit: tid=%d exitCode=%d status=%s",
				tid, exitCode, currentStatusForLog(tid));

			if (!explicitExit)
				current.dropPendingWait();
			auto onYieldDef = currentOnYieldDef(current);
			bool hasOnYield = onYieldDef !is null;
			const successor = current.firstSubmissionAccepted && !endedWait && !current.treeKilled
				&& (current.pendingContinuation !is null || hasOnYield);
			auto cleanExit = !killed && !failedStartup && current.status != TaskStatus.failed
				&& (exitCode == 0 || (!userEnd && successor))
				&& !current.undoStopInProgress;
			ProcessExitEvent ev;
			ev.code = exitCode;
			ev.is_continuation = (cleanExit && successor)
				|| host_.hasPendingChildQuestion(tid);
			host_.broadcastTask(tid, TranslatedEvent(toJson(ev), null));

			current = host_.getTask(tid);
			if (current is null)
			{
				host_.stopJsonlWatch(tid);
				removeSession(tid, resourcesReleased: true);
				return;
			}

			reconcileExitHistory();
			host_.stopJsonlWatch(tid);
			repairInterruptedContinuationOnExit(tid, current, cleanExit);
			auto memoryKill = session.memoryKill;
			bool memoryInterrupted = !explicitExit && !memoryKill.isNull
				&& current.agentSessionId.length > 0
				&& (current.status == TaskStatus.active || current.status == TaskStatus.waiting
					|| current.status == TaskStatus.alive);
			// A handshake interrupted by an attributed kill can report a
			// startup error even though the task has a resumable session.
			bool reportStartupFailure = failedStartup && !memoryInterrupted;
			removeSession(tid, resourcesReleased: true);
			current = host_.getTask(tid);
			if (current is null)
				return;
			bool memoryRecovers = memoryInterrupted && !current.treeKilled
				&& current.memoryKillResumes < maxMemoryKillResumes;
			MemoryKillNotice notice;
			if (memoryInterrupted)
			{
				assert(current.launch !is null, "A memory-killed session has a live launch");
				auto scopeConfig = current.launch.sandbox.agentScope;
				auto max = scopeConfig.get.memory.max;
				notice = MemoryKillNotice(memoryKill.get, max.isNull ? null : max.get.toDisplay(),
					current.memoryKillResumes + 1);
			}
			const wasBound = current.agentBound;
			releaseTaskLaunch(current);
			if (wasBound && !current.agentBound)
				host_.catalogChanged(tid);


			bool plannedContinuation = explicitExit && cleanExit && successor;
			host_.failSessionQuestionsOnExit(tid, plannedContinuation || memoryRecovers);

			// A Codex revert settles and reloads its own history, even
			// if the app-server exits before the request callback runs.
			bool revertOwnsHistory = cast(NativeHistoryMutationSession) session !is null
				&& (current.undoStopInProgress || current.nativeUndoState == NativeUndoState.inFlight);
			if (reportStartupFailure || (!revertOwnsHistory && !current.undoStopInProgress))
				host_.resetHistoryWatermarkAfterExit(tid);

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
						"Failed to resume session", buildExecFailureBody(tid, execFailure.get, taskAgent));
				else
				{
					auto reason = failureNote(startupFailure, startupSubject);
					finalizeLaunchFailure(tid, reason,
						startupSubject, markdownLiteral(reason), session.startupFailureReport);
				}
				cause = ReturnCause(ReturnCause.Kind.launchFailed, null, true);
				return;
			}

			scope (success)
			{
				auto stopped = host_.getTask(tid);
				if (stopped !is null && resumeSessionId.length == 0 && stopped.agentSessionId.length == 0
					&& stopped.firstSubmissionAccepted && !stopped.processQueue.taskDeleted)
				{
					string body = "The agent stopped before it saved this conversation. ";
					if (stopped.relationType == "subtask" || stopped.relationType == "continuation")
					{
						body ~= "The task prompt from task " ~ stopped.parentTid.to!string ~ " was not delivered";
						body ~= stopped.failureText.length > 0 ? "."
							: "; a message you send starts a new conversation without it.";
					}
					else
						body ~= stopped.failureText.length > 0 ? "The earlier prompt was not delivered."
							: "Your next message starts a new conversation without the earlier prompt.";
					host_.appendTaskDiagnostic(tid, "Conversation not saved", body);
				}
			}

			if (current.undoStopInProgress)
			{
				current.setUndoStopInProgress(false, &pauseAvailabilityChanged);
				if (killed)
					finishTaskExit(tid, exitCode, stderr);
				else if (cast(NativeHistoryMutationSession) session !is null)
					current.applyCodexUndoStopStatus = () {
						applyStoppedTaskStatus(tid, requireTask(tid, "Stopped undo task must exist"),
							exitCode, stderr, host_.applyTaskTransition);
						host_.catalogChanged(tid);
					};
				return;
			}

			if (endedWait)
			{
				completeEndedConditionWait(current);
				return;
			}
			if (!cleanExit || !successor)
				current.dropPendingWait();

			if (!intentionalExit && !exitKeepsStatus(current.status))
			{
				if (memoryRecovers)
				{
					++current.memoryKillResumes;
					auto interruption = Interruption(Nullable!MemoryKillNotice(notice), continuation);
					if (continuation !is null)
						current.pendingContinuation = null;
					resumeInterruptedTask(tid, interruption);
					return;
				}
				auto reason = memoryInterrupted
					? (current.treeKilled ? notice.reason() : memoryKillLimitError(notice))
					: stderr;
				current.recordFailure(reason, unexpectedExitSubject);
				if (!session.startupSettled || !current.firstSubmissionAccepted)
					cause = ReturnCause(ReturnCause.Kind.launchFailed, null, true);
				if (!current.firstSubmissionAccepted && current.status == TaskStatus.pending)
				{
					host_.persistFailureText(tid, current.failureText);
					host_.catalogChanged(tid);
					return;
				}
				host_.transitionTaskFrom(tid,
					[TaskStatus.pending, TaskStatus.active, TaskStatus.alive,
						TaskStatus.waiting], TaskStatus.failed,
					TaskNotificationChange.preserve);
				host_.recordChildTerminal(tid);
				if (memoryInterrupted)
					host_.appendTaskDiagnostic(tid, "Agent killed for memory", current.failureText);
				return;
			}

			if (cleanExit && successor && current.pendingContinuation !is null)
			{
				continuation = null;
				if (current.pendingContinuation.kind == PendingContinuation.Kind.waitUntil)
					host_.conditionWaits().enter(tid);
				else
					host_.spawnContinuation(tid);
				return;
			}

			if (cleanExit && successor && hasOnYield)
			{
				infof("on_yield: tid=%d type=%s → %s",
					tid, current.taskType, onYieldDef.on_yield.task_type);
				host_.spawnOnYieldContinuation(tid);
				return;
			}

			bool consumerWaiting = host_.hasLiveBatchOwner(tid);
			if (cleanExit && !current.treeKilled && consumerWaiting && !current.turns.failed)
			{
				beginYieldWindow(current);
				const token = ++nextGateToken_;
				const incarnation = current.sessionIncarnation;
				exitPending = true;
				beginPendingExit(tid, PendingExit(token,
					current.history.lineage, current.status, exitCode, sharedTmpRun));
				bool stillCurrent()
				{
					auto pending = tid in pendingExits_;
					if (pending !is null && pending.token == token)
					{
						if (exitStillAwaited(tid, *pending)
							&& host_.getTask(tid).sessionIncarnation == incarnation)
							return true;
						discardPendingExit(tid);
					}
					tracef("Discarding stale exit gate evaluation for tid=%d token=%s", tid, token);
					return false;
				}
				admitWorktree(tid, AdmissionOrigin.exitChecks, {
					if (!stillCurrent())
						return;
					auto context = GateContext(tid, launch.processLaunch.sandbox.isolate_filesystem,
						started.sharedBaseline.get, () => sharedTmpRun);
					runYieldGates(endGates(), context, (void delegate() ready) {
							if (stillCurrent())
								ready();
						}, {
							sharedTmpRuns_.finish(sharedTmpRun);
							removePendingExit(tid);
						}, () => finishTaskExit(tid, exitCode, stderr),
						(Exception e, string subject) => failGateEvaluation(tid, e, subject));
				}, () {});
				return;
			}
			finishTaskExit(tid, exitCode, stderr);
		};

		// Publish the task-owned launch profile even before the native ID arrives.
		if (td.failureText.length)
		{
			td.clearFailure();
			host_.persistFailureText(tid, null);
		}
		if (td.status == TaskStatus.pending && td.firstSubmissionAccepted)
			host_.transitionTask(tid, TaskStatus.pending, TaskStatus.active,
				TaskNotificationChange.preserve);
		else
			host_.catalogChanged(tid);
	}

	// A follow-up reactivates the task before its turn. Exit preserves settled status.
	private static bool exitKeepsStatus(TaskStatus status)
	{
		return status == TaskStatus.completed || status == TaskStatus.failed;
	}

	/// An ordinary stop and a failed Codex busy undo use the same exit status.
	private bool applyStoppedTaskStatus(int tid, TaskData* task, int exitCode, string stderr,
		void delegate(int, TaskStatus[], TaskStatus, TaskNotificationChange) transition)
	{
		if ((!task.firstSubmissionAccepted && task.status == TaskStatus.pending)
			|| task.status == TaskStatus.failed || (task.status == TaskStatus.completed && !task.sessionKilled))
			return true;
		auto targetStatus = exitCode == 0 && !task.sessionKilled && !task.turns.failed
			? TaskStatus.completed : TaskStatus.failed;
		if (targetStatus == TaskStatus.completed)
			host_.persistResultText(tid, task.resultText);
		else if (task.sessionKilled)
			task.recordFailure(task.wasKilledByUser ? "Killed by the user"
				: "The shared Codex app-server was killed", "Task killed");
		else if (task.turns.failed)
			task.recordFailure(task.turns.failureReason, failedTurnSubject);
		else
			task.recordFailure(stderr, unexpectedExitSubject);
		transition(tid,
			[TaskStatus.pending, TaskStatus.active, TaskStatus.alive, TaskStatus.waiting, TaskStatus.completed],
			targetStatus, TaskNotificationChange.preserve);
		return false;
	}

	void preflightRetryableTaskLaunch(int tid)
	{
		auto task = requireTask(tid, "Task must exist before checking a user launch");
		if (auto reason = retryableLaunchRefusal(*task))
			throw new Exception(reason);
	}

	/// A user may correct a refused override before asking the queue to launch.
	string retryableLaunchRefusal(ref const TaskData td)
	{
		auto task = &td;
		if (task.overrides == TaskOverrides.init || sessionForTask(task.tid) !is null)
			return null;

		try
		{
			auto typeDef = inheritedTaskTypeDef(task);
			auto inherited = typeDef is null ? TaskTypeDef.init : copyTaskTypeDefinition(*typeDef);
			inherited.name = task.taskType;
			auto types = host_.taskTypeCatalog.getTaskTypesForProject(task.projectPath);
			auto entries = host_.taskTypeCatalog.getEntryPointsForProject(task.projectPath);
			auto selected = host_.taskAgent(task);
			resolveCheckedTaskSandboxPolicy(*host_.currentConfig(), task, selected.name, inherited, task.overrides,
				types.isInteractive(entries, task.taskType), selected.require().supportsDeveloperPrompt);
		}
		catch (PrivilegedTaskOverrideRefusal e)
			return e.msg;
		catch (Exception)
		{
			// The actual launch owns ordinary setup failures and their diagnostics.
		}
		return null;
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

	private Promise!ProcessState aliveRefusal(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return reject!ProcessState(new Exception("Task not found"));
		if (td.processQueue.deadPending)
			return resolve(ProcessState.Alive);
		// Older goals can still be draining when a current user wake authorizes reopening.
		if (td.treeKilled && !td.currentUserWakePending)
			return reject!(ProcessState, Exception)(new SessionStartSuperseded("Task was killed"));
		if (host_.shuttingDown())
			return reject!ProcessState(new Exception("Shutting down"));
		if (auto operation = tid in forkSourceOperations_)
		{
			version (unittest)
				if (*operation is null)
					return reject!ProcessState(new Exception("Codex fork source operation is in progress"));
			return reject!ProcessState(new Exception((*operation).wakeRefusal()));
		}

		// The transition serves any live wake. A cancellation here drains only stale goals.
		if (!td.processQueue.alivePending)
			return reject!(ProcessState, Exception)(new SessionStartSuperseded("Task start was cancelled"));

		return null;
	}

	private immutable(string)[] launchProbeTargets(const TaskData* td)
	{
		auto repo = repoOf(td);
		auto workDir = repo.repoPath;
		if (workDir.length == 0 || !(repo.isGitCheckout || td.hasWorktree))
			return null;

		string[] checkouts = [workDir];
		if (td.hasWorktree)
			checkouts ~= host_.worktreePath(td);
		return checkouts.idup;
	}

	private Promise!LaunchGitProbes probeCheckouts(immutable(string)[] targets)
	{
		import std.array : join;

		if (!targets.length)
			return null;
		auto key = targets.join("\0");
		if (auto pending = key in probesInFlight_)
			return *pending;

		Promise!LaunchGitProbes pendingProbe;
		try
			pendingProbe = host_.runLaunchProbe(makeLaunchProbeJob(targets));
		catch (Exception error)
			return reject!LaunchGitProbes(error);
		auto probe = pendingProbe.then((LaunchGitProbes probes) {
			probesInFlight_.remove(key);
			return probes;
		}, delegate LaunchGitProbes(Exception error) {
			probesInFlight_.remove(key);
			throw error;
		});
		probesInFlight_[key] = probe;
		return probe;
	}

	Promise!LaunchGitProbes probeLaunchGitMetadata(int tid)
	{
		auto td = requireTask(tid, "Task must exist when probing Git metadata");
		Promise!LaunchGitProbes probe;
		try
			probe = probeCheckouts(launchProbeTargets(td));
		catch (Exception error)
			return reject!LaunchGitProbes(error);
		if (probe is null)
			return resolve(LaunchGitProbes.init);
		return probe.then((LaunchGitProbes probes) {
			enforce(!host_.shuttingDown(), "Shutting down");
			return probes;
		});
	}

	private static LaunchGitProbes delegate() makeLaunchProbeJob(immutable(string)[] checkouts)
	{
		return () {
			auto probes = LaunchGitProbes(checkouts.dup,
				new launchSandbox.GitMetadata[checkouts.length]);
			foreach (i, checkout; checkouts)
				probes.metadata[i] = launchSandbox.probeGitMetadata(checkout);
			return probes;
		};
	}

	private Promise!ProcessState failStart(int tid, Exception failure)
	{
		if (requireTask(tid, "Task must exist when launch fails").status != TaskStatus.sleeping)
			host_.resetHistoryWatermarkAfterExit(tid);
		reportLaunchFailure(tid, failure);
		return reject!(ProcessState, Exception)(new ReportedStartFailure(failure));
	}

	private Promise!ProcessState transitionToAlive(int tid)
	{
		if (auto refused = aliveRefusal(tid))
			return refused;

		immutable(string)[] targets;
		bool readOnly, heldAtProbe;
		try
		{
			auto td = requireTaskForStart(tid);
			if (worktreeLock_ !is null)
			{
				readOnly = nextLaunchReadOnly(td);
				heldAtProbe = worktreeLock_.holder(lockKey(td)) == tid;
			}
			targets = launchProbeTargets(td);
		}
		catch (Exception e)
			return failStart(tid, e);

		auto probed = probeCheckouts(targets);

		Promise!ProcessState finish(LaunchGitProbes probes, bool admittedReadOnly, Exception probeFailure = null)
		{
			if (auto refused = aliveRefusal(tid))
				return refused;
			if (probeFailure !is null)
				return reject!ProcessState(probeFailure);

			auto task = requireTask(tid, "Task must exist before spawning session");
			if (worktreeLock_ !is null)
			{
				const currentReadOnly = nextLaunchReadOnly(task);
				// A reload can also release a previously held grant, even if a
				// second reload restores the original setting before the probe ends.
				const lostGrant = heldAtProbe && writesWorktree(task, currentReadOnly)
					&& worktreeLock_.holder(lockKey(task)) != tid;
				if (currentReadOnly != admittedReadOnly || lostGrant)
				{
					auto result = new Promise!ProcessState;
					admitWorktree(tid, AdmissionOrigin.launch, {
						finish(probes, currentReadOnly).then(
							(ProcessState state) { result.fulfill(state); },
							(Exception failure) { result.reject(failure); }).ignoreResult();
					}, {
						result.reject(new SessionSubmissionCancelled("Task start cancelled"));
					});
					return result;
				}
			}

			const provisional = task.status == TaskStatus.sleeping;
			StartedTaskSession started;
			try
				started = startTaskSession(tid, &probes.grant);
			catch (Exception e)
				return failStart(tid, e);
			if (provisional && !host_.conditionWaits().waking(tid))
				host_.conditionWaits().beginWake(tid, WakeOrigin.message);
			installTaskSession(tid, started, provisional);
			return resolve(ProcessState.Alive);
		}

		if (probed is null)
			return finish(LaunchGitProbes.init, readOnly);

		Promise!ProcessState finishAsync(LaunchGitProbes probes, Exception failure)
		{
			try
				return finish(probes, readOnly, failure);
			catch (Exception e)
			{
				// Fail fast if admission, failure reporting, or installation throws.
				onNextTick(socketManager, { throw e; });
				return new Promise!ProcessState;
			}
		}

		return probed.then((LaunchGitProbes probes) => finishAsync(probes, null),
			(Exception failure) => finishAsync(LaunchGitProbes.init, failure));
	}

	Promise!ProcessState delegate(ProcessState) makeProcessQueueSF(int tid)
	{
		return (ProcessState goal) => processTransition(tid, goal).then((ProcessState state) => state, delegate ProcessState(Exception e) {
			if (cast(SessionSubmissionCancelled) e)
				throw e;
			if (goal == ProcessState.Alive && host_.taskLaunchFailed !is null)
				host_.taskLaunchFailed(tid, e);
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
		if (intent.mode == EndMode.terminate || (!td.wasKilledByUser && (td.paused || !session.inputClosed)))
			endSession(tid, session, intent.mode);
		return exited;
	}

	void resumeInFlightTasks(bool noResumeTasks = false)
	{
		if (worktreeLock_ !is null)
			worktreeLock_.rebuildLocks(host_.snapshotTaskIds());
		int[] toResume;
		foreach (tid; host_.snapshotTaskIds())
		{
			auto td = host_.getTask(tid);
			if (td is null || td.paused)
				continue;
			if (td.status == TaskStatus.sleeping)
			{
				if (noResumeTasks)
					setTaskPaused(td, true);
				else
					host_.conditionWaits().schedule(tid, true);
				continue;
			}
			// The completed transition settles mailbox questions, so preserve
			// startup recovery for singletons with restored work.
			if (td.status == TaskStatus.alive && host_.isSingletonTask(td)
				&& !host_.hasOutstandingWork(tid))
				host_.transitionTask(tid, TaskStatus.alive, TaskStatus.completed,
					TaskNotificationChange.preserve);
			else if (pauseStatus(td.status) && (!noResumeTasks || !td.resource.isVirtual))
				toResume ~= tid;
		}

		if (noResumeTasks)
		{
			foreach (tid; toResume)
				setTaskPaused(requireTask(tid, "Interrupted task must exist"), true);
			infof("Paused %d in-flight task(s) after restart (--no-resume-tasks)", toResume.length);
			return;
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
		admitWorktree(tid, interruption.memoryKill.isNull ? AdmissionOrigin.restart : AdmissionOrigin.oom,
			{ resumeAdmittedTask(tid, interruption); }, () {});
	}

	private void resumeAdmittedTask(int tid, Interruption interruption)
	{
		auto task = host_.getTask(tid);
		if (task is null || task.treeKilled || task.archived || task.archiving
			|| task.paused || host_.shuttingDown())
			return;
		auto status = task.status;
		// Active tasks can owe restored results after another event released
		// their carrier. Capture restored work before waking the task.
		bool restoredWork = (status == TaskStatus.active || status == TaskStatus.waiting)
			&& host_.hasOutstandingWork(tid);
		task.setIdleWaitingOnCydo(restoredWork && status == TaskStatus.waiting && task.turns.quiescent);
		if (status == TaskStatus.active
			|| (status == TaskStatus.waiting && !restoredWork))
			resumeActiveTask(tid, !restoredWork, interruption);
		else if (status == TaskStatus.waiting && restoredWork && interruption.memoryKill.isNull)
			host_.pump(tid);
		else if (interruption.memoryKill.isNull)
			resumeTask(tid).ignoreResult();
		else
		{
			auto notice = interruption.memoryKill.get;
			wakeInterruptedSession(tid, target => resolve(), interruption.continuation).then(() {
				host_.appendTaskDiagnostic(tid, "Agent killed for memory",
					notice.reason() ~ "; resumed automatically (" ~ notice.attempt.to!string
					~ " of " ~ maxMemoryKillResumes.to!string ~ ")", TaskDiagnosticSeverity.warning);
				host_.pump(tid);
			}).ignoreResult();
		}
	}

	Promise!void resumeTask(int tid)
	{
		enforce(requireTask(tid, "Resume requires an existing task").status != TaskStatus.sleeping,
			"Use Wake to end the wait");
		return wakeSession(tid, (AgentSession target) => resolve());
	}

	private Promise!void wakeInterruptedSession(int tid, TaskWakeWrite write, const(PendingContinuation)* continuation = null)
	{
		return wakeSession(tid, (AgentSession target) {
			if (continuation !is null)
			{
				auto task = requireTask(tid, "Recovered continuation requires a task");
				assert(task.pendingContinuation is null);
				task.pendingContinuation = continuation;
			}
			// The replacement transport can retry a mailbox parked by the old one.
			host_.unparkMailbox(tid);
			return write(target);
		});
	}

	void resumeActiveTask(int tid, bool retryToolCall, Interruption interruption = Interruption.init)
	{
		auto task = requireTask(tid, "Restart nudge requires a live task");
		auto claim = claimTurn(tid, task.turns.yielded ? TurnPurpose.gate : TurnPurpose.mainWork);
		submitThroughWake((int wakeTid, TaskWakeWrite write) =>
			wakeInterruptedSession(wakeTid, write, interruption.continuation),
			tid, target => interruption.memoryKill.isNull
				? host_.sendSystemRestartNudge(tid, target, claim, retryToolCall)
				: host_.sendMemoryKillResume(tid, target, claim, interruption.memoryKill.get))
			.then((SubmissionOutcome outcome) {
				if (cast(TaskWakeFailed) outcome.rejection)
					settleRecoveryWakeFailure(tid);
				settleClaim(tid, claim, outcome);
			}).except(&failFast).ignoreResult();
	}

	void delegate() sleepWakeConfirmation(int tid, AgentSession target)
	{
		auto binding = tid in sessions_;
		if (binding is null || binding.session !is target || !binding.provisionalWake)
			return null;
		return () => confirmSleepWake(tid, target);
	}

	void confirmSleepWake(int tid, AgentSession target)
	{
		auto binding = tid in sessions_;
		if (binding is null || binding.session !is target || !binding.provisionalWake
			|| host_.getTask(tid).status != TaskStatus.sleeping)
			return;
		binding.provisionalWake = false;
		host_.conditionWaits().commitWake(tid);
	}

	void noteAgentActivity(int tid)
	{
		if (auto target = sessionForTask(tid))
			confirmSleepWake(tid, target);
	}

	void wakeFromConditionWait(int tid, string body)
	{
		auto claim = claimTurn(tid, TurnPurpose.mainWork);
		submitThroughWake((int wakeTid, TaskWakeWrite write) => wakeInterruptedSession(wakeTid, write), tid,
			target => host_.sendConditionWaitWake(tid, target, claim, body))
			.then((SubmissionOutcome outcome) {
				if (!claim.accepted && sessionForTask(tid) is null && host_.conditionWaits().waking(tid))
					host_.conditionWaits().abandonWake(tid);
				settleClaim(tid, claim, outcome);
			}).except(&failFast).ignoreResult();
	}

	TurnClaim claimTurn(int tid, TurnPurpose purpose, bool endGate = false)
	{
		auto task = requireTask(tid, "Turn claim requires a live task");
		bool wasIdle = task.turns.quiescent;
		auto claim = task.claimTurn(purpose, endGate, () => pauseAvailabilityChanged(tid));
		if (wasIdle && endChecksQueued(tid))
			worktreeLock_.cancel(tid, AdmissionOrigin.endChecks, "new-turn");
		if (wasIdle)
			host_.catalogChanged(tid);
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
		if (task is null || !task.releaseTurn(claim))
			return;
		host_.catalogChanged(tid);
		settleIdle(tid);
	}

	void resettleIdle(int tid)
	{
		if (auto task = host_.getTask(tid))
			if (task.turns.quiescent)
				settleIdle(tid);
	}

	private void settleIdle(int tid, bool reminderAdmitted = false)
	{
		auto current = requireTask(tid, "Idle settlement requires a live task");
		assert(current.turns.quiescent);
		if (host_.shuttingDown() || current.treeKilled || sessionEnding(tid) || host_.pump(tid))
			return;
		// A CyDo-side claim rejection can reach idle settlement during Pause.
		if (current.paused)
			return;
		auto owed = current.turns.owed;
		auto result = owed.get(TurnResult(current.turns.failureReason,
			false, host_.hasLiveBatchOwner(tid)));
		bool failed = result.failureReason.length > 0;
		assert(!(current.turns.userOwned && result.batchWaiting), "A user-owned session has no batch consumer");

		auto session = sessionForTask(tid);
		if (session is null)
			return;
		if (current.status == TaskStatus.sleeping)
		{
			requestDead(tid).ignoreResult();
			return;
		}
		void closeSettledSession()
		{
			requestDead(tid, userEnd: current.turns.endRequested).ignoreResult();
		}
		void settleAlive()
		{
			if (!owed.isNull)
				current.takeTurnResult();
			host_.onTaskTurnCompletedAlive(tid);
		}
		if (current.status == TaskStatus.failed || (owed.isNull && exitKeepsStatus(current.status)))
		{
			closeSettledSession();
			host_.catalogChanged(tid);
			return;
		}

		bool hasOnYield = taskHasOnYield(current);
		bool awaited = result.batchWaiting && current.pendingContinuation is null && !hasOnYield;

		// Native background work can need a reminder. CyDo work resumes
		// through the mailbox when results arrive.
		auto running = session.backgroundWorkObservable ? observedBackgroundWork(session) : null;
		bool stoppedWithoutEnd = current.turns.interrupted && !current.turns.endRequested;
		const waitingOnCydo = !stoppedWithoutEnd && host_.hasOutstandingWork(tid);
		bool consumerWaiting = result.batchWaiting
			|| current.pendingContinuation !is null || hasOnYield;
		bool completesOnIdle = !consumerWaiting && current.relationType == "subtask" && !current.turns.userOwned
			&& !host_.shuttingDown();
		bool canRemind = !failed && current.pendingContinuation is null
			&& (completesOnIdle || consumerWaiting || current.turns.endRequested);
		if (!reminderAdmitted && current.pendingContinuation is null && !failed
			&& (running.length || ((waitingOnCydo || canRemind)
				&& host_.hasPendingChildQuestion !is null && host_.hasPendingChildQuestion(tid))))
		{
			if (worktreeLock_ !is null && worktreeLock_.queued(tid, AdmissionOrigin.reminder))
				return;
			admitWorktree(tid, AdmissionOrigin.reminder, {
				if (sessionForTask(tid) is session && current.turns.quiescent)
					settleIdle(tid, true);
			}, () {});
			return;
		}

		if (current.pendingContinuation is null && !failed
			&& (running.length > 0 || waitingOnCydo))
		{
			if (!stoppedWithoutEnd && host_.breakWaitCycles(tid, session))
			{
				host_.catalogChanged(tid);
				return;
			}
			if (running.length > 0 && current.remindTurnBackgroundWork(running))
			{
				host_.sendBackgroundWorkReminder(tid, session, running);
				host_.catalogChanged(tid);
				return;
			}
			if (!current.turns.endRequested && host_.awaitsUserAnswer(tid))
			{
				current.setIdleWaitingOnCydo(false);
				if (!owed.isNull || current.status != TaskStatus.alive)
					settleAlive();
				else
					host_.catalogChanged(tid);
				return;
			}
			current.setIdleWaitingOnCydo(waitingOnCydo);
			if (current.status == TaskStatus.waiting || (!waitingOnCydo && owed.isNull))
				host_.catalogChanged(tid);
			else
				host_.transitionTaskFrom(tid,
					[TaskStatus.active, TaskStatus.alive], TaskStatus.waiting,
					TaskNotificationChange.preserve);
			return;
		}

		current.setIdleWaitingOnCydo(false);
		// An accepted continuation owns the turn result and any owed question.
		if (!result.failedYield && failed && current.pendingContinuation is null
			&& (consumerWaiting || completesOnIdle) && host_.hasPendingChildQuestion(tid))
			host_.failPresentedChildQuestions(tid, result.failureReason);

		if (canRemind && host_.sendPendingChildAnswerReminder(tid, session))
		{
			host_.catalogChanged(tid);
			return;
		}
		if (consumerWaiting)
		{
			if (awaited && failed && !result.failedYield)
				settleFailedOutcome(tid, result.failureReason, failedTurnSubject);
			else if (awaited && !failed)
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
			runEndGates(tid);
		else if (!owed.isNull)
		{
			settleAlive();
			return;
		}

		host_.catalogChanged(tid);
	}

	void linkWorktreeFiles(const TaskData* td)
	{
		linkCheckoutFiles(repoOf(td).repoPath, host_.worktreePath(td), worktreeLinks(td));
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
						"repo_path": repoOf(td).repoPath,
					]))
					.filter!(link => link.length > 0)
					.array;
		return null;
	}

	/// The agent of task `tid` is working on a turn.
	private void assistantTurnWorkObserved(int tid, TaskData* current)
	{
		noteAgentActivity(tid);
		bool processingChanged = current.observeTurn();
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
			host_.catalogChanged(tid);
	}

	void failFast(Exception e)
	{
		onNextTick(socketManager, { throw e; });
	}

	package(cydo) void settleRecoveryWakeFailure(int tid)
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

	private const(TaskTypeDef)* inheritedTaskTypeDef(const TaskData* td)
	{
		return host_.taskTypeCatalog.getTaskTypesForProject(td.projectPath)
			.byName(td.taskType);
	}

	private DiskCleanupConfig diskCleanupConfig(const TaskData* task)
	{
		return host_.taskTypeCatalog.diskCleanupFor(task.projectPath, task.taskType);
	}

public:
	TaskTypeDef currentTaskTypeDef(const TaskData* td)
	{
		auto inherited = inheritedTaskTypeDef(td);
		return applyTaskOverrides(inherited is null ? TaskTypeDef.init : copyTaskTypeDefinition(*inherited), td.overrides);
	}


	ModelSpec launchModelSpec(const TaskData* td)
	{
		return launchModelSpec(td.workspace, td.agentName, host_.agentForTask(td.tid),
			inheritedTaskTypeDef(td), td.overrides);
	}

	/// Empty when the task has no type definition or model overrides.
	package(cydo) static ModelSpec launchModelSpec(string workspace, string agentName, Agent agent,
		const(TaskTypeDef)* typeDef, const TaskOverrides overrides)
	{
		auto modelClass = overrides.model_class.isNull
			? resolveModelClass(typeDef, workspace, agentName)
			: overrides.model_class.get;
		auto spec = agent.resolveModelSpec(modelClass);
		if (!overrides.effort.isNull)
			spec.effort = overrides.effort.get;
		if (agent.driver == AgentDriver.opencode)
		{
			validateOpenCodeModelEffort(spec.model, spec.effort);
			if (spec.model.length)
				opencodeModelSeparator(spec.model);
		}
		enforce(spec.effort.length == 0 || driverSupportsEffort(agent.driver),
			"Agent '" ~ agentName ~ "' does not support model effort. Clear the effort setting.");
		return spec;
	}

	ModelSpec resolveTaskModel(const TaskData* td)
	{
		return resolveTaskModel(td, td.overrides);
	}

	ModelSpec resolveTaskModel(const TaskData* td, const TaskOverrides overrides)
	{
		auto inherited = inheritedTaskTypeDef(td);
		return launchModelSpec(td.workspace, td.agentName, taskAgent(td.tid), inherited, overrides);
	}

	package(cydo) static ModelSpec resolveTaskModel(string workspace, string agentName, Agent agent, const TaskTypeDef def, const TaskOverrides overrides)
	{
		return launchModelSpec(workspace, agentName, agent, &def, overrides);
	}

	bool taskWritesWorktree(const TaskData* task)
	{
		return writesWorktree(task, taskReadOnly(task));
	}

	bool taskReadOnly(const TaskData* td)
	{
		if (auto binding = td.tid in sessions_)
			return binding.readOnly;
		return nextLaunchReadOnly(td);
	}

	private bool nextLaunchReadOnly(const TaskData* td)
	{
		auto typeDef = inheritedTaskTypeDef(td);
		return effectiveReadOnly(typeDef is null ? TaskTypeDef.init : *typeDef, td.overrides);
	}

	bool forkDestinationReadOnly(const TaskData* source)
	{
		auto typeDef = inheritedTaskTypeDef(source);
		auto inherited = typeDef is null ? TaskTypeDef.init : copyTaskTypeDefinition(*typeDef);
		// A history fork inherits the source worktree without owning it.
		validateTaskReadOnly(inherited.read_only, source.overrides.read_only, source.hasWorktree, false);
		return effectiveReadOnly(inherited, source.overrides);
	}

	private ProjectRepoResolution repoOf(const TaskData* td)
	{
		return host_.projectRepo(td.projectPath);
	}

	ConfiguredNativeHistoryContext taskNativeHistoryContext(const TaskData* td)
	{
		auto typeDef = inheritedTaskTypeDef(td);
		auto mount = resolveTaskMountPolicy(typeDef is null ? TaskTypeDef.init : *typeDef, td.overrides, td.hasWorktree, td.ownsWorktree);
		return ConfiguredNativeHistoryContext(td.agentName, td.workspace, repoOf(td).repoPath,
			mount.readOnly, mount.isolation);
	}

	ConfiguredNativeHistoryContext forkDestinationHistoryContext(const TaskData* source)
	{
		auto readOnly = forkDestinationReadOnly(source);
		return ConfiguredNativeHistoryContext(source.agentName, source.workspace, repoOf(source).repoPath,
			readOnly, TaskIsolationOverrides(source.overrides));
	}

private:
	/// A user-owned session has no automatic successor.
	const(TaskTypeDef)* currentOnYieldDef(const TaskData* td)
	{
		if (!td.firstSubmissionAccepted || td.pendingContinuation !is null || td.turns.userOwned)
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

	private LiveHistoryBinding* historyRepairBinding(int tid)
	{
		// Must run while the live binding still exists (before it is removed
		// below): the repair needs the exact agent/profile/cwd this session
		// was launched with, not a freshly re-resolved one.
		auto binding = tid in liveHistoryBindings_;
		if (binding is null || binding.sessionId.length == 0)
			return null;
		// In-conversation correction belongs to the session. Driver-served
		// history also has no file for CyDo to repair.
		if (cast(AbortedToolCallCorrection) binding.owner !is null
			|| HistoryAccess.driverServingHistory(binding.agent) !is null)
			return null;
		return binding;
	}

	private void repairShutdownToolResultsOnExit(int tid, TaskData* current)
	{
		auto binding = historyRepairBinding(tid);
		if (binding is null)
			return;
		auto repair = cast(ShutdownToolResultRepair) binding.agent;
		if (repair is null)
			return;
		auto toolUseIds = shutdownParkedCalls_.get(tid, null);
		if (toolUseIds.length == 0)
			return;

		repairInterruptedToolCallFile(
			binding.agent.historyPath(binding.sessionId, binding.profile), (string[] lines) {
				Nullable!string resultText;
				string loadResultText()
				{
					if (resultText.isNull)
						resultText = host_.readPromptFile("prompts/shutdown_interrupted_call.md",
							current.projectPath, null);
					return resultText.get;
				}

				InterruptedToolCallRepair repaired;
				foreach (toolUseId; toolUseIds)
					if (auto next = repair.repairShutdownToolResult(lines, toolUseId, loadResultText()))
					{
						repaired = next;
						lines = repaired.lines;
					}
				return repaired;
			}, () => host_.forgetClaudePromptVerdict(tid));
	}

	private void repairInterruptedContinuationOnExit(int tid, TaskData* current,
		bool cleanExit)
	{
		auto pc = current.pendingContinuation;
		if (!current.firstSubmissionAccepted || !cleanExit || pc is null || pc.resultText.length == 0)
			return;

		auto binding = historyRepairBinding(tid);
		if (binding is null)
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
		case PendingContinuation.Kind.waitUntil:
			toolName = "mcp__cydo__WaitUntil";
			break;
		}

		repairInterruptedToolCallFile(
			binding.agent.historyPath(binding.sessionId, binding.profile),
			lines => binding.agent.repairInterruptedToolCall(lines, toolName, pc.resultText, JSONFragment(pc.resultStructuredContent.json)),
			() {
				if (binding.agent.driver == AgentDriver.claude)
					host_.forgetClaudePromptVerdict(tid);
			});
	}

	private void releaseTaskLaunch(TaskData* td)
	{
		td.releaseLaunch();
		td.unsandboxedCommandExecution = UnsandboxedCommandExecution.no;
	}

	string currentStatusForLog(int tid)
	{
		auto td = host_.getTask(tid);
		return td is null ? "(gone)" : td.status;
	}

	package(cydo) void reportLaunchFailure(int tid, Exception failure)
	{
		enum subject = "Failed to resume session";
		auto reason = failureNote(failure.msg, subject);
		if (cast(TaskAgentUnavailable) failure)
			warningf("Task %d: Failed to resume session: %s", tid, reason);
		finalizeLaunchFailure(tid, reason, subject, buildLaunchFailureBody(failure, reason));
	}

	private void finalizeLaunchFailure(int tid, string message, string subject, string body,
		TranslatedEvent report = TranslatedEvent.init)
	{
		auto td = requireTask(tid, "Task must exist when launch fails");
		if (td.status == TaskStatus.sleeping)
		{
			publishLaunchFailure(tid, subject, body);
			return;
		}
		td.recordFailure(message, subject);
		if (td.status == TaskStatus.failed || (!td.firstSubmissionAccepted && td.status == TaskStatus.pending))
		{
			host_.persistFailureText(tid, td.failureText);
			host_.catalogChanged(tid);
		}
		else
			host_.transitionTaskFrom(tid,
				[TaskStatus.pending, TaskStatus.active, TaskStatus.alive,
					TaskStatus.waiting, TaskStatus.completed], TaskStatus.failed,
				TaskNotificationChange.preserve);
		if (report.translated.length > 0)
			host_.appendTaskEvent(tid, report);
		else
			publishLaunchFailure(tid, subject, body);
		host_.recordChildTerminal(tid);
	}

	private void publishLaunchFailure(int tid, string subject, string body)
	{
		host_.appendTaskDiagnostic(tid, subject, body);
	}

	private static string buildLaunchFailureBody(Exception e, string reason)
	{
		return "Failed to resume session.\n\n```\n"
			~ e.classinfo.name ~ ": " ~ reason ~ "\n```";
	}

	package(cydo) static string execFailureMessage(ExecFailure failure)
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

	private string buildExecFailureBody(int tid, ExecFailure failure, Agent ta)
	{
		import core.stdc.errno : ENOENT;
		import std.algorithm : canFind;
		import std.string : toUpper;

		auto td = requireTask(tid, "Task must exist while rendering launch failure");
		auto driverName = to!string(ta.driver);
		auto binEnvVar = "CYDO_" ~ driverName.toUpper ~ "_BIN";
		auto pathAdvice = " the `" ~ binEnvVar
			~ "` environment variable to its absolute path, then click **Resume** again.";

		if (failure.errorNumber != ENOENT)
			return "The **`" ~ td.agentName ~ "`** CLI (`" ~ failure.executable
				~ "`) could not be executed: " ~ execErrorDescription(failure.errorNumber)
				~ " (`" ~ execErrnoName(failure.errorNumber) ~ "`).\n\n"
				~ "Set" ~ pathAdvice;

		string installHint = "the appropriate package for your agent";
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
		case AgentDriver.pi:
			import cydo.agent.drivers.pi.rpc : piTestedVersion;
			installHint = "`npm install -g @earendil-works/pi-coding-agent@" ~ piTestedVersion ~ "`";
			break;
		case AgentDriver.agy:
			installHint = "https://antigravity.google";
			break;
		case AgentDriver.opencode:
			installHint = "`npm install -g @opencode/cli@2.5.1`";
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
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.foundation.testing : drainNextTicks;
	import std.datetime : Clock;
	import cydo.domain.tasks.model : stdTimeToUnixMillis;

	void assertRestart(TaskStatus before, bool singleton, bool restoredWork,
		TaskStatus after, ProcessState expectedGoal, bool[] expectedNudges, bool paused = false,
		bool noResumeTasks = false, bool expectPauseWrite = false, bool virtualTask = false, bool expectSchedule = false)
	{
		auto persistence = Persistence(":memory:", Durability.fast);
		auto tid = persistence.createTask("local", "/tmp/cydo-singleton-restart");
		persistence.setTaskPaused(tid, paused);
		auto task = TaskData(tid, "local", "/tmp/cydo-singleton-restart");
		task.status = before;
		task.paused = paused;
		if (virtualTask)
			task.resource = TaskResource(TaskResourceKind.codex_thread, "virtual-task");
		int pauseWrites;
		ConditionWaits waits;
		if (before == TaskStatus.sleeping)
		{
			import cydo.workflow.sessions.condition_waits : ConditionWaitsHost;
			persistence.insertConditionWait(tid, "marker", "exit 1", 60, Nullable!long.init,
				stdTimeToUnixMillis(Clock.currStdTime), false);
			persistence.setLifecycleStatus(tid, before, null, null);
			waits = new ConditionWaits(ConditionWaitsHost(
				getTask: id => &task, snapshotTaskIds: () => [tid], persistence: &persistence,
				catalogChanged: (int) {}, shuttingDown: () => false,
			), (long) => 0);
			waits.restore();
		}
		bool[] nudges;
		size_t pumps;
		auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int id) {
				assert(id == tid);
				return &task;
			},
			snapshotTaskIds: () => [tid],
			conditionWaits: () => waits,
			persistTaskPaused: (int id, bool value) {
				assert(id == tid && value);
				persistence.setTaskPaused(id, value);
				++pauseWrites;
			},
			catalogChanged: (int tid) {},
			isSingletonTask: (const TaskData* td) => singleton,
			hasOutstandingWork: (int id) => restoredWork,
			pump: (int id) {
				assert(id == tid);
				++pumps;
				return false;
			},
			transitionTask: (int id, TaskStatus from, TaskStatus to,
				TaskNotificationChange notification) {
				assert(id == tid && task.status == from);
				assert(notification == TaskNotificationChange.preserve);
				task.status = to;
			},
			unparkMailbox: (int) {},
			sendSystemRestartNudge: (int id, AgentSession target, TurnClaim claim, bool retryToolCall) {
				assert(id == tid);
				nudges ~= retryToolCall;
				task.acceptTurn(claim);
				return resolve(SubmissionOutcome());
			},
		));

		ProcessState observedGoal = ProcessState.Dead;
		task.installProcessQueue(new TaskProcessQueue((ProcessState goal) {
			observedGoal = goal;
			assert(goal == ProcessState.Alive);
			runner.mapTestSession(tid, new YieldGateTestSession,
				new ClaudeCodeAgent);
			return resolve(goal);
		}));
		runner.resumeInFlightTasks(noResumeTasks);
		drainNextTicks();
		assert(task.status == after);
		assert(pauseWrites == (expectPauseWrite ? 1 : 0));
		assert(task.paused == (paused || expectPauseWrite));
		assert(persistence.loadTasks()[0].paused == task.paused);
		assert(observedGoal == expectedGoal);
		assert(nudges == expectedNudges);
		assert(pumps == (before == TaskStatus.waiting && restoredWork && !paused && !noResumeTasks));
		if (waits !is null)
		{
			assert(!task.conditionWait.get.nextCheckAt.isNull == expectSchedule);
			waits.shutdown();
		}
	}

	assertRestart(TaskStatus.sleeping, false, false, TaskStatus.sleeping, ProcessState.Dead, [],
		expectSchedule: true);
	assertRestart(TaskStatus.sleeping, false, false, TaskStatus.sleeping, ProcessState.Dead, [],
		noResumeTasks: true, expectPauseWrite: true);
	assertRestart(TaskStatus.sleeping, false, false, TaskStatus.sleeping, ProcessState.Dead, [],
		paused: true);

	assertRestart(TaskStatus.alive, true, false, TaskStatus.completed, ProcessState.Dead, []);
	assertRestart(TaskStatus.alive, true, true, TaskStatus.alive, ProcessState.Alive, []);
	assertRestart(TaskStatus.alive, false, false, TaskStatus.alive, ProcessState.Alive, []);
	assertRestart(TaskStatus.active, true, false, TaskStatus.active, ProcessState.Alive, [true]);
	assertRestart(TaskStatus.waiting, true, false, TaskStatus.waiting, ProcessState.Alive, [true]);
	assertRestart(TaskStatus.waiting, true, true, TaskStatus.waiting, ProcessState.Dead, []);
	assertRestart(TaskStatus.active, false, false, TaskStatus.active, ProcessState.Dead, [], true);
	assertRestart(TaskStatus.waiting, false, true, TaskStatus.waiting, ProcessState.Dead, [], true);
	assertRestart(TaskStatus.alive, false, false, TaskStatus.alive, ProcessState.Dead, [], true);

	assertRestart(TaskStatus.active, false, false, TaskStatus.active, ProcessState.Dead, [],
		noResumeTasks: true, expectPauseWrite: true);
	assertRestart(TaskStatus.waiting, false, false, TaskStatus.waiting, ProcessState.Dead, [],
		noResumeTasks: true, expectPauseWrite: true);
	assertRestart(TaskStatus.alive, false, false, TaskStatus.alive, ProcessState.Dead, [],
		noResumeTasks: true, expectPauseWrite: true);
	assertRestart(TaskStatus.alive, true, true, TaskStatus.alive, ProcessState.Dead, [],
		noResumeTasks: true, expectPauseWrite: true);
	assertRestart(TaskStatus.alive, true, false, TaskStatus.completed, ProcessState.Dead, [],
		noResumeTasks: true);
	assertRestart(TaskStatus.alive, true, false, TaskStatus.alive, ProcessState.Dead, [],
		paused: true, noResumeTasks: true);
	assertRestart(TaskStatus.active, false, false, TaskStatus.active, ProcessState.Dead, [],
		noResumeTasks: true, virtualTask: true);
}

// Codex announces a call to a CyDo tool in its output and makes the call over
// MCP at the same moment, so the announcement can arrive after the call was
// handled. A parent that the Task call has put to wait stays waiting then,
// and still wakes when the agent resumes inference on its own.
unittest
{
	enum parentTid = 1;
	TaskTable tasks;
	tasks[parentTid] = TaskData(parentTid, "local", "/tmp/cydo-late-tool-announcement");
	tasks[parentTid].status = TaskStatus.active;
	tasks[parentTid].observeTurn();

	string[] log;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		transitionTaskFrom: (int tid, TaskStatus[] expectedFrom, TaskStatus to,
			TaskNotificationChange notification) {
			import std.algorithm : canFind;
			import std.conv : text;

			assert(tid == parentTid);
			assert(expectedFrom.canFind(tasks[tid].status));
			tasks[tid].status = to;
			log ~= text("status:", to);
		},
		catalogChanged: (int tid) { log ~= "snapshot"; },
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
	tasks[parentTid].closeTurnForTest();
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
	override string executableName(const string[string] env)
	{
		return "/bin/true";
	}
}

version (unittest) import cydo.runtime.launch.types : ResolvedSandbox;

version (unittest) package(cydo) final class AvailabilityTestAgent : ClaudeCodeAgent
{
	override string unavailableReason(const ref ResolvedSandbox sandbox)
	{
		return sandbox.env.get("CYDO_TEST_AGENT_UNAVAILABLE_REASON", null);
	}
}

@("Task launches report the driver reason from the workspace sandbox")
unittest
{
	import std.exception : collectException;

	enum reason = "This agent is disabled in this workspace";
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-driver-unavailable",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture, "task_types: {worker: {}}\n");
			auto type = catalog.getTaskTypesForProject(fixture.linkedCheckout).byName("worker");
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].agentName = "claude";
			tasks[1].taskType = "worker";
			auto agent = new AvailabilityTestAgent;
			auto sandbox = unrestrictedLaunchTestSandbox();
			sandbox.env["CYDO_TEST_AGENT_UNAVAILABLE_REASON"] = reason;
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				sandbox, "", fixture.linkedCheckout, lookupAgent: (int) => agent);

			auto failure = collectException!TaskAgentUnavailable(
				runner.prepareTaskSessionLaunch(1, agent, type));
			assert(failure && failure.state == TaskAgentState.driverUnavailable);
			assert(failure.msg == reason);
		});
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

			TaskTable tasks;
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

@("Separate Git metadata probes preserve checkout grants and rendered mounts")
unittest
{
	import std.file : exists;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-git-probe-apply",
		(GitMetadataLaunchFixture fixture) {
			checkedTestGit(["-C", fixture.primaryRepo, "config", "--local",
				"extensions.worktreeConfig", "true"]);
			auto commonConfig = buildPath(fixture.commonGitDir, "config.worktree");
			auto linkedConfig = buildPath(fixture.linkedGitDir, "config.worktree");
			assert(!exists(commonConfig) && !exists(linkedConfig));

			foreach (checkout; [fixture.primaryRepo, fixture.linkedCheckout])
			{
				auto gitDir = checkout == fixture.primaryRepo
					? fixture.commonGitDir : fixture.linkedGitDir;
				auto metadata = launchSandbox.probeGitMetadata(checkout);
				auto config = buildPath(gitDir, "config.worktree");
				assert(!exists(config));
				auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
					checkout, "checkout");
				foreach (access, mode; [PathAccess.ro: PathMode.ro, PathAccess.rw: PathMode.rw,
					PathAccess.alwaysRw: PathMode.always_rw])
				{
					SandboxPaths separate, inlineProbe;
					launchSandbox.grantGitMetadata(separate, metadata, access, origin);
					assert(exists(config) && exists(commonConfig));
					launchSandbox.grantGitMetadata(inlineProbe, checkout, access, origin);
					assert(separate.snapshot() == inlineProbe.snapshot());
					assert(separate.exact(gitDir).get.effectiveMode == mode);
					assert(separate.exact(fixture.commonGitDir).get.effectiveMode == mode);
					assert(separate.exact(config).get.effectiveMode == PathMode.ro);
					assert(separate.exact(commonConfig).get.effectiveMode == PathMode.ro);
					version (linux)
						assert(launchSandbox.planMounts(separate, null, null).mounts
							== launchSandbox.planMounts(inlineProbe, null, null).mounts);
				}
			}
		});
}

@("Git metadata grants check sandbox access before preparing guard files")
unittest
{
	import core.stdc.errno : EEXIST;
	import std.exception : collectException;
	import std.file : FileException, SpanMode, dirEntries, read, rmdirRecurse, write;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "git-metadata-grant-order", (GitMetadataLaunchFixture fixture) {
		checkedTestGit(["-C", fixture.primaryRepo, "config", "--local",
			"extensions.worktreeConfig", "true"]);
		auto hooks = buildPath(fixture.commonGitDir, "hooks");
		if (exists(hooks))
			rmdirRecurse(hooks);
		auto config = buildPath(fixture.commonGitDir, "config.worktree");

		ubyte[][string] checkoutSnapshot()
		{
			ubyte[][string] entries;
			foreach (entry; dirEntries(fixture.workspaceRoot, SpanMode.depth))
			{
				if (entry.isDir)
					entries[entry.name ~ "/"] = null;
				else
					entries[entry.name] = cast(ubyte[]) read(entry.name);
			}
			return entries;
		}

		auto beforeProbe = checkoutSnapshot();
		auto metadata = launchSandbox.probeGitMetadata(fixture.primaryRepo);
		launchSandbox.probeGitMetadata(fixture.linkedCheckout);
		assert(checkoutSnapshot() == beforeProbe);

		auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, "checkout", "metadata");
		SandboxConfig configured;
		configured.paths[fixture.commonGitDir] = PathMode.ro;
		AgentSandboxConfig agent;
		agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {};
		agent.workspaceName = "local";
		auto sandbox = launchSandbox.resolveSandbox(SandboxConfig.init, SandboxConfig.init,
			configured, agent, "");
		auto conflict = "sandbox write requirement rw for normalized path '" ~ fixture.commonGitDir
			~ "' from launchRequirement(scope=checkout, detail=metadata --git-dir)"
			~ " conflicts with configured ro declaration from workspaceConfig(scope=local, detail=sandbox.paths ("
			~ fixture.commonGitDir ~ "))";
		void grant(ref SandboxPaths paths, bool prefetched)
		{
			if (prefetched)
				launchSandbox.grantGitMetadata(paths, metadata, PathAccess.rw, origin);
			else
				launchSandbox.grantGitMetadata(paths, fixture.primaryRepo, PathAccess.rw, origin);
		}

		foreach (prefetched; [false, true])
		{
			auto refused = sandbox.paths;
			auto failure = collectException(grant(refused, prefetched));
			assert(failure !is null && failure.msg == conflict);
			assert(!exists(hooks) && !exists(config));
		}

		write(hooks, "not a directory");
		foreach (prefetched; [false, true])
		{
			auto refused = sandbox.paths;
			auto conflictFailure = collectException(grant(refused, prefetched));
			assert(conflictFailure !is null && conflictFailure.msg == conflict);

			SandboxPaths allowed;
			auto failure = collectException!FileException(grant(allowed, prefetched));
			assert(failure !is null && failure.errno == EEXIST && failure.msg == hooks ~ ": File exists");
			assert(allowed.exact(fixture.commonGitDir).get.effectiveMode == PathMode.rw);
			assert(!exists(config));
		}
	});
}

@("A Git metadata probe for a non-checkout retains the rev-parse diagnostic")
unittest
{
	import std.algorithm : startsWith;
	import std.exception : collectException;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("git-probe-failure");
	auto metadata = launchSandbox.probeGitMetadata(scratch.path);
	SandboxPaths paths;
	auto failure = collectException(launchSandbox.grantGitMetadata(paths, metadata,
		PathAccess.ro, SandboxPathOrigin.init));
	assert(failure !is null);
	assert(failure.msg.startsWith("Failed to resolve Git metadata --git-dir for "
		~ scratch.path ~ ": "), failure.msg);
}

version (unittest) package(cydo) TaskTypeCatalog gitMetadataTaskCatalog(
	GitMetadataLaunchFixture fixture, string yaml)
{
	import std.file : mkdirRecurse, write;

	auto defsDir = buildPath(fixture.root, "defs");
	mkdirRecurse(buildPath(defsDir, "prompts"));
	write(buildPath(defsDir, "prompts", "blank.md"), "Blank prompt\n");
	mkdirRecurse(buildPath(defsDir, "system_prompts"));
	write(buildPath(defsDir, "system_prompts", "master.md"), "{{ role_prompt }}");
	write(buildPath(defsDir, "task-types.yaml"), yaml);
	return new TaskTypeCatalog(buildPath(fixture.root, "config"), defsDir, buildPath(defsDir, "task-types.yaml"),
		(string name) => (name == "claude") ? [name] : null);
}

version (unittest) package(cydo) SandboxConfig unrestrictedLaunchTestSandbox()
{
	import configy.attributes : SetInfo;

	return SandboxConfig(
		isolate_filesystem: SetInfo!bool(false),
		isolate_processes: SetInfo!bool(false),
		isolate_environment: SetInfo!bool(false),
	);
}

version (unittest) package(cydo) TaskSessionRunner gitMetadataTestRunner(
	TaskTable* tasks, TaskTypeCatalog catalog, GitMetadataLaunchFixture fixture,
	SandboxConfig workspaceSandbox, string worktreePath, string taskCwd,
	string mcpSocketPath = "", string taskDirPath = "",
	bool isolateFilesystem = false, string configuredTmpDir = "",
	AgentDriver driver = AgentDriver.claude, Agent delegate(int) lookupAgent = null,
	Nullable!(string[]) bwrapCandidates = Nullable!(string[]).init,
	Nullable!AgentScopeHost scopeHost = Nullable!AgentScopeHost.init)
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

	return makeTestTaskSessionRunner(TaskSessionRunnerHost(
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
		shuttingDown: () => false,
		currentAgentScopeHost: () => scopeHost,
		permissionSettings: (const TaskData*) => PermissionSettings.init,
		reportMcpToolDescriptionLimit: (string projectPath, string taskType,
			ToolDescriptionViolation[] violations) {},
		resolveSharedTmpPath: (int tid) => buildPath(fixture.root, "shared-tmp"),
		mcpSocketPath: () => mcpSocketPath,
		agentForTask: lookupAgent,
		taskAgent: (const TaskData* task) => TaskAgent(
			resolveTaskAgentName(*config, task.tid, task.agentName, task.agentBound), lookupAgent(task.tid)),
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
				TaskTable tasks;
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
				first.lease.release();
				second.lease.release();
				resumed.lease.release();
			}
		});
}

version (linux)
@("Scoped Codex task launches in the same workspace have distinct server pool keys")
unittest
{
	import std.conv : octal;
	import std.file : setAttributes, write;
	import std.process : environment;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-codex-pool-key",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n  runner:\n    model_class: large\n");
			TaskTable tasks;
			foreach (tid; [1, 2])
			{
				tasks[tid] = TaskData(tid, "local", fixture.linkedCheckout);
				tasks[tid].taskType = "runner";
				tasks[tid].agentName = "codex";
			}
			auto systemdRun = buildPath(fixture.root, "systemd-run");
			write(systemdRun, "#!/bin/sh\nexit 1\n");
			setAttributes(systemdRun, octal!700);
			auto path = ScopedEnv(["PATH": fixture.root ~ ":" ~ environment.get("PATH")]);
			auto scopeHost = Nullable!AgentScopeHost(AgentScopeHost("cydo_test.slice", "cydo.service"));
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout,
				driver: AgentDriver.codex, scopeHost: scopeHost);
			auto typeDef = catalog.getTaskTypesForProject(fixture.linkedCheckout)
				.byName("runner");
			auto agent = new UnattachedExitTestCodexAgent;
			auto first = runner.prepareTaskSessionLaunch(1, agent, typeDef);
			scope (exit) tasks[1].releaseLaunch();
			auto second = runner.prepareTaskSessionLaunch(2, agent, typeDef);
			scope (exit) tasks[2].releaseLaunch();

			assert(commandPrefixForTest(first.processLaunch)[0] == systemdRun);
			assert(commandPrefixForTest(second.processLaunch)[0] == systemdRun);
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
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "operation";
			tasks[1].agentName = "claude";
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout);
			auto typeDef = catalog.getTaskTypesForProject(fixture.linkedCheckout)
				.byName("operation");
			auto launch = runner.prepareOperationSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);
			assert(tasks[1].launch is null);
			assert(launch.processLaunch.nativeHistoryProfile.root.length > 0);
			launch.lease.release();
		});
}

version (unittest) private final class SandboxedCommandTestAgent : ClaudeCodeAgent
{
	override string executableName(const string[string] env)
	{
		return "/bin/sh";
	}
}

version (unittest) private void withSandboxedCommandTestRunner(scope ref const(ScopedEnv) gitEnv, string name,
	void delegate(TaskSessionRunner, TaskData*, GitMetadataLaunchFixture) test,
	Agent delegate(int) configuredAgent = null, bool isolateFilesystem = false)
{
	import configy.attributes : SetInfo;

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-command-" ~ name,
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n  operation:\n    model_class: large\n");
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "operation";
			tasks[1].agentName = "claude";
			auto sandbox = unrestrictedLaunchTestSandbox();
			sandbox.isolate_filesystem = SetInfo!bool(isolateFilesystem);
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				sandbox, "", fixture.linkedCheckout, "", "", isolateFilesystem,
				"", AgentDriver.claude, configuredAgent);
			runner.host_.shuttingDown = () => false;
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

version (unittest) private Exception sandboxedCommandFailure(Promise!SandboxedCommandResult command)
{
	Exception failure;
	command.then((SandboxedCommandResult) { assert(false, "Sandboxed command unexpectedly succeeded"); },
		(Exception error) { failure = error; }).ignoreResult();
	socketManager.loop();
	assert(failure !is null, "The sandboxed command did not reject");
	return failure;
}


unittest
{
	auto gitEnv = testGitEnvironment();

	withSandboxedCommandTestRunner(gitEnv, "live",
		(TaskSessionRunner runner, TaskData* td, GitMetadataLaunchFixture fixture) {
			// Only the wrapper sets MARK. The scope fails, so only an unscoped
			// wrapped spawn reports it.
			td.installLaunch(testLaunch(
				profile: NativeHistoryProfile(AgentDriver.claude, buildPath(fixture.root, "live-profile")),
				recipe: LinuxLaunchRecipe(scopeArgs: ["false", "--"], bwrapArgs: ["/bin/sh", "-c",
					`while [ "$1" != -- ]; do shift; done; shift; MARK=live exec "$@"`, "wrapper"]),
				isolation: LaunchIsolation.bubblewrap));
			scope (exit) td.releaseLaunch();
			assert(td.overrides == TaskOverrides.init);
			runner.host_.runLaunchProbe = (LaunchGitProbes delegate()) {
				assert(false, "A live launch must bypass Git probing");
			};
			auto result = waitForSandboxedCommand(runner.runInTaskSandbox(1,
				["/bin/sh", "-c", "printf %s \"$MARK\""]));
			assert(result.status == 0);
			assert(cast(string) result.stdout == "live");
		},
		delegate Agent(int) { assert(false, "A live launch must be reused without building a launch"); });
}

unittest // A sandboxed command reads the supplied bytes through EOF.
{
	auto gitEnv = testGitEnvironment();
	withSandboxedCommandTestRunner(gitEnv, "input",
		(TaskSessionRunner runner, TaskData*, GitMetadataLaunchFixture) {
			immutable(ubyte)[] input = [0x41, 0, 0xFF, 0x0A];
			auto result = waitForSandboxedCommand(runner.runInTaskSandbox(1,
				["/bin/sh", "-c", "cat"], input));
			assert(result.status == 0, result.stderr);
			assert(result.stdout == input);
		},
		(int) => new SandboxedCommandTestAgent());
}

unittest // Readers without a payload still receive /dev/null.
{
	auto gitEnv = testGitEnvironment();
	withSandboxedCommandTestRunner(gitEnv, "no-input",
		(TaskSessionRunner runner, TaskData*, GitMetadataLaunchFixture) {
			auto result = waitForSandboxedCommand(runner.runInTaskSandbox(1,
				["/bin/sh", "-c", "test /proc/self/fd/0 -ef /dev/null && cat"]));
			assert(result.status == 0, result.stderr);
			assert(result.stdout.length == 0);
		},
		(int) => new SandboxedCommandTestAgent());
}

@("A one-shot sandbox command waits for Git grants and cleans up its owned launch")
unittest
{
	import std.range : empty;
	import std.file : dirEntries, exists, mkdir, readText, SpanMode, write;
	import cydo.runtime.launch.sandbox_materialization : runtimeDir;

	auto gitEnv = testGitEnvironment();

	withSandboxedCommandTestRunner(gitEnv, "operation",
		(TaskSessionRunner runner, TaskData* td, GitMetadataLaunchFixture fixture) {
			// The Nix build sandbox cannot create another mount namespace.
			// Run the command with the working directory from the rendered prefix.
			auto bin = buildPath(fixture.root, "bin");
			mkdir(bin);
			auto bwrap = buildPath(bin, "bwrap");
			auto args = buildPath(fixture.root, "bwrap-args");
			auto runtime = runtimeDir(runner.host_.runtimeBase);
			write(bwrap, "#!/bin/sh\n"
				~ "printf '%s\\n' \"$@\" > '" ~ args ~ "'\n"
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

			td.projectPath = fixture.primaryRepo;
			td.worktreeTid = td.tid;
			runner.host_.worktreePath = (const TaskData*) => fixture.linkedCheckout;
			auto inlineLaunch = runner.prepareOperationSessionLaunch(td.tid,
				runner.host_.taskAgent(td), runner.inheritedTaskTypeDef(td));
			auto inlineArgs = commandPrefixForTest(inlineLaunch.processLaunch, false);
			inlineLaunch.lease.release();

			auto pending = new Promise!LaunchGitProbes;
			LaunchGitProbes delegate() job;
			runner.host_.runLaunchProbe = (LaunchGitProbes delegate() probe) {
				assert(job is null);
				job = probe;
				return pending;
			};
			auto prefixTemps = TestDir("op");
			auto command = runner.runSandboxedCommand(td.tid,
				["/bin/sh", "-c", "printf %s \"$PWD\""], prefixTemps.path);
			bool settled, otherTickRan;
			command.then((SandboxedCommandResult) { settled = true; },
				(Exception) { settled = true; }).ignoreResult();
			onNextTick(socketManager, { otherTickRan = true; });
			drainNextTicks();
			assert(job !is null && otherTickRan && !settled && !exists(args));
			assert(dirEntries(runtime, "cydo-gitconfig-*", SpanMode.shallow).empty);

			pending.fulfill(job());
			drainNextTicks();
			assert(!dirEntries(runtime, "cydo-gitconfig-*", SpanMode.shallow).empty,
				"The operation launch created no Git config overlay");
			auto result = waitForSandboxedCommand(command);
			import std.array : split;
			auto actualArgs = readText(args).split("\n");
			foreach (path; [fixture.commonGitDir, fixture.linkedGitDir])
			{
				import std.algorithm : count;
				assert(inlineArgs.count(path) > 0);
				assert(actualArgs.count(path) == inlineArgs.count(path));
			}
			assert(result.status == 0, result.stderr);
			assert(cast(string) result.stdout == fixture.linkedCheckout);
			assert(dirEntries(prefixTemps.path, SpanMode.shallow).empty,
				"The operation launch left temporary files");
			assert(dirEntries(runtime, "cydo-gitconfig-*", SpanMode.shallow).empty,
				"The operation launch left a Git config overlay");
			assert(td.launch is null);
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
			assert(sandboxedCommandFailure(runner.runInTaskSandbox(1, ["/bin/sh", "-c", ":"])).msg
				== "The task is importable");
		},
		delegate Agent(int) { assert(false, "An importable task must be rejected before building a launch"); });
}

unittest
{
	import core.exception : AssertError;
	import std.exception : collectException;
	import cydo.agent.contract : ActionSupport, ResourceLiveState;
	import cydo.protocol : TaskResourceKind;

	static final class NoResumeAgent : ClaudeCodeAgent
	{
		override ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
		{
			auto caps = super.capabilities(kind, state);
			caps.resume = ActionState.unsupported;
			return caps;
		}
	}

	auto task = TaskData(1, "local", "/tmp/cydo-no-resume");
	task.taskType = "test";
	task.wasKilledByUser = true;
	auto agent = new NoResumeAgent;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => &task,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
	));

	auto failure = collectException!AssertError(runner.spawnTaskSession(task.tid));
	assert(failure !is null && failure.msg == "Task must support resume before spawning its session");
	assert(task.wasKilledByUser);
}

@("Stopped Copilot history loads with unsupported model effort")
unittest
{
	static final class PassiveHistoryTestAgent : CopilotAgent
	{
		override string executableName(const string[string] env) { return "/bin/true"; }

		override Promise!DriverHistory loadHistory(string sessionId,
			const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
			const(bool[string]) delegate() liveTurnIds,
			Promise!DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init)
		{
			assert(currentOwner() is null);
			auto capturedProfile = profile;
			return obtainLaunch().then((launch) {
				assert(launch.processLaunch.nativeHistoryProfile.sameHistory(capturedProfile));
				assert(!launch.sessionConfig.model.length && !launch.sessionConfig.effort.length);
				return DriverHistory([TranslatedEvent(
					toJson(SessionInitEvent(session_id: sessionId)), null)]);
			});
		}
	}

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-passive-history-effort",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture, "task_types: { worker: { model_class: large } }");
			auto sandbox = unrestrictedLaunchTestSandbox();
			auto profileRoot = buildPath(fixture.root, "copilot-profile");
			sandbox.env["COPILOT_HOME"] = profileRoot;
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			auto task = &tasks[1];
			task.status = TaskStatus.completed;
			task.agentName = "copilot";
			task.agentSessionId = "stopped-session";
			task.taskType = "worker";
			task.overrides = TaskOverrides(effort: Nullable!string("high"));
			auto agent = new PassiveHistoryTestAgent;
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				sandbox, "", fixture.linkedCheckout, driver: AgentDriver.copilot, lookupAgent: (int) => agent);
			runner.host_.shuttingDown = () => false;
			auto profile = NativeHistoryProfile(AgentDriver.copilot, profileRoot);
			auto access = HistoryAccess.driverServed(agent, profile, task.agentSessionId);
			TranslatedEvent[] rows;
			runner.loadDriverHistory(task.tid, access).then((DriverHistory history) {
				rows = history.events;
			}, (Exception error) { assert(false, error.msg); }).ignoreResult();
			drainNextTicks();
			assert(rows.length == 1 && translatedEventAs!SessionInitEvent(rows[0].translated).session_id
				== task.agentSessionId);
		});
}

version (unittest) private final class ColdImportPreviewTestAgent : CodexAgent
{
	DriverHistoryLaunch launch;

	override string executableName(const string[string] env) { return "/bin/true"; }

	override Promise!DriverHistory loadHistory(string sessionId,
		const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
		const(bool[string]) delegate() liveTurnIds,
		Promise!DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init)
	{
		assert(currentOwner() is null);
		auto capturedProfile = profile;
		return obtainLaunch().then((obtained) {
			launch = obtained;
			assert(obtained.processLaunch.nativeHistoryProfile.sameHistory(capturedProfile));
			return DriverHistory.init;
		});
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
			TaskTable tasks;
			tasks[1] = TaskData(1, "", fixture.linkedCheckout);
			auto task = &tasks[1];
			task.status = TaskStatus.importable;
			task.agentName = "codex";
			task.agentSessionId = "imported-thread";
			auto agent = new ColdImportPreviewTestAgent;
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				workspaceSandbox, "", fixture.linkedCheckout, driver: AgentDriver.codex, lookupAgent: (int) => agent);
			runner.host_.shuttingDown = () => false;
			auto config = runner.host_.currentConfig();
			auto otherWorkspace = config.workspaces[0];
			otherWorkspace.name = "other";
			otherWorkspace.sandbox.env = ["CODEX_HOME": buildPath(fixture.root, "other-profile")];
			config.workspaces = [otherWorkspace, config.workspaces[0]];

			auto profile = NativeHistoryProfile(AgentDriver.codex, workspaceProfile);
			auto access = HistoryAccess.driverServed(agent, profile, task.agentSessionId);
			access.previewWorkspace = Nullable!string("local");
			bool loaded;
			runner.loadDriverHistory(task.tid, access)
				.then((DriverHistory) { loaded = true; },
					(Exception e) { assert(false, e.msg); }).ignoreResult();
			drainNextTicks();

			assert(loaded);
			assert(agent.launch.tid == task.tid);
			assert(agent.launch.sessionConfig.workspace == "local");
			assert(agent.launch.sessionConfig.workDir == fixture.linkedCheckout);
			assert(agent.launch.processLaunch.sandbox.env["CODEX_HOME"] == workspaceProfile);
			assert(task.launch is null);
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
	mkdirRecurse(buildPath(defsDir, "system_prompts"));
	write(buildPath(defsDir, "system_prompts", "master.md"), "{{ role_prompt }}");
	write(buildPath(defsDir, "task-types.yaml"),
		"task_types:\n  conversation:\n    model_class: large\n");
	auto catalog = new TaskTypeCatalog(buildPath(root, "config"), defsDir, buildPath(defsDir, "task-types.yaml"),
		(string name) => (name == "claude") ? [name] : null);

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

	TaskTable tasks;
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
	prepareHistoryIndexForTest(agent, NativeHistoryProfile(agent.driver, buildPath(root, "claude-profile")));
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		runtimeBase: RuntimeDirBase(root, "cydo"),
		getTask: (int tid) {
			auto task = tid in tasks;
			return task is null ? null : &tasks[tid];
		},
		effectiveCwd: (const TaskData* td) => td.projectPath,
		currentConfig: () => config,
		currentAgentScopeHost: () => Nullable!AgentScopeHost.init,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		taskTypeCatalog: catalog,
	));

	auto resolution = runner.resolveTaskHistory(1);
	assert(resolution.kind == TaskHistoryResolutionKind.access);
	auto access = resolution.requireAccess();
	assert(access.sessionId == tasks[1].agentSessionId);
	assert(access.path == historyFile);
}

version (unittest) package(cydo) void assertRunnerMcpConfigCleanup(scope ref const(ScopedEnv) gitEnv,
	string fixtureName, string agentName, string executableEnvName, Agent agent,
	bool stop = false,
	void delegate(TaskSessionRunner, TaskTable*, string[]*) checkSession = null,
	void delegate(int tid) failPermissionPrompt = null, bool shuttingDown = false,
	string childScript = "while IFS= read -r line; do :; done\n")
{
	import ae.net.asockets : socketManager;
	import configy.attributes : SetInfo;
	import std.algorithm : canFind, count, endsWith, startsWith;
	import std.conv : to;
	import std.file : exists, write;
	import std.path : baseName;
	import cydo.runtime.config : AgentConfig, WorkspaceConfig;

	withGitMetadataLaunchFixture(gitEnv, fixtureName,
		(GitMetadataLaunchFixture fixture) {
			auto profileRoot = buildPath(fixture.root, agentName ~ "-profile");
			prepareHistoryIndexForTest(agent, NativeHistoryProfile(agent.driver, profileRoot));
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

			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "runner";
			tasks[1].agentName = agentName;
			string[] lifecycle;
			bool shutdownInProgress;
			auto taskDir = buildPath(fixture.root, "tasks", "task");
			auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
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
				permissionSettings: (const TaskData*) => PermissionSettings.init,
				reportMcpToolDescriptionLimit: (string projectPath, string taskType,
					ToolDescriptionViolation[] violations) {},
				resolveSharedTmpPath: (int tid) => buildPath(fixture.root, "shared-tmp"),
					mcpSocketPath: () => mcpSocket,
					agentForTask: (int tid) => agent,
					taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
					setAgentSessionId: (int tid, string sessionId) {
						tasks[tid].agentSessionId = sessionId;
					},
				broadcastTask: (int tid, TranslatedEvent event) {},
				catalogChanged: (int tid) {},
				pump: (int tid) => false,
				hasLiveBatchOwner: (int tid) => false,
				hasPendingChildQuestion: (int tid) => false,
				sendPendingChildAnswerReminder: (int tid, AgentSession target) => false,
				touchAndPersistLastActive: (int tid) { assert(tid == 1); lifecycle ~= "last-active"; },
					ensureHistoryLoadedForExit: (int tid) => Nullable!TaskHistoryResolution.init,
					finalReconcileJsonlIfPresent: (int tid, Nullable!TaskHistoryResolution) {},
					ingestTranscriptRows: (int tid, const(string)[] rows) {},
					acknowledgeNativeSubmission: (int tid, string uuid, string rawLine) {},
					completeNativeSubmission: (int tid, string uuid, string rawLine) {},
					startClaudeFeed: (int tid, ClaudeLaunchBaseline) {},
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
					JSONFragment input, bool dangerous) { assert(0, "unexpected call"); },
				withdrawToolPermissionPrompt: (int tid, string toolUseId) {},
				resetHistoryWatermarkAfterExit: (int tid) {},
				recordChildTerminal: (int tid) => false,
				persistFailureText: (int tid, string failureText) {},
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
				shuttingDown: () => shutdownInProgress,
				taskTypeCatalog: catalog,
			));
			tasks[1].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1)));
			runner.resumeTask(1).ignoreResult();
			drainNextTicks();
			assert(lifecycle == ["open"]);
			shutdownInProgress = shuttingDown;
			if (checkSession !is null)
			{
				checkSession(runner, &tasks, &lifecycle);
				return;
			}
			auto configPath = agent.lastMcpConfigPath;
			assert(tasks[1].launch.nativeHistoryProfile.root == profileRoot);
			assert(dirName(configPath) == buildPath(profileRoot, "mcp-configs"));
			assert(baseName(configPath).startsWith("cydo-1-") && configPath.endsWith(".json"));
			assert(exists(configPath));
			assert(tasks[1].launch.artifacts.files.canFind(configPath));

			if (stop)
			{
				if (runner.taskCanKill(1))
					assert(runner.killTask(1, true) is null);
				else
					assert(runner.killPlan(1, true).action == TaskSessionRunner.KillAction.none);
			}
			else
				runner.endTask(1);
			auto beforeExit = lifecycle;
			auto stillMapped = runner.sessionForTask(1) !is null;
			socketManager.loop();

			assert(stillMapped);
			assert(runner.sessionForTask(1) is null);
			assert(!exists(configPath));
			assert(tasks[1].launch is null);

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
			runner.host_.appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {
				assert(tid == 1 && subject == "Agent startup failed" && body == markdownLiteral(session.startupFailure));
				++diagnostics;
			};
			bool publishedEnding;
			runner.host_.catalogChanged = (int tid) { publishedEnding |= task.ending; };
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
					classifiedAsEnd = task.exitRequested && task.status == TaskStatus.pending;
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
				assert(diagnostics == 1 && task.status == TaskStatus.pending && task.failureText == session.startupFailure);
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
IFS= read -r initialize || exit 1
initialize_id=${initialize#*'"request_id":"'}
initialize_id=${initialize_id%%'"'*}
printf '{"type":"control_response","response":{"request_id":"%s","subtype":"success","response":{"models":[{"value":"default","resolvedModel":"claude-opus-5-5"}]}}}\n' "$initialize_id"
SCRIPT";

@("Claude stdin loss withdraws pending permission and queues Dead without signalling")
unittest
{
	auto gitEnv = testGitEnvironment();
	import ae.net.asockets : onNextTick, socketManager;
	import core.sys.posix.signal : signal, SIGPIPE, SIG_IGN;
	import core.sys.posix.unistd : unlink;
	import cydo.agent.process : FixtureProcessCleanup;
	import std.string : toStringz;
	import std.file : exists, write;
	import cydo.foundation.testing : FixtureReleaseGate, HangGuard;

	import cydo.protocol : ItemPermissionStage;

	auto previous = signal(SIGPIPE, SIG_IGN);
	scope (exit) signal(SIGPIPE, previous);
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-claude-stdin-loss", "claude",
		"CYDO_CLAUDE_BIN", new ClaudeCodeAgent(), false, (runner, tasks, lifecycle) {
			auto task = &(*tasks)[1];
			auto session = cast(ClaudeCodeSession) runner.sessionForTask(1);
			auto executable = task.launch.executablePath;
			auto gate = new FixtureReleaseGate(executable ~ ".release");
			scope (exit) gate.dispose();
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
			bool publishedEnding, publishedReap, publishedExit;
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
				// Let the driver attach the decision continuation before closing stdin.
				onNextTick(socketManager, { gate.release(); });
				return decision;
			};
			auto stderrHandler = __traits(getMember, session, "stderrHandler");
			session.onStderr = (string line) {
				// An earlier queued write may already have exposed the loss.
				if (line == "fixture stdin closed" && !session.inputClosed)
					session.sendMessage([ContentBlock("text", "detect broken stdin")]).ignoreResult();
				stderrHandler(line);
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
			runner.host_.catalogChanged = (int tid) {
				if (!guard.fired() && task.ending && runner.sessionForTask(1) is session)
				{
					validSnapshots &= task.processQueue.deadPending && session.inputClosed;
					if (!session.alive)
						publishedExit = publishedReap;
					else if (!session.canKill)
						publishedReap = publishedEnding;
					else if (!publishedEnding)
					{
						publishedEnding = true;
						decision.fulfill("{}");
						gate.release();
					}
				}
			};
			socketManager.loop();
			guard.assertNotFired();
			assert(validEnding && validSnapshots && allWakesReplaced);
			assert(prompted == ["toolu_pending"] && permissionItems == ["toolu_pending", "toolu_pending"]);
			assert(writes == [1, 2]);
			assert(publishedEnding && publishedReap && publishedExit);
			assert(!task.ending && !task.processQueue.deadPending);
			assert(replacementDetached && runner.sessionForTask(1) is null,
				"Replacement exit did not clear task 1's session mapping and ending state");
			assert(withdrawn == ["toolu_pending"]);
			assert(stages == [cast(string) ItemPermissionStage.asked,
				cast(string) ItemPermissionStage.withdrawn]);
			assert(exists(executable ~ ".done") && !exists(executable ~ ".term"));
		}, childScript: cancellableClaudeReplacement ~ q"SCRIPT
exec 3<"$0.release"
touch "$0.started"
trap 'touch "$0.term"; exit 42' TERM
printf '{"type":"system","subtype":"init","session_id":"fixture","cwd":"%s","claude_code_version":"0.0.0"}\n' "$PWD"
echo '{"type":"control_request","request_id":"pending","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_pending","input":{}}}'
IFS= read -r gate <&3 || exit 3
exec 0<&-
echo 'fixture stdin closed' >&2
IFS= read -r gate <&3 || exit 4
touch "$0.done"
SCRIPT");
}

@("Reap-first Claude exit notifies before settling queued wakes")
unittest
{
	auto gitEnv = testGitEnvironment();
	import ae.net.asockets : socketManager;
	import posix = core.sys.posix.unistd;
	import cydo.agent.process : FixtureProcessCleanup;
	import cydo.foundation.testing : FixtureExitHandshake, FixtureReleaseGate;
	import std.file : write;
	import std.string : toStringz;

	assertRunnerMcpConfigCleanup(gitEnv, "cydo-claude-reap-first", "claude", "CYDO_CLAUDE_BIN",
		new ClaudeCodeAgent(), false, (runner, tasks, lifecycle) {
			auto task = &(*tasks)[1];
			auto original = cast(ClaudeCodeSession) runner.sessionForTask(1);
			auto originalEnding = __traits(getMember, original, "ending_").handler;
			auto originalExit = __traits(getMember, original, "exitHandler");
			void delegate() held;
			void releaseHeldLock()
			{
				if (held is null)
					return;
				auto release = held;
				held = null;
				release();
			}

			string[] callbacks;
			AgentSession delivered;
			Exception rejected;
			bool unexpectedWake;
			bool replacementDetached;
			auto executable = task.launch.executablePath;
			auto gate = new FixtureReleaseGate(executable ~ ".release");
			scope (exit) gate.dispose();
			auto hold = executable ~ ".hold";
			write(hold, "");
			auto holdName = hold.toStringz;
			auto originalFixture = new FixtureProcessCleanup(__traits(getMember, original, "process"), descendants: true);
			auto handshake = new FixtureExitHandshake("Claude reap-first ending, inherited stdout release and replacement exit", {
				gate.dispose();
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
				if (handshake.fired())
					return;
				assert(callbacks.length == 0);
				gate.release();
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
				assert(runner.killPlan(1, true).action == TaskSessionRunner.KillAction.none);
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
			task.processQueue.holdLockForTest(ProcessState.Alive).then((void delegate() release) {
				held = release;
				if (handshake.fired())
				{
					releaseHeldLock();
					return;
				}
				queueWake(false);
				__traits(getMember, original, "initialized_").then({
					original.sendMessage([ContentBlock("text", "exit after reaping")]).ignoreResult();
				}).ignoreResult();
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
IFS= read -r user || exit 2
touch "$0.started"
IFS= read -r ack < "$0.ack" || exit 3
exec 3< "$0.release" 4> "$ack"
(IFS= read -r release <&3 && test -z "$release" && printf x >&4) &
exit 0
SCRIPT");
}

@("Codex thread setup failure settles a queued wake without a replacement")
unittest
{
	import cydo.agent.session : startFailureReported;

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
			Exception rejection, startRejection;
			runner.startTask(1).except((Exception error) { startRejection = error; }).ignoreResult();
			runner.host_.appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {
				assert(tid == 1 && subject == "Agent startup failed" && body == failure);
				++diagnostics;
			};
			session.onEnding = (EndingCause cause, string reason) {
				assert(cause == EndingCause.startupFailed && reason == failure);
				runner.wakeSession(1, (AgentSession) {
					assert(false, "startup failure granted an earlier wake");
					return resolve();
				}).except((Exception error) { rejection = error; }).ignoreResult();
				ending(cause, reason);
			};
			socketManager.loop();
			assert(cast(SessionSubmissionCancelled) rejection);
			assert(cast(SessionSubmissionCancelled) startRejection);
			assert(startFailureReported(startRejection) && diagnostics == 1);
			assert(!cast(SessionStartSuperseded) rejection);
			assert(runner.sessionForTask(1) is null && task.sessionIncarnation == 1);
			assert(task.status == TaskStatus.pending && task.failureText == failure);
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
			assert(cast(SessionStartSuperseded) rejection);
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
			runner.requestDead(1, mode: EndMode.cancelTurn).ignoreResult();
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
			(*tasks)[1].observeTurn();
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
			task.observeTurn();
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
					(*tasks)[1].observeTurn();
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

version (unittest) private TaskSessionRunner yieldGateTestRunner(
	TaskTable* tasks, GitMetadataLaunchFixture fixture)
{
	auto catalog = gitMetadataTaskCatalog(fixture,
		"task_types:\n"
		~ "  reporter: {output_type: [report]}\n"
		~ "  committer: {output_type: [commit]}\n"
		~ "  worker: {output_type: [worktree]}\n"
		~ "  reader: {read_only: true}\n"
		~ "  writer: {}\n");
	return gitMetadataTestRunner(tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), fixture.linkedCheckout, fixture.linkedCheckout);
}

version (unittest) private Nullable!GateFinding checkTestOutputGate(TaskSessionRunner runner, int tid)
{
	auto input = runner.yieldProbeInput(tid);
	return evaluateOutputGate(input, makeYieldProbeJob(input)());
}

version (unittest) private Nullable!GateFinding checkTestYieldGates(TaskSessionRunner runner, int tid)
{
	auto input = runner.yieldProbeInput(tid);
	return checkYieldGates(input, makeYieldProbeJob(input)());
}

@("Report output gate names the missing report and passes when it exists")
unittest
{
	import std.file : mkdirRecurse, write;
	import std.path : dirName;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-report-output-gate",
		(GitMetadataLaunchFixture fixture) {
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.primaryRepo);
			tasks[1].taskType = "reporter";
			auto runner = yieldGateTestRunner(&tasks, fixture);
			auto path = runner.host_.outputPath(&tasks[1]);

			auto missing = checkTestOutputGate(runner, 1);
			assert(!missing.isNull && missing.get.gate == outputsGate
				&& missing.get.message.vars["missing_outputs"] == "Missing declared outputs: report (expected at " ~ path ~ ")",
				"A missing report must name its expected path");

			mkdirRecurse(path.dirName);
			write(path, "Report contents\n");
			assert(checkTestOutputGate(runner, 1).isNull, "An existing report satisfies the output gate");
		});
}

@("Missing output skips a branch probe that would fail")
unittest
{
	import std.exception : assertThrown;

	auto fixture = TestDir("yt");
	auto input = YieldProbeInput(worktreeTid: 1, hasWorktree: true,
		outputs: [OutputType.report], worktreePath: buildPath(fixture.path, "absent"));
	auto job = makeYieldProbeJob(input);
	assert(checkYieldGates(input, job()).get.message.vars["missing_outputs"] == "Missing declared outputs: report (expected at )");
	input.nagged.mark(outputsGate);
	assertThrown!Exception(makeYieldProbeJob(input)());
}

@("End discards a pending Git result after task or session invalidation")
unittest
{
	enum Change { end, resume, userTurn, kill, archive, removal }
	foreach (change; [Change.end, Change.resume, Change.userTurn, Change.kill, Change.archive, Change.removal])
	{
		auto task = TaskData(1, "local", "");
		task.firstSubmissionAccepted = true;
		task.status = TaskStatus.alive;
		task.naggedYieldGates.mark(outputsGate);
		// End gates run for a task with a live session, which holds a launch.
		task.installLaunch(testLaunch().launch);
		bool removed;
		auto pending = new Promise!YieldGitProbes;
		auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int tid) => removed ? null : &task,
			runYieldProbe: (YieldProbeInput input, YieldGitProbes delegate() job) => pending,
		));
		runner.sharedTmpBaselines_[1] = Rebindable!(immutable(SharedTmpBaseline)).init;
		runner.startEndGates(&task);
		assert(1 in runner.endScans_);
		final switch (change)
		{
		case Change.end:
			runner.endScans_.remove(1);
			break;
		case Change.resume:
			++task.sessionIncarnation;
			break;
		case Change.userTurn:
			task.observeTurn();
			break;
		case Change.kill:
			task.sessionKilled = true;
			break;
		case Change.archive:
			task.archived = true;
			break;
		case Change.removal:
			removed = true;
			break;
		}
		pending.reject(new Exception("stale Git failure"));
		drainNextTicks();
		assert(1 !in runner.endScans_ && task.failureText.length == 0);
	}
}

version (unittest) private final class GateWalk
{
	TaskData task;
	string[] log;
	GateFinding[] retries;
	TaskSessionRunner runner;

	this()
	{
		task = TaskData(1, "local", "");
		runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int tid) => &task,
			markYieldGateNagged: (int tid, string gate) {
				log ~= "mark " ~ gate;
				task.naggedYieldGates.mark(gate);
			},
			requestYieldGateRetry: (int tid, GateFinding finding) {
				log ~= "retry " ~ finding.gate;
				retries ~= finding;
			},
		));
	}

	EndGate gate(string name, string[] ids, Promise!(Nullable!GateFinding) result,
		bool alwaysRuns = false)
	{
		return EndGate(ids, (GateContext context) {
			assert(context.tid == 1);
			log ~= "evaluate " ~ name;
			return result;
		}, name ~ " failed", alwaysRuns);
	}

	void run(EndGate[] gates)
	{
		runner.runYieldGates(gates, GateContext(1),
			(void delegate() ready) { ready(); },
			() { log ~= "finish"; },
			() { log ~= "pass"; },
			(Exception e, string subject) { log ~= "fail " ~ subject ~ ": " ~ e.msg; });
	}

	static Promise!(Nullable!GateFinding) passing()
	{
		return resolve(Nullable!GateFinding.init);
	}

	static Promise!(Nullable!GateFinding) finding(string gate)
	{
		return resolve(Nullable!GateFinding(GateFinding(gate)));
	}
}

@("End gates run one at a time in list order before passing")
unittest
{
	auto walk = new GateWalk;
	auto first = new Promise!(Nullable!GateFinding);
	walk.run([walk.gate("b", ["b"], first), walk.gate("a", ["a"], GateWalk.passing),
		walk.gate("c", ["c"], GateWalk.passing)]);
	drainNextTicks();
	assert(walk.log == ["evaluate b"], "a later gate waits for the pending one");
	first.fulfill(Nullable!GateFinding.init);
	drainNextTicks();
	assert(walk.log == ["evaluate b", "evaluate a", "evaluate c", "finish", "pass"]);
}

@("An end gate is skipped only when all its IDs were nagged")
unittest
{
	auto walk = new GateWalk;
	walk.task.naggedYieldGates.mark("a");
	walk.task.naggedYieldGates.mark("b1");
	walk.task.naggedYieldGates.mark("b2");
	walk.run([
		walk.gate("a", ["a"], GateWalk.finding("a")),
		walk.gate("b", ["b1", "b2"], GateWalk.finding("b1")),
		walk.gate("partly", ["a", "c"], GateWalk.passing),
		walk.gate("d", ["d"], GateWalk.passing),
	]);
	drainNextTicks();
	assert(walk.log == ["evaluate partly", "evaluate d", "finish", "pass"]);
}

@("An always-running end gate is evaluated when nagged but does not ask again")
unittest
{
	auto walk = new GateWalk;
	walk.task.naggedYieldGates.mark("a");
	auto result = new Promise!(Nullable!GateFinding);
	walk.run([walk.gate("a", ["a"], result, true), walk.gate("b", ["b"], GateWalk.passing)]);
	drainNextTicks();
	assert(walk.log == ["evaluate a"], "completion stays asynchronous");
	result.fulfill(Nullable!GateFinding(GateFinding("a")));
	drainNextTicks();
	assert(walk.log == ["evaluate a", "evaluate b", "finish", "pass"]);
	assert(walk.retries.length == 0);
}

@("The first end gate finding that was not nagged stops the walk")
unittest
{
	auto walk = new GateWalk;
	walk.run([walk.gate("a", ["a"], GateWalk.passing), walk.gate("b", ["b"], GateWalk.finding("b")),
		walk.gate("c", ["c"], GateWalk.finding("c"))]);
	drainNextTicks();
	assert(walk.log == ["evaluate a", "evaluate b", "finish", "mark b", "retry b"]);
	assert(walk.retries == [GateFinding("b")]);
}

@("A failing end gate reports its subject and stops the walk")
unittest
{
	foreach (failing; [0, 1])
		foreach (synchronous; [true, false])
		{
			auto walk = new GateWalk;
			EndGate[] gates;
			foreach (i, name; ["a", "b", "c"])
			{
				auto gate = walk.gate(name, [name], GateWalk.passing);
				if (i == failing)
				{
					auto evaluate = (string name) => (GateContext context) {
						walk.log ~= "evaluate " ~ name;
						auto error = new Exception("broken");
						if (synchronous)
							throw error;
						return reject!(Nullable!GateFinding)(error);
					};
					gate.evaluate = evaluate(name);
				}
				gates ~= gate;
			}
			walk.run(gates);
			drainNextTicks();
			assert(walk.log == (failing == 0
				? ["evaluate a", "finish", "fail a failed: broken"]
				: ["evaluate a", "evaluate b", "finish", "fail b failed: broken"]), walk.log.to!string);
		}
}

@("Commit output gate requires a clean checkout with a commit beyond the fork base")
unittest
{
	import std.algorithm : canFind;
	import std.file : write;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-commit-output-gate",
		(GitMetadataLaunchFixture fixture) {
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.primaryRepo);
			tasks[2] = TaskData(2, "local", fixture.primaryRepo);
			tasks[2].parentTid = 1;
			tasks[2].taskType = "committer";
			tasks[2].worktreeTid = 2;
			auto runner = yieldGateTestRunner(&tasks, fixture);
			auto base = checkedTestGit(["-C", fixture.primaryRepo, "rev-parse", "HEAD"]).strip;

			auto unchanged = checkTestOutputGate(runner, 2);
			assert(!unchanged.isNull && unchanged.get.gate == outputsGate
				&& unchanged.get.message.vars["missing_outputs"].canFind("no commits in this worktree")
				&& unchanged.get.message.vars["missing_outputs"].canFind("at " ~ base[0 .. 8] ~ " —"),
				"A clean checkout at the fork base must report the base SHA8");

			write(buildPath(fixture.linkedCheckout, "change.txt"), "Task output\n");
			auto dirty = checkTestOutputGate(runner, 2);
			assert(!dirty.isNull && dirty.get.gate == outputsGate
				&& dirty.get.message.vars["missing_outputs"].canFind("worktree has uncommitted changes")
				&& dirty.get.message.vars["missing_outputs"].canFind("git status:\n?? change.txt"),
				"A dirty checkout must report its Git porcelain status");

			checkedTestGit(["-C", fixture.linkedCheckout, "add", "change.txt"]);
			checkedTestGit(["-C", fixture.linkedCheckout, "commit", "-qm", "Task output"]);
			assert(checkTestOutputGate(runner, 2).isNull, "A clean checkout with a new commit satisfies the gate");
		});
}

@("Worktree output gate accepts uncommitted changes at the fork base")
unittest
{
	import std.algorithm : canFind;
	import std.file : write;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-worktree-output-gate",
		(GitMetadataLaunchFixture fixture) {
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.primaryRepo);
			tasks[1].taskType = "worker";
			tasks[1].worktreeTid = 1;
			auto runner = yieldGateTestRunner(&tasks, fixture);

			auto unchanged = checkTestOutputGate(runner, 1);
			assert(!unchanged.isNull && unchanged.get.gate == outputsGate
				&& unchanged.get.message.vars["missing_outputs"].canFind("worktree (no changes"));

			write(buildPath(fixture.linkedCheckout, "change.txt"), "Uncommitted task output\n");
			assert(checkTestOutputGate(runner, 1).isNull, "Uncommitted changes satisfy the worktree output gate");
		});
}

@("Commit output gate skips a parent sharing the task checkout")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-grandparent-fork-base",
		(GitMetadataLaunchFixture fixture) {
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.primaryRepo);
			tasks[1].worktreeTid = 1;
			tasks[2] = TaskData(2, "local", fixture.primaryRepo);
			tasks[2].parentTid = 1;
			tasks[2].worktreeTid = 2;
			tasks[3] = TaskData(3, "local", fixture.primaryRepo);
			tasks[3].parentTid = 2;
			tasks[3].taskType = "committer";
			tasks[3].worktreeTid = 2;
			auto runner = yieldGateTestRunner(&tasks, fixture);
			auto grandparentCheckout = buildPath(fixture.workspaceRoot, "grandparent");
			checkedTestGit(["-C", fixture.primaryRepo, "worktree", "add", "--detach", grandparentCheckout]);
			checkedTestGit(["-C", grandparentCheckout, "commit", "--allow-empty", "-qm", "Grandparent output"]);
			auto base = checkedTestGit(["-C", grandparentCheckout, "rev-parse", "HEAD"]).strip;
			checkedTestGit(["-C", fixture.linkedCheckout, "reset", "--hard", base]);
			runner.host_.worktreePath = (const TaskData* task) =>
				task.worktreeTid == 1 ? grandparentCheckout : fixture.linkedCheckout;

			import std.algorithm : canFind;
			auto unchanged = checkTestOutputGate(runner, 3);
			assert(!unchanged.isNull && unchanged.get.message.vars["missing_outputs"].canFind("at " ~ base[0 .. 8] ~ " —"),
				"Commits already in the grandparent checkout do not satisfy the gate");

			checkedTestGit(["-C", fixture.linkedCheckout, "commit", "--allow-empty", "-qm", "Task output"]);
			assert(checkTestOutputGate(runner, 3).isNull,
				"A commit beyond the grandparent checkout satisfies the gate even if the parent shares it");
		});
}

@("Worktree branch gate exempts read-only and worktree-less tasks")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-worktree-branch-exemptions",
		(GitMetadataLaunchFixture fixture) {
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.primaryRepo);
			tasks[1].releaseLaunch();
		tasks[1].taskType = "writer";
			tasks[1].worktreeTid = 1;
			auto runner = yieldGateTestRunner(&tasks, fixture);
			checkedTestGit(["-C", fixture.primaryRepo, "branch", "cydo/1"]);

			auto offBranch = checkTestYieldGates(runner, 1);
			assert(!offBranch.isNull && offBranch.get.gate == worktreeBranchGate,
				"A writable task on this detached checkout must get a branch finding");

			tasks[1].taskType = "reader";
			assert(checkTestYieldGates(runner, 1).isNull, "Read-only tasks are exempt");

			tasks[1].releaseLaunch();
		tasks[1].taskType = "writer";
			tasks[1].worktreeTid = 0;
			runner.host_.worktreePath = (const TaskData*) {
				assert(0, "A worktree-less task has no checkout to inspect");
			};
			assert(checkTestYieldGates(runner, 1).isNull, "Worktree-less tasks are exempt");
		});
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
			(*tasks)[1].observeTurn();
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
				task.observeTurn();
				task.compactionReminder.compacted();
				if (!replacementWorks)
					task.compactionReminder.submitted("reminder", new TurnClaim);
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
				assert(!task.turns.busy && task.compactionReminder.sendable);
				assert(task.killPromise is null);

				drainNextTicks();
				assert(agent.session !is retiring && runner.sessionForTask(1) is agent.session);
				assert(!task.turns.busy && task.compactionReminder.sendable);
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
			TaskTable tasks;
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
			foreach (path; [
				buildPath(fixture.commonGitDir, "config"),
				buildPath(fixture.commonGitDir, "hooks"),
				buildPath(fixture.linkedCheckout, ".git"),
				buildPath(fixture.linkedGitDir, "commondir"),
			])
				assert(writablePaths.exact(path).get.effectiveMode == PathMode.ro, path);
			foreach (dir; [fixture.commonGitDir, fixture.linkedGitDir])
				assert(writablePaths.exact(buildPath(dir, "config.worktree")).isNull);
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

			TaskTable readonlyTasks;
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
			assert(readonlyPaths.exact(buildPath(managedCheckout, ".git")).get.effectiveMode == PathMode.ro);
			assert(readonlyPaths.exact(buildPath(managedGitDir.strip, "commondir"))
				.get.effectiveMode == PathMode.ro);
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
	import std.file : exists, isDir, readText, rename, write;

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-git-metadata-guards",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  writable:\n"
				~ "    model_class: large\n");
			const(SandboxPaths) prepare(string checkout, SandboxConfig workspaceSandbox)
			{
				TaskTable tasks;
				tasks[1] = TaskData(1, "local", checkout);
				tasks[1].taskType = "writable";
				tasks[1].agentName = "claude";
				auto typeDef = catalog.getTaskTypesForProject(checkout).byName("writable");
				auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
					workspaceSandbox, "", checkout);
				return runner.prepareTaskSessionLaunch(1, new LinkedWorktreeSandboxTestAgent(),
					typeDef).processLaunch.sandbox.paths;
			}

			auto config = buildPath(fixture.commonGitDir, "config");
			auto hooks = buildPath(fixture.commonGitDir, "hooks");
			auto workspaceSandbox = unrestrictedLaunchTestSandbox();
			assert(!exists(hooks));
			auto main = prepare(fixture.primaryRepo, workspaceSandbox);
			assert(isDir(hooks));
			assert(main.exact(buildPath(fixture.primaryRepo, ".git")).get.effectiveMode == PathMode.rw);
			assert(main.exact(config).get.effectiveMode == PathMode.ro);
			assert(main.exact(hooks).get.effectiveMode == PathMode.ro);
			assert(main.exact(buildPath(fixture.commonGitDir, "commondir")).isNull);

			auto configured = unrestrictedLaunchTestSandbox();
			configured.paths[fixture.commonGitDir] = PathMode.always_rw;
			configured.paths[config] = PathMode.always_rw;
			configured.paths[hooks] = PathMode.empty_dir;
			auto declared = prepare(fixture.linkedCheckout, configured);
			assert(declared.exact(fixture.commonGitDir).get.effectiveMode == PathMode.always_rw);
			assert(declared.exact(config).get.declaration.get.mode == PathMode.always_rw);
			assert(declared.exact(config).get.effectiveMode == PathMode.always_rw);
			assert(declared.exact(config).get.finalReadOnlyBy.isNull);
			assert(declared.exact(hooks).get.effectiveMode == PathMode.empty_dir);
			assert(declared.exact(buildPath(fixture.linkedGitDir, "commondir"))
				.get.effectiveMode == PathMode.ro);
			foreach (mode; [PathMode.rw, PathMode.dev])
			{
				configured.paths[config] = mode;
				auto capped = prepare(fixture.linkedCheckout, configured);
				assert(capped.exact(config).get.declaration.get.mode == mode);
				assert(capped.exact(config).get.effectiveMode == PathMode.ro);
			}
			configured.paths.remove(config);
			auto inherited = prepare(fixture.linkedCheckout, configured);
			assert(inherited.exact(fixture.commonGitDir).get.effectiveMode == PathMode.always_rw);
			assert(inherited.exact(config).get.effectiveMode == PathMode.ro);

			checkedTestGit(["-C", fixture.primaryRepo, "config", "extensions.worktreeConfig", "true"]);
			auto commonConfig = buildPath(fixture.commonGitDir, "config.worktree");
			auto linkedConfig = buildPath(fixture.linkedGitDir, "config.worktree");
			auto enabled = prepare(fixture.linkedCheckout, workspaceSandbox);
			foreach (path; [commonConfig, linkedConfig])
			{
				assert(readText(path) == "", path);
				assert(enabled.exact(path).get.effectiveMode == PathMode.ro, path);
			}
			auto contents = "[user]\n\tname = Worktree User\n";
			write(linkedConfig, contents);
			auto existing = prepare(fixture.linkedCheckout, workspaceSandbox);
			assert(readText(linkedConfig) == contents);
			assert(existing.exact(linkedConfig).get.effectiveMode == PathMode.ro);

			rename(config, config ~ ".saved");
			bool thrown;
			try
				prepare(fixture.linkedCheckout, workspaceSandbox);
			catch (Exception e)
			{
				thrown = true;
				assert(e.msg.canFind(config), e.msg);
			}
			assert(thrown, "launch preparation accepted missing Git config");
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
				TaskTable tasks;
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
				TaskTable tasks;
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
			assert(forward.exact(buildPath(fixture.commonGitDir, "config")).get.effectiveMode
				== PathMode.ro);

			SandboxPaths reverse;
			launchSandbox.grantGitMetadata(reverse, fixture.linkedCheckout,
				PathAccess.alwaysRw, reachability);
			launchSandbox.grantGitMetadata(reverse, fixture.primaryRepo, PathAccess.rw, worktree);
			launchSandbox.grantGitMetadata(reverse, fixture.linkedCheckout, PathAccess.ro, base);
			assert(reverse.exact(fixture.commonGitDir).get.effectiveMode
				== PathMode.always_rw);
			assert(reverse.exact(buildPath(fixture.commonGitDir, "config")).get.effectiveMode
				== PathMode.ro);

			SandboxConfig configured;
			configured.paths[fixture.commonGitDir] = PathMode.always_rw;
			AgentSandboxConfig agent;
			agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {};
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
				agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {};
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
			TaskTable tasks;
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
			scope (exit) tasks[1].releaseLaunch();
			assert(commandPrefixForTest(launch.processLaunch).canFind([
				"--ro-bind", physicalTaskRoot, physicalTaskRoot]));
			assert(commandPrefixForTest(launch.processLaunch).canFind([
				"--bind", physicalTaskDir, physicalTaskDir]));
			assert(!commandPrefixForTest(launch.processLaunch).canFind(logicalTaskRoot));
			assert(!commandPrefixForTest(launch.processLaunch).canFind(logicalTaskDir));
			foreach (entry; childEnvironmentForTest(launch.processLaunch))
				assert(entry.value != logicalTaskRoot && entry.value != logicalTaskDir, entry.name);
		});
}

@("Default task directories expose task files and Git metadata without mounting the data directory")
unittest
{
	assertDefaultTaskDirectoryLaunch(false);
}

@("A migrated tasks root mounts its target and recreates the data-directory symlink")
unittest
{
	assertDefaultTaskDirectoryLaunch(true);
}

version (unittest) private void assertDefaultTaskDirectoryLaunch(bool migrated)
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind, startsWith;
	import std.file : exists, mkdirRecurse, remove, symlink, write;
	import cydo.domain.task_types.definition : WorktreeMode, parsePromptTemplateText;
	import cydo.domain.tasks.model : defaultTaskDirTemplate, resolveTaskDir;
	import cydo.workflow.workspace.tree_turns : TreeTurns;
	import cydo.workflow.workspace.worktree : addWorktree;
	import cydo.workflow.workspace.worktree_allocator : WorktreeAllocator, WorktreeAllocatorHost;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-default-task-paths",
		(GitMetadataLaunchFixture fixture) {
			auto dataDir = buildPath(fixture.root, "data");
			auto tasksRoot = buildPath(dataDir, "tasks", "local");
			auto expectedTaskDir = buildPath(tasksRoot, "1");
			auto expectedWorktree = buildPath(expectedTaskDir, "worktree");
			auto physicalTasksRoot = buildPath(fixture.root, "vol", "tasks");
			auto legacyTasksRoot = buildPath(fixture.workspaceRoot, ".cydo", "tasks");
			if (migrated)
			{
				mkdirRecurse(physicalTasksRoot);
				mkdirRecurse(dirName(tasksRoot));
				mkdirRecurse(dirName(legacyTasksRoot));
				symlink(physicalTasksRoot, tasksRoot);
				symlink(physicalTasksRoot, legacyTasksRoot);
			}

			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n"
				~ "  writable:\n"
				~ "    model_class: large\n");
			auto typeDef = catalog.getTaskTypesForProject(fixture.primaryRepo).byName("writable");
			assert(typeDef !is null);
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.primaryRepo);
			tasks[1].taskType = "writable";
			tasks[1].agentName = "claude";

			auto template_ = parsePromptTemplateText(defaultTaskDirTemplate);
			auto allocator = new WorktreeAllocator(WorktreeAllocatorHost(
				findRootTid: (int tid) => tid,
				taskDirFor: (int tid, string workspace, string project) =>
					resolveTaskDir(tid, workspace, fixture.workspaceRoot, dataDir, project, project, template_),
			), new TreeTurns);
			auto plan = allocator.plan(0, 1, "local", fixture.primaryRepo, WorktreeMode.require);
			mkdirRecurse(plan.taskDir);
			addWorktree(plan.repoDir, plan.ownerTid, plan.path);
			tasks[1].worktreeTid = plan.ownerTid;
			assert(exists(buildPath(expectedWorktree, ".git")));
			auto worktreeGitDir = checkedTestGit(["-C", expectedWorktree, "rev-parse",
				"--path-format=absolute", "--git-dir"]).strip;
			assert(worktreeGitDir.startsWith(buildPath(fixture.commonGitDir, "worktrees") ~ "/"),
				worktreeGitDir);

			auto fakeBwrap = buildPath(fixture.root, "bwrap");
			write(fakeBwrap, "");
			auto workspaceSandbox = unrestrictedLaunchTestSandbox();
			workspaceSandbox.isolate_filesystem = SetInfo!bool(true);
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				workspaceSandbox, plan.path, plan.path, "", plan.taskDir,
				bwrapCandidates: Nullable!(string[])([fakeBwrap]));
			auto launch = runner.prepareTaskSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);
			scope (exit) tasks[1].releaseLaunch();

			auto paths = launch.processLaunch.sandbox.paths;
			assert(paths.exact(expectedTaskDir).get.requirement.get.access == PathAccess.rw);
			assert(paths.exact(tasksRoot).get.requirement.get.access == PathAccess.ro);
			assert(paths.exact(worktreeGitDir).get.requirement.get.access == PathAccess.rw);
			assert(paths.exact(dataDir).isNull);
			assert(paths.exact(buildPath(dataDir, "cydo.db")).isNull);
			assert(launch.sessionConfig.tasksDir == tasksRoot);

			if (migrated)
			{
				auto cmd = commandPrefixForTest(launch.processLaunch);
				auto physicalTaskDir = buildPath(physicalTasksRoot, "1");
				assert(cmd.canFind(["--ro-bind", physicalTasksRoot, physicalTasksRoot]));
				assert(cmd.canFind(["--bind", physicalTaskDir, physicalTaskDir]));
				assert(cmd.canFind(["--symlink", physicalTasksRoot, tasksRoot]));
				assert(paths.exact(fixture.workspaceRoot).get.effectiveMode == PathMode.ro);
				assert(!cmd.canFind(legacyTasksRoot));
				foreach (entry; childEnvironmentForTest(launch.processLaunch))
					assert(entry.value != legacyTasksRoot, entry.name);
			}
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

			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "managed";
			tasks[1].agentName = "claude";
			tasks[1].worktreeTid = 1;

			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), managedCheckout, fixture.linkedCheckout);
			auto launch = runner.prepareTaskSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);
			assert(launch.processLaunch.workDir == fixture.linkedCheckout);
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

		TaskTable tasks;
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

			TaskTable tasks;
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
				scope (exit) task.releaseLaunch();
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

			TaskTable tasks;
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

unittest // Shipped steward type exposes CreateWorktree and grants writable common Git metadata.
{
	import std.algorithm : canFind;
	import std.path : dirName;
	import cydo.domain.task_types.catalog : TaskTypeCatalog;
	import cydo.domain.task_types.definition : packagedTaskTypesPath;

	auto gitEnv = testGitEnvironment();

	withGitMetadataLaunchFixture(gitEnv, "cydo-task-runner-steward-create-worktree",
		(GitMetadataLaunchFixture fixture) {
			auto packagedPath = packagedTaskTypesPath();
			auto catalog = new TaskTypeCatalog(buildPath(fixture.root, "config"), dirName(packagedPath), packagedPath,
				(string name) => [name]);
			auto types = catalog.getTaskTypesForProject(fixture.linkedCheckout);
			auto typeDef = types.byName("steward");
			assert(typeDef !is null && typeDef.read_only);

			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "steward";
			tasks[1].agentName = "claude";

			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout);
			auto launch = runner.prepareTaskSessionLaunch(1,
				new LinkedWorktreeSandboxTestAgent(), typeDef);

			assert(launch.sessionConfig.includeTools.canFind("CreateWorktree"));
			auto paths = launch.processLaunch.sandbox.paths;
			assert(paths.exact(fixture.linkedGitDir).get.effectiveMode == PathMode.always_rw);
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

			TaskTable tasks;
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
			foreach (path; [
				buildPath(fixture.commonGitDir, "config"),
				buildPath(fixture.commonGitDir, "hooks"),
				buildPath(fixture.linkedCheckout, ".git"),
				buildPath(fixture.linkedGitDir, "commondir"),
			])
				assert(launch.processLaunch.sandbox.paths.exact(path).get.effectiveMode == PathMode.ro, path);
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

			TaskTable tasks;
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

			TaskTable tasks;
			tasks[1] = TaskData(1, "local", projectPath);
			tasks[1].taskType = "parent";
			tasks[1].agentName = "claude";
			assert(!probeProjectRepo(projectPath).isGitCheckout);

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

unittest
{
	import cydo.workflow.sessions.capabilities : taskCapabilities;

	auto task = TaskData(1, "local", "/tmp");
	auto claude = new ClaudeCodeAgent;
	auto codex = new CodexAgent;
	int snapshots, historyUpdates;
	TaskSessionRunner runner;
	runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		actionRefusals: (ref TaskData task) => runner.admitTask(task).refusals(
			(refusal, action, virtualTask) => refusal.reason, false),
		getTask: (int) => &task,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, codex),
		closeToolCalls: (int) {},
		shuttingDown: () => false,
		catalogChanged: (int) { snapshots++; },
		broadcastHistoryOperations: (int) { historyUpdates++; },
	));
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(task.tid)));
	runner.mapTestSession(task.tid, new YieldGateTestSession, claude);
	assert(snapshots == 1);
	assert(runner.taskAgent(task.tid) is claude);
	assertThrown!Exception(runner.launchAgent(task.tid));
	assert(taskCapabilities(task, runner.taskAgent(task.tid)).background_tool_call == ActionState.available);

	runner.removeSession(task.tid);
	assert(runner.taskAgent(task.tid) is codex);
	assert(taskCapabilities(task, codex).background_tool_call == ActionState.available);
	assert(snapshots == 2 && historyUpdates == 1);
}

@("Stopped tasks use the configured agent's image acceptance")
unittest
{
	auto task = TaskData(1, "local", "/tmp");
	Agent selected = new CodexAgent;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int) => &task,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, selected),
	));
	assert(runner.imageInputRefusal(task, null) == unsupportedImageInput);

	selected = new CopilotAgent;
	assert(runner.imageInputRefusal(task, null) is null);
}

@("A live session overrides the configured agent's image acceptance")
unittest
{
	auto task = TaskData(1, "local", "/tmp");
	auto agent = new ClaudeCodeAgent;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int) => &task,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
	));
	assert(runner.imageInputRefusal(task, null) is null);
	runner.sessions_[task.tid] = TaskSessionRunner.SessionBinding(new YieldGateTestSession, agent);
	assert(runner.imageInputRefusal(task, runner.sessionForTask(task.tid)) == unsupportedImageInput);
}

@("A stopped task projects the last image refusal for its configured agent and launch model")
unittest
{
	auto scratch = TestDir("tr");
	auto packaged = repositoryTestPath("defs/task-types.yaml");
	auto catalog = new TaskTypeCatalog(scratch.path, dirName(packaged), packaged, name => [name]);
	catalog.reloadGlobal();
	auto task = TaskData(1, "local", scratch.path);
	task.agentName = "copilot";
	task.overrides = TaskOverrides(model_class: Nullable!string("small"));
	auto agent = new CopilotAgent;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int) => &task,
		taskTypeCatalog: catalog,
		agentForTask: (int) => agent,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
	));
	enum reason = "The launch model refused the attached image";
	auto config = SessionConfig(agentName: "copilot", model: agent.resolveModelSpec("small").model);
	auto session = new YieldGateTestSession;
	runner.mapTestSession(task.tid, session, agent, sessionConfig: config);
	runner.recordImageRefusal(task.tid, ImageInputCapability.refusedForModel(reason, config.model));
	assert(runner.imageInputRefusal(task, runner.sessionForTask(task.tid)) == unsupportedImageInput);

	runner.unmapTestSession(task.tid);
	assert(runner.imageInputRefusal(task, null) == reason);
	task.overrides = TaskOverrides(model_class: Nullable!string("medium"));
	assert(runner.imageInputRefusal(task, null) is null);
	task.overrides = TaskOverrides(model_class: Nullable!string("small"));
	task.agentName = "other-copilot";
	assert(runner.imageInputRefusal(task, null) is null);
	task.agentName = "copilot";
	assert(runner.imageInputRefusal(task, null) == reason);
}

@("An accepting live answer clears the recorded image refusal")
unittest
{
	auto task = TaskData(1, "local", "/tmp");
	auto agent = new CopilotAgent;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int) => &task,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
	));
	runner.mapTestSession(task.tid, new YieldGateTestSession, agent);
	runner.recordImageRefusal(task.tid, ImageInputCapability.refused("Image refused"));
	assert(task.recordedImageRefusal.reason == "Image refused");

	runner.recordImageRefusal(task.tid, ImageInputCapability.accepts);
	assert(task.recordedImageRefusal.reason is null);
}

// Resumes the fixture's stopped task with a session that answers `liveAnswer`
// about images. `whileLive` runs before the session is ended.
version (unittest) private void resumeAndEndWithImageAnswer(MemoryExitFixture fixture,
	ImageInputCapability liveAnswer, void delegate() whileLive = null)
{
	fixture.agent.configureSession = (DeferredExitTestSession session) {
		session.imageCapability = liveAnswer;
	};
	// No consumer waits, so a clean exit finishes without the yield gates.
	fixture.runner.host_.hasLiveBatchOwner = (int) => false;
	fixture.runner.host_.broadcastHistoryOperations = (int) {};
	fixture.runner.resumeTask(1).ignoreResult();
	drainNextTicks();
	auto session = fixture.agent.sessions[$ - 1];
	assert(fixture.runner.sessionForTask(1) is session);
	assert(session.inputState == InputState.ready);
	if (whileLive !is null)
		whileLive();
	fixture.runner.endTask(1);
	drainNextTicks();
	session.exit(0);
	drainNextTicks();
	assert(fixture.runner.sessionForTask(1) is null);
}

@("Ending a session records its image refusal across a same-model resume")
unittest
{
	auto scratch = TestDir("image-refusal-resume");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, startSession: false);
	enum reason = "The launch model refuses images";

	foreach (_; 0 .. 2)
	{
		resumeAndEndWithImageAnswer(fixture, ImageInputCapability.refusedForModel(reason, fixture.runner.launchModelSpec(fixture.task).model));
		assert(fixture.runner.imageInputRefusal(*fixture.task, null) == reason);
	}
}

@("Ending a session that accepts images clears the recorded refusal")
unittest
{
	auto scratch = TestDir("image-refusal-vision");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, startSession: false);
	enum reason = "Image refused";

	// A send can be refused while the session otherwise answers that it accepts.
	resumeAndEndWithImageAnswer(fixture, ImageInputCapability.accepts, {
		fixture.runner.recordImageRefusal(1, ImageInputCapability.refused(reason));
		assert(fixture.task.recordedImageRefusal.reason == reason);
		assert(fixture.runner.imageInputRefusal(*fixture.task,
			fixture.runner.sessionForTask(1)) is null);
	});

	assert(fixture.task.recordedImageRefusal.reason is null);
	assert(fixture.runner.imageInputRefusal(*fixture.task, null) is null);
}

@("Ending a session before it answers about images preserves the recorded refusal")
unittest
{
	auto scratch = TestDir("image-refusal-unanswered");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, startSession: false);
	auto task = fixture.task;
	enum reason = "The launch model refuses images";
	const small = TaskOverrides(model_class: Nullable!string("small"));
	resumeAndEndWithImageAnswer(fixture,
		ImageInputCapability.refusedForModel(reason, fixture.runner.launchModelSpec(task).model));

	resumeAndEndWithImageAnswer(fixture, ImageInputCapability.init);
	assert(fixture.runner.imageInputRefusal(*task, null) == reason);

	// An unanswered session for another model does not take over the record.
	task.overrides = small;
	resumeAndEndWithImageAnswer(fixture, ImageInputCapability.init);
	assert(fixture.runner.imageInputRefusal(*task, null) is null);
	task.overrides = TaskOverrides.init;
	assert(fixture.runner.imageInputRefusal(*task, null) == reason);
}

@("A recorded image refusal is keyed by the ended session's agent and model")
unittest
{
	auto scratch = TestDir("image-refusal-binding");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, startSession: false);
	auto task = fixture.task;
	enum reason = "The launch model refuses images";
	const small = TaskOverrides(model_class: Nullable!string("small"));

	// The selection changes while the session that answered is still live.
	resumeAndEndWithImageAnswer(fixture,
		ImageInputCapability.refusedForModel(reason, fixture.runner.launchModelSpec(task).model),
		{ task.overrides = small; });
	assert(fixture.runner.imageInputRefusal(*task, null) is null);
	task.overrides = TaskOverrides.init;
	assert(fixture.runner.imageInputRefusal(*task, null) == reason);

	resumeAndEndWithImageAnswer(fixture,
		ImageInputCapability.refusedForModel(reason, fixture.runner.launchModelSpec(task).model),
		{ task.agentName = "other-claude"; });
	assert(fixture.runner.imageInputRefusal(*task, null) is null);
	task.agentName = "claude";
	assert(fixture.runner.imageInputRefusal(*task, null) == reason);
}

@("A native model change records the refusing model instead of the launch model")
unittest
{
	foreach (saveRefusingModel; [false, true])
	{
		auto scratch = TestDir("image-refusal-native-switch");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, startSession: false);
		auto task = fixture.task;
		const vision = fixture.runner.launchModelSpec(task).model;
		const textSelection = TaskOverrides(model_class: Nullable!string("small"));
		task.overrides = textSelection;
		const textModel = fixture.runner.launchModelSpec(task).model;
		task.overrides = TaskOverrides.init;
		assert(vision.length && textModel.length && vision != textModel);
		enum reason = "The running model refuses images";

		resumeAndEndWithImageAnswer(fixture, ImageInputCapability.accepts, {
			assert(fixture.runner.sessionBinding(1).sessionConfig.model == vision);
			fixture.agent.sessions[$ - 1].imageCapability =
				ImageInputCapability.refusedForModel(reason, textModel);
			if (saveRefusingModel)
				task.overrides = textSelection;
			assert(fixture.runner.imageInputRefusal(*task, fixture.runner.sessionForTask(1)) == reason);
		});

		assert(task.recordedImageRefusal.refusingModel.get == textModel);
		assert(fixture.runner.imageInputRefusal(*task, null) == (saveRefusingModel ? reason : null));
	}
}

@("Resuming with another model replaces or clears the recorded image refusal")
unittest
{
	auto scratch = TestDir("image-refusal-new-model");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, startSession: false);
	auto task = fixture.task;
	const small = TaskOverrides(model_class: Nullable!string("small"));
	resumeAndEndWithImageAnswer(fixture,
		ImageInputCapability.refusedForModel("Large model refuses images", fixture.runner.launchModelSpec(task).model));

	task.overrides = small;
	assert(fixture.runner.imageInputRefusal(*task, null) is null);
	resumeAndEndWithImageAnswer(fixture,
		ImageInputCapability.refusedForModel("Small model refuses images", fixture.runner.launchModelSpec(task).model));
	assert(fixture.runner.imageInputRefusal(*task, null) == "Small model refuses images");

	resumeAndEndWithImageAnswer(fixture, ImageInputCapability.accepts);
	assert(fixture.runner.imageInputRefusal(*task, null) is null);
	task.overrides = TaskOverrides.init;
	assert(fixture.runner.imageInputRefusal(*task, null) is null);
}

@("A session that has not answered about images leaves the recorded refusal showing")
unittest
{
	auto scratch = TestDir("start-after-image-refusal");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, startSession: false);
	auto task = fixture.task;
	auto runner = fixture.runner;
	auto model = runner.launchModelSpec(task).model;
	task.recordedImageRefusal = typeof(task.recordedImageRefusal)("Image refused", task.agentName, Nullable!string(model));
	fixture.agent.configureSession = (DeferredExitTestSession session) {
		session.imageCapability = ImageInputCapability.init;
	};

	runner.startTask(task.tid).ignoreResult();
	drainNextTicks();
	auto session = fixture.agent.sessions[$ - 1];
	assert(runner.sessionForTask(task.tid) is session);
	assert(runner.imageInputRefusal(*task, session) == "Image refused");

	// The fallback applies only to the agent and model that were refused.
	task.overrides = TaskOverrides(model_class: Nullable!string("small"));
	assert(runner.imageInputRefusal(*task, session) is null);
	task.overrides = TaskOverrides.init;
	task.agentName = "other-claude";
	assert(runner.imageInputRefusal(*task, session) is null);
	task.agentName = "claude";

	session.imageCapability = ImageInputCapability.accepts;
	assert(runner.imageInputRefusal(*task, session) is null);
	session.imageCapability = ImageInputCapability.refused("Live refusal");
	assert(runner.imageInputRefusal(*task, session) == "Live refusal");
}

@("A live session that has not answered about images falls back to the agent's refusal")
unittest
{
	auto task = TaskData(1, "local", "/tmp");
	auto agent = new CodexAgent;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int) => &task,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
	));
	auto session = new DeferredExitTestSession;
	session.imageCapability = ImageInputCapability.init;
	runner.mapTestSession(task.tid, session, agent);
	assert(runner.imageInputRefusal(task, session) == unsupportedImageInput);
}

@("A virtual task uses the attached route's image acceptance")
unittest
{
	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/tmp");
	tasks[2] = TaskData(2, "local", "/tmp");
	auto child = &tasks[2];
	child.parentTid = 1;
	child.resource = TaskResource(TaskResourceKind.claude_subagent, "child");
	auto agent = new ClaudeCodeAgent;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid in tasks,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		agentForTask: (int) => agent,
	));
	assert(runner.imageInputRefusal(*child, null) is null);
	runner.resourceSessions_[1] = [2: cast(AgentSession) new YieldGateTestSession];
	assert(runner.imageInputRefusal(*child, null) == unsupportedImageInput);
}

@("A virtual task whose route has not answered about images falls back to the agent's refusal")
unittest
{
	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/tmp");
	tasks[2] = TaskData(2, "local", "/tmp");
	auto child = &tasks[2];
	child.parentTid = 1;
	child.resource = TaskResource(TaskResourceKind.copilot_subagent, "child");
	auto agent = new CopilotAgent;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid in tasks,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		agentForTask: (int) => agent,
	));
	auto route = new DeferredExitTestSession;
	route.imageCapability = ImageInputCapability.init;
	runner.resourceSessions_[1] = [2: cast(AgentSession) route];
	assert(runner.imageInputRefusal(*child, null) == unsupportedImageInput);
}

version (unittest) class YieldGateTestSession : AgentSession
{
	Promise!ModelSpec setModel(ModelChange change) { assert(false, "Live model changes are unsupported"); }

	private void delegate(TranslatedEvent) onOutput_;
	void outputCallback(TranslatedEvent event) { onOutput_(event); }
	void delegate(int) exitCallback;
	int stdinCloses;
	int submissions;
	BackgroundWork[] runningBackgroundWork;

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content,
		string correlationId = null, bool isContextBootstrap = false,
		string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		++submissions;
		return resolve(AgentSubmissionReceipt.localEnqueued);
	}
	void invalidatePendingSubmittedMessages() {}
	@property ImageInputCapability imageInputCapability() { return ImageInputCapability.refused(unsupportedImageInput); }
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
	@property bool frozen() const { return false; }
	@property void onHeldReaped(void delegate() callback) {}
	@property void onReaped(void delegate() callback) {}
	@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }
	void beginEnding(EndingCause cause)
	{
		if (ending_.begin(cause))
			ending_.notify("test ending");
	}
	@property bool stdinClosed() const { return stdinCloses != 0; }
	@property bool canKill() const { return true; }
	@property string pauseUnavailable() const { return "Agent scope unavailable"; }
	void setFrozen(bool frozen) { assert(0, "Test session has no freezer"); }

	void signalScopeKill() {}
	@property string killScope() const { return "test process"; }
	@property void onNativeSessionStarted(void delegate(string) callback) {}
	mixin ResourceSessionCallbacks;

	@property void onOutput(void delegate(TranslatedEvent) callback) { onOutput_ = callback; }
	@property bool startupSettled() { return true; }
	@property string startupFailure() { return null; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	Nullable!MemoryKill memoryKillAtExit;
	@property void onNativeSessionPersisted(void delegate(string) callback) {}
	@property Nullable!MemoryKill memoryKill() { return memoryKillAtExit; }
	@property Nullable!ExecFailure execFailure() { return Nullable!ExecFailure.init; }
	void delegate(string) stderr;
	@property void onStderr(void delegate(string) callback) { stderr = callback; }
	@property void onExit(void delegate(int) callback) { exitCallback = callback; }
	@property void onToolCallsAbandoned(void delegate() dg) {}
	@property bool toolCallsSurviveStdinClose() { return false; }
	@property bool alive() { return true; }
	@property bool inputClosed() { return stdinClosed; }
	@property InputState inputState() { return inputClosed ? InputState.busy : InputState.ready; }
	@property InputState publishedInputState() { return inputState; }
	@property bool modelChangeReady() { return !inputClosed; }
	@property void onModelChangeReady(void delegate() callback) {}

	@property void onPublishedStateChanged(void delegate() callback) {}
	bool observesBackgroundWork = true;
	@property bool backgroundWorkObservable() { return observesBackgroundWork; }
	bool waitsForCydoCalls = true;
	@property bool toolCallWaitUnbounded() { return waitsForCydoCalls; }
	@property const(BackgroundWork)[] backgroundWork() { assert(backgroundWorkObservable); return runningBackgroundWork; }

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

version (unittest) package(cydo) final class SynchronousCloseTestAgent : ClaudeCodeAgent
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
	static class FreezerSession : YieldGateTestSession
	{
		private bool frozen_;
		private void delegate() heldReaped;
		override @property bool frozen() const { return frozen_; }
		override @property void onHeldReaped(void delegate() callback) { heldReaped = callback; }

		void bypassHold(TranslatedEvent event) { super.outputCallback(event); }
		private TranslatedEvent[] heldOutput;
		private Nullable!int heldExit;
		private Nullable!EndingCause heldEnding;

		override @property bool canKill() const { return heldExit.isNull; }
		override @property bool inputClosed() { return !heldExit.isNull || super.inputClosed; }
		override @property string pauseUnavailable() const { return null; }

		override void setFrozen(bool value)
		{
			assert(frozen != value);
			frozen_ = value;
			if (value)
				return;
			onNextTick(socketManager, &deliverHeld);
		}

		private void deliverHeld()
		{
			foreach (event; heldOutput)
				super.outputCallback(event);
			heldOutput = null;
			if (!heldEnding.isNull)
			{
				auto cause = heldEnding.get;
				heldEnding.nullify();
				beginEnding(cause);
			}
			if (!heldExit.isNull)
			{
				auto code = heldExit.get;
				heldExit.nullify();
				exit(code);
			}
		}

		override void outputCallback(TranslatedEvent event)
		{
			if (frozen)
				heldOutput ~= event;
			else
				super.outputCallback(event);
		}

		override void beginEnding(EndingCause cause)
		{
			if (frozen && (cause == EndingCause.exited || cause == EndingCause.lost))
			{
				if (heldEnding.isNull)
					heldEnding = cause;
			}
			else
				super.beginEnding(cause);
		}

		override void exit(int code)
		{
			if (frozen)
			{
				assert(heldExit.isNull);
				heldExit = code;
				if (heldReaped)
					heldReaped();
			}
			else
				super.exit(code);
		}

		override void end(EndMode mode)
		{
			const reaped = !heldExit.isNull;
			if (frozen)
				setFrozen(false);
			if (!reaped)
				super.end(mode);
		}

		override bool kill()
		{
			const killed = canKill;
			if (frozen)
				setFrozen(false);
			return killed;
		}
	}

	YieldGateTestSession session;
	bool useFreezer;

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config = SessionConfig.init)
	{
		import std.file : write;
		write(buildPath(launch.sandbox.sharedTmpPath, "agent-first-write"), "agent");
		session = useFreezer ? new FreezerSession : new YieldGateTestSession;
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
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			auto task = &tasks[1];
			task.taskType = "runner";
			task.agentName = "claude";
			task.status = TaskStatus.alive;
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), fixture.linkedCheckout, fixture.linkedCheckout);
			scope (exit) task.releaseLaunch();
			auto agent = new YieldGateTestAgent;
			int mailboxPumps, completions;
			with (runner.host_)
			{
				agentForTask = (int tid) => agent;
				taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);

				touchAndPersistLastActive = (int tid) {};
				persistResultText = (int tid, string result) {};
				shuttingDown = () => false;
				broadcastTask = (int tid, TranslatedEvent event) {};
				startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
				startJsonlWatch = (int tid) {};
				broadcastHistoryOperations = (int tid) {};
				failPendingPermissionPromptOnExit = (int tid) {};
				catalogChanged = (int tid) {};
				hasLiveBatchOwner = (int tid) => true;
				pump = (int tid) {
					++mailboxPumps;
					return false;
				};
				onTaskTurnCompletedAlive = (int tid) { ++completions; };
			}

			task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1)));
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
			assert(task.hadTurnResult && task.turns.failed && task.resultText == "failed");
			TaskStatus exitStatus;
			runner.applyStoppedTaskStatus(1, task, 0, null,
				(int, TaskStatus[], TaskStatus target, TaskNotificationChange) {
					exitStatus = target;
				});
			assert(exitStatus == TaskStatus.failed);
			drainNextTicks();
			assert(agent.session.stdinCloses == 1);
		});
}

version (unittest) private final class EndDialogTestSession : YieldGateTestSession, AgentDialogSession
{
	int cancellations;
	@property void onDialogRequested(void delegate(AgentDialog) handler) {}
	@property void onDialogSettled(void delegate(string) handler) {}
	@property void onDialogRejected(void delegate(string, string)) {}
	void respondDialog(string id, AgentDialogOutcome outcome) { assert(0); }
	void expireDialog(string id) { assert(0); }
	void cancelDialogsForEnd() { ++cancellations; }
}

version (unittest) private final class EndDialogTestAgent : ClaudeCodeAgent
{
	EndDialogTestSession session;

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config = SessionConfig.init)
	{
		session = new EndDialogTestSession;
		return session;
	}
}

version (unittest) private final class DailyDiskRunnerFixture
{
	import core.time : Duration, minutes;
	import std.datetime : DateTime, SysTime, UTC;

	TestDir scratch;
	TaskTable tasks;
	TaskData* task;
	TaskSessionRunner runner;
	YieldGateTestSession session;
	int scans;
	string[string][] sent;
	long usage = 120;

	SysTime now, deadline, nextAlarm;
	void delegate() alarm;

	this(string taskType = "worker")
	{
		enum tid = 1;
		scratch = TestDir("daily-disk-cleanup");
		auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path);
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types: {worker: {disk_cleanup: {on_exit: false, daily: '08:00', threshold_bytes: 100}}, "
			~ "high: {disk_cleanup: {daily: '08:00', threshold_bytes: 200}}}\n");
		catalog.reloadGlobal();
		tasks[tid] = TaskData(tid, "local", "");
		task = &tasks[tid];
		task.taskType = taskType;
		task.agentName = "claude";
		task.firstSubmissionAccepted = true;
		task.status = TaskStatus.alive;
		runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", scratch.path);
		auto agent = new YieldGateTestAgent;
		configureControllableSessionHost(runner.host_, agent);
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
		session = new YieldGateTestSession;
		runner.mapTestSession(tid, session, agent);
		runner.sharedTmpBaselines_[tid] = Rebindable!(immutable(SharedTmpBaseline)).init;
		with (runner.host_)
		{
			inspectionSharedTmpPath = resolveSharedTmpPath;
			ResolvedSandbox sandbox;
			sandbox.sharedTmpPath = inspectionSharedTmpPath(tid);
			auto launch = testLaunch(sandbox: sandbox).launch;
			task.installLaunch(launch);
			runner.sharedTmpRuns_.start(launch.sandbox.sharedTmpPath, tid, (int) => 0);
			isSingletonTask = (const TaskData*) => false;
			pump = (int tid) => false;
			hasLiveBatchOwner = (int tid) => false;
			onTaskTurnCompletedAlive = (int tid) {};
			sendPendingChildAnswerReminder = (int tid, AgentSession owner) => false;
			evaluateDiskUsage = (int tid, immutable(SharedTmpBaseline) baseline) {
				assert(tid == task.tid);
				++scans;
				DiskEvaluation evaluation;
				evaluation.usage.taskBytes = usage;
				evaluation.usage.totalBytes = usage;
				return resolve(evaluation);
			};
			sendScheduledDiskCleanup = (int tid, AgentSession owner, string[string] vars) {
				assert(tid == task.tid && owner is session);
				sent ~= vars;
				return resolve(SubmissionOutcome());
			};
		}
		now = SysTime(DateTime(2026, 1, 2, 7, 59, 0), UTC());
		deadline = now + 1.minutes;
		runner.dailyDiskCleanup_ = new DailyDiskCleanup(DailyDiskCleanupClock(
			() => now, (Duration delay, void delegate() callback) {
				assert(alarm is null);
				nextAlarm = now + delay;
				alarm = callback;
				return () { alarm = null; };
			}), null);
		runner.refreshDailyDiskCleanup();
		assert(alarm !is null && nextAlarm == deadline);
	}

	void fireAlarm()
	{
		auto fire = alarm;
		alarm = null;
		fire();
		drainNextTicks();
	}

	void due()
	{
		now = nextAlarm;
		fireAlarm();
	}

	void finishTurn()
	{
		task.recordTurnResult(TurnResult.init);
		runner.resettleIdle(task.tid);
		drainNextTicks();
	}
}

@("Daily disk cleanup scans an idle task above threshold without using its exit nag")
unittest
{
	auto f = new DailyDiskRunnerFixture;
	scope (exit) destroy(f);
	auto nagged = f.task.naggedYieldGates;
	f.due();
	assert(f.scans == 1 && f.sent.length == 1);
	assert(f.sent[0]["trigger"] == "scheduled" && f.sent[0]["total_bytes"] == "120");
	assert(f.task.naggedYieldGates == nagged);

	f.task.naggedYieldGates.mark(diskCleanupGate);
	nagged = f.task.naggedYieldGates;
	f.due();
	assert(f.scans == 2 && f.sent.length == 2);
	assert(f.task.naggedYieldGates == nagged);
}

@("Daily disk cleanup uses the threshold of each task type")
unittest
{
	foreach (type; ["worker", "high"])
	{
		auto f = new DailyDiskRunnerFixture(type);
		scope (exit) destroy(f);
		f.due();
		assert(f.scans == 1 && f.sent.length == (type == "worker" ? 1 : 0));
	}
}

@("Schedule replacement or clearing at an elapsed deadline preserves the due check")
unittest
{
	import core.time : minutes;
	import std.file : write;

	enum Reload { atDeadline, afterDeadline, afterDispatch }
	foreach (busy; [false, true])
	foreach (reload; [Reload.atDeadline, Reload.afterDeadline, Reload.afterDispatch])
	foreach (replacement; ["", "09:00"])
	{
		auto f = new DailyDiskRunnerFixture;
		scope (exit) destroy(f);

		if (busy)
			f.task.acceptTurn(f.runner.claimTurn(1, TurnPurpose.userWork));
		// Reload can run on either side of the elapsed timer's callback.
		f.now = reload == Reload.atDeadline ? f.deadline : f.deadline + 5.minutes;
		if (reload == Reload.afterDispatch)
		{
			f.fireAlarm();
			assert(f.scans == 1);
		}
		auto catalog = f.runner.host_.taskTypeCatalog;
		write(buildPath(f.scratch.path, "defs", "task-types.yaml"),
			"task_types: {worker: {disk_cleanup: {on_exit: false, daily: '"
			~ replacement ~ "', threshold_bytes: 100}}}\n");
		catalog.reloadGlobal();
		f.runner.refreshDailyDiskCleanup();
		drainNextTicks();
		assert(f.scans == 1 && f.sent.length == 1);

		if (busy)
			f.finishTurn();
		assert(f.scans == 1 && f.sent.length == 1);

		if (replacement.length)
		{
			assert(f.alarm !is null && f.nextAlarm == f.deadline + 60.minutes);
			f.due();
			assert(f.scans == 2 && f.sent.length == 2);
		}
		else
			assert(f.alarm is null);
		f.runner.dailyDiskCleanup_.stop();
	}
}

@("Daily disk cleanup dispatches to busy roots and singletons before their turns finish")
unittest
{
	import cydo.domain.task_types.definition : SingletonDef;
	import cydo.domain.tasks.audience : singletonOf;

	const singletons = [SingletonDef(name: "worker-service", task_type: "worker")];
	foreach (singleton; [false, true])
	{
		auto f = new DailyDiskRunnerFixture;
		scope (exit) destroy(f);
		f.task.parentTid = singleton ? -1 : 0;
		f.task.entryPoint = singleton ? "worker-service" : null;
		f.runner.host_.isSingletonTask = (const TaskData* task) => singletonOf(*task, singletons) !is null;
		assert(f.runner.host_.isSingletonTask(f.task) == singleton);
		f.task.status = TaskStatus.active;
		f.task.acceptTurn(f.runner.claimTurn(f.task.tid, TurnPurpose.userWork));
		f.task.naggedYieldGates.mark(diskCleanupGate);
		auto nagged = f.task.naggedYieldGates;

		assert(f.scans == 0 && f.sent.length == 0);
		f.due();
		assert(f.scans == 1 && f.sent.length == 1);
		assert(f.sent[0]["trigger"] == "scheduled");
		assert(f.task.naggedYieldGates == nagged);

		f.finishTurn();
		assert(f.scans == 1 && f.sent.length == 1);
	}
}

@("Scheduled disk cleanup scans outside the grant and submits only after admission")
unittest
{
	auto f = new DailyDiskRunnerFixture;
	scope (exit) destroy(f);
	f.tasks[2] = TaskData(2, "local", "");
	f.tasks[2].status = TaskStatus.active;
	f.tasks[2].worktreeTid = 1;
	auto runner = f.runner;
	auto waits = new ConditionWaits(ConditionWaitsHost.init);
	runner.host_.snapshotTaskIds = () => [1, 2];
	runner.host_.conditionWaits = () => waits;
	runner.installTestWorktreeLock(f.tasks);
	f.tasks[2].observeTurn();
	drainNextTicks();
	assert(runner.worktreeLock.holder(1) == 2);

	f.due();
	assert(f.scans == 1 && f.sent.length == 0);
	assert(runner.worktreeLock.queued(1, AdmissionOrigin.diskCleanup));
	f.tasks[2].closeTurnForTest();
	drainNextTicks();
	assert(f.scans == 1 && f.sent.length == 1 && !runner.worktreeLock.queued(1));
	runner.worktreeLock.checkQuiet();
}

@("Daily disk cleanup skips ordinary subtasks and ineligible task states")
unittest
{
	enum Exclusion { subtask, completed, paused, sleeping, stopped, archived }
	foreach (excluded; [Exclusion.subtask, Exclusion.completed, Exclusion.paused,
		Exclusion.sleeping, Exclusion.stopped, Exclusion.archived])
	{
		auto f = new DailyDiskRunnerFixture;
		scope (exit) destroy(f);
		final switch (excluded)
		{
			case Exclusion.subtask: f.task.parentTid = 2; break;
			case Exclusion.completed: f.task.status = TaskStatus.completed; break;
			case Exclusion.paused: f.task.paused = true; break;
			case Exclusion.sleeping: f.task.status = TaskStatus.sleeping; break;
			case Exclusion.stopped: f.runner.unmapTestSession(f.task.tid); break;
			case Exclusion.archived: f.task.archived = true; break;
		}
		f.due();
		assert(f.scans == 0 && f.sent.length == 0);
	}
}

@("A failed daily disk cleanup reports one diagnostic and does not retry when idle")
unittest
{
	enum Failure { scan, send }
	foreach (failure; [Failure.scan, Failure.send])
	{
		auto f = new DailyDiskRunnerFixture;
		scope (exit) destroy(f);
		f.task.acceptTurn(f.runner.claimTurn(f.task.tid, TurnPurpose.userWork));
		string[] subjects, bodies;
		auto scan = new Promise!DiskEvaluation;
		auto send = new Promise!SubmissionOutcome;
		int sends;
		auto evaluate = f.runner.host_.evaluateDiskUsage;
		f.runner.host_.evaluateDiskUsage = (int tid, immutable(SharedTmpBaseline) baseline) {
			if (failure != Failure.scan)
				return evaluate(tid, baseline);
			++f.scans;
			return scan;
		};
		f.runner.host_.sendScheduledDiskCleanup = (int tid, AgentSession owner, string[string] vars) {
			assert(tid == f.task.tid && owner is f.session);
			++sends;
			return send;
		};
		f.runner.host_.appendTaskDiagnostic = (int tid, string subject, string body,
			TaskDiagnosticSeverity severity) {
			assert(tid == f.task.tid && severity == TaskDiagnosticSeverity.warning);
			subjects ~= subject;
			bodies ~= body;
		};

		f.due();
		assert(f.scans == 1 && subjects.length == 0);
		auto error = new Exception("scheduled cleanup failed");
		if (failure == Failure.scan)
			scan.reject(error);
		else
			send.fulfill(SubmissionOutcome(error));
		drainNextTicks();

		auto expectedSubject = failure == Failure.scan ? "Scheduled disk usage check failed"
			: "Failed to request scheduled disk cleanup";
		auto expectedSends = failure == Failure.scan ? 0 : 1;
		assert(subjects == [expectedSubject] && bodies == [error.msg]);
		assert(sends == expectedSends);

		f.finishTurn();
		assert(f.scans == 1 && sends == expectedSends && subjects == [expectedSubject]);
	}
}

@("End and batch exit with exit cleanup disabled still require outputs and skip disk evaluation")
unittest
{
	import std.file : write;
	import std.path : dirName;

	foreach (batchExit; [false, true])
	foreach (hasReport; [false, true])
	{
		auto scratch = TestDir("disabled-exit-disk-cleanup");
		auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path);
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types: {reporter: {output_type: [report], disk_cleanup: {on_exit: false}}}\n");
		TaskTable tasks;
		tasks[1] = TaskData(1, "local", "");
		auto task = &tasks[1];
		task.taskType = "reporter";
		task.agentName = "claude";
		task.firstSubmissionAccepted = true;
		task.status = TaskStatus.alive;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", scratch.path);
		scope (exit) task.releaseLaunch();
		auto agent = new YieldGateTestAgent;
		configureControllableSessionHost(runner.host_, agent);
		int diskEvaluations, completed;
		GateFinding[] retries;
		with (runner.host_)
		{
			hasLiveBatchOwner = (int tid) => batchExit;
			pump = (int tid) => false;
			persistResultText = (int tid, string result) {};
			persistYieldedOutcome = (int tid, string result) {};
			appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {};
			onTaskTurnCompletedAlive = (int tid) {};
			hasPendingChildQuestion = (int tid) => false;
			sendPendingChildAnswerReminder = (int tid, AgentSession) => false;
			finalizeCompletedSubTask = (int tid) {
				++completed;
				return true;
			};
			markYieldGateNagged = (int tid, string gate) { task.naggedYieldGates.mark(gate); };
			requestYieldGateRetry = (int tid, GateFinding finding) { retries ~= finding; };
			evaluateDiskUsage = (int tid, immutable(SharedTmpBaseline) baseline) {
				++diskEvaluations;
				return resolve(DiskEvaluation.init);
			};
		}
		auto reportPath = runner.host_.outputPath(task);
		if (hasReport)
		{
			mkdirRecurse(reportPath.dirName);
			write(reportPath, "Report contents\n");
		}
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Dead));
		runner.resumeTask(1).ignoreResult();
		drainNextTicks();
		if (batchExit)
		{
			agent.session.result();
			drainNextTicks();
			agent.session.exit(0);
		}
		else
			runner.requestTaskEnd(1);
		drainNextTicks();

		assert(diskEvaluations == 0, "Disabling exit cleanup must skip automatic disk evaluation");
		if (hasReport)
		{
			assert(retries.length == 0);
			assert(batchExit ? completed == 1 : agent.session.endModes == [EndMode.finishTurn]);
		}
		else
		{
			assert(retries.length == 1 && retries[0].gate == outputsGate);
			assert(batchExit ? completed == 0 : agent.session.endModes.length == 0);
		}
	}
}

@("End and batch exit gate disk cleanup at the task type's threshold")
unittest
{
	import std.file : write;

	static struct Case
	{
		string taskType;
		bool fromProject;
		bool nagged;
	}

	foreach (batchExit; [false, true])
	foreach (testCase; [
		Case("low", false, true),
		Case("high", false, false),
		// The project layer lowers the threshold of the inherited "high" type.
		Case("high", true, true),
	])
	{
		auto scratch = TestDir("disk-cleanup-threshold");
		auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path);
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types:\n"
			~ "  low: {disk_cleanup: {threshold_bytes: 50}}\n"
			~ "  high: {disk_cleanup: {threshold_bytes: 200}}\n");
		auto project = buildPath(scratch.path, "project");
		mkdirRecurse(buildPath(project, ".cydo"));
		if (testCase.fromProject)
			write(buildPath(project, ".cydo", "task-types.yaml"),
				"task_types: {high: {disk_cleanup: {threshold_bytes: 50}}}\n");
		TaskTable tasks;
		tasks[1] = TaskData(1, "local", project);
		auto task = &tasks[1];
		task.taskType = testCase.taskType;
		task.agentName = "claude";
		task.firstSubmissionAccepted = true;
		task.status = TaskStatus.alive;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", project);
		scope (exit) task.releaseLaunch();
		auto agent = new YieldGateTestAgent;
		configureControllableSessionHost(runner.host_, agent);
		int diskEvaluations, completed;
		GateFinding[] retries;
		with (runner.host_)
		{
			hasLiveBatchOwner = (int tid) => batchExit;
			pump = (int tid) => false;
			persistResultText = (int tid, string result) {};
			persistYieldedOutcome = (int tid, string result) {};
			appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {};
			onTaskTurnCompletedAlive = (int tid) {};
			hasPendingChildQuestion = (int tid) => false;
			sendPendingChildAnswerReminder = (int tid, AgentSession) => false;
			finalizeCompletedSubTask = (int tid) {
				++completed;
				return true;
			};
			markYieldGateNagged = (int tid, string gate) { task.naggedYieldGates.mark(gate); };
			requestYieldGateRetry = (int tid, GateFinding finding) { retries ~= finding; };
			evaluateDiskUsage = (int tid, immutable(SharedTmpBaseline) baseline) {
				++diskEvaluations;
				DiskEvaluation evaluation;
				evaluation.usage.totalBytes = 100;
				return resolve(evaluation);
			};
		}
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Dead));
		runner.resumeTask(1).ignoreResult();
		drainNextTicks();
		if (batchExit)
		{
			agent.session.result();
			drainNextTicks();
			agent.session.exit(0);
		}
		else
			runner.requestTaskEnd(1);
		drainNextTicks();

		assert(diskEvaluations == 1);
		if (testCase.nagged)
		{
			assert(retries.length == 1 && retries[0].gate == diskCleanupGate);
			assert(batchExit ? completed == 0 : agent.session.endModes.length == 0);
		}
		else
		{
			assert(retries.length == 0);
			assert(batchExit ? completed == 1 : agent.session.endModes == [EndMode.finishTurn]);
		}
	}
}

@("Task type defaults set the exit disk gate for every type without its own value")
unittest
{
	import std.file : write;

	static struct Case
	{
		string yaml;
		string taskType;
		bool gated;
		string projectYaml;
	}

	enum off = "task_type_defaults: {disk_cleanup: {on_exit: false, threshold_bytes: 50}}\n";
	enum types = "task_types:\n  worker: {}\n  keen: {disk_cleanup: {on_exit: true}}\n";
	foreach (batchExit; [false, true])
	foreach (testCase; [
		Case(off ~ types, "worker", false),
		Case(off ~ types, "keen", true),
		Case(off ~ types, "blank", false), // Synthesized.
		Case(off ~ types ~ "  blank: {}\n", "blank", false),
		Case(off ~ types ~ "  blank: {disk_cleanup: {on_exit: true}}\n", "blank", true),
		Case(off ~ types, "deleted", false),
		Case(off ~ types, "worker", false, "task_types: {worker: {bogus: 1}}\n"), // The project never loads.
		Case("task_type_defaults: {disk_cleanup: {threshold_bytes: 50}}\n" ~ types, "deleted", true),
	])
	{
		auto scratch = TestDir("disk-cleanup-threshold");
		auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path);
		auto catalog = gitMetadataTaskCatalog(fixture, testCase.yaml);
		auto project = buildPath(scratch.path, "project");
		mkdirRecurse(buildPath(project, ".cydo"));
		if (testCase.projectYaml.length)
		{
			write(buildPath(project, ".cydo", "task-types.yaml"), testCase.projectYaml);
			assert(!catalog.hasTaskTypes(project));
		}
		TaskTable tasks;
		tasks[1] = TaskData(1, "local", project);
		auto task = &tasks[1];
		task.taskType = testCase.taskType;
		task.agentName = "claude";
		task.firstSubmissionAccepted = true;
		task.status = TaskStatus.alive;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", project);
		scope (exit) task.releaseLaunch();
		auto agent = new YieldGateTestAgent;
		configureControllableSessionHost(runner.host_, agent);
		int diskEvaluations, completed;
		GateFinding[] retries;
		with (runner.host_)
		{
			hasLiveBatchOwner = (int tid) => batchExit;
			pump = (int tid) => false;
			persistResultText = (int tid, string result) {};
			persistYieldedOutcome = (int tid, string result) {};
			appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {};
			onTaskTurnCompletedAlive = (int tid) {};
			hasPendingChildQuestion = (int tid) => false;
			sendPendingChildAnswerReminder = (int tid, AgentSession) => false;
			finalizeCompletedSubTask = (int tid) {
				++completed;
				return true;
			};
			markYieldGateNagged = (int tid, string gate) { task.naggedYieldGates.mark(gate); };
			requestYieldGateRetry = (int tid, GateFinding finding) { retries ~= finding; };
			evaluateDiskUsage = (int tid, immutable(SharedTmpBaseline) baseline) {
				++diskEvaluations;
				DiskEvaluation evaluation;
				evaluation.usage.totalBytes = 100;
				return resolve(evaluation);
			};
		}
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Dead));
		runner.resumeTask(1).ignoreResult();
		drainNextTicks();
		if (batchExit)
		{
			agent.session.result();
			drainNextTicks();
			agent.session.exit(0);
		}
		else
			runner.requestTaskEnd(1);
		drainNextTicks();

		assert(diskEvaluations == (testCase.gated ? 1 : 0), testCase.yaml ~ testCase.taskType);
		if (testCase.gated)
		{
			assert(retries.length == 1 && retries[0].gate == diskCleanupGate);
			assert(batchExit ? completed == 0 : agent.session.endModes.length == 0);
		}
		else
		{
			assert(retries.length == 0);
			assert(batchExit ? completed == 1 : agent.session.endModes == [EndMode.finishTurn]);
		}
	}
}

@("First End latches dialog cancellation only on a writable session")
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (deadPending; [false, true])
	withGitMetadataLaunchFixture(gitEnv, "cydo-end-with-dialog",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n  runner:\n    model_class: large\n");
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			auto task = &tasks[1];
			task.taskType = "runner";
			task.agentName = "claude";
			task.status = TaskStatus.alive;
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), fixture.linkedCheckout, fixture.linkedCheckout);
			scope (exit) task.releaseLaunch();
			auto agent = new EndDialogTestAgent;
			configureControllableSessionHost(runner.host_, agent);
			runner.host_.hasLiveBatchOwner = (int tid) => false;
			runner.host_.pump = (int tid) => false;
			runner.host_.onTaskTurnCompletedAlive = (int tid) {};
			runner.host_.sendPendingChildAnswerReminder = (int tid, AgentSession) => false;
			task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1)));
			runner.resumeTask(1).ignoreResult();
			drainNextTicks();

			task.observeTurn();
			if (deadPending)
			{
				runner.requestDead(1, mode: EndMode.terminate).ignoreResult();
				assert(runner.writableSession(1) is null && runner.sessionForTask(1) is agent.session);
				runner.requestTaskEnd(1);
				assert(agent.session.cancellations == 0 && !task.turns.endRequested);
				drainNextTicks();
				assert(agent.session.endModes == [EndMode.terminate]);
				return;
			}
			runner.requestTaskEnd(1);
			assert(agent.session.cancellations == 1);
			assert(task.turns.endRequested && !task.processQueue.deadPending && !agent.session.inputClosed);

			task.naggedYieldGates.mark(diskCleanupGate);
			agent.session.result();
			drainNextTicks();
			assert(agent.session.endModes == [EndMode.finishTurn]);
		});
}

@("End after an aside uses the settled failure of the main turn")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-end-after-aside",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n  runner:\n    model_class: large\n");
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			auto task = &tasks[1];
			task.taskType = "runner";
			task.agentName = "claude";
			task.status = TaskStatus.alive;
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), fixture.linkedCheckout, fixture.linkedCheckout);
			scope (exit) task.releaseLaunch();
			auto agent = new YieldGateTestAgent;
			configureControllableSessionHost(runner.host_, agent);
			int completions;
			with (runner.host_)
			{
				hasLiveBatchOwner = (int tid) => false;
				pump = (int tid) => false;
				onTaskTurnCompletedAlive = (int tid) { ++completions; };
				sendBackgroundWorkReminder = (int tid, AgentSession, const(BackgroundWork)[]) {
					assert(false, "A failed task must not be reminded before End");
				};
			}
			task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1)));
			runner.resumeTask(1).ignoreResult();
			drainNextTicks();

			agent.session.runningBackgroundWork = [BackgroundWork.init];
			task.observeTurn();
			task.compactionReminder.compacted();
			task.compactionReminder.submitted("reminder", new TurnClaim);
			task.compactionReminder.echoed("reminder");
			agent.session.result(true, "main failure");
			assert(completions == 1 && task.turns.failed && !task.processQueue.deadPending);
			assert(!task.compactionReminder.owed);

			task.acceptTurn(runner.claimTurn(1, TurnPurpose.aside));
			runner.requestTaskEnd(1);
			assert(task.turns.endRequested && !task.processQueue.deadPending);
			task.compactionReminder.compacted();
			task.compactionReminder.submitted("reminder", new TurnClaim);
			agent.session.result(true, "aside failure");
			assert(task.compactionReminder.outstanding == "reminder");
			assert(task.processQueue.deadPending && task.resultText == "main failure");
			TaskStatus exitStatus;
			runner.applyStoppedTaskStatus(1, task, 0, null,
				(int, TaskStatus[], TaskStatus target, TaskNotificationChange) {
					exitStatus = target;
				});
			assert(exitStatus == TaskStatus.failed);
			drainNextTicks();
			assert(agent.session.endModes == [EndMode.finishTurn]);
		});
}

@("an aside result while the session is ending keeps the main outcome")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-aside-result-while-ending",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture,
				"task_types:\n  runner:\n    model_class: large\n");
			foreach (mainFailed; [false, true])
			{
				TaskTable tasks;
				tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
				auto task = &tasks[1];
				task.taskType = "runner";
				task.agentName = "claude";
				task.status = TaskStatus.alive;
				auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
					unrestrictedLaunchTestSandbox(), fixture.linkedCheckout, fixture.linkedCheckout);
				scope (exit) task.releaseLaunch();
				auto agent = new YieldGateTestAgent;
				configureControllableSessionHost(runner.host_, agent);
				with (runner.host_)
				{
					hasLiveBatchOwner = (int tid) => false;
					pump = (int tid) => false;
					onTaskTurnCompletedAlive = (int tid) {};
					persistResultText = (int tid, string text) {};
				}
				task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1)));
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();

				auto report = mainFailed ? "main failure" : "main report";
				task.observeTurn();
				agent.session.result(mainFailed, report);
				assert(task.turns.quiescent && task.turns.failed == mainFailed);
				task.acceptTurn(runner.claimTurn(1, TurnPurpose.aside));
				runner.requestTaskEnd(1);
				runner.requestTaskEnd(1);
				assert(task.processQueue.deadPending && runner.sessionEnding(1));

				agent.session.result(!mainFailed, mainFailed ? "" : "COMPACT_PROBE_REFUSED");
				assert(task.resultText == report && task.turns.failed == mainFailed);
				TaskStatus exitStatus;
				runner.applyStoppedTaskStatus(1, task, 0, null,
					(int, TaskStatus[], TaskStatus target, TaskNotificationChange) {
						exitStatus = target;
					});
				assert(exitStatus == (mainFailed ? TaskStatus.failed : TaskStatus.completed));
				drainNextTicks();
			}
		});
}

/// Avoid process-launch setup while retaining TaskSessionRunner's production
/// session callback wiring and exit handling.
version (unittest) final class FollowUpExitRunner : TaskSessionRunner
{
	private string fixtureRoot_;
	private string sharedTmpPath_;

	this(string fixtureRoot, TaskSessionRunnerHost host)
	{
		super(withTestAdmissionDefaults(host));
		fixtureRoot_ = fixtureRoot;
		sharedTmpPath_ = buildPath(fixtureRoot, "shared-tmp");
		mkdirRecurse(sharedTmpPath_);
	}

	override TaskSessionLaunch prepareTaskSessionLaunch(int tid, TaskAgent taskAgent,
		const(TaskTypeDef)* typeDef, GitMetadataSource gitMetadata)
	{
		TaskSessionLaunch launch;
		auto agent = taskAgent.require();
		ResolvedSandbox sandbox;
		sandbox.sharedTmpPath = sharedTmpPath_;
		launch.processLaunch = testLaunch(sandbox: sandbox,
			profile: NativeHistoryProfile(agent.driver, fixtureRoot_)).launch;
		prepareHistoryIndexForTest(agent, launch.processLaunch.nativeHistoryProfile);
		return launch;
	}
}

version (unittest) package(cydo) void configureControllableSessionHost(
	ref TaskSessionRunnerHost host, Agent agent)
{
	host.agentForTask = (int tid) => agent;
	host.taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
	host.broadcastTask = (int tid, TranslatedEvent event) {};
	host.catalogChanged = (int tid) {};
	host.failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {};
	host.failPendingPermissionPromptOnExit = (int tid) {};
	host.abandonToolCalls = (int tid) {};
	host.closeToolCalls = (int tid) {};
	host.openToolCalls = (int tid) {};
	host.resetHistoryWatermarkAfterExit = (int tid) {};
	host.touchAndPersistLastActive = (int tid) {};
	host.ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
	host.finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
	host.stopJsonlWatch = (int tid) {};
	host.shuttingDown = () => false;
	host.ingestTranscriptRows = (int tid, const(string)[] rows) {};
	host.acknowledgeNativeSubmission = (int tid, string uuid, string rawLine) {};
	host.completeNativeSubmission = (int tid, string uuid, string rawLine) {};
	host.startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
	host.startJsonlWatch = (int tid) {};
	host.broadcastHistoryOperations = (int tid) {};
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
			auto config = new CydoConfig;
			host.currentConfig = () => config;
			if (host.persistResultText is null)
				host.persistResultText = (int tid, string resultText) {};
			host.appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {};
			host.pump = (int tid) => false;

			assert(child.status == TaskStatus.active);
			auto originalProjectPath = child.projectPath;
			child.projectPath = fixture.linkedCheckout;
			scope(exit) child.projectPath = originalProjectPath;
			auto runner = new FollowUpExitRunner(fixture.root, host);
			child.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(child.tid)));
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

	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost.init);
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

version (unittest) package(cydo) final class DeferredExitTestSession : YieldGateTestAgent.FreezerSession
{
	import cydo.agent.session : AgentSubmissionReceipt, MessageSource;
	import cydo.protocol : ContentBlock;

	bool running = true;
	bool killable;
	int scopeKills, processKills;
	string scopeKillFailure;
	void delegate(DeferredExitTestSession) onScopeKill;
	override void signalScopeKill()
	{
		++scopeKills;
		if (onScopeKill !is null)
			onScopeKill(this);
		if (scopeKillFailure)
			throw new Exception(scopeKillFailure);
	}
	override bool kill()
	{
		++processKills;
		return super.kill();
	}
	ImageInputCapability imageCapability = ImageInputCapability.refused(unsupportedImageInput);
	override @property ImageInputCapability imageInputCapability() { return imageCapability; }
	string failureAtExit;
	TranslatedEvent reportAtExit;
	void delegate(string) nativeSessionStarted;
	void delegate() publishedStateChanged;

	bool starting, startupUnsettledForTest;
	Promise!AgentSubmissionReceipt delegate(const(ContentBlock)[], string) submit;
	override @property InputState inputState()
	{
		return starting ? InputState.starting : super.inputState;
	}

	override Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content,
		string correlationId, bool isContextBootstrap, string nativeSubmissionUuid,
		MessageSource source)
	{
		assert(submit !is null, "unexpected submission");
		return submit(content, nativeSubmissionUuid);
	}
	override void interrupt() { assert(false, "unexpected interrupt"); }

	override @property void onPublishedStateChanged(void delegate() callback) { publishedStateChanged = callback; }
	void reaped() { publishedStateChanged(); }
	override void beginEnding(EndingCause cause)
	{
		running = false;
		super.beginEnding(cause);
	}
	override @property bool canKill() const { return killable; }
	override @property void onNativeSessionStarted(void delegate(string) callback) { nativeSessionStarted = callback; }
	void emit(TranslatedEvent event) { outputCallback(event); }
	Nullable!ExecFailure execFailureAtExit;
	override @property bool startupSettled() { return !starting && !startupUnsettledForTest; }
	override @property string startupFailure() { return failureAtExit; }
	override @property TranslatedEvent startupFailureReport() { return reportAtExit; }
	override @property Nullable!ExecFailure execFailure() { return execFailureAtExit; }
	override @property bool inputClosed() { return !running || super.inputClosed; }
	override @property bool alive() { return running; }
	private void delegate(string) nativeSessionPersisted;
	override @property void onNativeSessionPersisted(void delegate(string) callback) { nativeSessionPersisted = callback; }
	void emitNativeSessionPersisted(string id) { nativeSessionPersisted(id); }
	void delegate(string) emitStderr;
	override @property void onStderr(void delegate(string) callback) { emitStderr = callback; }
}

version (unittest) package(cydo) final class DeferredExitTestAgent : ClaudeCodeAgent
{
	DeferredExitTestSession[] sessions;
	string resumeId;
	string createFailure;
	int createCalls;
	void delegate(DeferredExitTestSession) configureSession;

	override string executableName(const string[string] env) { return "/bin/true"; }

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config)
	{
		++createCalls;
		resumeId = resumeSessionId;
		if (createFailure.length > 0)
			throw new Exception(createFailure);
		auto session = new DeferredExitTestSession;
		if (configureSession !is null)
			configureSession(session);
		sessions ~= session;
		return session;
	}
}

@("Exec errno names render a mapped errno and a numeric fallback")
unittest
{
	import core.stdc.errno : EACCES;

	assert(execErrnoName(EACCES) == "EACCES");
	assert(execErrnoName(12345) == "errno 12345");
}

@("A queued resume invalidates the retiring session’s yield probe")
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
	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "");
	auto task = &tasks[1];
	task.taskType = "runner";
	task.agentName = "claude";
	task.agentSessionId = "existing-session";
	task.status = TaskStatus.alive;
	task.naggedYieldGates.mark(diskCleanupGate);
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", workspace);
	scope (exit) task.releaseLaunch();
	auto agent = new DeferredExitTestAgent;
	prepareHistoryIndexForTest(agent, NativeHistoryProfile(agent.driver, buildPath(fixture.root, "claude-profile")));
	with (runner.host_)
	{
		agentForTask = (int tid) => agent;
		taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
		shuttingDown = () => false;
		catalogChanged = (int tid) {};
		broadcastTask = (int tid, TranslatedEvent event) {};
		hasLiveBatchOwner = (int tid) => true;
		finalizeCompletedSubTask = (int tid) {
			transitionTaskFrom(tid, [TaskStatus.alive], TaskStatus.completed, TaskNotificationChange.preserve);
			return true;
		};
		persistYieldedOutcome = (int tid, string result) {};
		hasPendingChildQuestion = (int tid) => false;
		sendPendingChildAnswerReminder = (int tid, AgentSession target) => false;
		pump = (int tid) => false;
		touchAndPersistLastActive = (int tid) {};
		ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
		finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
		broadcastHistoryOperations = (int tid) {};
		ingestTranscriptRows = (int tid, const(string)[] rows) {};
		acknowledgeNativeSubmission = (int tid, string uuid, string rawLine) {};
		completeNativeSubmission = (int tid, string uuid, string rawLine) {};
		startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
		startJsonlWatch = (int tid) {};
		stopJsonlWatch = (int tid) {};
		failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {};
		failPendingPermissionPromptOnExit = (int tid) {};
		resetHistoryWatermarkAfterExit = (int tid) {
			task.history.reset(Watermark.init);
		};
		persistResultText = (int tid, string result) {};
		transitionTaskFrom = (int tid, TaskStatus[] expectedFrom, TaskStatus status,
			TaskNotificationChange notification) { task.status = status; };
		recordChildTerminal = (int tid) => true;
	}
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1),
		ProcessState.Dead));
	runner.resumeTask(1).ignoreResult();
	drainNextTicks();
	assert(agent.sessions.length == 1);
	auto retiring = agent.sessions[0];

	retiring.emit(TranslatedEvent(
		`{"type":"turn/result","subtype":"success","result":"done"}`, null));
	drainNextTicks();
	assert(!runner.taskAlive(1) && runner.sessionForTask(1) is retiring);
	auto submissionGeneration = task.history.generation;
	bool resumed;
	runner.resumeTask(1)
		.then(() { resumed = true; }, (Exception e) { assert(false, e.msg); })
		.ignoreResult();
	drainNextTicks();
	assert(!resumed && agent.sessions.length == 1);

	retiring.exit(0);
	drainNextTicks();
	assert(task.history.generation > submissionGeneration);
	assert(task.status != TaskStatus.completed);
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
	TaskTable tasks;
	tasks[tid] = TaskData(tid, "local", "");
	auto task = &tasks[tid];
	task.taskType = "runner";
	task.agentName = "claude";
	task.agentSessionId = "existing-session";
	task.status = TaskStatus.completed;
	auto agent = new DeferredExitTestAgent;
	prepareHistoryIndexForTest(agent, NativeHistoryProfile(agent.driver, buildPath(fixture.root, "claude-profile")));
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", workspace);
	scope(exit) task.releaseLaunch();
	bool[] publishedKillCapabilities;
	with (runner.host_)
	{
		agentForTask = (int tid) => agent;
		taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
		shuttingDown = () => false;
		catalogChanged = (int id) { publishedKillCapabilities ~= runner.taskCanKill(id); };
		broadcastTask = (int, TranslatedEvent) {};
		hasPendingChildQuestion = (int) => false;
		hasLiveBatchOwner = (int) => false;
		touchAndPersistLastActive = (int) {};
		ensureHistoryLoadedForExit = (int) => Nullable!TaskHistoryResolution.init;
		finalReconcileJsonlIfPresent = (int, Nullable!TaskHistoryResolution) {};
		startClaudeFeed = (int, ClaudeLaunchBaseline) {};
		startJsonlWatch = (int) {};
		stopJsonlWatch = (int) {};
		failSessionQuestionsOnExit = (int, bool) {};
		failPendingPermissionPromptOnExit = (int) {};
		resetHistoryWatermarkAfterExit = (int) {};
		recordChildTerminal = (int) => true;
	}
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid)));

	assert(runner.historyOwner(tid) == HistoryOwner.none);
	runner.resumeTask(tid).except((Exception e) { assert(false, e.msg); }).ignoreResult();
	drainNextTicks();
	assert(agent.sessions.length == 1);
	auto session = agent.sessions[0];
	assert(runner.historyOwner(tid) == HistoryOwner.unbound);

	assert(publishedKillCapabilities.length > 0 && publishedKillCapabilities[$ - 1]);
	publishedKillCapabilities.length = 0;
	session.killable = true;
	session.publishedStateChanged();
	assert(runner.historyOwner(tid) == HistoryOwner.unbound);
	assert(publishedKillCapabilities == [true]);

	session.nativeSessionStarted(task.agentSessionId);
	assert(runner.historyOwner(tid) == HistoryOwner.bound);
	assert(publishedKillCapabilities == [true]);

	runner.requestDead(tid).ignoreResult();
	drainNextTicks();
	assert(!session.alive && task.processQueue.deadPending);
	assert(runner.historyOwner(tid) == HistoryOwner.bound);
	assert(runner.taskCanKill(tid) && publishedKillCapabilities[$ - 1]);

	session.killable = false;
	session.reaped();
	assert(!runner.taskCanKill(tid) && !publishedKillCapabilities[$ - 1]);

	session.exit(0);
	drainNextTicks();
	assert(!task.processQueue.deadPending);
	assert(runner.historyOwner(tid) == HistoryOwner.none);
}

version (unittest) private final class ClaudeLaunchHandoffTestAgent : ClaudeCodeAgent
{
	string path;
	string appendedRows;
	string[] wrapper;

	override string executableName(const string[string] env) { return "/bin/true"; }

	override string historyPath(string id, const ref NativeHistoryProfile profile,
		HistoryTarget target = HistoryTarget.init)
	{
		return path;
	}

	override AgentSession createSession(int tid, string resumeId, ProcessLaunch launch,
		SessionConfig config)
	{
		import std.file : append;

		// Put the write at the launch boundary so scheduling the child cannot
		// hide a baseline read that moves to after createSession.
		append(path, appendedRows);
		return new ClaudeCodeSession("true", resumeId, wrapperPrefix: wrapper, config: config);
	}
}

@("Claude runner joins the pre-launch file and pre-init mirrors in order")
unittest
{
	import ae.net.asockets : socketManager;
	import std.array : join;
	import std.file : write;
	import cydo.workflow.history.jsonl_tracker : JsonlTracker;
	import cydo.domain.tasks.model : Watermark;

	enum tid = 1;
	enum id = "resumed-session";
	enum prefix = `{"type":"user","uuid":"prior","message":{"content":"previous prompt"}}` ~ "\n";
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","content":"new prompt"}`;
	enum dequeue = `{"type":"queue-operation","operation":"dequeue"}`;
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"new prompt"}}`;
	auto scratch = TestDir("tr");
	auto workspace = buildPath(scratch.path, "workspace");
	mkdirRecurse(workspace);
	auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: workspace);
	auto catalog = gitMetadataTaskCatalog(fixture,
		"task_types:\n  runner:\n    model_class: large\n");
	auto agent = new ClaudeLaunchHandoffTestAgent;
	agent.path = buildPath(scratch.path, id ~ ".jsonl");
	write(agent.path, prefix);
	auto frame = `{"type":"transcript_mirror","filePath":` ~ toJson(agent.path) ~ `,"entries":[`;
	auto init = `{"type":"system","subtype":"init","session_id":"` ~ id ~ `","cwd":`
		~ toJson(workspace) ~ `,"claude_code_version":"fixture"}`;
	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	agent.appendedRows = [enqueue, dequeue, prompt].join("\n") ~ "\n";
	agent.wrapper = ["sh", "-c", `printf '%s\n' "$@"`, "claude-handoff-test",
		frame ~ [enqueue, dequeue].join(",") ~ "]}", init, frame ~ prompt ~ "]}"];

	TaskTable tasks;
	tasks[tid] = TaskData(tid, "local", "");
	auto task = &tasks[tid];
	task.taskType = "runner";
	task.agentName = "claude";
	task.agentSessionId = id;
	task.status = TaskStatus.completed;
	task.history.reset(Watermark.none());
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", workspace);
	scope(exit) task.releaseLaunch();
	configureControllableSessionHost(runner.host_, agent);
	runner.host_.hasPendingChildQuestion = (int) => false;
	runner.host_.hasLiveBatchOwner = (int) => false;
	runner.host_.recordChildTerminal = (int) => true;

	JsonlTracker tracker;
	tracker.getTask = runner.host_.getTask;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.resolveLiveHistoryWatch = &runner.resolveLiveHistoryWatch;
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	string[] received;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { received ~= row; };
	ClaudeLaunchBaseline[] baselines;
	runner.host_.startClaudeFeed = (int taskId, ClaudeLaunchBaseline baseline) {
		baselines ~= baseline;
		tracker.startClaudeFeed(taskId, baseline);
	};
	runner.host_.ingestTranscriptRows = &tracker.ingestMirrorRows;
	runner.host_.stopJsonlWatch = &tracker.stopJsonlWatch;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid)));
	runner.resumeTask(tid).except((Exception e) { assert(false, e.msg); }).ignoreResult();
	drainNextTicks();
	socketManager.loop();

	assert(baselines == [ClaudeLaunchBaseline(agent.path, prefix)]);
	assert(received == [enqueue, dequeue, prompt]);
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
				TaskTable tasks;
				tasks[1] = TaskData(1, "local", "");
				auto task = &tasks[1];
				task.taskType = "runner";
				task.agentName = "claude";
				task.agentSessionId = "existing-session";
				task.status = TaskStatus.alive;
				task.history.reset(Watermark.none());
				auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
					unrestrictedLaunchTestSandbox(), "", fixture.workspaceRoot);
				scope (exit) task.releaseLaunch();

				auto agent = new DeferredExitTestAgent;
				prepareHistoryIndexForTest(agent, NativeHistoryProfile(agent.driver, buildPath(fixture.root, "claude-profile")));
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
					taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
					shuttingDown = () => false;
					catalogChanged = (int tid) {};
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

				task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1),
					ProcessState.Dead));
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();
				assert(agent.sessions.length == 1);
				auto session = agent.sessions[0];
				assert(runner.sessionForTask(1) is session);
				assert(stoppedWatches.length == 0);

				write(path, "");
				tracker.startClaudeFeed(1, ClaudeLaunchBaseline.read(path));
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

version (unittest) package(cydo) final class UnattachedExitTestCodexAgent : CodexAgent
{
	void delegate(int) confirmedExit;
	int launchCount;

	override string executableName(const string[string] env) { return "/bin/true"; }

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

@("Killing a Pi task after its owner exits kills the draining defaults probe")
unittest
{
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.agent.drivers.pi.session : PiSession, checkTaskKillWithDrainingPiProbe;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.protocol : translatedEventHead;

	enum tid = 1;
	auto scratch = TestDir("pi-task-kill");
	auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path);
	auto catalog = gitMetadataTaskCatalog(fixture, "task_types:\n  runner:\n    model_class: large\n");
	TaskTable tasks;
	tasks[tid] = TaskData(tid, "local", "");
	auto task = &tasks[tid];
	task.taskType = "runner";
	task.agentName = "pi";
	task.status = TaskStatus.completed;
	auto agent = new PiAgent;
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", scratch.path, driver: AgentDriver.pi);
	configureControllableSessionHost(runner.host_, agent);
	auto lifecycle = TaskLifecycle(
		getTask: runner.host_.getTask,
		persistStatus: (int tid, string status, string result, string failureText) {},

	);
	runner.host_.transitionTaskFrom = &lifecycle.transitionTask;
	runner.host_.hasPendingChildQuestion = (int) => false;
	runner.host_.hasLiveBatchOwner = (int) => false;
	runner.host_.recordChildTerminal = (int) => true;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));

	bool killRequested, killDisabledWhileMapped;
	int[] exitCodes;
	checkTaskKillWithDrainingPiProbe((PiSession session, void delegate() startSwitch) {
		runner.host_.broadcastTask = (int id, TranslatedEvent event) {
			assert(id == tid);
			switch (translatedEventHead(event.translated).type)
			{
			case "session/init":
				startSwitch();
				break;
			case "process/exit":
				exitCodes ~= jsonParse!ProcessExitEvent(event.translated).code;
				break;
			default:
				break;
			}
		};
		runner.host_.catalogChanged = (int id) {
			assert(id == tid);
			if (killRequested && runner.sessionForTask(tid) is session && !runner.taskCanKill(tid))
				killDisabledWhileMapped = true;
		};
		runner.installControllableSession(tid, session, agent,
			NativeHistoryProfile(AgentDriver.pi, scratch.path), "");
	}, {
		assert(task.ending && runner.taskCanKill(tid) && !exitCodes.length);
		assert(!task.wasKilledByUser && !task.sessionKilled);
		killRequested = true;
		runner.killTask(tid, true);
		assert(task.wasKilledByUser && task.sessionKilled);
	});

	assert(killRequested && killDisabledWhileMapped);
	assert(exitCodes == [23]);
	assert(task.status == TaskStatus.failed);
	assert(runner.sessionForTask(tid) is null && !task.processQueue.deadPending);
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
		TaskTable tasks;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", fixture.workspaceRoot, driver: AgentDriver.codex);
		int failedStatusWrites;
		auto lifecycle = TaskLifecycle(
			getTask: runner.host_.getTask,
			persistStatus: (int tid, string status, string result, string failureText) {
				if (status == cast(string) TaskStatus.failed)
					++failedStatusWrites;
			},
		);
		int exitResets;
		int terminalCalls;
		string[] diagnosticSubjects;
		string[] diagnosticBodies;
		int[] exitCodes;
		with (runner.host_)
		{
			agentForTask = (int tid) => agent;
			taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
			applyTaskTransition = &lifecycle.applyTransition;
			persistResultText = (int tid, string result) {};
			taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
			shuttingDown = () => false;
			catalogChanged = (int tid) {};
			broadcastTask = (int tid, TranslatedEvent event) {
				import std.json : parseJSON;
				auto fields = parseJSON(event.translated);
				if (fields["type"].str == ProcessExitEvent.init.type)
					exitCodes ~= cast(int) fields["code"].integer;
			};
			setAgentSessionId = (int tid, string id) {};
			startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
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
			acknowledgeNativeSubmission = (int tid, string uuid, string rawLine) {};
			completeNativeSubmission = (int tid, string uuid, string rawLine) {};
			stopJsonlWatch = (int tid) {};
			failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {};
			failPendingPermissionPromptOnExit = (int tid) {};
			resetHistoryWatermarkAfterExit = (int tid) {
				++exitResets;
				tasks[tid].history.reset(Watermark.init);
			};
			transitionTaskFrom = &lifecycle.transitionTask;
			recordChildTerminal = (int tid) { ++terminalCalls; return true; };
			appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {
				diagnosticSubjects ~= subject;
				diagnosticBodies ~= body;
			};

		}

		enum tid = 1;
		tasks[tid] = TaskData(tid, "local", "");
		auto task = &tasks[tid];
		task.history.reset(Watermark.none());
		task.taskType = "runner";
		task.agentName = "codex";
		task.status = TaskStatus.alive;
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid)));
		runner.resumeTask(tid).ignoreResult();
		scope (exit) task.releaseLaunch();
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
			runner.killTask(tid, true);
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
			assert(task.resultText == "" && markdownLiteral(task.failureText) == diagnosticBodies[0]);
			assert(exitResets == 1);
		}
		else
		{
			assert(diagnosticSubjects.length == 0);
			assert(task.resultText == "" && task.failureText == (killing ? "Killed by the user" : "Process exited unexpectedly"));
		}
	});
}

@("unowned Codex exit 143 before thread readiness records one startup failure")
unittest { assertCodexTaskExit(CodexExitScenario.startup); }

@("unowned Codex exit 143 after thread readiness fails without relaunching")
unittest { assertCodexTaskExit(CodexExitScenario.ready); }

@("killing a Codex task settles its stop without a failure note")
unittest { assertCodexTaskExit(CodexExitScenario.kill); }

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
			TaskTable tasks;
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
			assert(tasks[1].launch is null);
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.no);
			operation.lease.release();

			auto defaultRunner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout);
			auto worker = defaultRunner.prepareTaskSessionLaunch(1, agent, types.byName("worker"));
			assert(!worker.sessionConfig.includeTools.canFind("UnsandboxedCommand"));
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.no);

			tasks[1].releaseLaunch();
			tasks[1].taskType = "chat";
			auto chat = defaultRunner.prepareTaskSessionLaunch(1, agent, types.byName("chat"));
			assert(!chat.sessionConfig.includeTools.canFind("UnsandboxedCommand"));
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.no);

			tasks[1].releaseLaunch();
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

			tasks[1].releaseLaunch();
			workspace.isolate_filesystem = SetInfo!bool(true);
			workspace.allow_privileged_task_overrides = SetInfo!bool(true);
			workspace.unsandboxed_command_execution = SetInfo!string("yes");
			auto trustedRunner = gitMetadataTestRunner(&tasks, catalog, fixture,
				workspace, "", fixture.linkedCheckout, bwrapCandidates: bwrapCandidates);
			auto trusted = trustedRunner.prepareTaskSessionLaunch(1, agent, types.byName("worker"));
			tasks[1].releaseLaunch();
			assert(trusted.sessionConfig.includeTools.canFind("UnsandboxedCommand"));
			assert(tasks[1].unsandboxedCommandExecution == UnsandboxedCommandExecution.yes);

			{
				TaskOverrides updatedOverrides = tasks[1].overrides;
				updatedOverrides.isolate_filesystem = false;
				tasks[1].overrides = updatedOverrides;
			}
			{
				TaskOverrides updatedOverrides = tasks[1].overrides;
				updatedOverrides.isolate_processes = false;
				tasks[1].overrides = updatedOverrides;
			}
			auto unrestricted = trustedRunner.prepareTaskSessionLaunch(1, agent, types.byName("worker"));
			scope (exit) tasks[1].releaseLaunch();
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
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) {
			assert(tid == 1);
			return &task;
		},
		catalogChanged: (int tid) {},
		transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to,
			TaskNotificationChange change) {
			assert(tid == 1 && to == TaskStatus.waiting);
			throw failure;
		},
	));
	task.installProcessQueue(new TaskProcessQueue(delegate Promise!ProcessState(ProcessState state) {
		assert(state == ProcessState.Alive);
		return reject!(ProcessState, Exception)(new TaskWakeFailed(new Exception("resume rejected")));
	}));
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
				TaskTable tasks;
				tasks[1] = TaskData(1, "local", "");
				auto task = &tasks[1];
				task.taskType = "runner";
				task.agentName = "claude";
				// Established workflow work can be accepted before its session installs.
				auto initialStatus = site == Site.activate
					? TaskStatus.pending : TaskStatus.active;
				task.status = initialStatus;
				task.firstSubmissionAccepted = true;
				auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
					unrestrictedLaunchTestSandbox(), "", fixture.workspaceRoot);
				scope (exit) task.releaseLaunch();

				auto agent = new DeferredExitTestAgent;
				auto failure = new Exception("unexpected launch transition exception");
				bool failsDuringFinalization = site == Site.finalizeAfterDead;
				bool failsOnPublish = site == Site.publish || site == Site.publishAfterDead;
				if (failsDuringFinalization)
					agent.createFailure = "session creation failed";
				int terminalCalls, activateCalls, publishCalls, failedTransitions;
				with (runner.host_)
				{
					agentForTask = (int tid) => agent;
					taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
					shuttingDown = () => false;
					openToolCalls = (int tid) {};
					transitionTask = (int tid, TaskStatus from, TaskStatus to,
						TaskNotificationChange notification) {
						activateCalls++;
						throw failure;
					};
					catalogChanged = (int tid) {
						publishCalls++;
						if (failsOnPublish && publishCalls == 2)
							throw failure;
					};
					persistResultText = (int tid, string result) {
						assert(false, "Unexpected separate result write");
					};
					resetHistoryWatermarkAfterExit = (int tid) {};
					transitionTaskFrom = (int tid, TaskStatus[] from, TaskStatus to,
						TaskNotificationChange notification) {
						assert(failsDuringFinalization && to == TaskStatus.failed);
						assert(task.resultText == "" && task.failureText == agent.createFailure);
						failedTransitions++;
						throw failure;
					};
					appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {};

					recordChildTerminal = (int tid) {
						terminalCalls++;
						return true;
					};
				}

				auto transition = runner.makeProcessQueueSF(1);
				if (site == Site.publishAfterDead || failsDuringFinalization)
				{
					auto stopping = new Promise!ProcessState;
					task.installProcessQueue(new TaskProcessQueue(
						(ProcessState goal) => goal == ProcessState.Dead
							? stopping : transition(goal), ProcessState.Alive));
					task.processQueue.requestDead().ignoreResult();
					drainNextTicks();
					runner.resumeTask(1).ignoreResult();
					drainNextTicks();
					assert(agent.sessions.length == 0);
					stopping.fulfill(ProcessState.Dead);
				}
				else
				{
					task.installProcessQueue(new TaskProcessQueue(transition, ProcessState.Dead));
					runner.resumeTask(1).ignoreResult();
				}
				assert(collectException(drainNextTicks()) is failure);
				assert(activateCalls == (site == Site.activate ? 1 : 0));
				assert(publishCalls == (failsOnPublish ? 2 : site == Site.activate ? 1 : 0));
				assert(failedTransitions == (failsDuringFinalization ? 1 : 0));
				assert(task.status == initialStatus && terminalCalls == 0);
				if (failsDuringFinalization)
					assert(agent.sessions.length == 0 && runner.sessionForTask(1) is null);
				else
				{
					assert(agent.sessions.length == 1 && runner.sessionForTask(1) is agent.sessions[0]);
					assert(agent.sessions[0].publishedStateChanged !is null);
				}
			});
}

// Phase 2.3: resource access uses its owner's live native history binding.
version (unittest) private final class BoundResourcePathTestAgent : ClaudeCodeAgent
{
	override string historyPath(string sessionId, const ref NativeHistoryProfile profile,
		HistoryTarget target = HistoryTarget.init)
	{
		import std.path : buildPath;

		return buildPath(profile.root, sessionId, target.id ~ ".jsonl");
	}
}

@("Nested resource history uses the live owner's driver, profile and session")
unittest
{
	import std.file : mkdirRecurse, remove, rmdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import cydo.agent.contract : TaskResource;
	import cydo.protocol : TaskResourceKind;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto sessionPath = buildPath(root, "live-session");
	auto path = buildPath(sessionPath, "child.jsonl");

	TaskTable tasks;
	tasks[1] = TaskData(1, "local", root);
	tasks[1].agentSessionId = "persisted-session";
	tasks[2] = TaskData(2, "local", root);
	tasks[2].parentTid = 1;
	tasks[2].resource = TaskResource(TaskResourceKind.claude_subagent, "parent");
	tasks[3] = TaskData(3, "local", root);
	tasks[3].parentTid = 2;
	tasks[3].resource = TaskResource(TaskResourceKind.claude_subagent, "child");

	auto configured = new CodexAgent;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid in tasks,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, configured),
	));
	auto agent = new BoundResourcePathTestAgent;
	auto session = new YieldGateTestSession;
	auto profile = NativeHistoryProfile(AgentDriver.claude, root);
	runner.mapTestSession(1, session, agent,
		NativeHistoryProfile(AgentDriver.claude, buildPath(root, "other-profile")));
	runner.liveHistoryBindings_[1] = LiveHistoryBinding(session, agent, profile,
		"live-session", true);

	assert(runner.resolveTaskHistory(3).kind == TaskHistoryResolutionKind.missingResource);
	write(sessionPath, "");
	assert(runner.resolveTaskHistory(3).kind == TaskHistoryResolutionKind.missingResource);
	remove(sessionPath);
	mkdirRecurse(path);
	assert(runner.resolveTaskHistory(3).kind == TaskHistoryResolutionKind.unavailable);
	rmdir(path);
	write(path, "");

	auto access = runner.resolveTaskHistory(3).requireAccess();
	assert(access.agent is agent && access.profile == profile);
	assert(access.sessionId == "live-session" && access.path == path);
	assert(access.target == HistoryTarget(TaskResourceKind.claude_subagent, "child"));
}

@("The shipped Configure task asks before running unsandboxed commands by default")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.domain.task_types.definition : loadTaskTypes, packagedTaskTypesPath;
	import cydo.runtime.config : AgentConfig, WorkspaceConfig;

	auto catalog = loadTaskTypes(packagedTaskTypesPath());
	auto type = catalog.types.byName("configure");
	assert(type !is null);
	auto interactive = isInteractive(catalog.types, catalog.entryPoints, type.name);
	CydoConfig config;
	config.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
	config.workspaces = [WorkspaceConfig(name: "cydo-config")];

	auto policy = resolveTaskSandboxPolicy(config, "claude", "cydo-config", *type,
		TaskOverrides.init, interactive);
	assert(policy.verdict == UnsandboxedCommandExecution.ask);

	config.sandbox.unsandboxed_command_execution = SetInfo!string("no");
	policy = resolveTaskSandboxPolicy(config, "claude", "cydo-config", *type,
		TaskOverrides.init, interactive);
	assert(policy.verdict == UnsandboxedCommandExecution.no);
}

unittest
{
	import cydo.foundation.json : jsonParse;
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
	import cydo.foundation.json : jsonParse;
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

@("Only task-owned launches deliver the blank developer prompt")
unittest
{
	import std.file : write;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-blank-developer-prompt", (GitMetadataLaunchFixture fixture) {
		auto catalog = gitMetadataTaskCatalog(fixture, "task_types:\n  blank: {model_class: large}\n");
		enum master = "Blank launch master";
		write(buildPath(fixture.root, "defs", "system_prompts", "master.md"), master);
		auto type = catalog.getTaskTypesForProject(fixture.linkedCheckout).byName("blank");
		TaskTable tasks;
		tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
		tasks[1].agentName = "claude";
		tasks[1].taskType = "blank";
		auto agent = new LinkedWorktreeSandboxTestAgent;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture, unrestrictedLaunchTestSandbox(),
			"", fixture.linkedCheckout, lookupAgent: (int) => agent);

		auto operation = runner.prepareOperationSessionLaunch(1, agent, type);
		scope (exit) operation.lease.release();
		assert(operation.sessionConfig.appendSystemPrompt is null);

		auto launch = runner.prepareTaskSessionLaunch(1, agent, type);
		scope (exit) tasks[1].releaseLaunch();
		assert(launch.sessionConfig.appendSystemPrompt == master);
	});
}

@("A conversation fork receives reply suggestion instructions on launch")
unittest
{
	import std.algorithm : canFind;
	import std.path : dirName;
	import cydo.domain.task_types.definition : packagedTaskTypesPath;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-fork-suggestion-prompt", (GitMetadataLaunchFixture fixture) {
		auto packagedPath = packagedTaskTypesPath();
		auto catalog = new TaskTypeCatalog(buildPath(fixture.root, "config"), dirName(packagedPath),
			packagedPath, (string name) => [name]);
		auto type = catalog.getTaskTypesForProject(fixture.linkedCheckout).byName("conversation");
		TaskTable tasks;
		foreach (tid; [1, 2])
		{
			tasks[tid] = TaskData(tid, "local", fixture.linkedCheckout);
			tasks[tid].agentName = "claude";
			tasks[tid].taskType = "conversation";
		}
		tasks[2].parentTid = 1;
		tasks[2].relationType = "fork";
		auto agent = new LinkedWorktreeSandboxTestAgent;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture, unrestrictedLaunchTestSandbox(),
			"", fixture.linkedCheckout, lookupAgent: (int) => agent);
		runner.host_.currentConfig().suggestions = true;

		auto launch = runner.prepareTaskSessionLaunch(2, agent, type);
		scope (exit) tasks[2].releaseLaunch();
		assert(launch.sessionConfig.appendSystemPrompt.canFind("## Suggesting Replies"));
	});
}

unittest // Only launches that render developer prompts check the stored role template.
{
	import cydo.foundation.json : jsonParse;
	import configy.attributes : SetInfo;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-task-override-template-gate", (GitMetadataLaunchFixture fixture) {
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types:\n  worker: {model_class: large}\n");
		auto type = catalog.getTaskTypesForProject(fixture.linkedCheckout).byName("worker");
		TaskTable tasks;
		tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
		auto td = &tasks[1];
		td.agentName = "claude";
		td.taskType = "worker";
		auto agent = new LinkedWorktreeSandboxTestAgent();
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture, unrestrictedLaunchTestSandbox(),
			"", fixture.linkedCheckout, lookupAgent: (int) => agent);
		auto config = runner.host_.currentConfig();

		{
			TaskOverrides updatedOverrides = td.overrides;
			updatedOverrides.system_prompt_template = "Role override";
			td.overrides = updatedOverrides;
		}
		runner.host_.taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
		runner.host_.shuttingDown = () => false;
		auto refusal = runner.retryableLaunchRefusal(*td);
		assert(refusal.canFind("System prompt template")
			&& refusal.canFind("sandbox.allow_privileged_task_overrides"));
		assert(td.status == TaskStatus.pending && td.overrides.system_prompt_template.get == "Role override");

		auto operation = runner.prepareOperationSessionLaunch(1, agent, type);
		assert(operation.sessionConfig.appendSystemPrompt is null);
		operation.lease.release();

		config.workspaces[0].sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		auto launch = runner.prepareTaskSessionLaunch(1, agent, type);
		assert(launch.sessionConfig.appendSystemPrompt.canFind("Role override"));
		td.releaseLaunch();

		td.firstSubmissionAccepted = true;
		td.agentSessionId = "previous-session";
		td.overrides = jsonParse!TaskOverrides(`{"prompt_template":"First message override"}`);
		config.workspaces[0].sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
		auto resumed = runner.prepareTaskSessionLaunch(1, agent, type);
		scope (exit) td.releaseLaunch();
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
		TaskTable tasks;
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
		tasks[1].releaseLaunch();

		tasks[1].agentSessionId = "previous-session";
		{
			TaskOverrides updatedOverrides = tasks[1].overrides;
			updatedOverrides.isolate_environment = false;
			tasks[1].overrides = updatedOverrides;
		}
		auto failure = collectException(runner.prepareTaskSessionLaunch(1, agent, type));
		assert(failure && failure.msg == "Environment isolation requires "
			~ "sandbox.allow_privileged_task_overrides for agent 'claude' / workspace 'local'. "
			~ "Reset the override or enable the setting.");
		assert(!tasks[1].overrides.isolate_environment.get);

		auto operation = runner.prepareOperationSessionLaunch(1, agent, type);
		assert(!operation.processLaunch.sandbox.isolate_environment);
		operation.lease.release();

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
		TaskTable tasks;
		tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
		tasks[1].agentName = "claude";
		tasks[1].taskType = "reader";
		auto sandbox = unrestrictedLaunchTestSandbox();
		sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		auto agent = new LinkedWorktreeSandboxTestAgent();
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture, sandbox, checkout, checkout,
			lookupAgent: (int) => cast(Agent) agent);
		{
			TaskOverrides updatedOverrides = tasks[1].overrides;
			updatedOverrides.read_only = false;
			tasks[1].overrides = updatedOverrides;
		}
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
		auto admission = runner.admitTask(tasks[1]);
		assert(!admission.decide(TaskAction.fork).admitted && !admission.decide(TaskAction.undo).admitted);

		tasks[1].releaseLaunch();
		tasks[1].worktreeTid = 0;
		auto absent = runner.prepareTaskSessionLaunch(1, agent, types.byName("reader"));
		assert(absent.processLaunch.sandbox.paths.exact(fixture.linkedCheckout).get.effectiveMode == PathMode.rw);

		tasks[1].releaseLaunch();
		tasks[1].taskType = "writer";
		{
			TaskOverrides updatedOverrides = tasks[1].overrides;
			updatedOverrides.read_only = true;
			tasks[1].overrides = updatedOverrides;
		}
		tasks[1].worktreeTid = 2;
		auto tightened = runner.prepareTaskSessionLaunch(1, agent, types.byName("writer"));
		assert(tightened.processLaunch.sandbox.paths.exact(checkout).get.effectiveMode == PathMode.ro);
		tasks[1].releaseLaunch();
		tasks[1].worktreeTid = 1;
		auto ownedTightened = runner.prepareTaskSessionLaunch(1, agent, types.byName("writer"));
		scope (exit) tasks[1].releaseLaunch();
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
		TaskTable tasks;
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
			fixture.linkedCheckout, lookupAgent: (int) => agent);
		assert(runner.resolveTaskModel(td).model == "inherited-model");

		{
			TaskOverrides updatedOverrides = td.overrides;
			updatedOverrides.model_class = "custom";
			td.overrides = updatedOverrides;
		}
		assert(runner.resolveTaskModel(td) == ModelSpec(ModelSpecFields("selected-model", "high")));
		{
			TaskOverrides updatedOverrides = td.overrides;
			updatedOverrides.effort = "low";
			td.overrides = updatedOverrides;
		}
		assert(runner.resolveTaskModel(td) == ModelSpec(ModelSpecFields("selected-model", "low")));

		td.taskType = "removed-type";
		{
			TaskOverrides updatedOverrides = td.overrides;
			updatedOverrides.allow_native_subagents = true;
			td.overrides = updatedOverrides;
		}
		auto config = runner.host_.currentConfig();
		size_t configLookups;
		runner.host_.currentConfig = () {
			configLookups++;
			return config;
		};
		auto operation = runner.prepareOperationSessionLaunch(1, agent, null);
		scope (exit) operation.lease.release();
		assert(configLookups == 1);
		assert(operation.sessionConfig.model == "selected-model");
		assert(operation.sessionConfig.effort == "low");
		assert(operation.sessionConfig.allowNativeSubagents);
		td.taskType = "worker";

		auto copilot = new CopilotAgent;
		td.agentName = "copilot";
		auto copilotRunner = gitMetadataTestRunner(&tasks, catalog, fixture, sandbox, "",
			fixture.linkedCheckout, driver: AgentDriver.copilot, lookupAgent: (int) => copilot);
		auto type = catalog.getTaskTypesForProject(fixture.linkedCheckout).byName("worker");
		auto failure = collectException(copilotRunner.prepareTaskSessionLaunch(1, copilot, type));
		assert(failure && failure.msg.canFind("copilot") && failure.msg.canFind("does not support model effort"));
	});
}

unittest // Before the driver reports a model, usage follows the resolved model class.
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-resolved-usage-model", (GitMetadataLaunchFixture fixture) {
		auto catalog = gitMetadataTaskCatalog(fixture, "task_types: {worker: {model_class: large}}");
		TaskTable tasks;
		tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
		tasks[1].agentName = "claude";
		tasks[1].taskType = "worker";
		auto agent = new LinkedWorktreeSandboxTestAgent;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout, lookupAgent: (int) => agent);
		runner.host_.taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);

		assert(runner.usageModelForTask(1) == "opus");
	});
}

unittest // Launch and draft usage agree when no model is passed.
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-launch-usage-model", (GitMetadataLaunchFixture fixture) {
		auto catalog = gitMetadataTaskCatalog(fixture, "task_types:\n"
			~ "  worker: {model_class: large}\n"
			~ "  default-model: {model_class: \"{% if agent == 'nobody' %}large{% endif %}\"}\n");
		TaskTable tasks;
		tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
		auto td = &tasks[1];
		td.agentName = "claude";
		auto agent = new LinkedWorktreeSandboxTestAgent;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout, lookupAgent: (int) => agent);

		auto types = catalog.getTaskTypesForProject(fixture.linkedCheckout);
		assert(TaskSessionRunner.launchModelSpec("local", "claude", agent, types.byName("worker"),
			td.overrides).model == "opus");
		assert(TaskSessionRunner.launchModelSpec("local", "claude", agent, null,
			td.overrides) == ModelSpec.init);

		foreach (typeName; ["default-model", "removed-type"])
		{
			td.taskType = typeName;
			auto type = types.byName(typeName);
			assert(TaskSessionRunner.launchModelSpec("local", "claude", agent, type, td.overrides).model == "");
			auto launch = runner.prepareTaskSessionLaunch(1, agent, type);
			scope(exit) runner.releaseTaskLaunch(td);
			assert(launch.sessionConfig.model == "");
			assert(runner.usageModelForTask(1) is null);
		}

		{
			TaskOverrides updatedOverrides = td.overrides;
			updatedOverrides.model_class = "small";
			td.overrides = updatedOverrides;
		}
		assert(TaskSessionRunner.launchModelSpec("local", "claude", agent, null,
			td.overrides).model == "haiku");
	});
}

unittest // An empty live launch model stays unset until the driver reports one.
{
	import cydo.runtime.config : ModelSpecFields;

	static class UsageTestSession : YieldGateTestSession, PlanUsageSource
	{
		@property void onPlanUsage(void delegate(PlanUsageReport) callback) {}
		@property void onPlanUsageRejected(void delegate(string) callback) {}
		Promise!PlanUsageReport requestPlanUsage() { assert(0, "Unexpected usage poll"); }
		@property bool planUsageAvailable() { return false; }
		@property string planUsageUnsupportedReason() { return null; }
	}

	enum tid = 1;
	auto scratch = TestDir("cydo-live-usage-model");
	auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path);
	auto catalog = gitMetadataTaskCatalog(fixture, "task_types: {worker: {model_class: large}}");
	TaskTable tasks;
	tasks[tid] = TaskData(tid, "local", scratch.path);
	tasks[tid].agentName = "claude";
	tasks[tid].taskType = "worker";
	tasks[tid].status = TaskStatus.active;
	auto agent = new LinkedWorktreeSandboxTestAgent;
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", scratch.path);
	configureControllableSessionHost(runner.host_, agent);
	tasks[tid].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
	string[] publishedModels;
	runner.host_.catalogChanged = (int id) {
		assert(id == tid);
		publishedModels ~= runner.usageModelForTask(id);
	};

	auto session = new UsageTestSession;
	runner.installControllableSession(tid, session, agent,
		NativeHistoryProfile(AgentDriver.claude, scratch.path), "");
	assert(runner.usageModelForTask(tid) is null);
	assert(publishedModels == [null, null]);

	session.outputCallback(TranslatedEvent(toJson(SessionInitEvent(model: "claude-sonnet-5-5")), null));
	assert(runner.usageModelForTask(tid) == "sonnet");
	assert(publishedModels == [null, null, "sonnet"]);

	session.outputCallback(TranslatedEvent(toJson(SessionMetadataEvent(model: "claude-opus-4-8")), null));
	assert(runner.usageModelForTask(tid) == "opus");
	assert(publishedModels == [null, null, "sonnet", "opus"]);

	agent.setModelAliases(["large": ModelSpec(ModelSpecFields("fable"))]);
	assert(runner.usageModelForTask(tid) == "opus");
	publishedModels = null;
	runner.removeSession(tid);
	assert(runner.sessionForTask(tid) is null);
	assert(publishedModels.length && publishedModels[0] == "fable",
		"The first stopped publication must use the current configured model");
}

@("Mapped session usage is complete at the first possible catalog flush")
unittest
{
	import core.time : MonoTime;
	import std.typecons : Tuple;
	import cydo.workflow.usage.service : PlanUsageService;

	static class UsageTestSession : YieldGateTestSession, PlanUsageSource
	{
		@property void onPlanUsage(void delegate(PlanUsageReport) callback) {}
		@property void onPlanUsageRejected(void delegate(string) callback) {}
		Promise!PlanUsageReport requestPlanUsage() { assert(0, "Unexpected usage poll"); }
		@property bool planUsageAvailable() { return false; }
		@property string planUsageUnsupportedReason() { return "test"; }
	}

	enum tid = 1;
	auto scratch = TestDir("cydo-map-usage-publication");
	auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path);
	auto catalog = gitMetadataTaskCatalog(fixture, "task_types: {worker: {model_class: large}}");
	TaskTable tasks;
	tasks[tid] = TaskData(tid, "local", scratch.path);
	tasks[tid].agentName = "claude";
	tasks[tid].taskType = "worker";
	tasks[tid].status = TaskStatus.active;
	auto agent = new LinkedWorktreeSandboxTestAgent;
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", scratch.path);
	configureControllableSessionHost(runner.host_, agent);
	tasks[tid].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));

	alias Usage = Tuple!(string, string);
	Usage[] observations;
	void observe()
	{
		if (runner.sessionForTask(tid) !is null)
			observations ~= Usage(runner.usageAgentForTask(tid), runner.usageModelForTask(tid));
	}
	auto service = new PlanUsageService((string) { observe(); },
		delegate void delegate()(MonoTime, void delegate()) { return () {}; },
		() => MonoTime(1), () => 100L,
		(string, PlanUsageReport, long) {}, name => name);
	runner.host_.usageSessionStarted = &service.sessionStarted;
	runner.host_.usageSessionEnded = &service.sessionEnded;
	runner.host_.catalogChanged = (int) { observe(); };
	runner.host_.resourceOwnerBindingChanged = (int) { observe(); };
	runner.host_.broadcastHistoryOperations = (int) { observe(); };
	service.catalogChanged = runner.host_.catalogChanged;

	auto session = new UsageTestSession;
	runner.installResourceTestOwner(tid, session, agent, NativeHistoryProfile(AgentDriver.claude, scratch.path),
		SessionConfig(model: "claude-opus-4-8"));
	assert(observations.length >= 2);
	foreach (index, usage; observations)
		assert(usage == Usage("claude", "opus"),
			"Mapped catalog observation " ~ index.to!string ~ " has incomplete usage");
	runner.removeSession(tid);
	assert(runner.usageAgentForTask(tid) == "claude");
}

@("An applied live pair updates only the owning session and resets with a new binding")
unittest
{
	import std.typecons : nullable;

	auto task = TaskData(1, "local", "/workspace");
	task.overrides = TaskOverrides(model_class: nullable("selected"));
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(getTask: id => &task));
	auto owner = new YieldGateTestSession;
	auto replacement = new YieldGateTestSession;
	runner.mapTestSession(1, owner, sessionConfig: SessionConfig(model: "original", effort: "medium"),
		appliedOverrides: task.overrides);
	auto binding = runner.sessionBinding(1);
	assert(binding.liveModel.appliedOverrides == task.overrides);
	assert(runner.modelApplied(1, owner, ModelSpec(ModelSpecFields("original", "low"))));
	assert(binding.sessionConfig.model == "original" && binding.sessionConfig.effort == "low");
	assert(runner.modelApplied(1, owner, ModelSpec(ModelSpecFields("changed", "low"))));
	assert(binding.sessionConfig.model == "changed" && binding.sessionConfig.effort == "low");
	binding.liveModel.phase = LiveModelStatus.refused;
	runner.unmapTestSession(1);
	runner.mapTestSession(1, replacement, sessionConfig: SessionConfig(model: "restart", effort: "high"));
	assert(!runner.modelApplied(1, owner, ModelSpec(ModelSpecFields("stale", "low"))));
	auto resumed = runner.liveModelView(1).get;
	assert(resumed.status == LiveModelStatus.synced && resumed.model == "restart" && resumed.effort == "high");
	runner.unmapTestSession(1);
}

@("Antigravity Resume waits for the input observer after launch has settled")
unittest
{
	import cydo.agent.drivers.agy : withAgyResumeForTest;

	InputState[] publications;
	bool[] pending;
	bool settled;
	withAgyResumeForTest((session, replyToLoad) {
		auto task = TaskData(1, "local", "/workspace");
		TaskSessionRunner runner;
		runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: tid => &task,
			catalogChanged: (int tid) {
				if (session.inputState == InputState.ready && tid in runner.sessions_)
				{
					publications ~= session.publishedInputState;
					pending ~= runner.sessions_[1].startup !is null;
				}
			},
		));
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Alive));
		runner.mapSession(1, TaskSessionRunner.SessionBinding(session));
		runner.sessions_[1].startup = new Promise!void;
		replyToLoad();
		settled = runner.sessions_[1].startup is null;
		runner.unmapSession(1);
	});
	assert(publications == [InputState.starting, InputState.ready] && pending == [true, true],
		"Resume settled at the synchronous launch-settled notification before the input observer advanced");
	assert(settled);
}

@("Codex Resume waits for published readiness after the route-ready callback")
unittest
{
	import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest, readyCodexSessionForTest;

	auto task = TaskData(1, "local", "/workspace");
	InputState[] publications;
	void delegate(int) confirmedExit;
	auto session = makeUnattachedCodexSessionForTest(1, SessionConfig.init, confirmedExit);
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: tid => &task,
		catalogChanged: (int tid) { publications ~= session.publishedInputState; },
	));
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Alive));
	runner.mapSession(1, TaskSessionRunner.SessionBinding(session));
	auto startup = new Promise!void;
	runner.sessions_[1].startup = startup;
	bool routeReady;
	readyCodexSessionForTest(session, {
		routeReady = true;
		assert(session.inputState == InputState.ready && session.publishedInputState == InputState.starting);
		assert(runner.sessions_[1].startup is startup,
			"Resume settled before its readiness sample was published");
	});
	assert(routeReady && runner.sessions_[1].startup is null);
	assert(publications.length && publications[$ - 1] == InputState.ready);
	runner.unmapSession(1);
}

@("Replacing a task session transfers snapshot publication to the new session")
unittest
{
	static class PublishedStateTestSession : YieldGateTestSession
	{
		void delegate() publish;
		bool killable = true;

		override @property bool canKill() const { return killable; }
		override @property void onPublishedStateChanged(void delegate() callback) { publish = callback; }

		void observeReap()
		{
			killable = false;
			if (publish !is null)
				publish();
		}
	}

	enum tid = 1;
	auto scratch = TestDir("cydo-published-state-runner");
	auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path);
	auto catalog = gitMetadataTaskCatalog(fixture, "task_types: {worker: {model_class: large}}");
	TaskTable tasks;
	tasks[tid] = TaskData(tid, "local", scratch.path);
	tasks[tid].agentName = "claude";
	tasks[tid].taskType = "worker";
	tasks[tid].status = TaskStatus.active;
	auto agent = new ClaudeCodeAgent;
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", scratch.path);
	configureControllableSessionHost(runner.host_, agent);
	tasks[tid].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));

	int[] published;
	runner.host_.catalogChanged = (int id) { published ~= id; };
	auto profile = NativeHistoryProfile(AgentDriver.claude, scratch.path);
	auto first = new PublishedStateTestSession;
	runner.installControllableSession(tid, first, agent, profile, "");
	assert(first.publish !is null);

	auto second = new PublishedStateTestSession;
	runner.installControllableSession(tid, second, agent, profile, "");
	published = null;

	first.observeReap();
	assert(first.publish is null && published.length == 0);

	// Reaping can change Kill eligibility while the task is already ending.
	tasks[tid].ending = true;
	second.observeReap();
	assert(published == [tid]);
}

unittest // Native title callbacks forward only for the task's current session while running.
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	static class NativeTitleTestSession : YieldGateTestSession, NativeTitleSource
	{
		void delegate(string) nativeTitleCallback;

		@property void onNativeTitle(void delegate(string) callback)
		{
			nativeTitleCallback = callback;
		}
	}

	static class NativeTitleMarkerTestAgent : ClaudeCodeAgent, NativeTitleAgent {}

	enum tid = 1;
	auto scratch = TestDir("cydo-native-title-runner");
	auto fixture = GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path);
	auto catalog = gitMetadataTaskCatalog(fixture, "task_types: {worker: {model_class: large}}");
	TaskTable tasks;
	tasks[tid] = TaskData(tid, "local", scratch.path);
	tasks[tid].agentName = "claude";
	tasks[tid].taskType = "worker";
	tasks[tid].status = TaskStatus.active;
	auto agent = new NativeTitleMarkerTestAgent;
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", scratch.path);
	configureControllableSessionHost(runner.host_, agent);
	tasks[tid].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));

	bool shuttingDown;
	runner.host_.shuttingDown = () => shuttingDown;
	string[] observed;
	runner.host_.nativeTitleObserved = (int id, string title) {
		assert(id == tid);
		observed ~= title;
	};

	auto broken = collectException!Exception(runner.installControllableSession(
		tid, new YieldGateTestSession, agent,
		NativeHistoryProfile(AgentDriver.claude, scratch.path), ""));
	assert(broken !is null
		&& broken.msg.canFind("A native-title agent created a session without a native title source"));
	assert(runner.sessionForTask(tid) is null);
	assert(tasks[tid].sessionIncarnation == 0);

	auto first = new NativeTitleTestSession;
	runner.installControllableSession(tid, first, agent,
		NativeHistoryProfile(AgentDriver.claude, scratch.path), "");
	const firstIncarnation = tasks[tid].sessionIncarnation;
	first.nativeTitleCallback("First title");
	assert(observed == ["First title"]);

	// Rejecting a broken replacement leaves the prior mapping and incarnation intact.
	auto brokenReplacement = collectException!Exception(runner.installControllableSession(
		tid, new YieldGateTestSession, agent,
		NativeHistoryProfile(AgentDriver.claude, scratch.path), ""));
	assert(brokenReplacement !is null
		&& brokenReplacement.msg.canFind("A native-title agent created a session without a native title source"));
	assert(runner.sessionForTask(tid) is first);
	assert(tasks[tid].sessionIncarnation == firstIncarnation);
	first.nativeTitleCallback("Still mapped");
	assert(observed == ["First title", "Still mapped"]);

	auto second = new NativeTitleTestSession;
	runner.installControllableSession(tid, second, agent,
		NativeHistoryProfile(AgentDriver.claude, scratch.path), "");
	first.nativeTitleCallback("Stale title");
	second.nativeTitleCallback("Replacement title");
	assert(observed == ["First title", "Still mapped", "Replacement title"]);

	shuttingDown = true;
	second.nativeTitleCallback("Shutdown title");
	assert(observed == ["First title", "Still mapped", "Replacement title"]);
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

version (unittest) package(cydo) final class MemoryExitFixture
{
	import cydo.runtime.config.limits : MemorySize;
	import cydo.runtime.launch.types : AgentScope;

	private TaskTable ownedTasks;
	private TaskTable* taskTable;
	@property ref TaskTable tasks() { return *taskTable; }
	TaskSessionRunner runner;
	DeferredExitTestAgent agent;
	bool shuttingDown;
	bool pendingQuestion;
	MemoryKillNotice[] nudges;
	string[] terminalResults, terminalFailures;
	string[] diagnostics;
	TaskDiagnosticSeverity[] diagnosticSeverities;
	string[] heldReapSubjects;
	int[] exitCodes;

	this(string root, TaskStatus status, string nativeId = "existing-session", bool startSession = true,
		bool onYield = false, TaskTable* sharedTasks = null)
	{
		taskTable = sharedTasks is null ? &ownedTasks : sharedTasks;
		auto fixture = GitMetadataLaunchFixture(root: root, workspaceRoot: root);
		auto types = "task_types:\n  runner:\n    model_class: large\n";
		if (onYield)
			types ~= "    on_yield: {task_type: next, prompt_template: prompts/blank.md}\n"
				~ "  next: {model_class: large}\n";
		auto catalog = gitMetadataTaskCatalog(fixture, types);
		agent = new DeferredExitTestAgent;
		prepareHistoryIndexForTest(agent, NativeHistoryProfile(agent.driver, buildPath(root, "claude-profile")));
		runner = gitMetadataTestRunner(taskTable, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", root);
		with (runner.host_)
		{
			agentForTask = (int tid) => agent;
			taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
			pauseUnavailableReason = () => cast(string) null;
			shuttingDown = () => this.shuttingDown;
			catalogChanged = (int tid) {};
			broadcastTask = (int tid, TranslatedEvent event) {
				import std.json : parseJSON;
				auto json = parseJSON(event.translated);
				switch (json["type"].str)
				{
					case "cydo/task_diagnostic":
						assert(json["severity"].str == "info");
						heldReapSubjects ~= json["subject"].str;
						break;
					case "process/exit":
						exitCodes ~= cast(int) json["code"].integer;
						break;
					default: break;
				}
			};
			hasLiveBatchOwner = (int tid) => true;
			hasOutstandingWork = (int tid) => false;
			hasPendingChildQuestion = (int tid) => pendingQuestion;
			sendPendingChildAnswerReminder = (int tid, AgentSession target) => false;
			pump = (int tid) => false;
			unparkMailbox = (int tid) {};
			touchAndPersistLastActive = (int tid) {};
			ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
			finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
			ingestTranscriptRows = (int tid, const(string)[] rows) {};
			acknowledgeNativeSubmission = (int tid, string uuid, string rawLine) {};
			completeNativeSubmission = (int tid, string uuid, string rawLine) {};
			stopJsonlWatch = (int tid) {};
			failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {
				if (!plannedContinuation)
					pendingQuestion = false;
			};
			failPendingPermissionPromptOnExit = (int tid) {};
			resetHistoryWatermarkAfterExit = (int tid) {};
			persistResultText = (int tid, string result) {};
			persistYieldedOutcome = (int tid, string result) {};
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
				terminalFailures ~= tasks[tid].failureText;
				return true;
			};
			appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {
				diagnostics ~= subject ~ "\n" ~ body;
				diagnosticSeverities ~= severity;
			};
			sendMemoryKillResume = (int tid, AgentSession target, TurnClaim claim, MemoryKillNotice notice) {
				assert(target is runner.sessionForTask(tid));
				nudges ~= notice;
				tasks[tid].acceptTurn(claim);
				return resolve(SubmissionOutcome());
			};
		}
		if (sharedTasks is null)
			addTask(1, status, nativeId, startSession);
		else
			initializeTask(1, status, nativeId, startSession);
	}

	void addTask(int tid, TaskStatus status, string nativeId = "existing-session", bool startSession = true)
	{
		tasks[tid] = TaskData(tid, "local", "");
		tasks[tid].firstSubmissionAccepted = status != TaskStatus.pending;
		initializeTask(tid, status, nativeId, startSession);
	}

	private void initializeTask(int tid, TaskStatus status, string nativeId, bool startSession)
	{
		auto task = &tasks[tid];
		task.taskType = "runner";
		task.agentName = "claude";
		task.agentSessionId = nativeId;
		task.status = status;
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Dead));
		if (startSession)
		{
			runner.resumeTask(tid).ignoreResult();
			drainNextTicks();
			assert(runner.sessionForTask(tid) !is null);
		}
	}

	@property TaskData* task() { return 1 in tasks; }

	void exit(bool attributed = true, int tid = 1)
	{
		auto task = &tasks[tid];
		auto session = cast(DeferredExitTestSession) runner.sessionForTask(tid);
		assert(session !is null);
		if (attributed)
		{
			AgentScope memoryScope;
			memoryScope.memory.max = MemorySize.fromString("1G");
			auto scopedSandbox = task.launch.sandboxCopyForTest;
			scopedSandbox.agentScope = memoryScope;
			task.installLaunch(testLaunchVariant(task.launch, null, null, &scopedSandbox));
			session.memoryKillAtExit = MemoryKill(MemoryKiller.kernelTaskLimit, 1);
		}
		session.exit(-9);
		drainNextTicks();
	}
}

@("Explicit End during startup rejects Start without a reported startup failure")
unittest
{
	import cydo.agent.session : startFailureReported;

	auto scratch = TestDir("end-during-startup");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.alive);
	fixture.runner.host_.hasLiveBatchOwner = (int) => false;
	auto session = fixture.agent.sessions[0];
	session.starting = true;
	Exception rejection;
	fixture.runner.startTask(1).then({
		assert(false, "Start succeeded before the session became ready");
	}, (Exception error) { rejection = error; }).ignoreResult();

	fixture.runner.endTask(1);
	drainNextTicks();
	assert(session.endModes == [EndMode.finishTurn] && rejection is null);
	session.failureAtExit = "Startup interrupted";
	session.exit(0);
	drainNextTicks();

	assert(cast(SessionSubmissionCancelled) rejection && rejection.msg == "Startup interrupted");
	assert(!startFailureReported(rejection));
	assert(fixture.diagnostics.length == 0);
}

version (unittest) private final class AdmissionTestSession : YieldGateTestSession, ToolAdmissionSession
{
	private ToolAdmission admission_;
	@property void onToolAdmission(ToolAdmission callback) { admission_ = callback; }
	Promise!void admitTool(ToolAdmissionRequest request) { return admission_(request); }
}

version (unittest) private final class AdmissionTestAgent : ClaudeCodeAgent
{
	AdmissionTestSession[int] sessions;

	override string executableName(const(string[string]) env) { return "/bin/true"; }

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config)
	{
		return sessions[tid] = new AdmissionTestSession;
	}
}

/// Three tasks writing one worktree, launched by the real runner so that it
/// wires their permission gate. Task 2 holds the worktree through its turn.
version (unittest) private final class AdmissionGateFixture
{
	import cydo.domain.tasks.model : withTestProcessQueue;

	MemoryExitFixture base;
	AdmissionTestAgent agent;
	ConditionWaits waits;

	static struct Request
	{
		bool admitted, denied;
		bool liveAtAllow;
		int holderAtAllow;
	}

	this(string root)
	{
		base = new MemoryExitFixture(root, TaskStatus.active, "existing-session", false);
		agent = new AdmissionTestAgent;
		prepareHistoryIndexForTest(agent,
			NativeHistoryProfile(agent.driver, buildPath(root, "claude-profile")));
		waits = new ConditionWaits(ConditionWaitsHost.init);
		base.tasks[1].worktreeTid = 99;
		foreach (tid; [2, 3])
		{
			base.addTask(tid, TaskStatus.active, "session-" ~ tid.to!string, false);
			base.tasks[tid].worktreeTid = 99;
		}
		configureControllableSessionHost(runner.host_, agent);
		runner.host_.snapshotTaskIds = () => [1, 2, 3];
		runner.host_.conditionWaits = () => waits;
		runner.installTestWorktreeLock(base.tasks);
		foreach (tid; [1, 2, 3])
		{
			runner.resumeTask(tid).ignoreResult();
			drainNextTicks();
		}
		base.tasks[2].observeTurn();
		sweep();
		assert(holder == 2);
	}

	@property TaskSessionRunner runner() { return base.runner; }
	@property int holder() { return runner.worktreeLock.holder(99); }

	void sweep()
	{
		drainNextTicks();
		runner.worktreeLock.checkQuiet();
	}

	void endHolderTurn()
	{
		base.tasks[2].closeTurnForTest();
		sweep();
	}

	Request* request(int tid, string item)
	{
		auto state = new Request;
		agent.sessions[tid].admitTool(ToolAdmissionRequest(item, null, new ToolAdmissionCancellation))
			.then(() {
				state.admitted = true;
				state.liveAtAllow = base.tasks[tid].turns.admittedTool;
				state.holderAtAllow = holder;
			}, (Exception error) { state.denied = true; }).ignoreResult();
		drainNextTicks();
		return state;
	}

	void toolResult(int tid, string item)
	{
		agent.sessions[tid].outputCallback(TranslatedEvent(
			`{"type":"item/result","item_id":"` ~ item ~ `","content":""}`, null));
		drainNextTicks();
	}
}

@("Native permission admission uses the session launch setting until exit")
unittest
{
	auto scratch = TestDir("admission-gate-reload");
	auto f = new AdmissionGateFixture(scratch.path);

	f.base.tasks[3].overrides = TaskOverrides(read_only: nullable(true));
	auto held = f.request(3, "launched-writer");
	assert(!held.admitted && f.holder == 2);
	f.agent.sessions[3].exit(0);
	f.sweep();
	assert(held.denied && !held.admitted && f.holder == 2);

	f.runner.resumeTask(3).ignoreResult();
	f.sweep();
	auto reader = f.request(3, "launched-reader");
	assert(reader.admitted && f.holder == 2);
	f.base.tasks[3].overrides = TaskOverrides.init;
	assert(f.request(3, "still-reader").admitted && f.holder == 2);
}

@("A held permission is live when allowed and pins the worktree until its result or process exit")
unittest
{
	foreach (exit; [false, true])
	{
		auto scratch = TestDir("admission-gate");
		auto f = new AdmissionGateFixture(scratch.path);
		auto holderTool = f.request(2, "holder-tool");
		assert(holderTool.admitted && !holderTool.denied);
		f.toolResult(2, "holder-tool");


		auto held = f.request(1, "held-tool");
		assert(!held.admitted && !held.denied && !f.base.tasks[1].turns.admittedTool && f.holder == 2);
		f.endHolderTurn();
		assert(held.admitted && held.liveAtAllow && held.holderAtAllow == 1);

		// Task 1 has no open turn. Only its running tool keeps the worktree.
		auto next = f.request(3, "next-tool");
		assert(!next.admitted && f.holder == 1);
		if (exit)
		{
			f.agent.sessions[1].exit(-9);
			drainNextTicks();
		}
		else
			f.toolResult(1, "held-tool");
		assert(!f.base.tasks[1].turns.admittedTool);
		assert(next.admitted && f.holder == 3);
	}
}

@("Two pending permissions of one task join one place in the worktree queue")
unittest
{
	auto scratch = TestDir("admission-gate");
	auto f = new AdmissionGateFixture(scratch.path);
	auto first = f.request(1, "first");
	auto other = f.request(3, "other");
	auto second = f.request(1, "second");
	assert(!first.admitted && !other.admitted && !second.admitted);
	f.endHolderTurn();
	assert(first.admitted && second.admitted && !other.admitted && f.holder == 1);
	f.toolResult(1, "first");
	assert(!other.admitted && f.holder == 1);
	f.toolResult(1, "second");
	assert(other.admitted && f.holder == 3);
}

@("Interrupt, End now and Kill deny a held permission, which never runs afterwards")
unittest
{
	foreach (action; ["none", "interrupt", "end", "end now", "kill"])
	{
		auto scratch = TestDir("admission-gate");
		auto f = new AdmissionGateFixture(scratch.path);
		// End waits for the open turn to settle instead of closing at once.
		f.base.tasks[1].observeTurn();
		auto held = f.request(1, "held-tool");
		assert(!held.admitted && !held.denied);
		if (action == "interrupt")
			f.runner.interruptTask(1);
		else if (action == "end" || action == "end now")
		{
			f.runner.requestTaskEnd(1);
			if (action == "end now")
				f.runner.requestTaskEnd(1);
		}
		else if (action == "kill")
			assert(f.runner.killTaskTree(1, (int) => true).length == 0);
		drainNextTicks();
		const allowed = action == "none" || action == "end";
		assert(held.denied == !allowed && !held.admitted, action);
		auto late = action == "end" ? f.request(1, "late-tool") : null;

		f.base.tasks[1].closeTurnForTest();
		f.endHolderTurn();
		assert(held.admitted == allowed, action);
		assert(f.base.tasks[1].turns.admittedTool == allowed, action);
		if (late !is null)
			assert(late.admitted);
	}
}

@("Interrupt denies a permission its turn emitted earlier, and the next turn's requests work")
unittest
{
	foreach (holding; [true, false])
	{
		auto scratch = TestDir("interrupt-late-tool");
		auto f = new AdmissionGateFixture(scratch.path);
		auto task = &f.base.tasks[2];
		auto session = f.agent.sessions[2];
		f.runner.host_.hasLiveBatchOwner = (int tid) => false;
		f.runner.host_.onTaskTurnCompletedAlive = (int tid) { task.status = TaskStatus.alive; };
		if (!holding)
		{
			// Task 2 works in a turn of its own while task 1 has the worktree.
			f.endHolderTurn();
			f.base.tasks[1].observeTurn();
			f.sweep();
			task.observeTurn();
			f.sweep();
			assert(f.holder == 1);
		}
		auto sent = holding ? f.request(2, "allow-sent") : null;
		auto unsent = new ToolAdmissionCancellation;
		if (holding)
		{
			session.admitTool(ToolAdmissionRequest("allow-unsent", null, unsent)).ignoreResult();
			assert(sent.admitted && unsent.maySend());
		}

		f.runner.interruptTask(2);
		auto late = f.request(2, "late");
		assert(late.denied && !late.admitted && !f.runner.worktreeLock.queued(2));
		if (holding)
		{
			// The driver withdraws an allow it has yet to send. One that is out
			// keeps its pin until the tool's result.
			assert(!unsent.maySend());
			unsent.cancel();
			assert(task.turns.admittedTool);
			f.toolResult(2, "allow-sent");
		}
		assert(!task.turns.admittedTool);

		session.outputCallback(TranslatedEvent(
			`{"type":"turn/result","subtype":"interrupted","end_reason":"interrupted","is_error":false,"result":""}`, null));
		drainNextTicks();
		assert(!task.turns.turnOpen && !task.turns.interrupting);
		session.outputCallback(TranslatedEvent(
			`{"type":"item/started","item_id":"next","item_type":"text"}`, null));
		drainNextTicks();
		assert(task.turns.turnOpen);
		auto next = f.request(2, "next-turn");
		assert(!next.denied && next.admitted == holding);
	}
}

@("Copilot keeps a sent permission pinned until its tool result or its interrupted turn result")
unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent, TestCopilotEchoOrder;

	foreach (reportsToolResult; [true, false])
	{
		auto scratch = TestDir("copilot-interrupt-pin");
		auto f = new AdmissionGateFixture(scratch.path);
		auto test = new TestCopilotEchoOrder(false);
		scope (exit) test.confirmedExit(0);
		auto task = &f.base.tasks[2];
		f.runner.mapTestSession(2, test.session, new CopilotAgent);
		test.session.onToolAdmission = request => f.runner.admitNativeTool(2, 2, test.session, request);
		int results;
		test.session.onOutput = (TranslatedEvent event) {
			f.runner.observeTestOutput(2, event);
			if (translatedEventHead(event.translated).type == "turn/result")
			{
				task.recordTurnResult(TurnResult.init, true);
				++results;
			}
		};
		test.connection.respond(test.request, test.success());
		test.echo();
		test.event("assistant.turn_start", "start", `{"turnId":"0"}`);
		test.event("tool.execution_start", "tool-start",
			`{"toolCallId":"native-id","toolName":"create","arguments":{"path":"/work/file","file_text":"created"}}`);
		assert(f.runner.canWrite(2, test.session));
		test.event("permission.requested", "permission",
			`{"requestId":"permission-id","permissionRequest":{"kind":"write","toolCallId":"native-id"}}`);
		f.sweep();
		auto allow = test.connection.takeRequest("session.permissions.handlePendingPermissionRequest");
		assert(toJson(allow.params).canFind("approve-once"), toJson(allow.params));
		auto accepted = test.success();
		accepted.result = jsonParse!(typeof(accepted.result))(`{"success":true}`);
		test.connection.respond(allow, accepted);
		auto peer = f.request(3, "peer");
		assert(task.turns.admittedTool && f.holder == 2 && !peer.admitted);

		f.runner.interruptTask(2);
		auto abort = test.connection.takeRequest("session.abort");
		test.connection.respond(abort, test.success());
		f.sweep();
		assert(test.connection.sentMessages.length == 0);
		assert(task.turns.admittedTool && f.holder == 2 && !peer.admitted && results == 0);

		if (reportsToolResult)
		{
			test.event("tool.execution_complete", "tool-end",
				`{"toolCallId":"native-id","success":true,"result":"created"}`);
			f.sweep();
			assert(!task.turns.admittedTool && !peer.admitted);
		}
		// Copilot history fixtures contain abort/turn_end/idle with no tool
		// completion for an interrupted tool.
		test.event("abort", "abort");
		test.event("assistant.turn_end", "end", `{"turnId":"0"}`);
		test.idle("end");
		f.sweep();
		assert(results == 1 && !task.turns.admittedTool);
		assert(test.connection.sentMessages.length == 0);
		assert(peer.admitted && f.holder == 3);
	}
}

@("Interrupt fencing clears at process exit and never marks an idle session")
unittest
{
	foreach (open; [true, false])
	{
		auto scratch = TestDir("interrupt-reset");
		auto f = new AdmissionGateFixture(scratch.path);
		auto task = &f.base.tasks[2];
		auto session = f.agent.sessions[2];
		f.runner.host_.hasLiveBatchOwner = (int) => false;
		if (!open)
			f.endHolderTurn();
		f.runner.interruptTask(2);
		assert(task.turns.interrupting == open);

		if (open)
		{
			// A steer accepted into the open turn has the same generation.
			const generation = task.turns.generation;
			task.acceptTurn(f.runner.claimTurn(2, TurnPurpose.userWork));
			assert(task.turns.generation == generation);
			assert(f.request(2, "steer-in-interrupted-turn").denied);
			session.exit(0);
			f.sweep();
			assert(!task.turns.interrupting && f.runner.sessionForTask(2) is null);
			auto claim = f.runner.claimTurn(2, TurnPurpose.userWork);
			f.runner.wakeSession(2, (AgentSession) {
				task.acceptTurn(claim);
				return resolve();
			}, userReopen: true).ignoreResult();
			f.sweep();
		}
		else
		{
			task.acceptTurn(f.runner.claimTurn(2, TurnPurpose.userWork));
			f.sweep();
		}
		assert(task.turns.turnOpen && !task.turns.interrupting);
		assert(f.request(2, "next-open-turn").admitted);
	}
}

@("Plain End keeps a working holder and leaves its peer queued")
unittest
{
	auto scratch = TestDir("end-lock");
	auto f = new AdmissionGateFixture(scratch.path);
	auto waiting = f.request(1, "peer-tool");
	f.runner.requestTaskEnd(2);
	f.sweep();
	assert(f.base.tasks[2].turns.turnOpen && f.base.tasks[2].turns.endRequested);
	assert(f.holder == 2 && !waiting.admitted && !waiting.denied);
}

@("End now and Kill keep a working holder until its open-turn process exits")
unittest
{
	foreach (kill; [false, true])
	{
		auto scratch = TestDir("end-exit-lock");
		auto f = new AdmissionGateFixture(scratch.path);
		auto waiting = f.request(1, "peer-tool");
		if (kill)
			assert(f.runner.killTaskTree(2, (int) => true).length == 0);
		else
		{
			f.runner.requestTaskEnd(2);
			f.runner.requestTaskEnd(2);
		}
		f.sweep();
		assert(f.base.tasks[2].turns.turnOpen);
		assert(f.holder == 2 && !waiting.admitted);
		assert(f.request(2, "late-tool").denied);
		f.agent.sessions[2].exit(kill ? -9 : 0);
		f.sweep();
		assert(waiting.admitted && f.holder == 1);
	}
}

@("An End fix-up reenters its grant or waits behind another writer")
unittest
{
	foreach (tid; [2, 1])
	{
		auto scratch = TestDir("end-fixup-lock");
		auto f = new AdmissionGateFixture(scratch.path);
		auto task = &f.base.tasks[tid];
		task.requestTurnEnd();
		// The scan finished before sending a remediation turn.
		task.closeTurnForTest();
		int started;
		f.runner.host_.markYieldGateNagged = (int, string) {};
		f.runner.host_.requestYieldGateRetry = (int retryTid, GateFinding) {
			assert(retryTid == tid && f.holder == tid);
			++started;
			task.observeTurn();
		};
		f.runner.refuseYield(tid, GateFinding.init);
		if (tid == 1)
		{
			assert(started == 0 && f.runner.worktreeLock.queued(tid));
			f.endHolderTurn();
		}
		else
		{
			auto peer = f.request(1, "peer");
			assert(!peer.admitted && f.holder == tid);
		}
		assert(started == 1 && f.holder == tid);
	}
}

@("Restart grants a sleeping writer first and resumes in-flight writers one at a time")
unittest
{
	auto scratch = TestDir("restart-lock");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "session-1", false);
	fixture.addTask(2, TaskStatus.sleeping, "session-2", false);
	fixture.addTask(3, TaskStatus.active, "session-3", false);
	foreach (tid; [1, 2, 3])
		fixture.tasks[tid].worktreeTid = 99;
	// Startup refuses a sleeping task without its recorded wait.
	fixture.tasks[2].conditionWait = Nullable!ConditionWaitState(ConditionWaitState(startedAt: 1));
	// The condition wait itself stays unarmed, so it does not wake during the test.
	auto waits = new ConditionWaits(ConditionWaitsHost(
		getTask: (int tid) => tid in fixture.tasks,
		shuttingDown: () => true,
	));
	auto runner = fixture.runner;
	runner.host_.snapshotTaskIds = () => [1, 2, 3];
	runner.host_.conditionWaits = () => waits;
	int[] nudged;
	runner.host_.sendSystemRestartNudge = (int tid, AgentSession target, TurnClaim claim, bool retry) {
		nudged ~= tid;
		fixture.tasks[tid].acceptTurn(claim);
		return resolve(SubmissionOutcome());
	};
	runner.installTestWorktreeLock(fixture.tasks);

	runner.resumeInFlightTasks();
	drainNextTicks();
	assert(runner.worktreeLock.holder(99) == 2 && nudged.length == 0);
	assert(runner.worktreeLock.queued(1) && runner.worktreeLock.queued(3));
	assert(fixture.agent.sessions.length == 0);

	fixture.tasks[2].status = TaskStatus.completed;
	drainNextTicks();
	assert(nudged == [1] && runner.worktreeLock.holder(99) == 1);
	assert(runner.worktreeLock.queued(3) && fixture.agent.sessions.length == 1);

	fixture.tasks[1].closeTurnForTest();
	drainNextTicks();
	assert(nudged == [1, 3] && runner.worktreeLock.holder(99) == 3);
}

@("A memory-killed writer resumes only once the worktree is free")
unittest
{
	auto scratch = TestDir("oom-lock");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	fixture.addTask(2, TaskStatus.active, "session-2");
	foreach (tid; [1, 2])
		fixture.tasks[tid].worktreeTid = 99;
	auto waits = new ConditionWaits(ConditionWaitsHost.init);
	auto runner = fixture.runner;
	runner.host_.snapshotTaskIds = () => [1, 2];
	runner.host_.conditionWaits = () => waits;
	runner.installTestWorktreeLock(fixture.tasks);
	fixture.tasks[2].observeTurn();
	drainNextTicks();
	assert(runner.worktreeLock.holder(99) == 2);

	fixture.exit();
	assert(runner.worktreeLock.queued(1) && runner.sessionForTask(1) is null);
	assert(fixture.agent.sessions.length == 2 && fixture.nudges.length == 0);

	fixture.tasks[2].closeTurnForTest();
	drainNextTicks();
	assert(runner.worktreeLock.holder(99) == 1);
	assert(fixture.agent.sessions.length == 3 && fixture.nudges.length == 1);
}

@("Pause keeps an open-turn holder's worktree until it is unpaused and the turn ends")
unittest
{
	auto scratch = TestDir("pause-lock");
	auto f = new AdmissionGateFixture(scratch.path);
	f.runner.host_.persistTaskPaused = (int tid, bool paused) {};
	f.runner.host_.pauseUnavailableReason = () => cast(string) null;
	f.runner.host_.pump = (int tid) => false;
	auto session = new YieldGateTestAgent.FreezerSession;
	f.runner.mapTestSession(2, session, f.agent);
	auto next = f.request(1, "next-tool");
	assert(!next.admitted && f.holder == 2);

	assert(f.runner.pauseTask(2) is null && f.base.tasks[2].paused && session.frozen);
	f.sweep();
	assert(f.holder == 2 && !next.admitted);

	assert(f.runner.unpauseTask(2) is null && !f.base.tasks[2].paused);
	drainNextTicks();
	f.sweep();
	assert(f.holder == 2 && !next.admitted);

	f.endHolderTurn();
	assert(f.holder == 1 && next.admitted);
}

@("A paused unmapped task passes its grant on, and Unpause admits it again")
unittest
{
	auto scratch = TestDir("paused-lock");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "session-1", false);
	fixture.addTask(2, TaskStatus.active, "session-2", false);
	fixture.addTask(3, TaskStatus.active, "session-3", false);
	foreach (tid; [1, 2, 3])
		fixture.tasks[tid].worktreeTid = 99;
	auto waits = new ConditionWaits(ConditionWaitsHost.init);
	auto runner = fixture.runner;
	runner.host_.snapshotTaskIds = () => [1, 2, 3];
	runner.host_.conditionWaits = () => waits;
	runner.host_.persistTaskPaused = (int tid, bool paused) {};
	runner.host_.pauseUnavailableReason = () => cast(string) null;
	runner.host_.pump = (int tid) => false;
	int[] nudged;
	runner.host_.sendSystemRestartNudge = (int tid, AgentSession target, TurnClaim claim, bool retry) {
		nudged ~= tid;
		fixture.tasks[tid].acceptTurn(claim);
		return resolve(SubmissionOutcome());
	};
	runner.installTestWorktreeLock(fixture.tasks);
	runner.resumeInFlightTasks();
	drainNextTicks();
	// Task 1 holds the worktree; tasks 2 and 3 wait to be resumed.
	assert(nudged == [1] && runner.worktreeLock.holder(99) == 1);
	assert(runner.worktreeLock.queued(2) && runner.worktreeLock.queued(3));

	assert(runner.pauseTask(2) is null && fixture.tasks[2].paused);
	fixture.tasks[1].closeTurnForTest();
	drainNextTicks();
	assert(nudged == [1, 3] && runner.worktreeLock.holder(99) == 3);
	assert(runner.worktreeLock.queued(2) && runner.sessionForTask(2) is null);

	assert(runner.unpauseTask(2) is null && !fixture.tasks[2].paused);
	drainNextTicks();
	assert(runner.worktreeLock.queued(2) && nudged == [1, 3]);
	fixture.tasks[3].closeTurnForTest();
	drainNextTicks();
	assert(nudged == [1, 3, 2] && runner.worktreeLock.holder(99) == 2);
}

version (unittest) private enum LockEvent { end, endNow, kill, cleanExit, crash, lost, interrupt, archive }

version (unittest) private void wireLockHost(TaskSessionRunner runner)
{
	runner.host_.closeToolCalls = (int tid) {};
	runner.host_.openToolCalls = (int tid) {};
	runner.host_.abandonTreeWork = (int tid) {};
	runner.host_.persistFailureText = (int tid, string text) {};
	runner.host_.persistTaskPaused = (int tid, bool paused) {};
}

/// Task 1 is the subject of each row. All sessions are mapped and idle, and
/// every yield probe stays pending, so an End scan can be observed.
version (unittest) private final class LockRowFixture
{
	AdmissionGateFixture f;
	AdmissionTestSession subject;
	Promise!YieldGitProbes probe;
	int spawned;

	this(string root)
	{
		f = new AdmissionGateFixture(root);
		subject = f.agent.sessions[1];
		wireLockHost(f.runner);
		probe = new Promise!YieldGitProbes;
		f.runner.host_.runYieldProbe = (YieldProbeInput, YieldGitProbes delegate() job) => probe;
		f.runner.host_.spawnContinuation = (int tid) {
			++spawned;
			assert(f.holder == tid);
			task(tid).pendingContinuation = null;
			auto claim = f.runner.claimTurn(tid, TurnPurpose.mainWork);
			f.runner.wakeSession(tid, (AgentSession) {
				task(tid).acceptTurn(claim);
				return resolve();
			}).ignoreResult();
		};
		foreach (tid; [1, 2, 3])
			f.base.tasks[tid].firstSubmissionAccepted = true;
		f.endHolderTurn();
		assert(f.holder == 0);
	}

	TaskData* task(int tid) { return &f.base.tasks[tid]; }

	void act(LockEvent event)
	{
		final switch (event)
		{
		case LockEvent.end:
			f.runner.requestTaskEnd(1);
			break;
		case LockEvent.endNow:
			f.runner.requestTaskEnd(1);
			f.runner.requestTaskEnd(1);
			break;
		case LockEvent.kill:
			assert(f.runner.killTask(1, true) is null);
			break;
		case LockEvent.cleanExit:
			f.agent.sessions[1].exit(0);
			break;
		case LockEvent.crash:
			f.agent.sessions[1].exit(1);
			break;
		case LockEvent.lost:
			f.agent.sessions[1].beginEnding(EndingCause.lost);
			f.agent.sessions[1].exit(-9);
			break;
		case LockEvent.interrupt:
			f.runner.interruptTask(1);
			break;
		case LockEvent.archive:
			f.runner.updateArchiveState(task(1), true, true);
			f.runner.updateArchiveState(task(1), true, false);
			break;
		}
		drainNextTicks();
	}

	/// Let a process that was asked to stop actually exit.
	void reap()
	{
		if (f.runner.sessionForTask(1) is subject)
			subject.exit(-9);
		drainNextTicks();
		f.sweep();
	}
}

/// Three mapped, idle writers of one worktree whose sessions can be paused.
version (unittest) private MemoryExitFixture pausableLockFixture(string root)
{
	auto fixture = new MemoryExitFixture(root, TaskStatus.active, "session-1");
	fixture.addTask(2, TaskStatus.active, "session-2");
	fixture.addTask(3, TaskStatus.active, "session-3");
	foreach (tid; [1, 2, 3])
		fixture.tasks[tid].worktreeTid = 99;
	auto waits = new ConditionWaits(ConditionWaitsHost.init);
	auto runner = fixture.runner;
	wireLockHost(runner);
	runner.host_.snapshotTaskIds = () => [1, 2, 3];
	runner.host_.conditionWaits = () => waits;
	runner.installTestWorktreeLock(fixture.tasks);
	return fixture;
}

@("Worktree admission survives or settles across task lifecycle events")
unittest
{
	void queuedOrigins()
	{
		import std.traits : EnumMembers;

		string[] failures;
		foreach (origin; EnumMembers!AdmissionOrigin)
			foreach (event; [LockEvent.endNow, LockEvent.crash,
				LockEvent.lost, LockEvent.interrupt, LockEvent.archive])
			{
				auto scratch = TestDir("lock-queued");
				auto r = new LockRowFixture(scratch.path);
				auto f = r.f;
				int[int] started, cancelled;
				void queue(int tid, AdmissionOrigin with_)
				{
					f.runner.admitWorktree(tid, with_, { ++started[tid]; }, { ++cancelled[tid]; });
				}
				r.task(2).observeTurn();
				f.sweep();
				assert(f.holder == 2);
				queue(1, origin);
				queue(3, AdmissionOrigin.child);
				const row = format!"queued %s / %s"(origin, event);
				void check(bool ok, string what)
				{
					if (!ok)
						failures ~= row ~ ": " ~ what;
				}

				r.act(event);
				if (event == LockEvent.crash || event == LockEvent.lost || event == LockEvent.endNow)
					r.reap();
				check(f.holder == 2, "the holder lost its grant");

				f.endHolderTurn();
				const interrupted = event == LockEvent.interrupt && origin == AdmissionOrigin.toolGate;
				const dropped = interrupted || event == LockEvent.endNow || event == LockEvent.archive
					|| (origin == AdmissionOrigin.toolGate
						&& (event == LockEvent.crash || event == LockEvent.lost));
				const starts = started.get(1, 0), cancels = cancelled.get(1, 0);
				if (dropped)
					check(starts == 0 && cancels == 1,
						format!"expected a cancellation, started %s cancelled %s"(starts, cancels));
				else
					check(starts == 1 && cancels == 0,
						format!"expected a grant, started %s cancelled %s"(starts, cancels));
				// Task 1's action, if it still runs, passes the grant on within the sweep.
				check(started.get(3, 0) == 1 && !f.runner.worktreeLock.queued(1)
					&& !f.runner.worktreeLock.queued(3) && f.holder != 1,
					format!"stale queue or grant, holder %s"(f.holder));
			}
		assert(!failures.length, failures.join("\n"));
	}

	void workingAndIdle()
	{
		enum State { starting, open, blocked, admitted, continuation, sleeping, endScan }
		struct Row { State state; LockEvent event; bool keeps; int spawns; }
		// `keeps`: the grant stays with task 1 until its process has exited or its
		// turn has settled.
		const rows = [
			Row(State.starting, LockEvent.kill), Row(State.starting, LockEvent.crash),
			Row(State.starting, LockEvent.lost),
			Row(State.open, LockEvent.end, true), Row(State.open, LockEvent.endNow, true),
			Row(State.open, LockEvent.kill, true), Row(State.open, LockEvent.crash),
			Row(State.open, LockEvent.lost), Row(State.open, LockEvent.interrupt, true),
			Row(State.blocked, LockEvent.endNow), Row(State.blocked, LockEvent.kill),
			Row(State.blocked, LockEvent.crash), Row(State.blocked, LockEvent.lost),
			Row(State.blocked, LockEvent.interrupt),
			Row(State.admitted, LockEvent.endNow, true), Row(State.admitted, LockEvent.kill, true),
			Row(State.admitted, LockEvent.crash), Row(State.admitted, LockEvent.lost),
			Row(State.admitted, LockEvent.interrupt, true),
			// CyDo is closing the session for an accepted SwitchMode: the successor
			// keeps the grant, even if the old process fails on its way out.
			Row(State.continuation, LockEvent.cleanExit, true, 1),
			Row(State.continuation, LockEvent.crash, true, 1),
			Row(State.sleeping, LockEvent.end), Row(State.sleeping, LockEvent.kill),
			Row(State.sleeping, LockEvent.interrupt, true),
			Row(State.endScan, LockEvent.endNow), Row(State.endScan, LockEvent.kill),
			Row(State.endScan, LockEvent.crash), Row(State.endScan, LockEvent.lost),
		];
		string[] failures;
		foreach (row; rows)
		{
			auto scratch = TestDir("lock-holder");
			auto r = new LockRowFixture(scratch.path);
			auto f = r.f;
			auto task = r.task(1);
			TurnClaim starting;
			const name = format!"%s / %s"(row.state, row.event);
			void check(bool ok, string what)
			{
				if (!ok)
					failures ~= name ~ ": " ~ what;
			}

			final switch (row.state)
			{
			case State.starting:
				f.runner.admitWorktree(1, AdmissionOrigin.diskCleanup,
					() { starting = f.runner.claimTurn(1, TurnPurpose.aside); }, () {});
				break;
			case State.open:
				task.observeTurn();
				break;
			case State.blocked:
				task.observeTurn();
				task.addLockCarrier("call", "Task");
				f.runner.observeTestOutput(1, TranslatedEvent(`{"type":"item/started","item_id":"call",`
					~ `"item_type":"tool_use","tool_server":"cydo","name":"Task"}`, null));
				break;
			case State.admitted:
				assert(f.request(1, "tool").admitted);
				break;
			case State.continuation:
				task.observeTurn();
				f.sweep();
				task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.switchMode, "next");
				f.runner.requestDead(1).ignoreResult();
				drainNextTicks();
				break;
			case State.sleeping:
				task.status = TaskStatus.sleeping;
				break;
			case State.endScan:
				f.runner.host_.hasLiveBatchOwner = (int tid) => false;
				f.runner.requestTaskEnd(1);
				assert(1 in f.runner.endScans_);
				break;
			}
			f.sweep();
			const free = row.state == State.blocked;
			assert(f.holder == (free ? 0 : 1), name);
			auto peer = f.request(3, "peer");
			assert(peer.admitted == free, name);

			r.act(row.event);
			if (row.keeps && !row.spawns)
				check(f.holder == 1 && !peer.admitted, "released before exit or settlement");

			if (row.event == LockEvent.interrupt)
			{
				// Only settlement of the interrupted work releases the grant.
				if (row.state == State.admitted)
					f.toolResult(1, "tool");
				if (row.state == State.sleeping)
					task.status = TaskStatus.alive;
				task.closeTurnForTest();
				f.sweep();
			}
			else if (row.event == LockEvent.end && row.state == State.open)
			{
				check(f.holder == 1, "plain End released a working holder");
				r.reap();
			}
			else
				r.reap();
			if (starting !is null)
			{
				// The driver rejects a submission its session did not accept.
				f.runner.settleClaim(1, starting, SubmissionOutcome(new Exception("Session ended")));
				f.sweep();
			}

			check(r.spawned == row.spawns, format!"spawned %s continuations"(r.spawned));
			if (row.spawns)
				check(f.holder == 1 && !peer.admitted, "the successor lost the grant");
			else
				check(peer.admitted && f.holder == 3,
					format!"stale grant or queue, holder %s"(f.holder));
			check(!f.runner.worktreeLock.queued(1) && !task.turns.admittedTool,
				"task 1 kept a queue entry or a tool pin");
		}
		assert(!failures.length, failures.join("\n"));
	}

	void heldPermission()
	{
		foreach (event; [LockEvent.crash, LockEvent.lost, LockEvent.archive])
		{
			auto scratch = TestDir("lock-held");
			auto r = new LockRowFixture(scratch.path);
			auto f = r.f;
			r.task(2).observeTurn();
			f.sweep();
			auto held = f.request(1, "held");
			assert(!held.admitted && !held.denied);
			r.act(event);
			f.endHolderTurn();
			assert(held.denied && !held.admitted && !r.task(1).turns.admittedTool, event.to!string);
			assert(!f.runner.worktreeLock.queued(1) && f.holder == 0, event.to!string);
		}
	}

	void pausedHolder()
	{
		foreach (action; ["unpause", "kill", "end now"])
		{
			auto scratch = TestDir("lock-paused-mapped");
			auto fixture = pausableLockFixture(scratch.path);
			auto runner = fixture.runner;
			auto session = fixture.agent.sessions[0];
			session.killable = true;
			fixture.tasks[1].observeTurn();
			drainNextTicks();
			int started;
			runner.admitWorktree(2, AdmissionOrigin.child, { ++started; }, { assert(false); });
			assert(runner.pauseTask(1) is null && session.frozen);
			drainNextTicks();
			assert(runner.worktreeLock.holder(99) == 1 && started == 0, action);

			if (action == "unpause")
				assert(runner.unpauseTask(1) is null);
			else
			{
				if (action == "kill")
					assert(runner.killTask(1, true) is null);
				else
				{
					runner.requestTaskEnd(1);
					runner.requestTaskEnd(1);
				}
				drainNextTicks();
				assert(runner.worktreeLock.holder(99) == 1 && started == 0, action);
				if (session.frozen)
					session.setFrozen(false);
				session.exit(-9);
			}
			drainNextTicks();
			if (action == "unpause")
			{
				assert(runner.worktreeLock.holder(99) == 1 && started == 0);
				fixture.tasks[1].closeTurnForTest();
				drainNextTicks();
			}
			assert(started == 1 && runner.worktreeLock.holder(99) != 1, action);
		}
	}

	void actionRefusals()
	{
		auto scratch = TestDir("lock-refusals");
		auto fixture = pausableLockFixture(scratch.path);
		auto runner = fixture.runner;
		auto task = &fixture.tasks[1];

		auto claim = runner.claimTurn(1, TurnPurpose.aside);
		assert(runner.pauseTask(1) == "Task is starting");
		runner.settleClaim(1, claim, SubmissionOutcome(new Exception("refused")));

		task.observeTurn();
		runner.requestTaskEnd(1);
		assert(runner.pauseTask(1) == "Task is ending");

		fixture.tasks[2].status = TaskStatus.completed;
		assert(runner.pauseTask(2) == "Task is not in flight");

		fixture.tasks[3].status = TaskStatus.sleeping;
		assert(collectException(runner.resumeTask(3)).msg == "Use Wake to end the wait");
		assert(!task.paused && !fixture.tasks[2].paused);
	}

	void pausedQueue()
	{
		foreach (action; ["unpause", "end", "kill", "delete", "archive", "shutdown"])
		{
			auto scratch = TestDir("lock-skipped");
			auto fixture = pausableLockFixture(scratch.path);
			auto runner = fixture.runner;
			// Only an unmapped task is skipped while paused.
			fixture.agent.sessions[1].exit(0);
			drainNextTicks();
			fixture.tasks[2].status = TaskStatus.active;
			fixture.tasks[1].observeTurn();
			drainNextTicks();
			int[] started, cancelled;
			foreach (tid; [2, 3])
			{
				const id = tid;
				runner.admitWorktree(id, AdmissionOrigin.delivery,
					((int t) => () { started ~= t; fixture.tasks[t].observeTurn(); })(id),
					((int t) => () { cancelled ~= t; })(id));
			}
			assert(runner.pauseTask(2) is null);
			fixture.tasks[1].closeTurnForTest();
			drainNextTicks();
			assert(started == [3] && runner.worktreeLock.queued(2));
			if (action != "unpause")
			{
				switch (action)
				{
				case "end": runner.requestTaskEnd(2); break;
				case "kill": assert(runner.killTask(2, true) is null); break;
				case "delete": runner.taskDeleted(fixture.tasks[2]); break;
				case "archive": runner.updateArchiveState(&fixture.tasks[2], true, true); break;
				case "shutdown": runner.shutdownSessions(); break;
				default: assert(false);
				}
				drainNextTicks();
				assert(cancelled == [2] && !runner.worktreeLock.queued(2), action);
				assert(started == [3], action);
				continue;
			}

			// Task 1 queues behind task 2's retained place.
			runner.admitWorktree(1, AdmissionOrigin.delivery, { started ~= 1; }, { assert(false); });
			assert(runner.unpauseTask(2) is null);
			drainNextTicks();
			assert(started == [3]);
			fixture.tasks[3].closeTurnForTest();
			drainNextTicks();
			assert(started == [3, 2]);
			fixture.tasks[2].closeTurnForTest();
			drainNextTicks();
			assert(started == [3, 2, 1]);
		}
	}

	void pauseEligibility()
	{
		foreach (mapped; [true, false])
		{
			auto scratch = TestDir("lock-pause-eligibility");
			auto fixture = pausableLockFixture(scratch.path);
			auto runner = fixture.runner;
			if (!mapped)
			{
				fixture.agent.sessions[1].exit(0);
				drainNextTicks();
				fixture.tasks[2].status = TaskStatus.active;
			}
			fixture.tasks[1].observeTurn();
			drainNextTicks();
			int started;
			runner.admitWorktree(2, AdmissionOrigin.delivery, { ++started; }, { assert(false); });
			assert(runner.pauseTask(2) is null);
			fixture.tasks[1].closeTurnForTest();
			drainNextTicks();
			assert(started == (mapped ? 1 : 0));
			if (!mapped)
				assert(runner.unpauseTask(2) is null);
			drainNextTicks();
			assert(started == 1 && !runner.worktreeLock.queued(2));
		}
	}

	void restart()
	{
		foreach (state; ["active", "killed", "completed", "paused"])
		{
			auto scratch = TestDir("lock-restart");
			auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "session-1", false);
			fixture.tasks[1].worktreeTid = 99;
			fixture.tasks[1].status = state == "killed" ? TaskStatus.failed
				: state == "completed" ? TaskStatus.completed : TaskStatus.active;
			fixture.tasks[1].paused = state == "paused";
			auto runner = fixture.runner;
			runner.host_.snapshotTaskIds = () => [1];
			runner.host_.conditionWaits = () => new ConditionWaits(ConditionWaitsHost.init);
			int nudged;
			runner.host_.sendSystemRestartNudge = (int tid, AgentSession target, TurnClaim claim, bool retry) {
				++nudged;
				fixture.tasks[tid].acceptTurn(claim);
				return resolve(SubmissionOutcome());
			};
			runner.installTestWorktreeLock(fixture.tasks);
			runner.resumeInFlightTasks();
			drainNextTicks();
			const resumed = state == "active";
			assert(nudged == resumed && fixture.agent.sessions.length == resumed, state);
			assert(runner.worktreeLock.holder(99) == (resumed ? 1 : 0), state);
		}
	}

	void abortedContinuation()
	{
		import cydo.runtime.config.limits : MemorySize;
		import cydo.runtime.launch.types : AgentScope;

		void markMemoryKill(LockRowFixture row)
		{
			AgentScope scopeConfig;
			scopeConfig.memory.max = MemorySize.fromString("1G");
			auto task = row.task(1);
			auto sandbox = task.launch.sandboxCopyForTest;
			sandbox.agentScope = scopeConfig;
			task.installLaunch(testLaunchVariant(task.launch, null, null, &sandbox));
			row.subject.memoryKillAtExit = MemoryKill(MemoryKiller.kernelTaskLimit, 1);
		}

		string[] failures;
		foreach (action; ["kill", "end now, failing exit", "crash", "memory-resume limit"])
		{
			auto scratch = TestDir("lock-continuation");
			auto r = new LockRowFixture(scratch.path);
			auto f = r.f;
			r.task(1).observeTurn();
			f.sweep();
			auto task = r.task(1);
			task.pendingContinuation = new PendingContinuation(
				action == "kill" ? PendingContinuation.Kind.handoff : PendingContinuation.Kind.switchMode, "next");
			auto peer = f.request(3, "peer");
			assert(f.holder == 1 && !peer.admitted);
			// Kill and End now arrive while CyDo is closing the session for the
			// successor. The crash happens before CyDo asked it to exit.
			if (action == "memory-resume limit")
			{
				task.memoryKillResumes = maxMemoryKillResumes;
				markMemoryKill(r);
			}
			else if (action != "crash")
			{
				f.runner.requestDead(1).ignoreResult();
				drainNextTicks();
				r.act(action == "kill" ? LockEvent.kill : LockEvent.endNow);
			}
			f.agent.sessions[1].exit(1);
			drainNextTicks();
			f.sweep();
			assert(task.pendingContinuation is null, action ~ ": an abandoned continuation remains armed");
			assert(r.spawned == 0 && f.runner.sessionForTask(1) is null, action);
			assert(f.base.terminalResults.length == 1, action ~ ": the parent has no terminal slot");
			if (!peer.admitted || f.holder != 3)
				failures ~= format!"%s: task %s still holds the worktree"(action, f.holder);

			f.toolResult(3, "peer");
			f.runner.host_.hasLiveBatchOwner = (int) => false;
			auto claim = f.runner.claimTurn(1, TurnPurpose.userWork);
			f.runner.wakeSession(1, (AgentSession) {
				task.acceptTurn(claim);
				return resolve();
			}, userReopen: true).ignoreResult();
			drainNextTicks();
			assert(f.runner.sessionForTask(1) !is null && task.turns.turnOpen, action);
			f.agent.sessions[1].outputCallback(TranslatedEvent(
				`{"type":"turn/result","is_error":false,"result":"reopened"}`, null));
			f.sweep();
			assert(r.spawned == 0 && f.holder == 0, action);
		}
		assert(!failures.length, failures.join("\n"));

		foreach (cancelRecovery; [false, true])
		{
			auto scratch = TestDir("lock-continuation-memory-recovery");
			auto r = new LockRowFixture(scratch.path);
			auto f = r.f;
			auto task = r.task(1);
			if (cancelRecovery)
			{
				r.task(2).observeTurn();
				f.sweep();
				assert(f.holder == 2);
			}
			task.observeTurn();
			task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.switchMode, "next");
			f.sweep();
			markMemoryKill(r);
			r.subject.exit(-9);
			drainNextTicks();
			if (cancelRecovery)
			{
				assert(f.runner.worktreeLock.queued(1) && task.pendingContinuation is null);
				assert(f.runner.killTask(1, true) is null);
				f.endHolderTurn();
				assert(r.spawned == 0 && !f.runner.worktreeLock.queued(1) && f.runner.sessionForTask(1) is null);
			}
			else
			{
				assert(f.runner.sessionForTask(1) !is r.subject && task.pendingContinuation !is null
					&& task.pendingContinuation.key == "next");
				f.agent.sessions[1].outputCallback(TranslatedEvent(
					`{"type":"turn/result","is_error":false,"result":"recovered"}`, null));
				drainNextTicks();
				f.agent.sessions[1].exit(0);
				drainNextTicks();
				assert(r.spawned == 1 && task.pendingContinuation is null);
			}
		}
	}

	void killUnmapped()
	{
		string[] failures;
		foreach (action; ["restart", "paused restart", "oom", "yield retry"])
		{
			auto scratch = TestDir("lock-unmapped-kill");
			auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "session-1",
				action == "oom");
			// Task 2 has a process, so that its open turn holds the worktree.
			fixture.addTask(2, TaskStatus.active, "session-2");
			foreach (tid; [1, 2])
				fixture.tasks[tid].worktreeTid = 99;
			auto runner = fixture.runner;
			wireLockHost(runner);
			runner.host_.snapshotTaskIds = () => [1, 2];
			runner.host_.conditionWaits = () => new ConditionWaits(ConditionWaitsHost.init);
			int[] nudged, retried;
			runner.host_.isSingletonTask = (const TaskData*) => false;
			runner.host_.sendSystemRestartNudge = (int tid, AgentSession target, TurnClaim claim, bool retry) {
				nudged ~= tid;
				fixture.tasks[tid].acceptTurn(claim);
				return resolve(SubmissionOutcome());
			};
			runner.host_.markYieldGateNagged = (int, string) {};
			runner.host_.requestYieldGateRetry = (int tid, GateFinding) { retried ~= tid; };
			runner.installTestWorktreeLock(fixture.tasks);

			// Task 2 holds the worktree; task 1 queues without a process.
			fixture.tasks[2].observeTurn();
			drainNextTicks();
			if (action == "oom")
				fixture.exit();
			else if (action == "yield retry")
				runner.retryTestYieldGate(1);
			else
			{
				// Only task 1 is in flight: task 2 runs a user-driven turn.
				fixture.tasks[2].status = TaskStatus.completed;
				runner.resumeInFlightTasks();
				drainNextTicks();
			}
			assert(runner.worktreeLock.queued(1) && runner.sessionForTask(1) is null, action);
			if (action == "paused restart")
				assert(runner.pauseTask(1) is null);
			const sessions = fixture.agent.sessions.length;
			const nudges = fixture.nudges.length;

			assert(runner.killTask(1, true) is null);
			drainNextTicks();
			assert(fixture.tasks[1].status == TaskStatus.failed && !fixture.tasks[1].paused, action);
			const stillQueued = runner.worktreeLock.queued(1);

			fixture.tasks[2].closeTurnForTest();
			drainNextTicks();
			const launched = fixture.agent.sessions.length - sessions;
			const sent = nudged.length + retried.length + (fixture.nudges.length - nudges);
			if (stillQueued || launched || sent)
				failures ~= format!"%s: queued after Kill %s, processes launched %s, prompts sent %s"(
					action, stillQueued, launched, sent);
		}
		assert(!failures.length, failures.join("\n"));
	}

	void killMapped()
	{
		import std.traits : EnumMembers;

		string[] failures;
		foreach (origin; EnumMembers!AdmissionOrigin)
		{
			auto scratch = TestDir("lock-mapped-kill");
			auto r = new LockRowFixture(scratch.path);
			auto f = r.f;
			r.task(2).observeTurn();
			f.sweep();
			int started, cancelled;
			f.runner.admitWorktree(1, origin, { ++started; }, { ++cancelled; });
			assert(f.holder == 2 && f.runner.worktreeLock.queued(1));
			r.act(LockEvent.kill);
			r.reap();
			f.endHolderTurn();
			if (started != 0 || cancelled != 1 || f.runner.worktreeLock.queued(1) || f.holder != 0)
				failures ~= format!"queued %s / kill: started %s, cancelled %s, holder %s"(
					origin, started, cancelled, f.holder);
		}
		assert(!failures.length, failures.join("\n"));
	}

	void lostWake()
	{
		auto scratch = TestDir("lock-lost-wake");
		auto r = new LockRowFixture(scratch.path);
		auto f = r.f;
		auto task = r.task(1);
		task.status = TaskStatus.completed;
		int[] holderAtWrite;
		f.runner.admitWorktree(1, AdmissionOrigin.diskCleanup, {
			auto claim = f.runner.claimTurn(1, TurnPurpose.aside);
			f.runner.wakeSession(1, (AgentSession target) {
				holderAtWrite ~= f.holder;
				task.acceptTurn(claim);
				return resolve();
			}).ignoreResult();
		}, { assert(false); });
		bool peerStarted;
		f.runner.admitWorktree(3, AdmissionOrigin.child, {
			peerStarted = true;
			r.task(3).observeTurn();
		}, { assert(false); });
		assert(f.holder == 1 && !peerStarted && !holderAtWrite.length);
		auto lost = f.agent.sessions[1];

		r.act(LockEvent.lost);
		f.sweep();
		assert(f.agent.sessions[1] !is lost, "the wake did not relaunch");
		// Either the grant bridged the relaunch, or the write waits for a new one.
		if (!holderAtWrite.length)
		{
			assert(f.runner.worktreeLock.queued(1));
			r.task(3).closeTurnForTest();
			f.sweep();
		}
		assert(holderAtWrite == [1], format!"wake wrote while task %s held the worktree"(holderAtWrite));
		auto replacement = f.runner.sessionForTask(1);
		lost.exit(0);
		f.sweep();
		assert(f.runner.sessionForTask(1) is replacement && f.holder == 1);
		assert(holderAtWrite == [1]);
	}

	void finalAllow()
	{
		foreach (event; [LockEvent.end, LockEvent.endNow, LockEvent.kill])
		{
			auto scratch = TestDir("permission-send-fence");
			auto f = new AdmissionGateFixture(scratch.path);
			auto cancellation = new ToolAdmissionCancellation;
			auto task = &f.base.tasks[2];
			f.agent.sessions[2].admitTool(ToolAdmissionRequest("race", null, cancellation)).ignoreResult();
			assert(task.turns.admittedTool && cancellation.maySend());
			if (event == LockEvent.kill)
				assert(f.runner.killTask(2, true) is null);
			else
			{
				f.runner.requestTaskEnd(2);
				if (event == LockEvent.endNow)
					f.runner.requestTaskEnd(2);
			}
			assert(cancellation.maySend() == (event == LockEvent.end));
			if (event != LockEvent.end)
			{
				cancellation.cancel();
				assert(!task.turns.admittedTool);
			}
		}
	}

	foreach (row; [
		&queuedOrigins, &workingAndIdle, &heldPermission, &pausedHolder,
		&actionRefusals, &pausedQueue, &pauseEligibility, &restart, &abortedContinuation,
		&killUnmapped, &killMapped, &lostWake, &finalAllow,
	])
		row();
}

/// Three writers of one worktree driven only through session callbacks. Task 2
/// is a batch child. Its yield probe is under the test's control, and its
/// fix-up claims and wakes the way the backend's does.
version (unittest) private final class BatchChildLockFixture
{
	AdmissionGateFixture f;
	Promise!YieldGitProbes[] probes;
	bool batchLive = true;
	int fixups, peerStarts;

	this(string root)
	{
		f = new AdmissionGateFixture(root);
		auto runner = f.runner;
		wireLockHost(runner);
		with (runner.host_)
		{
			hasLiveBatchOwner = (int tid) => tid == 2 && batchLive;
			runYieldProbe = (YieldProbeInput, YieldGitProbes delegate() job) {
				probes ~= new Promise!YieldGitProbes;
				return probes[$ - 1];
			};
			finalizeCompletedSubTask = (int tid) {
				transitionTaskFrom(tid, [TaskStatus.active, TaskStatus.alive, TaskStatus.waiting],
					TaskStatus.completed, TaskNotificationChange.preserve);
				return recordChildTerminal(tid);
			};
			markYieldGateNagged = (int tid, string gate) { task(tid).naggedYieldGates.mark(gate); };
			requestYieldGateRetry = (int tid, GateFinding finding) {
				++fixups;
				auto claim = f.runner.claimTurn(tid, TurnPurpose.gate);
				submitThroughWake((int wakeTid, TaskWakeWrite write) => f.runner.wakeSession(wakeTid, write),
					tid, (AgentSession target) {
						task(tid).acceptTurn(claim);
						return resolve(SubmissionOutcome());
					}).then((SubmissionOutcome outcome) { f.runner.settleClaim(tid, claim, outcome); })
					.ignoreResult();
			};
		}
		task(2).firstSubmissionAccepted = true;
		task(2).naggedYieldGates.mark(diskCleanupGate);
		assert(f.holder == 2 && task(2).turns.turnOpen);
	}

	TaskData* task(int tid) { return &f.base.tasks[tid]; }
	AdmissionTestSession session() { return f.agent.sessions[2]; }

	void queuePeer()
	{
		f.runner.admitWorktree(3, AdmissionOrigin.delivery, {
			++peerStarts;
			task(3).observeTurn();
		}, { assert(false); });
		drainNextTicks();
	}

	/// Emit the turn's result, then let several loop iterations pass before the exit.
	void endTurn(string text = "done")
	{
		session.result(false, text);
		foreach (_; 0 .. 5)
			drainNextTicks();
	}

	void exit()
	{
		session.exit(0);
		drainNextTicks();
	}
}

@("A peer queued during the exit scan starts once the scan settles")
unittest
{
	string[] failures;
	foreach (outcome; ["passes", "fails", "is discarded"])
	{
		auto scratch = TestDir("exit-scan-lock");
		auto b = new BatchChildLockFixture(scratch.path);
		b.endTurn();
		b.exit();
		assert(b.f.runner.hasPendingExit(2) && b.probes.length == 1);
		b.queuePeer();
		if (b.peerStarts != 0)
			failures ~= outcome ~ ": the peer started during the scan";
		if (outcome == "fails")
			b.probes[0].reject(new Exception("probe failed"));
		else
		{
			if (outcome == "is discarded")
				b.batchLive = false;
			b.probes[0].fulfill(YieldGitProbes());
		}
		drainNextTicks();
		assert(!b.f.runner.hasPendingExit(2));
		if (b.peerStarts != 1 || b.f.holder != 3)
			failures ~= format!"%s: the peer never started, task %s holds the worktree"(outcome, b.f.holder);
	}
	assert(!failures.length, failures.join("\n"));
}

@("A batch child keeps its grant from its result through the exit scan into its fix-up")
unittest
{
	string[] failures;
	foreach (end; [false, true])
	{
		auto scratch = TestDir("exit-fixup-lock");
		auto b = new BatchChildLockFixture(scratch.path);
		b.queuePeer();
		assert(b.peerStarts == 0);
		void check(string when)
		{
			if (b.peerStarts != 0)
				failures ~= format!"%s: the peer started %s"(end ? "End" : "no End", when);
		}

		if (end)
			b.f.runner.requestTaskEnd(2);
		b.endTurn();
		check("before the exit");
		b.exit();
		b.probes[0].fulfill(YieldGitProbes(missingOutputs: "report"));
		drainNextTicks();
		check("before the fix-up");
		if (b.fixups != 1 || !b.task(2).turns.turnOpen)
		{
			failures ~= format!"%s: the fix-up did not start"(end ? "End" : "no End");
			continue;
		}
		b.endTurn();
		b.exit();
		check("before the fix-up's checks passed");
		assert(b.probes.length == 2);
		b.probes[1].fulfill(YieldGitProbes());
		drainNextTicks();
		assert(b.task(2).status == TaskStatus.completed);
		if (b.peerStarts != 1 || b.f.holder != 3)
			failures ~= format!"%s: the peer did not start after the fix-up"(end ? "End" : "no End");
	}
	assert(!failures.length, failures.join("\n"));
}

@("Final checks and idle reminders wait for admission")
unittest
{
	foreach (action; ["end", "end now", "kill", "exit", "exit kill", "remind", "answered"])
	{
		auto scratch = TestDir("queued-final-work");
		auto b = new BatchChildLockFixture(scratch.path);
		auto runner = b.f.runner;
		b.batchLive = action == "exit" || action == "exit kill";
		b.task(2).closeTurnForTest();
		b.f.sweep();
		b.queuePeer();
		assert(b.f.holder == 3, action);
		bool reminderDue = action == "remind" || action == "answered";
		int reminders;
		runner.host_.hasLiveBatchOwner = (int) => b.batchLive;
		runner.host_.hasOutstandingWork = (int) => reminderDue;
		runner.host_.hasPendingChildQuestion = (int) => reminderDue;
		runner.host_.breakWaitCycles = (int tid, AgentSession) {
			++reminders;
			b.task(tid).observeTurn();
			return true;
		};
		if (b.batchLive)
		{
			b.task(2).observeTurn();
			b.endTurn("batch child output");
			b.exit();
		}
		else if (reminderDue)
			runner.resettleIdle(2);
		else
			runner.requestTaskEnd(2);
		drainNextTicks();
		assert(b.probes.length == 0 && reminders == 0, action);
		if (action == "end now")
			runner.requestTaskEnd(2);
		else if (action == "kill" || action == "exit kill")
		{
			assert(runner.killTask(2, true) is null);
			assert(!runner.worktreeLock.queued(2), "Kill left the queued checks behind");
			if (action == "exit kill")
				assert(b.f.base.terminalResults == ["batch child output"]);
		}
		else if (action == "answered")
			reminderDue = false;
		b.task(3).closeTurnForTest();
		b.f.sweep();
		assert(b.probes.length == (action == "end" || action == "exit"), action);
		assert(reminders == (action == "remind"), action);
		if (action == "exit")
		{
			assert(b.f.base.terminalResults.length == 0);
			b.probes[0].fulfill(YieldGitProbes());
			drainNextTicks();
			assert(b.f.base.terminalResults == ["batch child output"]);
		}
	}
}

@("An accepted continuation keeps the grant while a batch commits before the session closes")
unittest
{
	auto scratch = TestDir("continuation-commit-lock");
	auto b = new BatchChildLockFixture(scratch.path);
	b.batchLive = false;
	bool committing = true;
	b.f.runner.host_.pump = (int tid) => tid == 2 && committing;
	b.task(2).pendingContinuation = new PendingContinuation(PendingContinuation.Kind.switchMode, "next");
	b.queuePeer();
	b.endTurn();
	assert(b.peerStarts == 0 && b.f.holder == 2);
	committing = false;
	b.f.runner.resettleIdle(2);
	drainNextTicks();
	assert(b.peerStarts == 0 && b.f.holder == 2);
}

@("Shutdown releases a worktree that only a background job kept")
unittest
{
	auto scratch = TestDir("shutdown-job-lock");
	auto b = new BatchChildLockFixture(scratch.path);
	b.session.runningBackgroundWork = [BackgroundWork("job", "build")];
	b.task(2).closeTurnForTest();
	b.f.sweep();
	assert(b.f.holder == 2);
	b.f.runner.host_.shuttingDown = () => true;
	b.f.runner.unmapTestSession(2);
	b.f.sweep();
	assert(b.f.holder == 0);
}

@("Requested exit stores the turn failure or stderr separately from output")
unittest
{
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;

	foreach (scenario; ["failed turn", "blank failed turn", "context limit", "stderr", "blank stderr"])
	{
		auto scratch = TestDir("requested-exit-failure");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
		auto database = Persistence(":memory:", Durability.fast);
		assert(database.createTask() == 1);
		database.setStatus(1, "active");
		auto lifecycle = TaskLifecycle(getTask: id => fixture.task,
			persistStatus: &database.setLifecycleStatus);
		fixture.runner.host_.transitionTaskFrom = &lifecycle.applyTransition;
		fixture.runner.host_.onTaskTurnCompletedAlive = (int tid) =>
			lifecycle.applyTransition(tid, [TaskStatus.active], TaskStatus.alive,
				TaskNotificationChange.preserve);
		fixture.runner.host_.hasLiveBatchOwner = (int tid) => false;
		fixture.runner.host_.startJsonlWatch = (int tid) {};
		fixture.runner.host_.broadcastHistoryOperations = (int tid) {};
		auto session = fixture.agent.sessions[0];
		string expectedReport = "partial";
		string expectedFailure;
		int code;
		final switch (scenario)
		{
		case "failed turn":
			expectedFailure = "first detail\nπ second detail";
			session.emit(TranslatedEvent(`{"type":"turn/result","is_error":true,"errors":["first detail","π second detail"],"result":"partial"}`, null));
			break;
		case "blank failed turn":
			expectedReport = "";
			expectedFailure = "Agent turn failed";
			session.emit(TranslatedEvent(`{"type":"turn/result","is_error":true,"errors":[],"result":""}`, null));
			break;
		case "context limit":
			expectedFailure = "Context limit reached";
			session.emit(TranslatedEvent(`{"type":"turn/result","is_error":true,"subtype":"error","end_reason":"context_limit","errors":[],"result":"partial"}`, null));
			break;
		case "stderr":
		case "blank stderr":
			fixture.task.resultText = expectedReport;
			if (scenario == "stderr")
				session.emitStderr("boom");
			expectedFailure = scenario == "stderr" ? "boom" : "Process exited unexpectedly";
			code = 3;
			break;
		}
		assert(fixture.task.status == (code == 0 ? TaskStatus.alive : TaskStatus.active));
		assert(fixture.task.failureText == "");
		assert(fixture.task.resultText == expectedReport);
		fixture.task.exitRequested = true;
		session.exit(code);
		drainNextTicks();
		auto row = database.loadTasks()[0];
		assert(fixture.task.status == TaskStatus.failed && row.status == "failed");
		assert(fixture.task.resultText == expectedReport && row.resultText == expectedReport);
		assert(fixture.task.failureText == expectedFailure && row.failureText == expectedFailure);
	}
}

@("A failed draft launch survives exit and clears when the next session installs")
unittest
{
	import cydo.domain.storage.persistence : Durability, Persistence;

	foreach (startupFailure; [false, true])
	{
		auto scratch = TestDir("draft-failure");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.pending, "");
		auto database = Persistence(":memory:", Durability.fast);
		assert(database.createTask() == 1);
		fixture.runner.host_.persistFailureText = &database.setFailureText;
		fixture.runner.host_.hasLiveBatchOwner = (int tid) => false;
		fixture.runner.host_.startJsonlWatch = (int tid) {};
		enum reason = "launch stopped";
		if (startupFailure)
			fixture.agent.sessions[0].failureAtExit = reason;
		else
			fixture.agent.sessions[0].emitStderr(reason);
		fixture.exit(false);
		auto row = database.loadTasks()[0];
		assert(fixture.task.status == TaskStatus.pending && row.status == "pending");
		assert(fixture.task.resultText == "" && row.resultText == "");
		assert(fixture.task.failureText == reason && row.failureText == reason);
		fixture.runner.resumeTask(1).ignoreResult();
		drainNextTicks();
		assert(fixture.runner.sessionForTask(1) is fixture.agent.sessions[$ - 1]);
		assert(fixture.task.failureText == "" && database.loadTasks()[0].failureText == "");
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
	fixture.runner.host_.startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
	fixture.runner.host_.startJsonlWatch = (int tid) {};
	fixture.runner.host_.setAgentSessionId = (int tid, string id) { persisted ~= id; };

	assert(fixture.runner.historyOwner(1) == HistoryOwner.unbound);
	assert(fixture.runner.resolveTaskHistory(1).kind == TaskHistoryResolutionKind.noSession);

	session.nativeSessionStarted(nativeId);
	assert(fixture.task.agentSessionId.length == 0 && persisted.length == 0);
	assert(fixture.runner.historyOwner(1) == HistoryOwner.bound);
	assert(fixture.runner.resolveTaskHistory(1).requireUnavailable().sessionId == nativeId);

	session.emitNativeSessionPersisted(nativeId);
	assert(fixture.task.agentSessionId == nativeId && persisted == [nativeId]);
	session.emit(TranslatedEvent(`{"type":"session/init"}`, null));
	assert(persisted == [nativeId]);
}

@("Native ownership follows the live binding until exit and the saved ID thereafter")
unittest
{
	auto scratch = TestDir("native-ownership");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "");
	auto runner = fixture.runner;
	auto task = fixture.task;
	runner.host_.startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
	runner.host_.startJsonlWatch = (int tid) {};
	runner.host_.setAgentSessionId = (int tid, string id) {};
	assert(runner.ownedNativeSession(1).isNull);
	assert(runner.resolveTaskHistory(1).kind == TaskHistoryResolutionKind.noSession);

	enum firstId = "unsaved-native-id";
	fixture.agent.sessions[0].nativeSessionStarted(firstId);
	assert(task.agentSessionId.length == 0);
	auto live = runner.ownedNativeSession(1);
	assert(!live.isNull && live.get == OwnedNativeSession(task.launch.nativeHistoryProfile, firstId));
	auto missing = runner.resolveTaskHistory(1).requireUnavailable();
	assert(missing.kind == UnavailableHistoryKind.profilePath && missing.sessionId == firstId);
	fixture.exit(false);
	assert(runner.ownedNativeSession(1).isNull);
	assert(runner.resolveTaskHistory(1).kind == TaskHistoryResolutionKind.noSession);

	runner.resumeTask(1).ignoreResult();
	drainNextTicks();
	enum secondId = "saved-native-id";
	auto session = fixture.agent.sessions[1];
	session.nativeSessionStarted(secondId);
	session.emitNativeSessionPersisted(secondId);
	fixture.exit(false);
	auto saved = runner.ownedNativeSession(1);
	missing = runner.resolveTaskHistory(1).requireUnavailable();
	assert(!saved.isNull && saved.get == OwnedNativeSession(missing.profile, secondId));
	assert(missing.kind == UnavailableHistoryKind.profilePath && missing.sessionId == secondId);
}

@("Memory recovery resumes a fresh launch only after native persistence")
unittest
{
	foreach (confirmed; [false, true])
	{
		auto scratch = TestDir("fresh-memory-exit");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "");
		fixture.runner.host_.startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
		fixture.runner.host_.startJsonlWatch = (int tid) {};
		fixture.runner.host_.setAgentSessionId = (int tid, string id) {};
		auto original = fixture.agent.sessions[0];
		enum nativeId = "fresh-session";
		original.nativeSessionStarted(nativeId);
		if (confirmed)
			original.emitNativeSessionPersisted(nativeId);

		fixture.exit();
		assert(fixture.agent.sessions.length == (confirmed ? 2 : 1));
		assert(fixture.nudges.length == (confirmed ? 1 : 0));
		assert(fixture.agent.resumeId == (confirmed ? nativeId : ""));
	}
}

@("Exit notices identify the prompt that an unsaved conversation lost")
unittest
{
	foreach (relation; ["", "subtask", "continuation"])
		foreach (exitKind; ["kill", "kill with stderr", "crash", "memory kill"])
		{
			auto scratch = TestDir("unsaved-conversation");
			auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "");
			fixture.task.relationType = relation;
			fixture.task.parentTid = 42;
			fixture.task.firstSubmissionAccepted = true;
			if (exitKind == "kill" || exitKind == "kill with stderr")
			{
				fixture.task.sessionKilled = true;
				fixture.task.wasKilledByUser = true;
			}
			if (exitKind == "kill with stderr")
				fixture.agent.sessions[0].emitStderr("Captured stderr");
			fixture.exit(exitKind == "memory kill");

			enum prefix = "Conversation not saved\nThe agent stopped before it saved this conversation. ";
			auto reason = fixture.task.wasKilledByUser ? "Killed by the user" : "Process exited unexpectedly";
			assert(fixture.task.resultText == "" && fixture.task.failureText == reason);
			auto expected = relation.length == 0 ? "The earlier prompt was not delivered."
				: "The task prompt from task 42 was not delivered.";
			assert(fixture.diagnostics == [prefix ~ expected]);
		}
}

@("Exit notices skip saved conversations and startup refusals")
unittest
{
	foreach (scenario; ["persisted", "resumed", "startup"])
	{
		auto scratch = TestDir("saved-conversation");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active,
			scenario == "resumed" ? "existing-session" : "");
		fixture.task.firstSubmissionAccepted = true;
		auto session = fixture.agent.sessions[0];
		if (scenario == "persisted")
		{
			fixture.runner.host_.startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
			fixture.runner.host_.startJsonlWatch = (int tid) {};
			fixture.runner.host_.setAgentSessionId = (int tid, string id) {};
			session.nativeSessionStarted("new-session");
			session.emitNativeSessionPersisted("new-session");
		}
		if (scenario == "startup")
			session.failureAtExit = "CLI refused to start";
		fixture.exit(false);
		assert(fixture.diagnostics == (scenario == "startup"
			? ["Agent startup failed\nCLI refused to start"] : []));
	}
}

@("A user reopen after an unsaved Kill launches fresh and persists the replacement native ID")
unittest
{
	import std.algorithm : startsWith;

	auto scratch = TestDir("unsaved-kill-reopen");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "");
	auto runner = fixture.runner;
	auto task = fixture.task;
	const tid = task.tid;
	string[] persisted;
	runner.host_.startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
	runner.host_.startJsonlWatch = (int tid) {};
	runner.host_.setAgentSessionId = (int persistedTid, string id) {
		assert(persistedTid == tid);
		persisted ~= id;
	};

	task.firstSubmissionAccepted = true;
	task.sessionKilled = true;
	task.wasKilledByUser = true;
	fixture.exit(false);
	assert(task.status == TaskStatus.failed && task.agentSessionId == "");
	assert(fixture.diagnostics.length == 1 && fixture.diagnostics[0].startsWith("Conversation not saved\n"));
	assert(fixture.agent.sessions.length == 1);

	bool started;
	runner.startTask(tid, userReopen: true).then({ started = true; }).ignoreResult();
	drainNextTicks();
	assert(started && fixture.agent.sessions.length == 2 && fixture.agent.resumeId == "");

	enum replacementId = "fresh-id";
	auto replacement = fixture.agent.sessions[1];
	replacement.nativeSessionStarted(replacementId);
	assert(task.agentSessionId == "" && persisted.length == 0);
	replacement.emitNativeSessionPersisted(replacementId);
	assert(task.agentSessionId == replacementId && persisted == [replacementId]);
}

@("A memory-killed user-reopened subtask resumes and stays open")
unittest
{
	auto scratch = TestDir("memory-exit");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = fixture.runner;
	auto task = fixture.task;
	task.relationType = "subtask";
	runner.host_.hasLiveBatchOwner = (int tid) => false;
	runner.host_.onTaskTurnCompletedAlive = (int tid) {};
	runner.host_.startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
	runner.host_.startJsonlWatch = (int tid) {};
	runner.host_.broadcastHistoryOperations = (int tid) {};
	task.acceptTurn(runner.claimTurn(1, TurnPurpose.userWork));
	auto result = TranslatedEvent(`{"type":"turn/result","result":"Recovered"}`, null);
	auto original = fixture.agent.sessions[0];
	original.emit(result);
	drainNextTicks();
	assert(runner.writableSession(1) is original);

	fixture.exit();
	assert(fixture.nudges.length == 1 && fixture.agent.sessions.length == 2);
	auto recovered = fixture.agent.sessions[1];
	recovered.emit(result);
	drainNextTicks();
	assert(task.turns.userOwned && task.status == TaskStatus.active);
	assert(runner.writableSession(1) is recovered && !recovered.inputClosed);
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
	auto error = fixture.task.failureText;
	assert(error.canFind("kernel OOM killer") && error.canFind("automatic resume limit of 3 reached"), error);
	assert(fixture.terminalResults == [""] && fixture.terminalFailures == [error]
		&& fixture.task.resultText == "");
	assert(fixture.diagnostics == ["Agent killed for memory\n" ~ error]);
	assert(fixture.diagnosticSeverities == [TaskDiagnosticSeverity.error]);
}

@("A confirmed idle task can recover from startup errors caused by memory kills during resume")
unittest
{
	import std.algorithm : canFind;
	auto scratch = TestDir("memory-exit");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.alive);
	fixture.exit();
	assert(fixture.diagnosticSeverities == [TaskDiagnosticSeverity.warning]);
	foreach (attempt; 2 .. 4)
	{
		auto session = fixture.agent.sessions[$ - 1];
		session.starting = true;
		session.failureAtExit = "Resume handshake disconnected";
		fixture.exit();
		assert(fixture.task.status == TaskStatus.alive && fixture.task.memoryKillResumes == attempt);
		assert(fixture.agent.sessions.length == attempt + 1 && fixture.nudges.length == 0);
		assert(fixture.agent.resumeId == fixture.task.agentSessionId);
		assert(fixture.terminalResults.length == 0 && fixture.diagnostics.length == attempt);
		assert(fixture.diagnostics[$ - 1].canFind("resumed automatically (" ~ attempt.to!string ~ " of 3)"));
	}

	fixture.agent.sessions[$ - 1].starting = true;
	fixture.agent.sessions[$ - 1].failureAtExit = "Resume handshake disconnected";
	fixture.exit();
	assert(fixture.task.status == TaskStatus.failed && fixture.task.memoryKillResumes == 3);
	assert(fixture.agent.sessions.length == 4 && fixture.nudges.length == 0);
	assert(fixture.task.failureText.canFind("kernel OOM killer") && fixture.task.failureText.canFind("automatic resume limit of 3 reached"));
	assert(fixture.terminalResults == [""] && fixture.terminalFailures == [fixture.task.failureText] && fixture.diagnostics.length == 4);
	assert(fixture.diagnostics[$ - 1] == "Agent killed for memory\n" ~ fixture.task.failureText);
	with (TaskDiagnosticSeverity)
		assert(fixture.diagnosticSeverities == [warning, warning, warning, error]);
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
	assert(fixture.terminalResults == [""] && fixture.terminalFailures == ["replacement launch failed"]);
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
			fixture.task.setUndoStopInProgress(mode == "undo", (int) {});
			fixture.shuttingDown = mode == "shutdown";
			if (mode == "startup")
				fixture.agent.sessions[0].failureAtExit = "Agent could not start";
			fixture.exit(fixture is attributed);
			assert(fixture.agent.sessions.length == 1 && fixture.nudges.length == 0, mode);
			assert(fixture.task.memoryKillResumes == 0, mode);
		}
		assert(attributed.task.status == ordinary.task.status, mode);
		assert(attributed.task.failureText == ordinary.task.failureText, mode);
		assert(attributed.task.resultText == ordinary.task.resultText, mode);
		assert(attributed.terminalResults == ordinary.terminalResults, mode);
		assert(attributed.terminalFailures == ordinary.terminalFailures, mode);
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
	assert(fixture.terminalResults == [""] && fixture.terminalFailures == ["Process exited unexpectedly"]);
	assert(fixture.task.failureText == "Process exited unexpectedly" && fixture.nudges.length == 0);
}


@("An attributed exit before native init fails without spending a memory recovery attempt")
unittest
{
	foreach (nativeId; ["", "provisional-native-id"])
	{
		auto scratch = TestDir("memory-exit");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "");
		fixture.runner.host_.startClaudeFeed = (int tid, ClaudeLaunchBaseline) {};
		fixture.runner.host_.startJsonlWatch = (int tid) {};
		if (nativeId.length)
			fixture.agent.sessions[0].nativeSessionStarted(nativeId);
		fixture.exit();
		assert(fixture.task.agentSessionId.length == 0);
		assert(fixture.task.status == TaskStatus.failed && fixture.task.memoryKillResumes == 0);
		assert(fixture.agent.sessions.length == 1 && fixture.nudges.length == 0);
		assert(fixture.terminalResults == [""] && fixture.terminalFailures == ["Process exited unexpectedly"]);
		fixture.runner.resumeTask(1).ignoreResult();
		drainNextTicks();
		assert(fixture.agent.sessions.length == 2 && fixture.agent.resumeId.length == 0);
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

unittest // Launch failures preserve the stored agent and existing native history.
{
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;
	import std.algorithm : canFind;

	foreach (scenario; ["concrete launch", "native history", "removed recovery"])
	{
		auto persistence = Persistence(":memory:", Durability.fast);
		auto name = scenario == "removed recovery" ? "removed"
			: scenario == "concrete launch" ? "claude" : "rotation";
		auto tid = persistence.createTask("local", "", name);
		auto task = TaskData(tid, "local", "");
		task.taskType = "worker";
		task.agentName = name;
		task.firstSubmissionAccepted = scenario.canFind("recovery") || scenario == "native history";
		task.status = task.firstSubmissionAccepted ? TaskStatus.active : TaskStatus.pending;
		if (scenario == "native history")
		{
			task.agentSessionId = "existing-history";
			persistence.setAgentSessionId(tid, task.agentSessionId);
		}

		CydoConfig config;
		config.agents.pools["rotation"] = AgentPoolConfig(null, PoolSpec(["claude"], PoolStrategy.round_robin));
		string subject, body;
		size_t lookups;
		auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: id => id == tid ? &task : null,
			currentConfig: () => &config,
			snapshotTaskIds: () => [tid],
			shuttingDown: () => false,
			hasOutstandingWork: id => false,
			hasLiveBatchOwner: id => false,
			pump: id => false,
			catalogChanged: (int id) {},
			taskAgent: delegate TaskAgent(const TaskData* current) {
				if (current.agentName == "removed")
					return TaskAgent(resolveTaskAgentName(config, current.tid, current.agentName, current.agentBound), null);
				if (current.agentName == "rotation")
					return TaskAgent(resolveTaskAgentName(config, current.tid, current.agentName, current.agentBound),
						current.agentBound ? null : new ClaudeCodeAgent);
				lookups++;
				assert(task.agentName == "claude");
				throw new Exception("Controlled launch failure");
			},
			persistFailureText: &persistence.setFailureText,
			persistResultText: &persistence.setResultText,
			resetHistoryWatermarkAfterExit: (int id) {},
			transitionTaskFrom: (int id, TaskStatus[] from, TaskStatus to, TaskNotificationChange notification) {
				assert(from.canFind(task.status));
				task.status = to;
			},
			appendTaskDiagnostic: (int id, string title, string detail, TaskDiagnosticSeverity severity) {
				subject = title;
				body = detail;
			},
			recordChildTerminal: id => true,
		));
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Dead));
		if (scenario.canFind("recovery"))
			runner.resumeInFlightTasks();
		else
			runner.resumeTask(tid).except((Exception e) {
				assert(cast(TaskWakeFailed) e !is null);
			}).ignoreResult();
		drainNextTicks();

		assert(task.status == (task.firstSubmissionAccepted ? TaskStatus.failed : TaskStatus.pending)
			&& subject == "Failed to resume session", scenario);
		final switch (scenario)
		{
			case "concrete launch":
				assert(lookups == 1 && persistence.loadTasks()[0].agentName == "claude");
				assert(body.canFind("Controlled launch failure"));
				break;
			case "removed recovery":
				assert(lookups == 0);
				assert(body.canFind("Unknown configured agent: removed"));
				break;
			case "native history":
				assert(lookups == 0);
				auto row = persistence.loadTasks()[0];
				assert(row.agentName == "rotation" && row.agentSessionId == "existing-history");
				assert(body.canFind("Restore the original agent under this name in the config"));
				break;
		}
	}
}

@("A pre-session sandbox read rejects an unallocated pool without allocating a member")
unittest
{
	import std.algorithm : canFind;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;

	auto gitEnv = testGitEnvironment();
	withSandboxedCommandTestRunner(gitEnv, "pool-draft",
		(TaskSessionRunner runner, TaskData* task, GitMetadataLaunchFixture fixture) {
			auto config = runner.host_.currentConfig();
			config.agents.pools["pool"] = AgentPoolConfig(null, PoolSpec(["claude"], PoolStrategy.round_robin));
			task.agentName = "pool";
			auto refusal = cast(TaskAgentUnavailable) sandboxedCommandFailure(runner.runInTaskSandbox(task.tid,
				["/bin/sh", "-c", "printf ok"]));
			assert(refusal !is null && refusal.state == TaskAgentState.unallocatedPool
				&& refusal.msg.canFind("Task 1 names pool pool"));
			assert(task.agentName == "pool" && task.launch is null);
		},
		(int) => new SandboxedCommandTestAgent());
}

@("A pre-session sandbox read rejects a bound pool with the native-history diagnostic")
unittest
{
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;
	import std.algorithm : canFind;

	auto gitEnv = testGitEnvironment();
	withSandboxedCommandTestRunner(gitEnv, "bound-pool",
		(TaskSessionRunner runner, TaskData* task, GitMetadataLaunchFixture fixture) {
			auto config = runner.host_.currentConfig();
			config.agents.pools["pool"] = AgentPoolConfig(null, PoolSpec(["claude"], PoolStrategy.round_robin));
			task.agentName = "pool";
			task.agentSessionId = "native-session";
			auto rejection = cast(TaskAgentUnavailable) sandboxedCommandFailure(runner.runInTaskSandbox(task.tid,
				["/bin/sh", "-c", "printf ok"]));
			assert(rejection !is null && rejection.state == TaskAgentState.boundPool
				&& rejection.msg.canFind("Restore the original agent"));
		},
		(int) => null);
}

@("A pre-session sandbox read rejects a removed concrete agent with its diagnostic")
unittest
{

	auto gitEnv = testGitEnvironment();
	withSandboxedCommandTestRunner(gitEnv, "removed-agent",
		(TaskSessionRunner runner, TaskData* task, GitMetadataLaunchFixture fixture) {
			task.agentName = "removed";
			auto rejection = cast(TaskAgentUnavailable) sandboxedCommandFailure(runner.runInTaskSandbox(task.tid,
				["/bin/sh", "-c", "printf ok"]));
			assert(rejection !is null && rejection.state == TaskAgentState.unconfigured
				&& rejection.msg == "Unknown configured agent: removed");
		},
		(int) => null);
}

@("A draft whose session constructor failed can resolve a pool after reload")
unittest
{
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;
	import std.algorithm : canFind;
	import std.exception : collectException;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-failed-construction-pool-reload",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture, "task_types: {worker: {}}\n");
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			auto task = &tasks[1];
			task.taskType = "worker";
			task.agentName = "reloadable";
			auto agent = new DeferredExitTestAgent;
			Agent lookup = agent;
			agent.createFailure = "MCP config write failed";
			auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
				unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout,
				lookupAgent: (int) => lookup);
			auto config = runner.host_.currentConfig();
			config.agents[task.agentName] = config.agents["claude"];

			auto constructionFailure = collectException(runner.spawnTaskSession(task.tid));
			assert(constructionFailure !is null && constructionFailure.msg == agent.createFailure);
			assert(task.agentName == "reloadable");
			assert(runner.sessionForTask(task.tid) is null && !task.agentBound);

			config.agents.remove(task.agentName);
			lookup = null;
			config.agents.pools[task.agentName] = AgentPoolConfig(null,
				PoolSpec(["claude"], PoolStrategy.round_robin));
			auto selected = runner.host_.taskAgent(task);
			assert(selected.name.state == TaskAgentState.unallocatedPool && selected.name.configured is null
				&& selected.agent is null);
			auto refusal = collectException!TaskAgentUnavailable(
				runner.startTaskSession(task.tid, inlineGitMetadataSource()));
			assert(refusal !is null && refusal.state == TaskAgentState.unallocatedPool
				&& refusal.msg.canFind("Task 1 names pool reloadable"));
			assert(task.agentName == "reloadable" && runner.sessionForTask(task.tid) is null);
		});
}

@("Reserved workflow children and successors reach the session constructor")
unittest
{
	import std.exception : collectException;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-reserved-workflow-start",
		(GitMetadataLaunchFixture fixture) {
			auto catalog = gitMetadataTaskCatalog(fixture, "task_types: {worker: {}}\n");
			foreach (relation; ["subtask", "continuation"])
			{
				TaskTable tasks;
				tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
				auto task = &tasks[1];
				task.taskType = "worker";
				task.agentName = "claude";
				task.status = TaskStatus.pending;
				task.relationType = relation;
				task.firstSubmissionAccepted = true;
				const reserved = task.claimSessionStart(workflow: true);
				assert(reserved);
				auto agent = new DeferredExitTestAgent;
				agent.createFailure = "Reached the session constructor";
				auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
					unrestrictedLaunchTestSandbox(), "", fixture.linkedCheckout,
					lookupAgent: (int) => agent);
				auto failure = collectException(runner.spawnTaskSession(task.tid));
				assert(failure !is null && failure.msg == agent.createFailure, relation);
			}
		});
}

version (unittest) private enum ChildHistoryServer { registered, liveOwner, pooled }

version (unittest) private void readChildHistoryUsing(ChildHistoryServer source)
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.domain.tasks.model : TaskData, Watermark;
	import cydo.agent.contract : TaskResource;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TurnStopEvent;
	import ae.utils.jsonrpc : JsonRpcResponse;
	import cydo.agent.contract : DriverHistory, DriverHistoryLaunch, HistoryTarget;
	import cydo.agent.drivers.codex : RouteOwnerKind, SO, TestCodexConnection, startCodexResourceTurnForTest;
	import cydo.agent.drivers.codex.rpc : SessionThreadStartResult, Sourced;

	enum ownerId = "owner";
	enum childId = "child";
	enum ownerTid = 1;
	enum childTid = 2;
	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	auto ownerConnection = new TestCodexConnection;
	auto ownerServer = makeTestAppServerProcess(ownerConnection);
	auto ownerTask = TaskData(ownerTid, "workspace", "/work");
	ownerTask.history.reset(Watermark.driverServed());
	auto owner = agent.makeSession(ownerServer, ownerTid, SessionConfig.init, RouteOwnerKind.task);
	owner.onLiveTurn = &ownerTask.history.noteLiveNativeTurn;
	SessionThreadStartResult opened;
	opened.thread.id = ownerId;
	opened.model = "model";
	owner.onThreadStarted(Sourced!SessionThreadStartResult(opened, ""), ownerId, "/work");
	startCodexResourceTurnForTest(owner, "historical");

	auto readerConnection = ownerConnection;
	auto child = TaskData(childTid, "workspace", "/work");
	child.resource = TaskResource(TaskResourceKind.codex_thread, childId);
	child.parentTid = ownerTid;
	child.history.reset(Watermark.driverServed());
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid == childTid ? &child : &ownerTask,
		resourceTids: (int) => [child.tid],
		applyNativeRun: (int, NativeRunView view) { child.resourceNativeRun = view; },
		shuttingDown: () => false,
		appendResourceEvent: (int, TranslatedEvent) {},
		catalogChanged: (int) {},
	));
	runner.bindResourceTestOwner(ownerTid, owner, agent, profile);

	auto target = HistoryTarget(TaskResourceKind.codex_thread, childId);
	Promise!DriverHistory read;
	int launches;
	final switch (source)
	{
		case ChildHistoryServer.registered:
			readerConnection = new TestCodexConnection;
			auto childServer = makeTestAppServerProcess(readerConnection);
			auto route = agent.makeSession(childServer, childTid, SessionConfig.init, RouteOwnerKind.task);
			opened.thread.id = childId;
			route.onThreadStarted(Sourced!SessionThreadStartResult(opened, ""), childId, "/work");
			runner.registerResourceSession(ownerTid, childTid, route);
			startCodexResourceTurnForTest(route, "latest");
			goto case ChildHistoryServer.liveOwner;
		case ChildHistoryServer.liveOwner:
			read = runner.loadDriverHistory(childTid, HistoryAccess.driverServed(agent, profile, ownerId, target));
			break;
		case ChildHistoryServer.pooled:
			readerConnection = new TestCodexConnection;
			auto pooled = makeTestAppServerProcess(readerConnection);
			auto launch = testLaunch(profile: profile,
				executable: "/bin/codex").launch;
			SessionConfig config;
			config.workspace = "workspace";
			__traits(getMember, agent, "serverPool")[agent.serverPoolKeyForTest(config.workspace, launch)] = pooled;
			read = agent.loadHistory(ownerId, profile, () => null,
				() => cast(const(bool[string])) null, () {
				launches++;
				return resolve(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.wait, launch, config));
			}, target);
			break;
	}
	drainNextTicks();
	assert(launches == (source == ChildHistoryServer.pooled ? 1 : 0));

	string[] stops;
	bool settled;
	read.then((DriverHistory history) {
		@JSONPartial static struct EventType { string type; }
		assert(history.resources.length == 0);
		foreach (event; history.events)
			if (jsonParse!EventType(event.translated).type == "turn/stop")
				stops ~= jsonParse!TurnStopEvent(event.translated).history_boundary.anchor;
		settled = true;
	}, (Exception error) { assert(false, error.msg); }).ignoreResult();

	void respond(string method, string result)
	{
		auto request = readerConnection.takeRequest(method);
		@JSONPartial static struct ThreadQuery { string threadId; }
		assert(jsonParse!ThreadQuery(toJson(request.params)).threadId == childId);
		JsonRpcResponse response;
		response.result = jsonParse!SO(result);
		readerConnection.respond(request, response);
		drainNextTicks();
	}

	respond("thread/read", `{"thread":{"id":"child","historyMode":"paginated","cwd":"/work",`
		~ `"cliVersion":"0.171.0","modelProvider":"openai","preview":""}}`);
	respond("thread/turns/list", `{"data":[{"id":"historical","status":"completed"},`
		~ `{"id":"latest","status":"completed"}],"nextCursor":null}`);
	respond("thread/items/list", `{"data":[{"turnId":"historical",`
		~ `"item":{"type":"agentMessage","id":"first","text":"Earlier reply"}},`
		~ `{"turnId":"latest","item":{"type":"agentMessage","id":"second","text":"Later reply"}}],`
		~ `"nextCursor":null}`);
	assert(settled && readerConnection.sentMessages.length == 0 && ownerConnection.sentMessages.length == 0);
	assert(stops == (source == ChildHistoryServer.registered ? ["through:historical"] : ["through:historical", "through:latest"]));
}

@("Child history prefers the registered route server and excludes its own live turns")
unittest
{
	readChildHistoryUsing(ChildHistoryServer.registered);
}

@("Child history on the live owner server keeps the child's durable turns")
unittest
{
	readChildHistoryUsing(ChildHistoryServer.liveOwner);
}

@("Cold child history takes one launch and reads on the owner's pooled server")
unittest
{
	readChildHistoryUsing(ChildHistoryServer.pooled);
}

@("A routed method-not-found read installs a stable empty prefix before live turns")
unittest
{
	import cydo.foundation.client : Client;
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode, JsonRpcResponse;
	import cydo.agent.contract : DriverHistory, HistoryTarget;
	import cydo.protocol : RawHistorySource;
	import cydo.agent.drivers.codex : CodexChildRouteFixture, SO;
	import cydo.agent.drivers.codex.rpc : TurnCompletedParams;
	import cydo.domain.tasks.model : TaskData;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.agent.contract : TaskHistoryResolution;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	auto f = new CodexChildRouteFixture("owner");
	auto ownerTask = TaskData(f.ownerTid, "workspace", "/work");
	enum tid = 2;
	auto task = TaskData(tid, "workspace", "/work");
	task.resource = TaskResource(TaskResourceKind.codex_thread, "child");
	task.title = "Child";
	task.parentTid = ownerTask.tid;
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	auto target = HistoryTarget(task.resource.kind, task.resource.id);
	TaskData* lookup(int id)
	{
		assert(id == tid || id == ownerTask.tid);
		return id == tid ? &task : &ownerTask;
	}

	TaskSessionRunner runner;
	int reads, opens;
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		subscribers: (int) => cast(Client[]) null,
		getTask: &lookup,
		resolveTaskHistory: (int id) => TaskHistoryResolution.access(
			HistoryAccess.driverServed(f.agent, profile, "owner", target)),
		loadDriverHistory: (int id, HistoryAccess access) {
			++reads;
			return runner.loadDriverHistory(id, access);
		},
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		resourceFeedActivity: (int) {},
		sendToSubscribed: (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {},
	));
	runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &lookup,
		shuttingDown: () => false,
		catalogChanged: (int) {},
		appendResourceEvent: &pipeline.appendLive,
		discoverResource: (int owner, ref ResourceDiscovery report) {
			assert(owner == ownerTask.tid && report.resource == task.resource);
			assert(report.runId is null);
			return true;
		},
	));
	runner.bindResourceTestOwner(ownerTask.tid, f.owner, f.agent, profile);
	assert(runner.attachResourceRoute(ownerTask.tid, tid));
	pipeline.resourceRouteAttached(tid);
	pipeline.whenHistoryLoaded(tid, () { ++opens; });

	JsonRpcResponse response;
	response.result = jsonParse!SO(
		`{"thread":{"id":"child","historyMode":"paginated","cwd":"/work","cliVersion":"0.171.0","modelProvider":"openai","preview":""}}`);
	f.connection.respond(f.connection.takeRequest("thread/read"), response);
	drainNextTicks();
	response = JsonRpcResponse.init;
	response.error = JsonRpcError.fromCode(JsonRpcErrorCode.methodNotFound, "index not ready");
	f.connection.respond(f.connection.takeRequest("thread/turns/list"), response);
	drainNextTicks();
	assert(reads == 1 && opens == 1 && f.connection.sentMessages.length == 0);
	assert(task.history.isLoaded && !task.history.needsResourceRecheck && task.history.length == 0);

	f.connection.receiveNotification(
		`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"next","rootTurnId":"next","items":[],"itemsView":"notLoaded","status":"inProgress"}}}`);
	f.connection.receiveNotification(`{"method":"thread/status/changed","params":{"threadId":"child","status":{"type":"idle"}}}`);
	f.connection.receiveNotification(
		`{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"next","rootTurnId":"next","items":[],"itemsView":"summary","status":"completed"}}}`);
	pipeline.whenHistoryLoaded(tid, () { ++opens; });
	drainNextTicks();
	assert(reads == 1 && opens == 2 && f.connection.sentMessages.length == 0);
	assert(task.history.isLoaded && !task.history.needsResourceRecheck && task.history.length == 1);
	auto raw = jsonParse!RawHistorySource(task.history.rawAt(0));
	@JSONPartial static struct NativeCompletion { string method; TurnCompletedParams params; }
	auto completed = jsonParse!NativeCompletion(raw.cydo_primary.json);
	assert(completed.method == "turn/completed" && completed.params.turn.id == "next");
}

@("Current OpenCode resource routes publish changes to writable input")
unittest
{
	import cydo.agent.drivers.opencode : OpencodeAgent;

	auto owner = TaskData(1, "workspace", "/work");
	auto child = TaskData(2, "workspace", "/work");
	child.parentTid = owner.tid;
	child.resource = TaskResource(TaskResourceKind.opencode_session, "child");
	auto route = new DeferredExitTestSession;
	bool[] writable;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid == child.tid ? &child : &owner,
		shuttingDown: () => false,
		failPendingPermissionPromptOnExit: (int) {},
	));
	runner.bindResourceTestOwner(owner.tid, new DeferredExitTestSession, new OpencodeAgent,
		NativeHistoryProfile(AgentDriver.opencode, "/profile"));
	runner.host_.catalogChanged = (int tid) {
		assert(tid == child.tid);
		writable ~= !runner.writableResourceRoute(child).isNull;
	};
	runner.registerResourceSession(owner.tid, child.tid, route);
	auto publish = route.publishedStateChanged;
	route.running = false;
	publish();
	assert(writable == [true, false]);
	route.exitCallback(0);
	publish();
	assert(route.publishedStateChanged is null && writable == [true, false, false]);
}

@("A retiring Codex owner cannot attach new resource routes")
unittest
{
	import std.algorithm : all;
	import cydo.agent.drivers.codex : CodexChildRouteFixture;
	import cydo.domain.tasks.model : TaskData;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto f = new CodexChildRouteFixture("owner");
	auto owner = TaskData(f.ownerTid, "workspace", "/work");
	auto child = TaskData(2, "workspace", "/work");
	child.resource = TaskResource(TaskResourceKind.codex_thread, "child");
	child.title = "Child";
	child.parentTid = owner.tid;
	int[] snapshots;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid == owner.tid ? &owner : &child,
		resourceTids: (int) => cast(int[]) null,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, null),
		closeToolCalls: (int) {},
		broadcastHistoryOperations: (int) {},
		catalogChanged: (int tid) { snapshots ~= tid; },
		shuttingDown: () => false,
	));
	runner.bindResourceTestOwner(owner.tid, f.owner, f.agent,
		NativeHistoryProfile(AgentDriver.codex, "/profile"));
	snapshots = null;
	f.server.confirmedExit(1);
	assert(runner.sessionForTask(owner.tid) is f.owner);
	assert(snapshots.length > 0 && snapshots.all!(tid => tid == owner.tid));
	const beforeAttach = snapshots.length;
	assert(!runner.attachResourceRoute(owner.tid, child.tid));
	assert(!f.server.hasThreadRouteForTest("child") && snapshots.length == beforeAttach);
	assert(f.owner.attachResource(ResourceDiscovery(child.resource, title: child.title)) is null);
	drainNextTicksAndDueTimers();
	assert(runner.sessionForTask(owner.tid) is null && !f.server.hasThreadRouteForTest("owner"));
	assert(!f.server.hasThreadRouteForTest("child"));
}

@("Startup skips paused tasks and Unpause preserves the normal singleton and active wake paths")
unittest
{
	foreach (singleton; [false, true])
	{
		auto task = TaskData(1, "local", "");
		task.status = singleton ? TaskStatus.alive : TaskStatus.active;
		task.paused = true;
		int nudges;
		bool[] persisted;
		auto session = new YieldGateTestSession;
		auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int tid) => &task,
			persistTaskPaused: (int tid, bool paused) { persisted ~= paused; },
			catalogChanged: (int tid) {},
			hasOutstandingWork: (int tid) => false,
			snapshotTaskIds: () => [1],
			isSingletonTask: (const TaskData*) => singleton,
			transitionTask: (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange change) {
				assert(0, "Startup must skip a paused singleton before deciding its status");
			},
			pump: (int tid) => false,
			unparkMailbox: (int) {},
			sendSystemRestartNudge: (int tid, AgentSession target, TurnClaim claim, bool retryTool) {
				assert(tid == 1 && target is session && retryTool);
				nudges++;
				task.acceptTurn(claim);
				return resolve(SubmissionOutcome());
			},
		));
		task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
			assert(state == ProcessState.Alive && !task.paused && persisted == [false]);
			runner.mapTestSession(1, session, new ClaudeCodeAgent);
			return resolve(state);
		}));

		runner.resumeInFlightTasks();
		drainNextTicks();
		assert(task.paused && runner.sessionForTask(1) is null);
		assert(runner.unpauseTask(1) is null);
		drainNextTicks();
		assert(nudges == (singleton ? 0 : 1) && !task.paused && runner.sessionForTask(1) is session);
	}
}

@("Live pause refusal preserves task state and a failed freezer write rolls back persistence")
unittest
{
	class FreezerRefusal : YieldGateTestSession
	{
		string unavailable = "Task is starting";
		bool freezeAttempted;
		override @property string pauseUnavailable() const { return unavailable; }
		override void setFrozen(bool frozen)
		{
			assert(frozen);
			freezeAttempted = true;
			throw new Exception("Freezer write failed");
		}
	}

	auto task = TaskData(1, "local", "");
	task.status = TaskStatus.active;
	string hostReason = "Pausing requires a systemd user service";
	bool[] persisted;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => &task,
		pauseUnavailableReason: () => hostReason,
		persistTaskPaused: (int tid, bool paused) { persisted ~= paused; },
	));
	auto session = new FreezerRefusal;
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) => resolve(state), ProcessState.Alive));
	runner.mapTestSession(1, session, new ClaudeCodeAgent);

	assert(runner.pauseTask(1) == hostReason);
	hostReason = null;
	assert(runner.pauseTask(1) == "Task is starting");
	assert(!task.paused && persisted.length == 0 && !session.freezeAttempted);

	session.unavailable = null;
	assert(runner.pauseTask(1) == "Freezer write failed");
	assert(session.freezeAttempted && persisted == [true, false] && !task.paused);
}

@("Kill signals the frozen scope before clearing Pause and queues Dead before releasing reads")
unittest
{
	auto task = TaskData(1, "local", "");
	task.status = TaskStatus.active;
	task.paused = true;
	bool persistedPaused = true;
	int pauseWrites, pausePublications;
	bool[] killOffers;

	class PausedKillSession : YieldGateTestSession
	{
		bool held = true;
		bool signalled, killed;
		override @property bool frozen() const { return held; }
		override void signalScopeKill()
		{
			assert(task.paused && persistedPaused && held);
			assert(!task.wasKilledByUser && !task.sessionKilled && !task.processQueue.deadPending);
			assert(pauseWrites == 0 && pausePublications == 0 && !signalled);
			signalled = true;
		}
		override bool kill()
		{
			assert(signalled && held && !task.paused && !persistedPaused);
			assert(task.wasKilledByUser && task.sessionKilled && task.processQueue.deadPending);
			assert(pauseWrites == 1 && pausePublications == 0);
			held = false;
			killed = true;
			return true;
		}
	}

	TaskSessionRunner runner;
	void observePublication(int tid) { killOffers ~= runner.taskCanKill(tid); }
	runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => &task,
		persistTaskPaused: (int tid, bool paused) {
			persistedPaused = paused;
			++pauseWrites;
		},
		publishPauseChange: (int tid) {
			assert(!task.paused && !persistedPaused);
			++pausePublications;
			observePublication(tid);
		},
		failPendingPermissionPromptOnExit: (int tid) {},
		closeToolCalls: (int tid) {},
	));
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) => resolve(state), ProcessState.Alive));
	auto session = new PausedKillSession;
	runner.mapTestSession(1, session, new ClaudeCodeAgent);
	runner.host_.catalogChanged = &observePublication;

	assertKillOffer(runner, 1, TaskSessionRunner.KillAction.killProcess, false, true);
	assert(runner.killTask(1, false) is null);
	drainNextTicks();
	assertKillOffer(runner, 1, TaskSessionRunner.KillAction.none);
	assert(session.killed && !session.frozen && pauseWrites == 1 && pausePublications == 1);
	assert(killOffers.length);
	foreach (offered; killOffers)
		assert(!offered);
}

@("Paused task starts assert at the session and fork-source launch boundaries")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto task = TaskData(1, "local", "");
	task.status = TaskStatus.active;
	task.paused = true;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int) => &task, shuttingDown: () => false));
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1)));
	task.processQueue.requestAlive(() => resolve()).ignoreResult();
	assertThrown!AssertError(drainNextTicks());
	HistoryAccess source;
	assertThrown!AssertError(runner.openCodexForkSourceOperation(1, source, NativeHistorySource.init));
}

@("Kill closes a private Codex fork owner and preserves the source task status")
unittest
{
	import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest, readyCodexSessionForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	alias Action = TaskSessionRunner.KillAction;
	enum Close { immediateKill, drainingKill, routeMismatch, retirement }
	foreach (status; [TaskStatus.active, TaskStatus.waiting, TaskStatus.failed])
	foreach (close; [Close.immediateKill, Close.drainingKill, Close.routeMismatch, Close.retirement])
	{
		enum tid = 1;
		auto task = TaskData(tid, "local", "");
		task.status = status;
		bool[] snapshots;
		TaskSessionRunner runner;
		void publish(int id)
		{
			assert(id == tid);
			snapshots ~= runner.taskCanKill(id);
		}
		runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int id) => &task,
			catalogChanged: &publish,
			pauseAvailabilityChanged: &publish,
			broadcastHistoryOperations: (int) {},
		));
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid)));

		auto releaseLease = runner.beginHistoryOperation(tid, HistoryLeaseKind.mutation);
		auto operation = new CodexForkSourceOperation(ProcessLaunch.init);
		void delegate(int) confirmedExit;
		auto session = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
		__traits(getMember, session, "startupOutstanding_") = close != Close.immediateKill;
		operation.attachOwner(new CodexForkSourceOwner(session, "source-thread"));
		runner.registerForkSourceOperation(tid, operation);
		int routeRefusals;
		operation.routeReady.except((Exception error) {
			++routeRefusals;
			releaseLease();
		}).ignoreResult();

		assert(runner.sessionForTask(tid) is null && runner.nativeHistorySourceOperationInProgress(tid));
		assertKillOffer(runner, tid, Action.closeForkSource);
		assert(snapshots[$ - 1]);
		snapshots = null;
		final switch (close)
		{
			case Close.immediateKill, Close.drainingKill:
				assert(runner.killTask(tid, true) is null);
				assert(session.inputClosed);
				break;
			case Close.routeMismatch: readyCodexSessionForTest(session); break;
			case Close.retirement: confirmedExit(0); break;
		}
		if (close != Close.immediateKill)
		{
			// Retirement marks the server dead before it delivers exit to the route.
			assert(runner.nativeHistorySourceOperationInProgress(tid));
			assertKillOffer(runner, tid, Action.none);
			assert(snapshots.length && !snapshots[$ - 1]);
			assert(task.status == status);
			if (close != Close.retirement)
				confirmedExit(0);
		}
		drainNextTicksAndDueTimers();
		assert(routeRefusals == 1 && task.historyOperations == 0);
		assert(!runner.nativeHistorySourceOperationInProgress(tid) && task.status == status);
		assert(snapshots[$ - 1] == runner.taskCanKill(tid));
		assertKillOffer(runner, tid, status == TaskStatus.failed ? Action.none : Action.failWithoutProcess);
	}
}

@("An owning task cannot pause while its virtual Codex or OpenCode resource holds a fork or undo lease")
unittest
{
	// Fork and undo both acquire a lease through beginHistoryOperation.
	foreach (kind; [TaskResourceKind.codex_thread, TaskResourceKind.opencode_session])
	{
		auto owner = TaskData(1, "local", "");
		owner.status = TaskStatus.active;
		auto resource = TaskData(2, "local", "");
		resource.parentTid = owner.tid;
		resource.resource = TaskResource(kind, "child-session");
		int[] catalogMarks;
		auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int tid) => tid == owner.tid ? &owner : &resource,
			resourceTids: (int tid) => tid == owner.tid ? [resource.tid] : null,
			pauseUnavailableReason: () => cast(string) null,
			persistTaskPaused: (int tid, bool paused) {
				assert(tid == owner.tid && paused);
			},
			catalogChanged: (int tid) { catalogMarks ~= tid; },
			pauseAvailabilityChanged: (int tid) { catalogMarks ~= tid; },
		));

		auto release = runner.beginHistoryOperation(resource.tid, HistoryLeaseKind.mutation);
		assert(resource.historyOperations == 1 && owner.historyOperations == 0);
		assert(runner.pauseTask(owner.tid) == "Fork or undo is in progress");
		assert(!owner.paused && catalogMarks == [resource.tid, owner.tid]);
		release();
		assert(resource.historyOperations == 0 && catalogMarks == [resource.tid, owner.tid, resource.tid, owner.tid]);
		assert(runner.pauseTask(owner.tid) is null && owner.paused);
	}
}

version (unittest) private void assertKillOffer(TaskSessionRunner runner, int tid,
	TaskSessionRunner.KillAction expected, bool stopSupported = true, bool clearsPause = false)
{
	auto plan = runner.killPlan(tid, stopSupported);
	assert(plan.action == expected && plan.clearsPause == clearsPause);
	string scopeName;
	assert(runner.taskCanKill(tid, scopeName, stopSupported) == plan.any);
	assert(scopeName == (expected == TaskSessionRunner.KillAction.killProcess ? "test process" : null));
}

@("Kill acts exactly when it is offered, in every lifecycle state")
unittest
{
	alias Action = TaskSessionRunner.KillAction;
	enum Ending { none, end, undo }
	struct Row
	{
		bool killable;
		bool stopSupported;
		Ending ending;
		Action action;
	}
	foreach (row; [
		Row(false, true, Ending.none, Action.terminateStartup),
		Row(false, false, Ending.none, Action.none),
		Row(true, true, Ending.none, Action.killProcess),
		Row(true, false, Ending.none, Action.none),
		Row(true, true, Ending.end, Action.killProcess),
		Row(false, true, Ending.end, Action.none),
		Row(true, true, Ending.undo, Action.killProcess),
	])
	{
		auto scratch = TestDir("mapped-kill-offer");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
		auto runner = fixture.runner;
		auto task = fixture.task;
		auto session = fixture.agent.sessions[0];
		session.killable = row.killable;
		bool[] snapshots;
		runner.host_.catalogChanged = (int tid) { snapshots ~= runner.taskCanKill(tid); };
		runner.host_.pauseAvailabilityChanged = runner.host_.catalogChanged;

		final switch (row.ending)
		{
			case Ending.none: break;
			case Ending.end: runner.endTask(1); break;
			case Ending.undo:
				task.setUndoStopInProgress(true, &runner.pauseAvailabilityChanged);
				runner.requestDead(1, mode: EndMode.cancelTurn).ignoreResult();
				break;
		}
		drainNextTicks();
		assertKillOffer(runner, 1, row.action, row.stopSupported);
		if (row.action == Action.none)
		{
			import core.exception : AssertError;
			import std.exception : assertThrown;
			assertThrown!AssertError(runner.killTask(1, row.stopSupported));
			assert(session.scopeKills == 0 && session.processKills == 0);
			if (row.ending == Ending.none)
				assert(session.endModes.length == 0);
			continue;
		}

		snapshots = null;
		assert(runner.killTask(1, row.stopSupported) is null);
		drainNextTicks();
		if (row.action == Action.terminateStartup)
			assert(session.endModes == [EndMode.terminate]);
		else
			assert(session.scopeKills == 1 && session.processKills == 1 && session.canKill);
		assertKillOffer(runner, 1, Action.none, row.stopSupported);
		assert(snapshots.length && !snapshots[$ - 1]);
		session.exit(0);
		drainNextTicks();
		assert(task.status == TaskStatus.failed && fixture.terminalResults.length == 1);
		assertKillOffer(runner, 1, Action.none);
	}
}

version (unittest) private struct KillPublication
{
	AgentSession session;
	bool agentBound;
	bool alivePending;
	bool deadPending;
	bool canKill;
}

version (unittest) private void observeKillPublications(MemoryExitFixture fixture,
	ref KillPublication[] publications)
{
	auto runner = fixture.runner;
	auto task = fixture.task;
	// Capture the caller's array through a pointer so both host callbacks append to it.
	auto observed = &publications;
	runner.host_.catalogChanged = (int tid) {
		*observed ~= KillPublication(runner.sessionForTask(tid), task.agentBound,
			task.processQueue.alivePending, task.processQueue.deadPending, runner.taskCanKill(tid));
	};
	runner.host_.pauseAvailabilityChanged = runner.host_.catalogChanged;
}

version (unittest) private final class LaunchProbeFixture
{
	MemoryExitFixture lifecycle;
	TaskSessionRunner runner;
	TaskData* task;
	string worktree;
	LaunchGitProbes delegate() job;
	Promise!LaunchGitProbes pendingProbe;
	int probeCalls;
	int historyResets;
	Exception rejection;
	bool resumed;

	this(GitMetadataLaunchFixture git, bool realWorker = false)
	{
		lifecycle = new MemoryExitFixture(git.root, TaskStatus.active, "", false);
		task = lifecycle.task;
		task.projectPath = git.primaryRepo;
		task.worktreeTid = task.tid;
		worktree = git.linkedCheckout;
		auto host = lifecycle.runner.host_;
		host.worktreePath = (const TaskData*) => worktree;
		host.effectiveCwd = (const TaskData*) => worktree;
		host.snapshotTaskIds = () => [task.tid];
		host.resetHistoryWatermarkAfterExit = (int tid) { ++historyResets; };
		if (realWorker)
			host.runLaunchProbe = null;
		else
			host.runLaunchProbe = (LaunchGitProbes delegate() probe) {
				++probeCalls;
				assert(job is null, "A second Git probe was scheduled while one was held");
				job = probe;
				pendingProbe = new Promise!LaunchGitProbes;
				return pendingProbe;
			};
		runner = lifecycle.runner = new TaskSessionRunner(host);
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(task.tid)));
	}

	void wake(bool userReopen = false)
	{
		runner.wakeSession(task.tid, (AgentSession) => resolve(), userReopen: userReopen).then({ resumed = true; },
			(Exception error) { rejection = error; }).ignoreResult();
	}

	void holdWake(bool userReopen = false)
	{
		wake(userReopen);
		drainNextTicks();
		assert(job !is null && probeCalls == 1);
		assert(task.processQueue.alivePending && !resumed && rejection is null);
		assert(lifecycle.agent.sessions.length == 0 && runner.sessionForTask(task.tid) is null);
	}

	void release()
	{
		assert(job !is null);
		auto result = job();
		job = null;
		pendingProbe.fulfill(result);
		drainNextTicks();
	}

	void assertStarted()
	{
		assert(resumed && rejection is null && lifecycle.agent.sessions.length == 1);
		assert(runner.sessionForTask(task.tid) is lifecycle.agent.sessions[0]);
		assert(!task.processQueue.alivePending);
		assert(task.launch.nativeHistoryProfile.root.length > 0);
	}

	void assertFailed(string reason)
	{
		import std.algorithm : canFind;

		assert(cast(TaskWakeFailed) rejection && rejection.msg == reason);
		assert(!resumed && !task.processQueue.alivePending);
		assert(lifecycle.agent.sessions.length == 0 && runner.sessionForTask(task.tid) is null);
		assert(task.status == TaskStatus.failed && task.failureText == reason);
		assert(historyResets == 1 && lifecycle.diagnostics.length == 1);
		assert(lifecycle.diagnostics[0].canFind("Failed to resume session")
			&& lifecycle.diagnostics[0].canFind(reason));
	}
}

@("A writer reenters worktree admission if its launch mode changes during the Git probe")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "worktree-launch-read-only-reload",
		(GitMetadataLaunchFixture git) {
			auto f = new LaunchProbeFixture(git);
			auto runner = f.runner;
			auto waits = new ConditionWaits(ConditionWaitsHost.init);
			f.lifecycle.addTask(2, TaskStatus.active, "holder", false);
			auto peer = &f.lifecycle.tasks[2];
			peer.worktreeTid = 99;
			f.task.worktreeTid = 99;
			f.task.overrides = TaskOverrides(read_only: nullable(true));
			runner.host_.snapshotTaskIds = () => [1, 2];
			runner.host_.conditionWaits = () => waits;
			runner.installTestWorktreeLock(f.lifecycle.tasks);
			peer.observeTurn();
			drainNextTicks();
			assert(runner.worktreeLock.holder(99) == 2);

			f.holdWake();
			f.task.overrides = TaskOverrides.init;
			runner.scheduleWorktreeSweep(f.task.tid);
			f.release();
			assert(runner.worktreeLock.queued(1, AdmissionOrigin.launch));
			assert(!f.resumed && f.lifecycle.agent.sessions.length == 0);

			peer.closeTurnForTest();
			drainNextTicks();
			f.assertStarted();
			assert(runner.taskWritesWorktree(f.task));
		});
}

version (unittest) private class HistoryProbeCodexAgent : CodexAgent
{
	override string executableName(const string[string] env) { return "/bin/true"; }
}

version (unittest) private final class HeldHistoryProbeAgent : HistoryProbeCodexAgent
{
	DriverHistoryLaunch launch;
	Promise!DriverHistory result;
	Promise!DriverHistoryLaunch delegate() requestLaunch;

	override Promise!DriverHistory loadHistory(string sessionId,
		const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
		const(bool[string]) delegate() liveTurnIds,
		Promise!DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init)
	{
		assert(currentOwner() is null);
		result = new Promise!DriverHistory;
		requestLaunch = obtainLaunch;
		return requestLaunch().then((obtained) {
			launch = obtained;
			return result;
		});
	}
}

version (unittest) private NativeHistoryProfile configureHistoryProbe(
	LaunchProbeFixture fixture, GitMetadataLaunchFixture git, HistoryProbeCodexAgent agent)
{
	import configy.attributes : SetInfo;
	import std.file : write;

	auto runner = fixture.runner;
	auto config = runner.host_.currentConfig();
	auto codex = config.agents.runnable["claude"];
	codex.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
	codex.sandbox.isolate_filesystem = SetInfo!bool(true);
	config.agents.runnable["codex"] = codex;
	config.workspaces[0].sandbox.isolate_filesystem = SetInfo!bool(true);
	auto bwrap = buildPath(git.root, "bwrap");
	write(bwrap, "");
	runner.host_.bwrapCandidates = Nullable!(string[])([bwrap]);
	runner.host_.taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
	fixture.task.agentName = "codex";
	fixture.task.agentSessionId = "history-thread";
	return NativeHistoryProfile(AgentDriver.codex, codex.sandbox.env["CODEX_HOME"]);
}

@("Cold driver history waits for Git grants and cleans up its launch when the read settles")
unittest
{
	import std.file : exists;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "history-probe-cold", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		auto agent = new HeldHistoryProbeAgent;
		auto profile = configureHistoryProbe(fixture, git, agent);
		auto task = fixture.task;
		bool loaded;
		fixture.runner.loadDriverHistory(task.tid, HistoryAccess.driverServed(agent, profile, task.agentSessionId))
			.then((DriverHistory) { loaded = true; }, (Exception e) { assert(false, e.msg); }).ignoreResult();
		drainNextTicks();
		assert(fixture.job !is null && agent.launch is null && !loaded);

		fixture.release();
		assert(agent.launch !is null && !loaded);
		auto sandbox = agent.launch.processLaunch.sandbox;
		assert(!sandbox.paths.exact(git.commonGitDir).isNull);
		assert(!sandbox.paths.exact(git.linkedGitDir).isNull);
		auto files = agent.launch.processLaunch.artifacts.files;
		assert(files.length > 0);
		foreach (path; files)
			assert(exists(path));

		DriverHistoryLaunch repeated;
		agent.requestLaunch().then((launch) { repeated = launch; },
			(Exception error) { assert(false, error.msg); }).ignoreResult();
		drainNextTicks();
		assert(repeated is agent.launch && fixture.probeCalls == 1);

		agent.result.fulfill(DriverHistory.init);
		drainNextTicks();
		assert(loaded);
		foreach (path; files)
			assert(!exists(path));
	});
}

@("Driver history borrows a newly mapped launch and obtains an owned launch after exit")
unittest
{
	import std.file : exists, write;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "history-probe-live", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		auto agent = new HeldHistoryProbeAgent;
		auto profile = configureHistoryProbe(fixture, git, agent);
		auto task = fixture.task;
		auto runner = fixture.runner;
		bool loaded;
		runner.loadDriverHistory(task.tid, HistoryAccess.driverServed(agent, profile, task.agentSessionId))
			.then((DriverHistory) { loaded = true; }, (Exception e) { assert(false, e.msg); }).ignoreResult();
		drainNextTicks();
		assert(fixture.job !is null && agent.launch is null && !loaded);

		auto liveTemp = buildPath(git.root, "live-history-temp");
		write(liveTemp, "");
		auto liveLease = testLaunch(profile: profile, files: [liveTemp]);
		task.installLaunch(liveLease);
		auto session = new DeferredExitTestSession;
		auto config = SessionConfig(workspace: "local", model: "live-model");
		runner.mapSession(task.tid, TaskSessionRunner.SessionBinding(session, agent, profile, config));

		fixture.release();
		assert(agent.launch !is null && !loaded);
		assert(agent.launch.processLaunch.artifacts.files == [liveTemp]);
		assert(agent.launch.sessionConfig == config);

		runner.unmapSession(task.tid);
		task.releaseLaunch();
		assert(!loaded && exists(liveTemp), "A pending history read must retain the stopped owner's files");
		auto observer = agent.launch.processLaunch.hold();
		DriverHistoryLaunch replacement;
		agent.requestLaunch().then((launch) { replacement = launch; },
			(Exception error) { assert(false, error.msg); }).ignoreResult();
		drainNextTicks();
		assert(fixture.probeCalls == 2 && replacement is null);
		fixture.release();
		assert(replacement !is null && replacement !is agent.launch);
		auto ownedPaths = replacement.processLaunch.artifacts.files;
		assert(ownedPaths.length > 0);
		foreach (path; ownedPaths)
			assert(exists(path));

		agent.result.fulfill(DriverHistory.init);
		drainNextTicks();
		assert(loaded && exists(liveTemp), "The read must leave files held by another lease intact");
		observer.release();
		assert(!exists(liveTemp), "The read must release its share of the live launch");
		foreach (path; ownedPaths)
			assert(!exists(path));
	});
}

@("Codex rejects driver history when its configured profile changes during Git probing")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "history-probe-profile", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		auto agent = new HistoryProbeCodexAgent;
		auto profile = configureHistoryProbe(fixture, git, agent);
		auto task = fixture.task;
		Exception failure;
		fixture.runner.loadDriverHistory(task.tid, HistoryAccess.driverServed(agent, profile, task.agentSessionId))
			.then((DriverHistory) { assert(false, "History resolved with a different profile"); },
				(Exception e) { failure = e; }).ignoreResult();
		drainNextTicks();
		assert(fixture.job !is null && failure is null);

		auto newRoot = buildPath(git.root, "new-codex-profile");
		fixture.runner.host_.currentConfig().agents.runnable["codex"].sandbox.env["CODEX_HOME"] = newRoot;
		fixture.release();
		assert(failure !is null);
		assert(failure.msg == "Codex history for session " ~ task.agentSessionId ~ " belongs to " ~ profile.root
			~ " but the launch resolves to " ~ newRoot, failure.msg);
	});
}

@("A sandbox command reuses a live launch installed while Git probing is pending")
unittest
{
	import std.file : exists, write;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "operation-probe-live", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		auto command = fixture.runner.runInTaskSandbox(fixture.task.tid,
			["/bin/sh", "-c", "printf %s \"$MARK\""]);
		assert(fixture.job !is null);
		auto liveTemp = buildPath(git.root, "live-temp");
		write(liveTemp, "");
		auto liveLease = testLaunch(
			profile: NativeHistoryProfile(AgentDriver.claude, buildPath(git.root, "live-profile")),
			unscopedWrapper: ["env", "MARK=live"], files: [liveTemp],
			recipe: LinuxLaunchRecipe(scopeArgs: ["false", "--"]));
		fixture.task.installLaunch(liveLease);

		fixture.release();
		auto result = waitForSandboxedCommand(command);
		assert(result.status == 0 && cast(string) result.stdout == "live");
		assert(exists(liveTemp), "The command cleaned up a borrowed launch");
	});
}

@("A live sandbox command holds its launch through exit after task release")
unittest
{
	import std.file : exists, write;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "operation-probe-held", (GitMetadataLaunchFixture git) {
		foreach (probePending; [false, true])
		{
			auto fixture = new LaunchProbeFixture(git);
			auto liveTemp = buildPath(git.root, "held-live-temp");
			write(liveTemp, "");
			Promise!SandboxedCommandResult run()
			{
				return fixture.runner.runInTaskSandbox(fixture.task.tid, ["/bin/sh", "-c", ":"]);
			}
			auto command = probePending ? run() : null;
			auto taskLease = testLaunch(
				profile: NativeHistoryProfile(AgentDriver.claude, buildPath(git.root, "live-profile")),
				files: [liveTemp]);
			fixture.task.installLaunch(taskLease);
			if (probePending)
				fixture.release();
			else
			{
				command = run();
				drainNextTicks();
			}

			// Only promise callbacks have run. The child exit is still pending.
			fixture.task.releaseLaunch();
			assert(exists(liveTemp), "The command must retain the stopped owner's files");
			assert(waitForSandboxedCommand(command).status == 0);
			assert(!exists(liveTemp), "The command must release the borrowed launch on exit");
		}
	});
}

@("Deleting a draft during Git probing rejects its sandbox command")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "operation-probe-deleted", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		fixture.task.status = TaskStatus.pending;
		auto command = fixture.runner.runInTaskSandbox(fixture.task.tid, ["/bin/sh", "-c", ":"]);
		assert(fixture.job !is null);
		fixture.runner.host_.getTask = (int) => null;
		Exception failure;
		command.then((SandboxedCommandResult) { assert(false, "Deleted task ran its command"); },
			(Exception error) { failure = error; }).ignoreResult();

		fixture.release();
		assert(failure !is null && failure.msg == "Task not found");
	});
}

@("A pending Git probe leaves the loop responsive and installs the inline launch grants")
unittest
{
	import cydo.workflow.workspace.archive_manager : archiveTaskSnapshot;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "launch-probe-pending", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		fixture.wake();
		bool otherTickRan;
		onNextTick(socketManager, { otherTickRan = true; });
		drainNextTicks();
		assert(otherTickRan && fixture.job !is null && fixture.probeCalls == 1);
		assert(!fixture.resumed && fixture.rejection is null);
		assert(fixture.lifecycle.agent.sessions.length == 0);
		assert(fixture.runner.sessionForTask(fixture.task.tid) is null);
		assert(fixture.task.processQueue.alivePending);
		assert(archiveTaskSnapshot(*fixture.task, false).running);
		assert(fixture.runner.pauseUnavailable(fixture.task, "") == "Task is starting");

		fixture.release();
		fixture.assertStarted();
		auto paths = fixture.task.launch.sandbox.paths;
		auto typeDef = fixture.runner.inheritedTaskTypeDef(fixture.task);
		fixture.task.releaseLaunch();
		auto inlineLaunch = fixture.runner.prepareTaskSessionLaunch(
			fixture.task.tid, fixture.lifecycle.agent, typeDef);
		scope (exit) fixture.task.releaseLaunch();
		assert(paths.snapshot() == inlineLaunch.processLaunch.sandbox.paths.snapshot());
		assert(!paths.exact(git.commonGitDir).isNull && !paths.exact(git.linkedGitDir).isNull);
	});
}

@("Tasks with the same checkouts share a pending Git metadata probe")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "launch-probe-shared", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		auto runner = fixture.runner;
		fixture.lifecycle.addTask(2, TaskStatus.active, "", false);
		auto second = 2 in fixture.lifecycle.tasks;
		second.projectPath = fixture.task.projectPath;
		second.worktreeTid = fixture.task.worktreeTid;

		SandboxPaths inlineGrants;
		foreach (checkout; [git.primaryRepo, git.linkedCheckout])
			launchSandbox.grantGitMetadata(inlineGrants, checkout, PathAccess.rw,
				SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, checkout, "checkout"));
		assert(!inlineGrants.exact(git.commonGitDir).isNull && !inlineGrants.exact(git.linkedGitDir).isNull);

		int completed;
		void checkGrants(LaunchGitProbes probes)
		{
			SandboxPaths grants;
			foreach (checkout; [git.primaryRepo, git.linkedCheckout])
				probes.grant(grants, checkout, PathAccess.rw,
					SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, checkout, "checkout"));
			assert(grants.snapshot() == inlineGrants.snapshot());
			++completed;
		}

		runner.probeLaunchGitMetadata(fixture.task.tid).then(&checkGrants).ignoreResult();
		runner.probeLaunchGitMetadata(second.tid).then(&checkGrants).ignoreResult();
		drainNextTicks();
		assert(fixture.probeCalls == 1 && completed == 0);

		fixture.release();
		assert(completed == 2);

		runner.probeLaunchGitMetadata(second.tid).then(&checkGrants).ignoreResult();
		drainNextTicks();
		assert(fixture.probeCalls == 2 && completed == 2);
		fixture.release();
		assert(completed == 3);
	});
}

@("A rejected shared Git probe allows the next request to schedule fresh work")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "launch-probe-shared-rejection", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		auto runner = fixture.runner;
		auto tid = fixture.task.tid;
		auto failure = new Exception("Git probe failed");
		Exception[] rejections;
		foreach (i; 0 .. 2)
			runner.probeLaunchGitMetadata(tid).then(
				(LaunchGitProbes) { assert(false, "Failed probe fulfilled"); },
				(Exception error) { rejections ~= error; }).ignoreResult();
		drainNextTicks();
		assert(fixture.probeCalls == 1 && rejections.length == 0);

		fixture.job = null;
		fixture.pendingProbe.reject(failure);
		drainNextTicks();
		assert(rejections == [failure, failure]);

		string[] checkouts;
		runner.probeLaunchGitMetadata(tid).then((LaunchGitProbes probes) {
			checkouts = probes.checkouts.dup;
		}, (Exception error) { assert(false, error.msg); }).ignoreResult();
		drainNextTicks();
		assert(fixture.probeCalls == 2 && checkouts.length == 0);
		fixture.release();
		assert(checkouts == [git.primaryRepo, git.linkedCheckout]);
	});
}

@("Probing launch metadata for a task without a checkout schedules no Git work")
unittest
{
	auto scratch = TestDir("launch-metadata-without-git");
	auto fixture = new LaunchProbeFixture(GitMetadataLaunchFixture(
		root: scratch.path, workspaceRoot: scratch.path));
	fixture.task.worktreeTid = 0;
	fixture.task.projectPath = scratch.path;
	bool completed;
	fixture.runner.probeLaunchGitMetadata(fixture.task.tid).then((LaunchGitProbes probes) {
		assert(probes.checkouts.length == 0 && probes.metadata.length == 0);
		completed = true;
	}).ignoreResult();
	drainNextTicks();
	assert(completed && fixture.probeCalls == 0);
}

@("Unpause records a recovery wake before the Git probe installs a session")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "unpause-probe", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		auto runner = fixture.runner;
		auto task = fixture.task;
		task.paused = true;
		runner.host_.persistTaskPaused = (int tid, bool paused) {};
		runner.host_.hasOutstandingWork = (int tid) => false;
		runner.host_.unparkMailbox = (int tid) {};
		bool nudged;
		runner.host_.sendSystemRestartNudge = (int tid, AgentSession target, TurnClaim claim, bool retry) {
			assert(retry && target is runner.sessionForTask(tid));
			task.acceptTurn(claim);
			nudged = true;
			return resolve(SubmissionOutcome());
		};
		const generation = task.processQueue.wakeGeneration;
		const incarnation = task.sessionIncarnation;
		auto refusal = runner.unpauseTask(task.tid);
		assert(refusal is null && task.processQueue.wakeGeneration == generation + 1);
		drainNextTicks();
		assert(fixture.job !is null && task.processQueue.alivePending && !nudged);
		assert(!task.currentUserWakePending && task.sessionIncarnation == incarnation);
		assert(runner.sessionForTask(task.tid) is null);

		fixture.release();
		assert(nudged && runner.sessionForTask(task.tid) !is null);
	});
}

version (unittest) private void checkKilledForkSourceProbe(bool retry)
{
	import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "launch-probe-kill-fork-source", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		auto task = fixture.task;
		const tid = task.tid;
		task.status = TaskStatus.completed;
		task.agentName = "codex";
		task.agentSessionId = "source-thread";

		auto agent = new UnattachedExitTestCodexAgent;
		auto runner = fixture.runner;
		auto config = runner.host_.currentConfig();
		auto configured = config.agents.runnable["claude"];
		configured.driver.value = AgentDriver.codex;
		config.agents.runnable["codex"] = configured;
		runner.host_.taskAgent = (const TaskData* td) => testTaskAgent(td.agentName, agent);
		runner.host_.broadcastHistoryOperations = (int) {};
		int launchFailures;
		runner.host_.taskLaunchFailed = (int, Exception) { ++launchFailures; };
		fixture.holdWake();

		auto releaseLease = runner.beginHistoryOperation(tid, HistoryLeaseKind.mutation);
		auto operation = new CodexForkSourceOperation(ProcessLaunch.init);
		void delegate(int) confirmedExit;
		auto source = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
		operation.attachOwner(new CodexForkSourceOwner(source, task.agentSessionId));
		runner.registerForkSourceOperation(tid, operation);
		operation.routeReady.except((Exception) { releaseLease(); }).ignoreResult();

		assert(runner.killPlan(tid, true).action == TaskSessionRunner.KillAction.closeForkSource);
		assert(runner.killTask(tid, true) is null && source.inputClosed);
		confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(cast(SessionSubmissionCancelled) fixture.rejection);
		assert(!runner.nativeHistorySourceOperationInProgress(tid) && task.historyOperations == 0);
		assert(!task.processQueue.deadPending);

		auto oldRejection = fixture.rejection;
		Exception retryRejection;
		bool retried;
		if (retry)
			runner.resumeTask(tid).then({ retried = true; },
				(Exception error) { retryRejection = error; }).ignoreResult();

		fixture.release();
		assert(!fixture.resumed && fixture.rejection is oldRejection);
		assert(!task.processQueue.alivePending && fixture.probeCalls == 1);
		assert(launchFailures == 0 && fixture.historyResets == 0 && fixture.lifecycle.diagnostics.length == 0);
		if (retry)
		{
			assert(retried, retryRejection is null ? "Replacement Resume did not settle" : retryRejection.msg);
			assert(agent.launchCount == 1 && runner.sessionForTask(tid) !is null);
		}
		else
		{
			assert(agent.launchCount == 0 && runner.sessionForTask(tid) is null);
			assert(task.status == TaskStatus.completed);
		}
	});
}

@("A killed Codex fork source cannot revive the canceled Resume after its probe")
unittest
{
	checkKilledForkSourceProbe(false);
}

@("A new Resume uses the held probe after a killed Codex fork source exits")
unittest
{
	checkKilledForkSourceProbe(true);
}

version (unittest) private void checkEndWithWorkflowWake(bool beforeTransition)
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "launch-probe-end", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		auto runner = fixture.runner;
		const tid = fixture.task.tid;
		Exception userRejection, workflowRejection;
		bool workflowSettled;
		int userWrites, workflowWrites;
		runner.wakeSession(tid, (AgentSession) {
			++userWrites;
			return resolve();
		}, userReopen: true).except((Exception error) { userRejection = error; }).ignoreResult();
		if (!beforeTransition)
		{
			drainNextTicks();
			assert(fixture.job !is null);
		}
		runner.wakeSession(tid, (AgentSession target) {
			assert(target is runner.sessionForTask(tid));
			++workflowWrites;
			return resolve();
		}).then({ workflowSettled = true; },
			(Exception error) { workflowRejection = error; }).ignoreResult();
		runner.requestTaskEnd(tid);
		drainNextTicks();
		assert(fixture.job !is null, "End prevented the workflow wake from reaching the probe");
		assert(!fixture.task.processQueue.deadPending && fixture.task.processQueue.alivePending);
		fixture.release();

		assert(workflowSettled, workflowRejection is null ? "Workflow wake did not settle" : workflowRejection.msg);
		assert(cast(SessionSubmissionCancelled) userRejection && userWrites == 0 && workflowWrites == 1);
		assert(fixture.lifecycle.agent.sessions.length == 1);
		assert(!fixture.task.processQueue.deadPending && !fixture.task.processQueue.alivePending);
	});
}

@("End during a held Git probe preserves the workflow wake")
unittest
{
	checkEndWithWorkflowWake(false);
}

@("End before an Alive transition preserves the workflow wake")
unittest
{
	checkEndWithWorkflowWake(true);
}

@("Kill and subtree Kill prevent a held Git probe from starting a session")
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (tree; [false, true])
		withGitMetadataLaunchFixture(gitEnv, "launch-probe-kill", (GitMetadataLaunchFixture git) {
			auto fixture = new LaunchProbeFixture(git);
			fixture.holdWake();
			const tid = fixture.task.tid;
			if (tree)
				assert(fixture.runner.killTaskTree(tid, (int) => true).length == 0);
			else
				assert(fixture.runner.killTask(tid, true) is null);
			assert(fixture.task.treeKilled == tree && fixture.task.status == TaskStatus.failed);
			auto queue = fixture.task.processQueue;
			assert(queue.deadPending);
			bool dead;
			queue.requestDead(() { dead = true; }).ignoreResult();
			fixture.release();
			assert(dead && !queue.deadPending && !queue.alivePending);
			assert(cast(SessionSubmissionCancelled) fixture.rejection);
			assert(!fixture.resumed && fixture.lifecycle.agent.sessions.length == 0);
			assert(fixture.runner.sessionForTask(tid) is null);
		});
}

@("Shutdown refuses a wake whose Git probe is held without reporting launch failure")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "launch-probe-shutdown", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		string[] transitionFailures;
		fixture.runner.host_.taskLaunchFailed = (int tid, Exception failure) {
			transitionFailures ~= failure.msg;
		};
		fixture.holdWake();
		fixture.lifecycle.shuttingDown = true;
		fixture.task.processQueue.refuseWakesOnShutdown();
		fixture.release();

		assert(cast(TaskWakeFailed) fixture.rejection && fixture.rejection.msg == "Shutting down");
		assert(transitionFailures == ["Shutting down"]);
		assert(fixture.historyResets == 0 && fixture.lifecycle.diagnostics.length == 0);
		assert(!fixture.resumed && fixture.lifecycle.agent.sessions.length == 0);
		assert(fixture.runner.sessionForTask(fixture.task.tid) is null);
	});
}

@("A Git probe failure surfaces the inline error and resets startup history")
unittest
{
	import std.algorithm : startsWith;
	import std.exception : collectException;
	import std.file : remove;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "launch-probe-failure", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		fixture.holdWake();
		remove(buildPath(git.linkedCheckout, ".git"));
		auto inlineFailure = collectException(fixture.runner.prepareTaskSessionLaunch(
			fixture.task.tid, fixture.lifecycle.agent, fixture.runner.inheritedTaskTypeDef(fixture.task)));
		assert(inlineFailure !is null
			&& inlineFailure.msg.startsWith("Failed to resolve Git metadata --git-dir for "));
		fixture.release();
		fixture.assertFailed(inlineFailure.msg);
	});
}

@("A different worktree path after probing causes a clean launch failure")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "launch-probe-path-drift", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		fixture.holdWake();
		fixture.worktree = buildPath(git.workspaceRoot, "moved");
		fixture.release();
		fixture.assertFailed("Task checkout changed while its launch was being prepared: "
			~ fixture.worktree);
	});
}

@("A task without a checkout starts without invoking the Git probe runner")
unittest
{
	auto scratch = TestDir("launch-without-git");
	auto fixture = new LaunchProbeFixture(GitMetadataLaunchFixture(
		root: scratch.path, workspaceRoot: scratch.path));
	fixture.task.worktreeTid = 0;
	fixture.wake();
	drainNextTicks();
	assert(fixture.probeCalls == 0);
	fixture.assertStarted();
}

@("The production Git probe worker installs a session through the event loop")
unittest
{
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "launch-probe-worker", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git, true);
		fixture.wake();
		// Start the transition and exhaust main-thread callbacks before servicing
		// the worker's completion anchor.
		drainNextTicks();
		assert(fixture.task.processQueue.alivePending && fixture.lifecycle.agent.sessions.length == 0);
		socketManager.loop();
		fixture.assertStarted();
	});
}

@("An install exception after a held Git probe escapes on the event loop")
unittest
{
	import std.exception : collectException;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "launch-probe-install-exception", (GitMetadataLaunchFixture git) {
		auto fixture = new LaunchProbeFixture(git);
		fixture.holdWake();
		auto failure = new Exception("unexpected session installation failure");
		fixture.runner.host_.catalogChanged = (int) { throw failure; };

		assert(collectException(fixture.release()) is failure);
		assert(fixture.lifecycle.agent.sessions.length == 1);
		assert(!fixture.resumed && fixture.rejection is null);
		assert(fixture.historyResets == 0 && fixture.lifecycle.diagnostics.length == 0);
	});
}

@("Queued startup publishes Kill before mapping and clears it after Kill")
unittest
{
	import std.algorithm : canFind;

	alias Action = TaskSessionRunner.KillAction;
	auto scratch = TestDir("queued-kill-publication");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "", false);
	auto runner = fixture.runner;
	auto task = fixture.task;
	KillPublication[] snapshots;
	observeKillPublications(fixture, snapshots);

	runner.resumeTask(1).ignoreResult();
	assert(task.processQueue.alivePending && runner.sessionForTask(1) is null);
	assertKillOffer(runner, 1, Action.failWithoutProcess);
	assert(snapshots == [KillPublication(null, false, true, false, true)]);

	drainNextTicks();
	auto session = fixture.agent.sessions[0];
	assert(runner.sessionForTask(1) is session);
	assertKillOffer(runner, 1, Action.terminateStartup);
	assert(snapshots.canFind(KillPublication(session, true, true, false, true)));
	assert(snapshots[$ - 1] == KillPublication(session, true, false, false, true));

	snapshots = null;
	assert(runner.killTask(1, true) is null);
	drainNextTicks();
	assert(snapshots.length && !snapshots[$ - 1].canKill);
	assertKillOffer(runner, 1, Action.none);

	snapshots = null;
	session.exit(0);
	drainNextTicks();
	assert(task.status == TaskStatus.failed && runner.sessionForTask(1) is null);
	assert(snapshots.length && !snapshots[$ - 1].canKill);
	assertKillOffer(runner, 1, Action.none);
}

@("Kill stays unavailable while a deferred startup exit settles")
unittest
{
	import std.algorithm : canFind;

	alias Action = TaskSessionRunner.KillAction;
	foreach (kill; [false, true])
	{
		auto scratch = TestDir("deferred-kill-settlement");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active, "");
		auto runner = fixture.runner;
		runner.host_.hasLiveBatchOwner = (int) => false;
		auto task = fixture.task;
		auto session = fixture.agent.sessions[0];
		assert(task.agentBound && !session.canKill && task.agentSessionId == "");
		KillPublication[] snapshots;
		observeKillPublications(fixture, snapshots);

		if (kill)
			assert(runner.killTask(1, true) is null);
		else
			runner.endTask(1);
		drainNextTicks();
		assert(session.endModes == [kill ? EndMode.terminate : EndMode.finishTurn]);
		session.exit(0);
		drainNextTicks();
		assert(snapshots.canFind(KillPublication(null, true, false, true, false)));
		assert(snapshots.canFind(KillPublication(null, false, false, true, false)));
		assert(!task.agentBound);
		foreach (snapshot; snapshots)
			assert(!snapshot.canKill);
		assert(fixture.exitCodes == [0] && task.status == (kill ? TaskStatus.failed : TaskStatus.completed));
		assertKillOffer(runner, 1, Action.none);
	}
}

@("Memory recovery becomes killable only when the pending exit clears")
unittest
{
	import std.algorithm : canFind;

	alias Action = TaskSessionRunner.KillAction;
	auto scratch = TestDir("memory-kill-offer");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = fixture.runner;
	auto task = fixture.task;
	auto session = fixture.agent.sessions[0];
	KillPublication[] snapshots;
	observeKillPublications(fixture, snapshots);
	import cydo.runtime.config.limits : MemorySize;
	import cydo.runtime.launch.types : AgentScope;
	AgentScope scopeConfig;
	scopeConfig.memory.max = MemorySize.fromString("1G");
	auto scopedSandbox = task.launch.sandboxCopyForTest;
	scopedSandbox.agentScope = scopeConfig;
	task.installLaunch(testLaunchVariant(task.launch, null, null, &scopedSandbox));
	session.memoryKillAtExit = MemoryKill(MemoryKiller.kernelTaskLimit, 1);

	session.exit(-9);
	assert(runner.sessionForTask(1) is null && task.processQueue.deadPending && task.processQueue.alivePending);
	assertKillOffer(runner, 1, Action.none);
	drainNextTicks();
	assert(snapshots.canFind(KillPublication(null, true, false, true, false)));
	assert(snapshots.canFind(KillPublication(null, true, true, false, true)));
	foreach (snapshot; snapshots)
		if (snapshot.session is null && snapshot.deadPending)
			assert(!snapshot.canKill);
	assert(fixture.nudges.length == 1 && fixture.agent.sessions.length == 2);
}

@("A failed user launch leaves the subtree fence in place")
unittest
{
	auto scratch = TestDir("subtree-kill-failed-reopen");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.completed, "saved-session", false);
	auto runner = fixture.runner;
	auto task = fixture.task;
	runner.host_.snapshotTaskIds = () => [1];
	assert(runner.killTaskTree(1, (int) => true).length == 0);

	Exception rejection;
	fixture.agent.createFailure = "replacement launch failed";
	Promise!void write(AgentSession target)
	{
		assert(target is runner.sessionForTask(1) && !task.treeKilled);
		return resolve();
	}
	runner.wakeSession(1, &write, userReopen: true)
		.except((Exception error) { rejection = error; }).ignoreResult();
	drainNextTicks();
	assert(cast(TaskWakeFailed) rejection && rejection.msg == fixture.agent.createFailure);
	assert(task.treeKilled && fixture.agent.sessions.length == 0);

	fixture.agent.createFailure = null;
	runner.wakeSession(1, &write).except((Exception error) { rejection = error; }).ignoreResult();
	drainNextTicks();
	assert(cast(SessionSubmissionCancelled) rejection && fixture.agent.sessions.length == 0);
	runner.wakeSession(1, &write, userReopen: true).ignoreResult();
	drainNextTicks();
	assert(!task.treeKilled && fixture.agent.sessions.length == 1);
}

@("Shutdown settles reaped subtree members without resuming them at startup")
unittest
{
	import cydo.domain.storage.persistence : Durability, Persistence;
	import std.algorithm : canFind;
	import std.typecons : tuple;

	foreach (scenario; [tuple(false, 0), tuple(false, -9), tuple(true, -9)])
	{
		const paused = scenario[0];
		const exitCode = scenario[1];
		auto scratch = TestDir("subtree-kill-shutdown-reap");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
		auto runner = fixture.runner;
		auto database = Persistence(":memory:", Durability.fast);
		assert(database.createTask() == 1);
		database.setLifecycleStatus(1, TaskStatus.active, "", null);
		database.setAgentSessionId(1, fixture.task.agentSessionId);
		runner.host_.snapshotTaskIds = () => [1];
		runner.host_.hasLiveBatchOwner = (int) => false;
		runner.host_.persistTaskPaused = &database.setTaskPaused;
		runner.host_.persistResultText = &database.setResultText;
		runner.host_.transitionTaskFrom = (int tid, TaskStatus[] from, TaskStatus status, TaskNotificationChange change) {
			assert(from.canFind(fixture.tasks[tid].status));
			fixture.tasks[tid].status = status;
			database.setLifecycleStatus(tid, status, fixture.tasks[tid].resultText, fixture.tasks[tid].failureText);
		};
		auto session = fixture.agent.sessions[0];
		if (paused)
		{
			session.killable = true;
			assert(runner.pauseTask(1) is null && fixture.task.paused);
			session.scopeKillFailure = "Scope kill write failed";
		}
		else
		{
			session.running = false;
			session.reaped();
			assert(session.inputClosed && runner.sessionForTask(1) is session && !runner.killPlan(1, true).any);
		}
		auto errors = runner.killTaskTree(1, (int) => true);
		assert(errors == (paused ? [session.scopeKillFailure] : null));
		assert(fixture.task.treeKilled && !fixture.task.sessionKilled);

		fixture.shuttingDown = true;
		fixture.task.processQueue.refuseWakesOnShutdown();
		runner.shutdownSessions();
		session.exit(exitCode);
		drainNextTicks();
		assert(runner.sessionForTask(1) is null && !fixture.task.processQueue.deadPending);
		auto row = database.loadTasks()[0];
		const status = cast(TaskStatus) row.status;
		assert(status == (paused ? TaskStatus.active : exitCode == 0 ? TaskStatus.completed : TaskStatus.failed));
		assert(row.paused == paused);
		auto restarted = new MemoryExitFixture(scratch.path, status, row.agentSessionId, false);
		restarted.task.paused = row.paused;
		restarted.runner.host_.snapshotTaskIds = () => [1];
		int nudges;
		restarted.runner.host_.sendSystemRestartNudge = (int tid, AgentSession target, TurnClaim claim, bool retry) {
			assert(target is restarted.runner.sessionForTask(tid));
			++nudges;
			restarted.task.acceptTurn(claim);
			return resolve(SubmissionOutcome());
		};
		restarted.runner.resumeInFlightTasks();
		drainNextTicks();
		assert(restarted.agent.sessions.length == 0 && nudges == 0);
	}
}

@("Subtree Kill settles a queued memory recovery behind Dead")
unittest
{
	import cydo.runtime.config.limits : MemorySize;
	import cydo.runtime.launch.types : AgentScope;

	auto scratch = TestDir("subtree-kill-memory");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = fixture.runner;
	auto task = fixture.task;
	runner.host_.snapshotTaskIds = () => [1];
	AgentScope scopeConfig;
	scopeConfig.memory.max = MemorySize.fromString("1G");
	auto scopedSandbox = task.launch.sandboxCopyForTest;
	scopedSandbox.agentScope = scopeConfig;
	task.installLaunch(testLaunchVariant(task.launch, null, null, &scopedSandbox));
	auto session = fixture.agent.sessions[0];
	session.memoryKillAtExit = MemoryKill(MemoryKiller.kernelTaskLimit, 1);

	session.exit(-9);
	assert(runner.sessionForTask(1) is null && task.processQueue.deadPending && task.processQueue.alivePending);
	assert(!runner.killPlan(1, true).any);
	assert(runner.killTaskTree(1, (int) => true).length == 0);
	drainNextTicks();
	runner.resumeInFlightTasks();
	drainNextTicks();
	assert(task.status == TaskStatus.failed && task.treeKilled);
	assert(fixture.agent.sessions.length == 1 && fixture.nudges.length == 0);
	assert(fixture.terminalResults.length == 1);
}

@("Subtree Kill before reaped output drains suppresses an accepted successor")
unittest
{
	foreach (handoff; [false, true])
	{
		auto scratch = TestDir("subtree-kill-draining-successor");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
		auto runner = fixture.runner;
		auto task = fixture.task;
		runner.host_.snapshotTaskIds = () => [1];
		runner.host_.hasLiveBatchOwner = (int) => false;
		runner.host_.spawnContinuation = (int) { assert(false, "Fenced handoff started"); };
		runner.host_.spawnOnYieldContinuation = (int) { assert(false, "Fenced on_yield started"); };
		enum edge = "{task_type: next, prompt_template: prompts/blank.md}";
		auto continuation = handoff ? "continuations: {next: " ~ edge ~ "}" : "on_yield: " ~ edge;
		runner.host_.taskTypeCatalog = gitMetadataTaskCatalog(
			GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path),
			"task_types: {runner: {" ~ continuation ~ "}, next: {}}");
		if (handoff)
			task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.handoff, "next", "result");
		assert(handoff || runner.taskHasOnYield(task));
		runner.requestDead(1).ignoreResult();
		auto session = fixture.agent.sessions[0];
		// Reap closes input before the driver announces ending after output drains.
		session.running = false;
		session.reaped();
		assert(session.inputClosed && !task.ending && !runner.killPlan(1, true).any);
		assert(runner.killTaskTree(1, (int) => true).length == 0);
		session.exit(0);
		drainNextTicks();
		assert(task.status == TaskStatus.completed && task.treeKilled);
		assert(fixture.agent.sessions.length == 1 && runner.sessionForTask(1) is null);
	}
}

@("Subtree Kill fences every member before stopping tasks in parent-first order")
unittest
{
	import cydo.agent.contract : ResourceLiveState;

	auto scratch = TestDir("subtree-kill");
	auto f = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = f.runner;
	void add(int tid, int parent, string relation, TaskStatus status, bool mapped = false)
	{
		f.addTask(tid, status, "session-" ~ tid.to!string, mapped);
		f.tasks[tid].parentTid = parent;
		f.tasks[tid].relationType = relation;
	}
	add(2, 1, "subtask", TaskStatus.active, true);
	add(3, 2, "subtask", TaskStatus.completed);
	add(4, 3, "continuation", TaskStatus.active, true);
	add(5, 4, "fork", TaskStatus.alive);
	add(6, 4, "subtask", TaskStatus.waiting);
	add(7, 4, "native-subagent", TaskStatus.completed);
	add(8, 7, "fork", TaskStatus.active, true);
	add(9, 0, "", TaskStatus.completed);
	add(10, 4, "undo-backup", TaskStatus.completed);
	// The whole-session fork was created while the idle native child route
	// was attached to its Codex owner. The route itself has no mapped session.
	auto codex = new CodexAgent;
	foreach (tid; [4, 8])
	{
		f.tasks[tid].agentName = "codex";
		runner.sessions_[tid].agent = codex;
		runner.sessions_[tid].profile = NativeHistoryProfile(AgentDriver.codex, scratch.path);
	}
	f.tasks[7].agentName = "codex";
	f.tasks[7].resource = TaskResource(TaskResourceKind.codex_thread, "child-thread");
	f.tasks[7].agentSessionId = "";
	f.tasks[7].taskType = "";
	assert(codex.capabilities(f.tasks[7].resource.kind,
		ResourceLiveState(ownerAlive: true, routeAttached: true)).fork);

	runner.host_.persistTaskPaused = (int tid, bool paused) {};
	runner.host_.publishPauseChange = (int tid) {};
	foreach (session; f.agent.sessions)
		session.killable = true;
	assert(runner.pauseTask(2) is null && f.tasks[2].paused);
	f.tasks[6].paused = true;

	int[] fenced, closed, stopped;
	enum members = [1, 2, 3, 4, 5, 6, 7, 8, 10];
	enum mapped = [1, 2, 4, 8];
	runner.host_.snapshotTaskIds = () => [8, 5, 3, 9, 6, 7, 1, 4, 2, 10];
	runner.host_.abandonTreeWork = (int tid) { fenced ~= tid; };
	runner.host_.closeToolCalls = (int tid) {
		foreach (member; members)
			assert(f.tasks[member].treeKilled);
		closed ~= tid;
	};
	int[DeferredExitTestSession] tidsBySession;
	foreach (tid; mapped)
	{
		auto session = cast(DeferredExitTestSession) runner.sessionForTask(tid);
		tidsBySession[session] = tid;
		session.onScopeKill = (DeferredExitTestSession owner) {
			assert(fenced == members && closed == mapped);
			stopped ~= tidsBySession[owner];
		};
	}
	runner.host_.recordChildTerminal = (int tid) {
		if (tid == 5 || tid == 6)
			stopped ~= tid;
		return true;
	};

	Exception rejection;
	runner.wakeSession(5, (AgentSession target) => resolve(), userReopen: true)
		.except((Exception e) { rejection = e; }).ignoreResult();
	assert(f.tasks[5].processQueue.alivePending && runner.sessionForTask(5) is null);
	assert(runner.killTaskTree(1, (int) => true).length == 0);
	drainNextTicks();
	assert(cast(SessionStartSuperseded) rejection);
	assert(stopped == [1, 2, 4, 5, 6, 8]);
	assert(f.agent.sessions.length == 4);
	foreach (session; f.agent.sessions)
		assert(session.processKills == 1);
	foreach (tid; [5, 6])
		assert(f.tasks[tid].status == TaskStatus.failed && !f.tasks[tid].paused);
	assert(f.tasks[3].status == TaskStatus.completed);
	assert(f.tasks[7].status == TaskStatus.completed && !f.tasks[7].wasKilledByUser);
	assert(!f.tasks[7].resourceNativeRun.running);
	assert(f.tasks[10].status == TaskStatus.completed && !f.tasks[10].wasKilledByUser);
	assert(f.tasks[9].status == TaskStatus.completed && !f.tasks[9].treeKilled);
}

@("Subtree Kill settles a waiting Codex fork source before restart")
unittest
{
	import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest;
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (subtree; [false, true])
	{
		auto scratch = TestDir("subtree-kill-fork-source");
		auto database = Persistence(":memory:", Durability.fast);
		enum tid = 1;
		assert(database.createTask("local", "", "codex") == tid);
		database.setLifecycleStatus(tid, TaskStatus.waiting, "", null);
		database.setAgentSessionId(tid, "source-thread");
		auto task = TaskData(tid, "local", "");
		task.agentName = "codex";
		task.agentSessionId = "source-thread";
		task.status = TaskStatus.waiting;
		auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int id) => &task,
			snapshotTaskIds: () => [tid],
			broadcastHistoryOperations: (int id) {},
			catalogChanged: (int id) {},
			transitionTaskFrom: (int id, TaskStatus[] from, TaskStatus status, TaskNotificationChange change) {
				assert(from.canFind(task.status));
				task.status = status;
				database.setLifecycleStatus(id, status, task.resultText, task.failureText);
			},
			recordChildTerminal: (int id) => false,
		));
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid)));
		auto releaseLease = runner.beginHistoryOperation(tid, HistoryLeaseKind.mutation);
		auto operation = new CodexForkSourceOperation(ProcessLaunch.init);
		void delegate(int) confirmedExit;
		auto source = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
		__traits(getMember, source, "startupOutstanding_") = false;
		operation.attachOwner(new CodexForkSourceOwner(source, task.agentSessionId));
		runner.registerForkSourceOperation(tid, operation);
		bool routeRefused;
		operation.routeReady.except((Exception error) {
			routeRefused = true;
			releaseLease();
		}).ignoreResult();
		assert(runner.sessionForTask(tid) is null && runner.nativeHistorySourceOperationInProgress(tid));

		if (subtree)
			assert(runner.killTaskTree(tid, (int id) => true).length == 0);
		else
			assert(runner.killTask(tid, true) is null);
		assert(source.inputClosed);
		drainNextTicksAndDueTimers();
		assert(routeRefused && !runner.nativeHistorySourceOperationInProgress(tid) && task.historyOperations == 0);
		auto row = database.loadTasks()[0];
		auto expected = subtree ? TaskStatus.failed : TaskStatus.waiting;
		assert(task.status == expected && row.status == expected);

		if (subtree)
		{
			auto restarted = new MemoryExitFixture(scratch.path, cast(TaskStatus) row.status, row.agentSessionId, false);
			restarted.runner.host_.snapshotTaskIds = () => [tid];
			restarted.runner.host_.sendSystemRestartNudge = delegate Promise!SubmissionOutcome(int id, AgentSession target, TurnClaim claim, bool retry) {
				assert(false, "Restart nudged the killed fork source");
			};
			restarted.runner.resumeInFlightTasks();
			drainNextTicks();
			assert(restarted.agent.sessions.length == 0);
		}
	}
}

@("A Copilot process exit with a pending submission leaves its native journals unchanged")
unittest
{
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.domain.tasks.model : PendingSubmission, Watermark;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.algorithm : map, sort;
	import std.array : array;
	import std.file : dirEntries, readText, SpanMode, write;
	import std.path : baseName;

	enum tid = 1;
	auto dir = TestDir("copilot-pending-exit");
	auto profile = NativeHistoryProfile(AgentDriver.copilot, dir.path);
	auto sessionDir = buildPath(profile.root, "session-state", "echo-order");
	mkdirRecurse(sessionDir);
	auto head = buildPath(sessionDir, "events.jsonl");
	auto archive = buildPath(sessionDir, "events.1.jsonl");
	enum original = `{"type":"session.start","id":"start","data":{"sessionId":"echo-order"}}` ~ "\n";
	enum archived = `{"type":"user.message","id":"prior","data":{"content":"prior prompt"}}` ~ "\n";
	write(head, original);
	write(archive, archived);

	auto agent = new CopilotAgent;
	auto test = new TestCopilotEchoOrder(false);
	auto fixture = GitMetadataLaunchFixture(root: dir.path, workspaceRoot: dir.path);
	auto catalog = gitMetadataTaskCatalog(fixture, "task_types: {runner: {model_class: large}}");
	TaskTable tasks;
	tasks[tid] = TaskData(tid, "local", dir.path);
	auto task = &tasks[tid];
	task.agentSessionId = "echo-order";
	task.agentName = "copilot";
	task.taskType = "runner";
	task.status = TaskStatus.active;
	task.history.reset(Watermark.driverServed());
	task.pendingSubmissions ~= PendingSubmission("accepted prompt", null);
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		unrestrictedLaunchTestSandbox(), "", dir.path, driver: AgentDriver.copilot);
	configureControllableSessionHost(runner.host_, agent);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: runner.host_.getTask,
		resolveTaskHistory: &runner.resolveTaskHistory,
	));
	runner.host_.ensureHistoryLoadedForExit = &pipeline.ensureHistoryLoadedForExit;
	runner.host_.hasPendingChildQuestion = (int) => false;
	runner.host_.hasLiveBatchOwner = (int) => false;
	runner.host_.recordChildTerminal = (int) => true;
	runner.host_.transitionTaskFrom = (int, TaskStatus[] from, TaskStatus to, TaskNotificationChange) {
		assert(from.canFind(task.status));
		task.status = to;
	};
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
	runner.installControllableSession(tid, test.session, agent, profile, task.agentSessionId);
	assert(runner.resolveTaskHistory(tid).requireAccess().isDriverServed);

	bool stopped;
	runner.waitForTaskExit(tid, null).then(() { stopped = true; }).ignoreResult();
	assert(runner.killTask(tid, true) is null);
	drainNextTicksAndDueTimers();
	assert(!stopped && task.pendingSubmissions.length == 1);
	test.confirmedExit(-9);
	drainNextTicksAndDueTimers();

	assert(stopped && runner.sessionForTask(tid) is null && task.status == TaskStatus.failed);
	assert(dirEntries(sessionDir, SpanMode.shallow).map!(entry => baseName(entry.name))
		.array.sort().release == ["events.1.jsonl", "events.jsonl"]);
	assert(readText(head) == original && readText(archive) == archived);
}

version (unittest) package(cydo) final class SleepingExitFixture
{
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.domain.tasks.model : stdTimeToUnixMillis;
	import std.datetime : Clock;
	import cydo.protocol : ConditionCheck, ConditionCheckOutcome;
	import cydo.workflow.sessions.condition_waits : ConditionWaitsHost;
	import cydo.foundation.testing : repositoryTestPath;
	import std.file : copy;

	MemoryExitFixture session;
	ConditionWaits waits;
	Persistence database;
	TaskLifecycle lifecycle;
	CydoConfig config;
	long started;
	string previousCheck;
	int parked;
	void delegate(int) parkMailbox;
	bool renderFails;
	string command;
	long timeout;

	alias session this;

	this(string root, string command = "exit 1", long timeout = 120, long age = 1_000, bool onYield = false,
		TaskTable* sharedTasks = null, bool blocking = false)
	{
		this.command = command;
		this.timeout = timeout;
		session = new MemoryExitFixture(root, TaskStatus.sleeping, "saved-session", false, onYield, sharedTasks);
		copy(repositoryTestPath("defs/prompts/wait_until_message.md"),
			buildPath(root, "defs", "prompts", "wait_until_message.md"));
		database = Persistence(":memory:", Durability.fast);
		assert(database.createTask() == 1);
		started = stdTimeToUnixMillis(Clock.currStdTime) - age;
		database.insertConditionWait(1, "marker", command, 60, Nullable!long(timeout), started, blocking);
		database.setLifecycleStatus(1, TaskStatus.sleeping, null, null);
		previousCheck = toJson(ConditionCheck(outcome: ConditionCheckOutcome.unmet,
			finished_at: started, exit_code: 1, output: "previous output"));
		database.recordConditionCheck(1, started, 2, 0, previousCheck);
		lifecycle = TaskLifecycle(getTask: id => task, persistStatus: &database.setLifecycleStatus);
		waits = new ConditionWaits(ConditionWaitsHost(
			getTask: id => id in tasks, snapshotTaskIds: () => [1], currentConfig: () => &config,
			persistence: &database, applyTransition: &lifecycle.applyTransition,
			catalogChanged: (int) {}, mcpSocketPath: () => "/test/mcp.sock",
			acquireOperationLaunch: (int id) { return resolve(testLaunch()); },
			wakeFromConditionWait: &runner.wakeFromConditionWait,
			renderWakeMessage: (id, vars) {
				if (renderFails)
					throw new Exception("undefined wake variable");
				return vars["reason"] ~ " " ~ vars["description"] ~ " " ~ vars["output"];
			},
			conditionWakeFailed: (id, body) {
				runner.settleRecoveryWakeFailure(id);
				runner.host_.appendTaskDiagnostic(id, "Wait ended, but the agent could not be resumed", body);
			},
			parkMailbox: (int id) {
				++parked;
				if (parkMailbox !is null)
					parkMailbox(id);
			},
			pump: id => false, shuttingDown: () => shuttingDown,
		), (long) => 0);
		lifecycle.onSleepEnded = &waits.onSleepEnded;
		runner.host_.transitionTaskFrom = &lifecycle.transitionTask;
		runner.host_.transitionTask = (id, from, to, change) => lifecycle.transitionTask(id, [from], to, change);
		runner.host_.broadcastHistoryOperations = (int) {};
		runner.host_.persistTaskPaused = &database.setTaskPaused;
		runner.host_.conditionWaits = () => waits;
		waits.restore();
	}

	void assertIntact(bool scheduled = true)
	{
		auto rows = database.loadConditionWaits();
		assert(rows.length == 1 && rows[0].startedAt == started && rows[0].checkCount == 2);
		assert(rows[0].lastCheckAt.get == started && rows[0].lastCheckJson == previousCheck);
		assert(rows[0].timeoutSeconds.get == timeout && rows[0].command == command);
		assert(task.status == TaskStatus.sleeping && !task.conditionWait.isNull);
		assert(task.conditionWait.get.nextCheckAt.isNull != scheduled);
	}

	void message(SubmissionOutcome delegate(AgentSession, TurnClaim) submit)
	{
		auto claim = runner.claimTurn(1, TurnPurpose.mainWork);
		submitThroughWake((id, write) => runner.wakeSession(id, write), 1, target => resolve(submit(target, claim)))
			.then((SubmissionOutcome outcome) => runner.settleClaim(1, claim, outcome))
			.except(&runner.failFast).ignoreResult();
	}
}

@("Ending a sleeper holds the worktree until every cancelled command reports exit")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;

	foreach (index, count; [1, 1, 2])
	{
		const cases = index == 0 ? [false, true] : [false];
		foreach (kill; cases)
		{
			auto scratch = TestDir("waituntil-retiring-grant");
			auto f = new SleepingExitFixture(scratch.path, "exec sleep 1000",
				blocking: index == 0);
			f.task.worktreeTid = 99;
			f.addTask(2, TaskStatus.active, "peer", false);
			f.tasks[2].worktreeTid = 99;
			f.runner.host_.snapshotTaskIds = () => [1, 2];
			f.runner.installTestWorktreeLock(f.tasks);
			auto lock = f.runner.worktreeLock;
			lock.acquire(1, AdmissionOrigin.child, () {}, { assert(false); });
			size_t grants;
			lock.acquire(2, AdmissionOrigin.child, {
				++grants;
				f.tasks[2].observeTurn();
			}, { assert(false); });

			void delegate()[] exits;
			auto guard = HangGuard("waiting for cancelled condition commands", { assert(false); });
			f.waits.reportCommandExitForTest = (void delegate() report) {
				exits ~= report;
				if (exits.length == count)
					guard.cancel();
			};
			assert(f.waits.checkNow(1) is null);
			drainNextTicks();
			assert(f.runner.sessionForTask(1) is null && lock.holder(99) == 1);
			if (count == 2)
			{
				f.waits.suspend(1);
				assert(f.waits.checkNow(1) is null);
				drainNextTicks();
			}

			if (kill)
				assert(f.runner.killTask(1, false) is null);
			else
				f.runner.requestTaskEnd(1);
			assert(f.task.status == (kill ? TaskStatus.failed : TaskStatus.completed));
			drainNextTicks();
			socketManager.loop();
			assert(exits.length == count, "A retiring polled check delayed the replacement");
			assert(lock.holder(99) == 1 && lock.queued(2) && grants == 0,
				"The next writer was admitted before command exit");
			foreach (report; exits[0 .. $ - 1])
			{
				report();
				drainNextTicks();
				assert(lock.holder(99) == 1 && grants == 0);
			}
			exits[$ - 1]();
			drainNextTicks();
			lock.checkQuiet();
			assert(lock.holder(99) == 2 && !lock.queued(2) && grants == 1);
		}
	}
}

@("An idle subtask with an accepted WaitUntil closes its process before entering sleep")
unittest
{
	auto scratch = TestDir("waituntil-subtask-exit");
	auto f = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto task = f.task;
	task.relationType = "subtask";
	task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.waitUntil,
		null, null, null, ConditionWaitSpec("marker", "exit 1", 60));
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.workflow.sessions.condition_waits : ConditionWaitsHost;

	auto database = Persistence(":memory:", Durability.fast);
	assert(database.createTask() == 1);
	database.setLifecycleStatus(1, TaskStatus.active, null, null);
	auto lifecycle = TaskLifecycle(getTask: id => task, persistStatus: &database.setLifecycleStatus);
	auto waits = new ConditionWaits(ConditionWaitsHost(
		getTask: id => task, persistence: &database, applyTransition: &lifecycle.applyTransition,
		catalogChanged: (int) {}, pump: id => false, shuttingDown: () => false,
	));
	f.runner.host_.conditionWaits = () => waits;
	f.runner.host_.spawnContinuation = (int) { assert(false, "WaitUntil spawned a continuation"); };

	f.runner.host_.persistYieldedOutcome = (int, string) {
		assert(false, "WaitUntil opened a yield window");
	};

	f.runner.resettleIdle(1);
	assert(task.processQueue.deadPending && task.status == TaskStatus.active);
	assert(f.terminalResults.length == 0);
	f.agent.sessions[0].exit(0);
	drainNextTicks();
	assert(task.status == TaskStatus.sleeping && f.terminalResults.length == 0);
	assert(f.runner.sessionForTask(1) is null && database.loadConditionWaits().length == 1);
	waits.suspend(1);
	assert(f.agent.sessions.length == 1);
}

@("A sleeping task pauses its checks and End or Kill settles without starting an agent")
unittest
{
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;

	foreach (kill; [false, true])
	{
		auto scratch = TestDir("waituntil-terminal");
		auto f = new SleepingExitFixture(scratch.path);
		f.task.resultText = "last result";
		f.waits.schedule(1);
		assert(f.runner.pauseUnavailable(f.task, null) is null);
		assert(f.runner.pauseTask(1) is null && f.task.paused);
		f.assertIntact(false);
		assert(f.runner.unpauseTask(1) is null && !f.task.paused);
		f.assertIntact();

		if (kill)
		{
			assert(f.runner.killPlan(1, true).action == TaskSessionRunner.KillAction.failWithoutProcess);
			assert(f.runner.killTask(1, true) is null);
			assert(f.task.status == TaskStatus.failed);
		}
		else
		{
			f.runner.requestTaskEnd(1);
			assert(f.task.status == TaskStatus.completed && f.terminalResults == ["last result"]);
		}
		drainNextTicks();
		assert(f.agent.sessions.length == 0 && f.database.loadConditionWaits().length == 0);
	}
}

@("End and Kill take precedence after WaitUntil queues its close")
unittest
{
	foreach (kill; [false, true])
	{
		auto scratch = TestDir("waituntil-end-before-exit");
		auto f = new MemoryExitFixture(scratch.path, TaskStatus.active);
		f.task.relationType = "subtask";
		f.task.resultText = "last result";
		f.task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.waitUntil);
		f.runner.host_.persistYieldedOutcome = (int, string) { assert(false, "Terminal action opened a yield window"); };
		f.runner.resettleIdle(1);
		assert(f.task.processQueue.deadPending);
		auto session = f.agent.sessions[0];
		if (kill)
		{
			session.killable = true;
			assert(f.runner.killTask(1, true) is null && session.processKills == 1);
		}
		else
			f.runner.requestTaskEnd(1);
		session.exit(kill ? -9 : 0);
		drainNextTicks();
		assert(f.task.status == (kill ? TaskStatus.failed : TaskStatus.completed));
		assert(f.task.pendingContinuation is null);
		if (!kill)
		{
			assert(f.terminalResults == ["last result"]);
			assert(f.diagnostics.length == 0);
		}
	}
}

@("An unsignallable reaped session cannot enter an armed wait after Kill")
unittest
{
	foreach (subtree; [false, true])
	{
		auto scratch = TestDir("waituntil-kill-reaped");
		auto f = new MemoryExitFixture(scratch.path, TaskStatus.active);
		f.task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.waitUntil);
		f.runner.host_.snapshotTaskIds = () => [1];
		f.runner.host_.abandonTreeWork = (int) {};
		f.runner.resettleIdle(1);
		assert(f.task.processQueue.deadPending);
		auto session = f.agent.sessions[0];
		session.running = false;
		session.reaped();
		assert(session.inputClosed && !session.canKill && f.runner.sessionForTask(1) is session);
		assert(f.runner.taskCanKill(1));
		if (subtree)
			assert(f.runner.killTaskTree(1, (int) => true).length == 0);
		else
			assert(f.runner.killTask(1, true) is null);
		session.exit(0);
		drainNextTicks();
		assert(session.processKills == 0 && session.scopeKills == 0);
		assert(f.task.status == TaskStatus.failed && f.task.pendingContinuation is null);
	}
}

@("End establishes its close intent after reap even before WaitUntil queued a close")
unittest
{
	auto scratch = TestDir("waituntil-end-reaped");
	auto f = new MemoryExitFixture(scratch.path, TaskStatus.active);
	f.task.resultText = "last result";
	f.task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.waitUntil);
	auto session = f.agent.sessions[0];
	session.running = false;
	session.reaped();
	assert(session.inputClosed && !f.task.processQueue.deadPending);
	f.runner.requestTaskEnd(1);
	session.exit(0);
	drainNextTicks();
	assert(f.task.status == TaskStatus.completed && f.task.pendingContinuation is null);
	assert(f.terminalResults == ["last result"]);
}

@("A synchronous submission refusal keeps the original sleeping wait")
unittest
{
	auto scratch = TestDir("waituntil-launch-refusal");
	auto f = new SleepingExitFixture(scratch.path);
	f.waits.schedule(1);
	f.agent.createFailure = "Agent launcher is unavailable";
	f.message(delegate SubmissionOutcome(AgentSession target, TurnClaim claim) {
		assert(false, "Launch refusal wrote to the agent");
	});
	drainNextTicks();
	f.assertIntact();
	assert(f.agent.createCalls == 1 && f.terminalResults.length == 0);
	assert(f.diagnostics.length == 1 && f.diagnostics[0].canFind(f.agent.createFailure));
	f.waits.suspend(1);
}

@("A provisional native wake commits only at the matching echo")
unittest
{
	import cydo.domain.tasks.model : Watermark;

	foreach (condition; [false, true])
		foreach (confirmed; [false, true])
		{
			auto scratch = TestDir("waituntil-native-wake");
			auto f = new SleepingExitFixture(scratch.path, age: condition ? 121_000 : 1_000);
			string[] cleanup;
			f.task.history.reset(Watermark.atBytes(10));
			f.runner.host_.finalReconcileJsonlIfPresent = (id, resolution) { cleanup ~= "reconcile"; };
			f.runner.host_.stopJsonlWatch = (id) { cleanup ~= "stop watch"; };
			f.runner.host_.failSessionQuestionsOnExit = (id, planned) {
				assert(f.runner.sessionForTask(id) is null && !f.waits.waking(id));
				assert(!planned);
				cleanup ~= "fail questions";
			};
			f.runner.host_.resetHistoryWatermarkAfterExit = (id) {
				assert(f.runner.sessionForTask(id) is null);
				f.task.history.reload(Watermark.atBytes(20));
				cleanup ~= "reset watermark";
			};
			SubmissionOutcome submit(AgentSession target, TurnClaim claim)
			{
				auto generation = f.task.history.generation;
				f.task.reserveNativeSubmission("wake-uuid", false, generation, null,
					f.runner.sleepWakeConfirmation(1, target));
				f.task.acceptSubmission(claim);
				f.task.publishNativeSubmissionReceipt("wake-uuid", generation);
				return SubmissionOutcome();
			}
			if (condition)
			{
				f.runner.host_.sendConditionWaitWake = (tid, target, claim, text) => resolve(submit(target, claim));
				assert(f.waits.checkNow(1) is null);
			}
			else
				f.message(&submit);
			drainNextTicks();
			f.assertIntact(false);
			assert(f.agent.sessions.length == 1 && f.diagnostics.length == 0);
			f.task.observeNativeStdout("other-uuid", f.task.history.generation);
			f.assertIntact(false);
			if (confirmed)
			{
				f.task.observeNativeStdout("wake-uuid", f.task.history.generation);
				assert(f.task.status == TaskStatus.active && f.database.loadConditionWaits().length == 0);
				assert(f.waits.cancelledWait(1) == (condition ? null : "marker"));
			}
			auto target = f.agent.sessions[0];
			target.failureAtExit = "Launcher could not execute";
			target.exit(127);
			drainNextTicks();
			assert(f.runner.sessionForTask(1) is null);
			if (!confirmed && !condition)
				f.assertIntact();
			if (!confirmed)
			{
				assert(cleanup == ["reconcile", "stop watch", "fail questions", "reset watermark"]);
				assert(f.task.history.watermark.maxBytes == 20);
				assert(!f.task.nativeSubmission("wake-uuid").found);
			}
			auto body = "Wait ended, but the agent could not be resumed\ntimeout marker previous output";
			assert(f.diagnostics.canFind(body) == (condition && !confirmed));
			f.waits.suspend(1);
		}
}

@("Rejected first writes close their provisional session without completing a sleeping subtask")
unittest
{
	foreach (condition; [false, true])
	{
		auto scratch = TestDir("waituntil-refused-write");
		auto f = new SleepingExitFixture(scratch.path, age: condition ? 121_000 : 1_000);
		f.task.relationType = "subtask";
		auto rejection = SubmissionOutcome(new Exception("first write rejected"));
		if (condition)
		{
			f.runner.host_.sendConditionWaitWake = (tid, target, claim, text) => resolve(rejection);
			assert(f.waits.checkNow(1) is null);
		}
		else
			f.message((target, claim) => rejection);
		drainNextTicks();
		assert(f.task.processQueue.deadPending);
		f.runner.host_.resetHistoryWatermarkAfterExit = (id) {
			assert(!f.waits.waking(id));
			assert(f.diagnostics.length == (condition ? 1 : 0));
		};
		f.agent.sessions[0].exit(0);
		drainNextTicks();
		assert(f.runner.sessionForTask(1) is null && f.terminalResults.length == 0);
		if (condition)
		{
			assert(f.task.status == TaskStatus.waiting && f.database.loadConditionWaits().length == 0);
			assert(f.diagnostics == ["Wait ended, but the agent could not be resumed\ntimeout marker previous output"]);
		}
		else
			f.assertIntact();
		f.waits.suspend(1);
	}
}

@("An unavailable agent consumes only a condition-origin wake and reports its body")
unittest
{
	import ae.net.asockets : socketManager;

	foreach (reason; ["timeout", "met"])
	{
		auto scratch = TestDir("waituntil-condition-refused");
		auto f = new SleepingExitFixture(scratch.path, "printf ready", 120,
			reason == "timeout" ? 121_000 : 1_000);
		f.agent.createFailure = "Agent launcher is unavailable";
		f.runner.host_.sendConditionWaitWake = delegate Promise!SubmissionOutcome(int tid, AgentSession target, TurnClaim claim, string text) {
			assert(false, "Launch refusal wrote the wake message");
		};
		assert(f.waits.checkNow(1) is null);
		socketManager.loop();
		assert(f.agent.createCalls == 1 && f.runner.sessionForTask(1) is null);
		assert(f.task.status == TaskStatus.waiting && f.database.loadConditionWaits().length == 0);
		assert(f.diagnostics.length == 2);
		assert(f.diagnostics[1] == "Wait ended, but the agent could not be resumed\n"
			~ reason ~ " marker " ~ (reason == "met" ? "ready" : "previous output"));
	}
}

@("A condition template render failure reports the error and raw fields without launching")
unittest
{
	import ae.net.asockets : socketManager;

	auto scratch = TestDir("waituntil-wake-render-error");
	auto f = new SleepingExitFixture(scratch.path, "printf ready");
	f.renderFails = true;
	assert(f.waits.checkNow(1) is null);
	socketManager.loop();
	assert(f.agent.createCalls == 0 && f.runner.sessionForTask(1) is null);
	assert(f.task.status == TaskStatus.waiting && f.database.loadConditionWaits().length == 0);
	assert(f.diagnostics.length == 1 && f.diagnostics[0].canFind("undefined wake variable")
		&& f.diagnostics[0].canFind("Description: marker") && f.diagnostics[0].canFind("Reason: met")
		&& f.diagnostics[0].canFind("Last output: ready") && f.diagnostics[0].canFind("Checks: 3"));
}

@("Pre-confirmation exit abandons a condition wake or preserves its row on shutdown")
unittest
{
	foreach (shutdown; [false, true])
	{
		auto scratch = TestDir("waituntil-wake-before-confirmation");
		auto f = new SleepingExitFixture(scratch.path, age: 121_000);
		auto receipt = new Promise!SubmissionOutcome;
		f.runner.host_.sendConditionWaitWake = (tid, target, claim, text) => receipt;
		assert(f.waits.checkNow(1) is null);
		drainNextTicks();
		f.assertIntact(false);
		auto target = f.agent.sessions[0];
		target.failureAtExit = "App-server startup failed";
		f.shuttingDown = shutdown;
		enum wakeFailure = "Wait ended, but the agent could not be resumed\ntimeout marker previous output";
		f.runner.host_.resetHistoryWatermarkAfterExit = (id) {
			assert(!f.waits.waking(id) && f.diagnostics == [wakeFailure]);
		};
		target.exit(127);
		receipt.fulfill(SubmissionOutcome(new SessionSubmissionCancelled("Session closed")));
		drainNextTicks();
		assert(f.runner.sessionForTask(1) is null && !f.waits.waking(1));
		if (shutdown)
		{
			f.assertIntact(false);
			assert(f.diagnostics.length == 0);
		}
		else
		{
			assert(f.task.status == TaskStatus.waiting && f.database.loadConditionWaits().length == 0);
			assert(f.diagnostics == [wakeFailure,
				"Agent startup failed\n" ~ markdownLiteral("App-server startup failed")]);
		}
	}
}

@("Assistant activity or agent acknowledgement commits a provisional wake")
unittest
{
	foreach (activity; [false, true])
	{
		auto scratch = TestDir("waituntil-confirmation");
		auto f = new SleepingExitFixture(scratch.path);
		f.message((target, claim) {
			f.assertIntact(false);
			if (activity)
				f.runner.assistantTurnWorkObserved(1, f.task);
			else
				f.runner.confirmSleepWake(1, target);
			assert(f.task.status == TaskStatus.active && f.database.loadConditionWaits().length == 0);
			f.task.acceptSubmission(claim);
			return SubmissionOutcome();
		});
		drainNextTicks();
		assert(f.waits.cancelledWait(1) == "marker");
		assert(f.diagnostics.length == 0);
	}
}

@("End and Kill settle provisional wakes immediately and exit cannot yield")
unittest
{
	foreach (condition; [false, true])
		foreach (terminal; ["End", "Kill", "subtree Kill"])
			foreach (code; [0, 3])
			{
				auto scratch = TestDir("waituntil-waking-terminal");
				auto f = new SleepingExitFixture(scratch.path, age: condition ? 121_000 : 1_000, onYield: true);
				f.task.relationType = "subtask";
				f.task.resultText = "last result";
				f.runner.host_.persistYieldedOutcome = (int, string) { assert(false, "Provisional exit yielded"); };
				f.runner.host_.spawnOnYieldContinuation = (int) { assert(false, "Provisional exit continued"); };
				f.runner.host_.snapshotTaskIds = () => [1];
				f.runner.host_.abandonTreeWork = (int) {};
				SubmissionOutcome accept(AgentSession target, TurnClaim claim)
				{
					f.task.acceptSubmission(claim);
					return SubmissionOutcome();
				}
				if (condition)
				{
					f.runner.host_.sendConditionWaitWake = (tid, target, claim, text) => resolve(accept(target, claim));
					assert(f.waits.checkNow(1) is null);
				}
				else
					f.message(&accept);
				drainNextTicks();
				f.assertIntact(false);
				auto target = f.agent.sessions[0];
				target.killable = true;
				if (terminal == "End")
					f.runner.requestTaskEnd(1);
				else if (terminal == "Kill")
					assert(f.runner.killTask(1, false) is null);
				else
					assert(f.runner.killTaskTree(1, (int) => false).length == 0);
				auto status = terminal == "End" ? TaskStatus.completed : TaskStatus.failed;
				assert(f.task.status == status && f.database.loadConditionWaits().length == 0);
				assert(f.terminalResults.length == 1);
				f.runner.confirmSleepWake(1, target);
				drainNextTicks();
				assert(f.task.processQueue.deadPending && f.task.status == status);
				target.exit(code);
				drainNextTicks();
				assert(f.task.status == status && f.terminalResults.length == 1);
				assert(f.runner.sessionForTask(1) is null && !f.waits.waking(1));
				if (terminal == "End")
				{
					assert(f.diagnostics.length == 0);
					assert(target.endModes == [EndMode.terminate]);
				}
				else
					assert(target.processKills == 1);
			}
}

@("A queued condition wake owns the only provisional attempt and blocks competing controls")
unittest
{
	import std.exception : assertThrown;

	auto scratch = TestDir("waituntil-queued-wake");
	auto f = new SleepingExitFixture(scratch.path, age: 121_000);
	assertThrown(f.runner.resumeTask(1));
	assertThrown(f.runner.startTask(1));
	AgentSession conditionTarget;
	auto receipt = new Promise!SubmissionOutcome;
	f.runner.host_.sendConditionWaitWake = (tid, target, claim, text) {
		assert(text == "timeout marker previous output");
		conditionTarget = target;
		f.task.acceptSubmission(claim);
		return receipt;
	};
	assert(f.waits.checkNow(1) is null && f.task.processQueue.alivePending);
	assert(f.agent.createCalls == 0);
	f.message((target, claim) {
		assert(target is conditionTarget);
		assert(f.runner.pauseUnavailable(f.task, null) == "Task is starting");
		assert(f.waits.checkNow(1) == "The task is already waking");
		f.waits.schedule(1);
		f.assertIntact(false);
		f.runner.confirmSleepWake(1, target);
		f.task.acceptSubmission(claim);
		return SubmissionOutcome();
	});
	drainNextTicks();
	receipt.fulfill(SubmissionOutcome());
	drainNextTicks();
	assert(conditionTarget !is null && f.agent.createCalls == 1);
	assert(f.task.status == TaskStatus.active && f.diagnostics.length == 0 && f.waits.cancelledWait(1) is null);
}

@("End and Kill fence real queued wakes before launching")
unittest
{
	foreach (condition; [false, true])
		foreach (terminal; ["End", "Kill", "subtree Kill"])
		{
			auto scratch = TestDir("waituntil-terminal-fences-launch");
			auto f = new SleepingExitFixture(scratch.path, age: condition ? 121_000 : 1_000);
			f.waits.schedule(1);
			f.runner.host_.snapshotTaskIds = () => [1];
			f.runner.host_.abandonTreeWork = (int) {};
			f.runner.host_.sendConditionWaitWake = delegate Promise!SubmissionOutcome(
				int, AgentSession, TurnClaim, string) { assert(false, "Condition write survived settlement"); };
			if (condition)
				assert(f.waits.checkNow(1) is null);
			else
				f.message(delegate SubmissionOutcome(AgentSession, TurnClaim) {
					assert(false, "Message write survived settlement");
				});
			assert(f.task.processQueue.alivePending && f.agent.createCalls == 0);
			if (terminal == "End")
				f.runner.requestTaskEnd(1);
			else if (terminal == "Kill")
				assert(f.runner.killTask(1, false) is null);
			else
				assert(f.runner.killTaskTree(1, (int) => false).length == 0);
			drainNextTicks();
			assert(f.task.status == (terminal == "End" ? TaskStatus.completed : TaskStatus.failed));
			assert(f.agent.createCalls == 0 && f.runner.sessionForTask(1) is null);
			assert(!f.task.processQueue.alivePending && !f.task.processQueue.deadPending);
			assert(f.database.loadConditionWaits().length == 0 && !f.waits.waking(1));
		}
}

@("Unexpected exit before the WaitUntil close consumes the pending continuation")
unittest
{
	auto scratch = TestDir("waituntil-pre-close-exit");
	auto f = new MemoryExitFixture(scratch.path, TaskStatus.active);
	f.task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.waitUntil);
	assert(!f.task.exitRequested && !f.task.processQueue.deadPending);
	f.agent.sessions[0].exit(3);
	drainNextTicks();
	assert(f.task.status == TaskStatus.failed && f.task.pendingContinuation is null);
	assert(f.runner.sessionForTask(1) is null && f.terminalResults.length == 1);
}

@("End and Kill escalate a provisional close already draining after a rejected write")
unittest
{
	foreach (kill; [false, true])
		foreach (queuedWrite; [false, true])
		{
			auto scratch = TestDir("waituntil-escalate-close");
			auto f = new SleepingExitFixture(scratch.path);
			f.waits.schedule(1);
			f.message((target, claim) => SubmissionOutcome(new Exception("first write rejected")));
			drainNextTicks();
			f.assertIntact(false);
			auto target = f.agent.sessions[0];
			assert(target.endModes == [EndMode.finishTurn]);
			assert(f.task.processQueue.deadPending && f.task.killPromise !is null);
			if (queuedWrite)
				f.message(delegate SubmissionOutcome(AgentSession, TurnClaim) {
					assert(false, "Queued write survived terminal settlement");
				});
			if (kill)
				assert(f.runner.killTask(1, false) is null);
			else
				f.runner.requestTaskEnd(1);
			assert(target.endModes == [EndMode.finishTurn, EndMode.terminate]);
			assert(f.task.processQueue.pendingDeadCountForTest == 1);
			assert(f.task.status == (kill ? TaskStatus.failed : TaskStatus.completed));
			assert(f.database.loadConditionWaits().length == 0);

			bool drained;
			f.task.processQueue.repumpAfterDead({
				assert(f.runner.sessionForTask(1) is null);
				drained = true;
			});
			target.exit(0);
			drainNextTicks();
			assert(drained && f.agent.createCalls == 1 && f.runner.sessionForTask(1) is null);
			assert(!f.task.processQueue.deadPending && !f.task.processQueue.alivePending);
			assert(f.task.status == (kill ? TaskStatus.failed : TaskStatus.completed));
		}
}

@("Sleeping wakes across a held Git probe handle End and post-probe launch failures")
unittest
{
	import cydo.workflow.workspace.archive_manager : archiveTaskSnapshot;

	auto gitEnv = testGitEnvironment();
	foreach (scenario; ["end", "createFails"])
	{
		withGitMetadataLaunchFixture(gitEnv, "waituntil-held-probe-" ~ scenario, (GitMetadataLaunchFixture git) {
			auto f = new SleepingExitFixture(git.root);
			f.task.projectPath = git.primaryRepo;
			f.task.worktreeTid = f.task.tid;
			f.runner.host_.worktreePath = (const TaskData*) => git.linkedCheckout;
			f.runner.host_.effectiveCwd = (const TaskData*) => git.linkedCheckout;
			int historyResets;
			f.runner.host_.resetHistoryWatermarkAfterExit = (int) { ++historyResets; };
			LaunchGitProbes delegate() job;
			auto pendingProbe = new Promise!LaunchGitProbes;
			f.runner.host_.runLaunchProbe = (LaunchGitProbes delegate() probe) {
				assert(job is null);
				job = probe;
				return pendingProbe;
			};
			f.waits.schedule(1);
			assert(archiveTaskSnapshot(*f.task, false).running);
			if (scenario == "createFails")
				f.agent.createFailure = "Agent launcher is unavailable";

			f.message(delegate SubmissionOutcome(AgentSession, TurnClaim) {
				assert(false, "Held probe wrote to an agent");
			});
			drainNextTicks();
			assert(job !is null && f.task.processQueue.alivePending && f.agent.createCalls == 0);
			assert(f.waits.checkNow(1) == "The task is already waking");
			assert(f.runner.pauseUnavailable(f.task, null) == "Task is starting");
			assert(archiveTaskSnapshot(*f.task, false).running);

			if (scenario == "end")
				f.runner.requestTaskEnd(1);
			pendingProbe.fulfill(job());
			drainNextTicks();

			assert(historyResets == 0);
			assert(f.runner.sessionForTask(1) is null && !f.task.processQueue.alivePending);
			if (scenario == "end")
			{
				assert(f.task.status == TaskStatus.completed && f.agent.createCalls == 0);
				assert(f.database.loadConditionWaits().length == 0 && !f.waits.waking(1));
			}
			else
			{
				f.assertIntact();
				assert(f.agent.createCalls == 1);
				assert(f.diagnostics.length == 1 && f.diagnostics[0].canFind(f.agent.createFailure));
				f.waits.suspend(1);
			}
		});
	}
}

@("Launch planning loads Codex wait guidance for agentic tasks and their history copies")
unittest
{
	import cydo.domain.task_types.definition : packagedTaskTypesPath;
	import std.file : mkdirRecurse, readText, write;
	import std.path : dirName;
	import std.string : strip;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-agentic-wait-guidance", (GitMetadataLaunchFixture fixture) {
		enum prompt = "prompts/codex_agentic_waits.md";
		auto packaged = packagedTaskTypesPath();
		auto defs = dirName(packaged);
		auto shippedGuidance = readText(buildPath(defs, prompt)).strip;
		assert(shippedGuidance.length > 0);
		auto catalog = new TaskTypeCatalog(buildPath(fixture.root, "config"), defs, packaged, name => [name]);

		TaskTable tasks;
		void addTask(int tid, string type, int parent = 0, string relation = null, string entryPoint = null)
		{
			tasks[tid] = TaskData(tid, "local", fixture.linkedCheckout);
			auto task = tid in tasks;
			task.agentName = "codex";
			task.taskType = type;
			task.parentTid = parent;
			task.relationType = relation;
			task.entryPoint = entryPoint;
		}
		addTask(1, "conversation");
		addTask(2, "conversation", 1, "subtask");
		addTask(3, "integrator", 0, null, "integrator");
		addTask(4, "conversation", 1, "fork");
		addTask(5, "conversation", 2, "fork");
		addTask(6, "conversation", 1, "subtask");
		tasks[6].agentName = "claude";
		addTask(7, "conversation", 1, "native-subagent");
		tasks[7].resource = TaskResource(TaskResourceKind.codex_thread);
		addTask(8, "conversation", 7, "fork");

		auto codex = new UnattachedExitTestCodexAgent;
		auto claude = new LinkedWorktreeSandboxTestAgent;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture, unrestrictedLaunchTestSandbox(),
			"", fixture.linkedCheckout, driver: AgentDriver.codex);
		auto claudeRunner = gitMetadataTestRunner(&tasks, catalog, fixture, unrestrictedLaunchTestSandbox(),
			"", fixture.linkedCheckout, driver: AgentDriver.claude);

		string guidanceFor(int tid, bool operation = false)
		{
			auto task = tid in tasks;
			auto selectedRunner = tid == 6 ? claudeRunner : runner;
			Agent agent = tid == 6 ? cast(Agent) claude : codex;
			auto type = catalog.getTaskTypesForProject(task.projectPath).byName(task.taskType);
			auto launch = operation
				? selectedRunner.prepareOperationSessionLaunch(tid, agent, type)
				: selectedRunner.prepareTaskSessionLaunch(tid, agent, type);
			scope (exit)
			{
				if (operation)
					launch.lease.release();
				else
					task.releaseLaunch();
			}
			return launch.sessionConfig.agenticWaitGuidance;
		}

		assert(guidanceFor(1) is null, "top-level conversation");
		assert(guidanceFor(2) == shippedGuidance, "Codex subtask");
		assert(guidanceFor(3) is null, "singleton");
		assert(guidanceFor(4, true) is null, "fork of a conversation");
		assert(guidanceFor(5, true) == shippedGuidance, "fork of a subtask");
		assert(guidanceFor(6) is null, "non-Codex subtask");

		HistoryOperationLaunchContext destination;
		destination.history.agent = codex;
		destination.agentName = testTaskAgent("codex", codex).name;
		HistoryAccess source;
		runner.captureHistoryOperationLaunch(1, source, destination, true, inlineGitMetadataSource());
		auto nativeFork = runner.prepareHistoryOperationLaunch(8, destination);
		scope (exit) nativeFork.lease.release();
		assert(nativeFork.sessionConfig.agenticWaitGuidance == shippedGuidance
			&& nativeFork.sessionConfig.agenticWaitGuidance == guidanceFor(8),
			"a native child fork gets the same guidance on fork and cold resume");

		auto overridePath = buildPath(fixture.linkedCheckout, ".cydo", "defs", prompt);
		mkdirRecurse(dirName(overridePath));
		write(overridePath, " \n\t");
		catalog.reloadProjects();
		assert(guidanceFor(2) is null, "blank project override");
	});
}

unittest
{
	TaskData task = TaskData(1, "local", "/project");
	static assert(!__traits(compiles, task.title_ = ""));
	static assert(!__traits(compiles, task.turns.observeTurn()));
}

@("Manual disk cleanup admission follows task lifecycle and outstanding turn work")
unittest
{
	auto task = TaskData(1, "local", "/tmp");
	task.agentName = "codex";
	task.firstSubmissionAccepted = true;
	task.status = TaskStatus.alive;
	auto owner = TaskData(2, "local", "/tmp");
	auto agent = new CodexAgent;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid == task.tid ? &task : &owner,
		taskAgent: (const TaskData* task) => testTaskAgent("codex", agent),
	));
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(task.tid)));
	owner.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(owner.tid)));
	auto admitted = () => runner.admitTaskForUser(task,
		UserGate(paused: task.paused, ownPause: task.paused, archived: task.archived, archiving: task.archiving))
		.decide(TaskAction.disk_cleanup).admitted;

	runner.sessions_[task.tid] = TaskSessionRunner.SessionBinding(new YieldGateTestSession, agent);
	assert(admitted(), "idle live task");
	auto claim = task.claimTurn(TurnPurpose.userWork);
	assert(!admitted(), "busy turn");
	task.releaseTurn(claim);
	assert(admitted());

	runner.sessions_.remove(task.tid);
	assert(admitted(), "stopped root");
	runner.pendingExits_[task.tid] = TaskSessionRunner.PendingExit.init;
	assert(!admitted(), "pending exit");
	runner.pendingExits_.remove(task.tid);
	runner.endScans_[task.tid] = TaskSessionRunner.EndScan.init;
	assert(!admitted(), "End scan");
	runner.endScans_.remove(task.tid);
	assert(admitted());

	task.firstSubmissionAccepted = false;
	assert(!admitted(), "unaccepted draft");
	task.firstSubmissionAccepted = true;
	task.archived = true;
	assert(!admitted(), "archived task");
	task.archived = false;
	task.archiving = true;
	assert(!admitted(), "archiving task");
	task.archiving = false;
	task.status = TaskStatus.sleeping;
	assert(!admitted(), "sleeping task");

	task.status = TaskStatus.completed;
	task.parentTid = owner.tid;
	task.relationType = "subtask";
	assert(admitted(), "completed child");
	task.paused = true;
	assert(!admitted(), "paused task");
	task.paused = false;
	task.resource = TaskResource(TaskResourceKind.codex_thread, "virtual-task");
	assert(!admitted(), "virtual task");
}

@("Browser admission applies user gates in precedence order")
unittest
{
	import std.typecons : tuple;
	alias A = TaskAction;
	alias K = TaskRefusal.Kind;
	foreach (cell; [
		tuple(A.stop, K.unsupported, UserGate(paused: true), K.unsupported),
		tuple(A.send, K.unavailableAgent, UserGate(paused: true), K.unavailableAgent),
		tuple(A.fork, K.resourceState, UserGate(paused: true), K.paused),
		tuple(A.resume, K.launch, UserGate(paused: true), K.paused),
		tuple(A.undo, K.destination, UserGate(paused: true), K.paused),
		tuple(A.undo, K.unsupported, UserGate(sleeping: true, historyMutations: true), K.unsupported),
		tuple(A.undo, K.resourceState, UserGate(sleeping: true), K.session),
		tuple(A.interrupt, K.resourceState, UserGate(), K.resourceState),
		tuple(A.configure, K.destination, UserGate(startingDraft: true), K.session),
	])
	{
		TaskAdmission admission;
		admission.actionRefusals[cell[0]] = TaskRefusal(cell[1]);
		admission.forUser(cell[2]);
		assert(admission.decide(cell[0]).refusal.get.kind == cell[3]);
	}

	foreach (gate; [UserGate(paused: true, sleeping: true), UserGate(paused: true, pendingWait: true)])
	{
		TaskAdmission admission;
		admission.forUser(gate);
		assert(admission.decide(A.stop).admitted);
	}

	TaskAdmission archived;
	archived.forUser(UserGate(archived: true));
	assert(archived.decide(A.send).refusal.get.kind == K.archived);

	TaskAdmission archiving;
	archiving.forUser(UserGate(archiving: true));
	assert(archiving.decide(A.send).refusal.get.kind == K.archiving);
	assert(archiving.decide(A.archive).refusal.get.kind == K.archiving);

	TaskAdmission sleepingArchive;
	sleepingArchive.forUser(UserGate(sleeping: true, archived: true));
	assert(sleepingArchive.decide(A.disk_cleanup).refusal.get.session == TaskRefusal.Session.sleeping);

	TaskAdmission stopped;
	stopped.forUser(UserGate(firstSubmissionAccepted: true, resumeNeedsSessionId: true));
	assert(stopped.decide(A.send).admitted);
	auto resumeRefusal = stopped.decide(A.resume).refusal;
	assert(!resumeRefusal.isNull && resumeRefusal.get.kind == K.session
		&& resumeRefusal.get.session == TaskRefusal.Session.resumeWithoutSessionId);
}
