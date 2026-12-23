module cydo.workflow.tools.backend;

version (unittest) import cydo.runtime.launch.types : ResolvedSandbox, testLaunch;
import cydo.workflow.workspace.project_repos : ProjectRepoResolution, probeProjectRepo;

import cydo.foundation.platform.features : Feature, Platform, currentPlatform, requireFeature;

version (unittest) import cydo.workflow.sessions.task_runner : withTestAdmissionDefaults;

import core.lifetime : move;

import cydo.agent.contract : UncorrelatedMcpAgent;
import cydo.agent.resolver : TaskAgent, TaskAgentCheck, TaskAgentUnavailable, resolveTaskAgentName;
version (unittest) import cydo.domain.tasks.model : withTestProcessQueue;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir, initTestRepo, testGitEnvironment, checkedTestGit;

import core.time : Duration;
import std.algorithm : any, sort;
import std.array : array, join;
import std.datetime.systime : Clock, SysTime;
import std.exception : enforce;
import std.format : format;
import std.logger : errorf, infof, tracef, warningf;
import std.string : strip;
import std.typecons : Nullable, nullable;

import ae.sys.timing : TimerTask, setTimeout;
import cydo.foundation.json : JSONFragment, OwnedJSONFragment, isOwnedJson, jsonParse, ownJson, toJson;
import ae.utils.vec : Vec;
import ae.utils.promise : Promise, reject, resolve;
import ae.utils.promise.await : async, await;

import cydo.agent.session : AgentDialog, AgentDialogOutcome, AgentDialogSession, SubmissionOutcome, isSubmissionDeliveryFailure;
import cydo.domain.tasks.model : submitThroughWake;
import cydo.agent.terminal : TerminalProcess;
import cydo.domain.policy.permissions : PermissionDecision, PermissionEscalation, PermissionPrompt,
	PermissionSettings, ToolCallDecision, ToolCallRuling, evaluatePermissionPolicy,
	makePermissionAllowJson, makePermissionDenyJson;
import cydo.workflow.sessions.condition_waits : ConditionWaits, conditionCheckExit, conditionCodeBlock;
import cydo.protocol : CydoMeta, ConditionCheck, ConditionCheckOutcome;
import cydo.domain.task_types.definition : ContinuationDef, CreatableTaskDef, DjinjaTemplate, OutputType, TaskTypeDef,
	UserEntryPointDef, SingletonDef, WorktreeMode, waitUntilAllowed, byName, creatableEntryPointsOf, isInteractive, singletonsOfferedTo,
	loadProjectMemory, renderContinuationPrompt, renderPrompt, resolveAgent,
	substituteVars;
import cydo.domain.storage.persistence : Durability, PersistedBatch, QuestionRecord, QuestionState;
import cydo.agent.session : AgentSession, BackgroundWork, SessionSubmissionCancelled, TaskWakeFailed;
import cydo.domain.tasks.model;
import cydo.domain.tasks.yield_gate : NaggedGates;
import cydo.domain.tasks.lifecycle : TaskNotificationChange, TaskTypeChange;
import cydo.foundation.platform.path : canonicalProjectPath;
import cydo.foundation.system.known_messages : KnownSystemMessageKind,
	followUpFromParentSubject, handoffSubject, modeSwitchSubject,
	questionFromTaskSubject, subTaskWaitingForAnswerSubject,
	systemMessageSubject, taskPromptSubject, wrapKnownSystemMessage;
import cydo.foundation.system.framing : prependTaskFraming;
import cydo.foundation.text.ecmascript : trimEcmaScript;
import cydo.foundation.text.title : truncateTitle;
import cydo.mcp : McpResult, ToolCallCancellation;
import cydo.mcp.binding : mcpToolDispatcher;
import cydo.mcp.payloads : CreatedTaskResult, TaskResult;
import cydo.mcp.tools : CydoTools, CydoToolsImpl, LaunchedTask, ToolsBackend, ToolCallEnricher, ValidatedTask;
import cydo.protocol : AgentDialogCancelTimeoutRequest, AgentDialogKind, AgentDialogMessage, AgentDialogPayload, AgentDialogResponseRequest, AgentDialogResult, AskUserQuestionResponse, AskUserQuestionSubmission, PermissionPromptBehavior, PermissionPromptResponse, TaskReloadReason, AskQuestion, AskUserQuestionAnswer, AskUserQuestionAnswers, AskUserQuestionMessage, PermissionPromptMessage, TaskCreatedMessage, TaskStatus, WsMessage, WsRequestType;
import cydo.protocol : AskUserQuestionPayload, PermissionPromptPayload;
import cydo.protocol : AnswerResult, AskUserQuestionDraft, AskUserQuestionDraftAnswer, BatchResultEnvelope, CallOutcome, CarrierResult, CarrierWait, ContentBlock, CydoItemEnrichedEvent, CydoTaskWaitingEvent, FailedQuestionResult, ItemEnrichmentSpawnedChild, PermissionPromptDraft, QuestionResult, TaskOverrides, WaitingBatch, WaitingQuestion;
import cydo.runtime.config : UnsandboxedCommandExecution;
import cydo.workflow.batch.registry : BatchHandle, BatchRegistry;
import cydo.workflow.mailbox : Mailbox, MailboxEvent;
import cydo.workflow.questions.router : makeQuestionMessage;
import cydo.workflow.sessions.task_runner : TaskSessionRunner, effectiveReadOnly, observedBackgroundWork;
import cydo.workflow.worktree_lock : sharesKey, writesCheckout, writesWorktree;
import cydo.workflow.sessions.yield_gates : GateFinding;
import cydo.workflow.tasks.subtask_delivery : SubtaskResultDelivery,
	SubtaskResultDeliveryHost, renderBatchResults;
import cydo.workflow.tools.live_calls : LiveToolCall, LiveToolCalls;
import cydo.workflow.tools.agent_dialogs : AgentDialogs;
version (unittest) import cydo.workflow.tools.live_calls : LiveToolCallsHost;

import cydo.workflow.workspace.worktree : worktreeBranchName;
import cydo.workflow.workspace.tree_turns : TreeTurns;
import cydo.workflow.workspace.worktree_allocator : PreparedWorktree, WorktreeAllocator, WorktreeAllocatorHost, WorktreePlan,
	WorktreePreparationFailure, createWorktreeUnavailableReason, PreparationAttempt, PreparationCancellation,
	PreparationCause, PreparationOutcome, PreparationRequest, inheritsMainCheckout;

package(cydo):

struct UserTaskSpec
{
	string workspace;
	string projectPath;
	string entryPoint;
	string title;
	string draft;
	int creatorTid;
}

struct WorkflowToolsHost
{
	void delegate(int tid) pendingBatchOwnerChanged;
	Promise!void delegate(const(string)[] paths) admitProjects;
	ProjectRepoResolution delegate(string projectPath) projectRepo;
	TaskSessionRunner delegate() taskSessionRunner;
	ConditionWaits delegate() conditionWaits;
	LiveToolCalls liveToolCalls;
	TaskAgent delegate(int tid) taskAgent;
	void delegate(int tid) bindTaskAgent;
	bool delegate(int tid) activateRunningTurn;
	bool delegate(const TaskData*) isSingletonTask;
	void delegate(int tid, NaggedGates) persistYieldGatesNagged;
	string delegate(string workspace, string projectPath) taskCreationRefusal;
	string delegate(string projectPath) unresolvedProjectRefusal;
	void delegate(const TaskData* task, const TaskTypeDef destination, const TaskOverrides overrides) validateContinuationLaunch;
	void delegate(const TaskData* task, const TaskOverrides overrides, bool usesPromptTemplate) validateStoredTemplateOverrides;
	TaskData* delegate(int tid) getTask;
	TaskTable* delegate() taskTable;
	int delegate(string workspace, string projectPath, string agentName) createTask;
	int delegate(string workspace, string projectPath, string agentName) reserveTask;
	void delegate(int tid, string workspace, string projectPath, string agentName) registerReservedTask;
	Promise!PreparedWorktree delegate(int childTid, int parentTid, string workspace, string projectPath,
		WorktreeMode mode, bool captureHead) prepareWorktreeForEdge;
	void delegate(int childTid, int ownerTid) assignWorktree;
	Promise!void delegate(int tid) acquireTreeTurn;
	void delegate(int tid) releaseTreeTurn;
	void delegate(int tid, string taskType) persistTaskType;
	void delegate(int tid, TaskOverrides overrides) persistTaskOverrides;
	void delegate(int tid, string description) persistWorkflowAssignment;
	void delegate(int tid, int parentTid) persistParentTid;
	void delegate(int tid, string relationType) persistRelationType;
	void delegate(int tid, string title) persistTitle;
	void delegate(int tid, TaskStatus expectedFrom, TaskStatus to,
		TaskNotificationChange notification) transitionTask;
	void delegate(int tid, TaskStatus[] expectedFrom, TaskStatus to,
		TaskNotificationChange notification) transitionTaskFrom;
	void delegate(int tid, bool needsAttention) persistNeedsAttention;
	void delegate(int tid, long lastActive) persistLastActive;
	void delegate(int tid, string resultText) persistResultText;
	TurnClaim delegate(int tid, TurnPurpose purpose) claimTurn;
	void delegate(int tid, TurnClaim claim, SubmissionOutcome outcome) settleClaim;
	void delegate(int tid) resettleIdle;
	void delegate(int tid, CydoTaskWaitingEvent event) appendTaskWaiting;
	void delegate(int tid, string reason, string fallback) settleFailedOutcome;
	void delegate(int tid, string taskStartHead) persistTaskStartHead;
	void delegate(int tid) touchTask;

	const(TaskTypeDef)[] delegate(string projectPath) taskTypesForProject;
	const(UserEntryPointDef)[] delegate(string projectPath) entryPointsForProject;
	string[] delegate(string projectPath) promptSearchPath;
	const(bool[string]) delegate(string projectPath) treeReadOnlyForProject;
	string delegate(DjinjaTemplate requestedAgent, string parentAgent, string workspace) resolveTaskAgent;
	string delegate(const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) resolveTaskAgentChoice;
	bool delegate(int tid) canReceiveAsk;
	string delegate(const TaskData* task, const(TaskTypeDef)* typeDef, Nullable!string sourceOverride) taskSystemPromptForMessage;
	string delegate(string relativePath, string projectPath,
		string[string] vars) readPromptFile;
	CydoMeta delegate(KnownSystemMessageKind kind, string subject,
		string[string] vars, string bodyVar, int sourceTid) buildKnownSystemMessageMeta;
	string delegate() systemKeyword;

	string delegate(int tid, string workspace, string projectPath) taskDir;
	string delegate(const TaskData* td) outputPath;
	string delegate(const TaskData* td) worktreePath;
	bool delegate(string projectPath, string taskTypeName) taskProducesCommitOutput;
	Promise!void delegate(PreparationAttempt, lazy PreparationRequest, void delegate(PreparationOutcome)) prepareAttempt;
	PreparationAttempt delegate(int tid, Nullable!PreparationCancellation delegate()) reservePreparation;
	bool delegate(int tid) preparationReserved;
	void delegate(int tid) discardReservedTask;
	void delegate(int tid, string agentName) persistReservedAgent;
	void delegate(int tid, TaskStatus[] expectedFrom, TaskStatus to, TaskNotificationChange notification)
		applyUnpublishedTaskTransition;
	void delegate(const TaskData* td) linkWorktreeFiles;
	Promise!void delegate(int tid, TaskWakeWrite write) wakeSession;
	AgentSession delegate(int tid) sessionForTask;
	bool delegate(int tid, AgentSession target) canWrite;
	bool delegate() shuttingDown;
	/// Tell the task's agent, if it keeps its own history, that the tool call
	/// it recorded as aborted was accepted. Fulfilled at once for the others.
	Promise!void delegate(int tid, AgentSession target, string correction) correctAbortedToolCall;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
		const(ContentBlock)[] broadcastContent, const(CydoMeta)[] cydoMeta,
		string nonce, void delegate(TaskData*) commit) sendTaskMessage;
	void delegate(int tid, TaskReloadReason reason) emitTaskReload;
	void delegate(int tid, string subject,
		string body) appendTaskDiagnostic;
	void delegate(int tid, string subject,
		string body) appendAndBroadcastRecoveryDeliveryDiagnostic;

	bool delegate(int tid) taskAlive;
	/// Find or start the named singleton.
	int delegate(int callerTid, string name) findExistingSingleton;
	Promise!int delegate(int callerTid, string name, Exception delegate() beforeWrite) singletonForTask;
	Promise!McpResult delegate(Promise!McpResult delegate() lookup) afterWorkspacesSettled;
	string[] delegate(string projectPath) workspacesWithProject;
	int delegate(UserTaskSpec spec) createUserTask;
	Promise!SubmissionOutcome delegate(int tid, string prompt) startUserTask;
	const(SingletonDef)[] delegate(string projectPath) singletonsForProject;
	string delegate(const TaskData* td) workDirectory;
	bool delegate(string aWorkspace, string aProjectPath, string bWorkspace, string bProjectPath) placementsShareWorkspace;
	Promise!void delegate(int tid) reactivateTask;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind, string body)
		sendKnownSystemMessage;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
		const(CydoMeta)[] cydoMeta, string nonce, void delegate(TaskData*) commit) sendPreparedKnownSystemMessage;

	void delegate(int parentTid, int childTid, ulong batchId, size_t ordinal) persistAddTaskDep;
	void delegate(ulong batchId, int oldTid, int newTid) persistReplaceTaskDepChild;
	void delegate(ulong batchId, int childTid, string result) persistTaskDepResult;
	void delegate(ulong batchId) persistRemoveTaskBatch;
	PersistedBatch[] delegate() loadTaskDeps;
	QuestionRecord[] delegate() loadQuestions;
	int delegate(int askerTid, int answererTid, string text) persistInsertQuestion;
	void delegate(int qid, string answer) persistAnswerQuestion;
	void delegate(int qid) persistCancelQuestion;
	void delegate(int qid) persistRemindQuestion;
	void delegate(int qid) persistDeleteQuestion;

	void delegate(int fromTid, int toTid) broadcastFocusHint;
	void delegate(int tid, AskQuestion[] questions, string toolUseId, AskUserQuestionDraft draft)
		sendAskUserQuestionPrompt;
	void delegate(AgentDialogMessage) sendAgentDialog;
	void delegate(int tid) clearAskUserQuestionPrompt;
	void delegate(int tid, const PendingPermission pending) sendPermissionPrompt;
	void delegate(int tid) clearPermissionPrompt;
	void delegate(TaskCreatedMessage message) broadcastTaskCreated;

	PermissionSettings delegate(const TaskData*) permissionSettings;
	void delegate(void delegate() cb) onNextTick;
	void delegate(int tid, string toolUseId) notifyPermissionPromptTimeoutCancelled;
}

unittest
{
	import ae.net.asockets : onNextTick, socketManager;
	import ae.utils.promise : reject;
	import ae.utils.promise.await : async;
	import cydo.domain.task_types.definition : CreatableTaskDef;
	import cydo.protocol : BatchResultEnvelope;
	import cydo.mcp.tools : CydoToolsImpl, TaskSpec;
	import cydo.runtime.config : SandboxConfig;
	import std.conv : to;
	import std.path : buildPath;

	import cydo.foundation.testing : drainNextTicks;

	auto gitEnv = testGitEnvironment();

	TaskTypeDef parentType;
	parentType.name = "parent";
	parentType.agent = "fake";
	CreatableTaskDef edge;
	edge.name = "child";
	edge.worktree = WorktreeMode.fork;
	parentType.creatable_tasks = [edge];
	TaskTypeDef childType;
	childType.name = "child";
	childType.agent = "fake";
	childType.read_only = true;
	ContinuationDef continuation;
	continuation.task_type = "child";
	parentType.continuations["continue"] = continuation;
	auto taskTypes = [parentType, childType];

	TaskTable tasks;
	auto scratch = TestDir("be");
	auto root = scratch.path;
	auto project = buildPath(root, "project");
	tasks[1] = TaskData(1, "local", project);
	tasks[1].taskType = "parent";
	tasks[1].agentName = "fake";
	int nextTid = 2;

	int lastQid;
	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		validateContinuationLaunch: (const TaskData*, const TaskTypeDef, const TaskOverrides) {},
		validateStoredTemplateOverrides: (const TaskData*, const TaskOverrides, bool) {},
		getTask: (int tid) { auto td = tid in tasks; return withTestProcessQueue(td); },
		createTask: (string workspace, string projectPath, string agentName) {
			auto tid = nextTid++; tasks[tid] = TaskData(tid, workspace, projectPath);
			tasks[tid].agentName = agentName; return tid;
		},
		reserveTask: (string workspace, string projectPath, string agentName) => nextTid++,
		registerReservedTask: (int tid, string workspace, string projectPath, string agentName) {
			tasks[tid] = TaskData(tid, workspace, projectPath);
			tasks[tid].agentName = agentName;
		},
		persistTaskType: (int tid, string taskType) {},
		persistWorkflowAssignment: (int tid, string description) {},
		persistParentTid: (int tid, int parentTid) {},
		persistRelationType: (int tid, string relationType) {},
		persistTitle: (int tid, string title) {},
		transitionTask: (int tid, TaskStatus expectedFrom, TaskStatus to, TaskNotificationChange notification) {
			assert(tasks[tid].status == expectedFrom); tasks[tid].status = to;
		},
		transitionTaskFrom: (int tid, TaskStatus[] expectedFrom, TaskStatus to, TaskNotificationChange notification) {
			bool expected; foreach (from; expectedFrom) expected = expected || tasks[tid].status == from;
			assert(expected); tasks[tid].status = to;
		},
		persistNeedsAttention: (int tid, bool needsAttention) {},
		persistLastActive: (int tid, long lastActive) {},
		persistResultText: (int tid, string resultText) {},
		touchTask: (int tid) {},
		taskTypesForProject: (string projectPath) => taskTypes,
		entryPointsForProject: (string projectPath) => cast(const(UserEntryPointDef)[]) null,
		promptSearchPath: (string projectPath) => cast(string[]) null,
		treeReadOnlyForProject: (string projectPath) => cast(bool[string]) null,
		resolveTaskAgent: (DjinjaTemplate requestedAgent, string parentAgent, string workspace) => "fake",
		resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) => agent,
		taskSystemPromptForMessage: (const TaskData* task, const(TaskTypeDef)* typeDef, Nullable!string sourceOverride) => "",
		readPromptFile: (string relativePath, string projectPath, string[string] vars) => "",
		buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars, string bodyVar, int sourceTid) => CydoMeta.init,
		systemKeyword: () => "SYSTEM",
		taskDir: (int tid, string workspace, string projectPath) => buildPath(root, "tasks", tid.to!string),
		outputPath: (const TaskData* td) => buildPath(root, "tasks", td.tid.to!string, "output.md"),
		worktreePath: (const TaskData* td) => buildPath(root, "tasks", td.tid.to!string, "worktree"),
		taskProducesCommitOutput: (string projectPath, string taskTypeName) => false,
		linkWorktreeFiles: (const TaskData* td) {},
		shuttingDown: () => false,
		wakeSession: (int tid, TaskWakeWrite write) {
			if (tasks[tid].status == TaskStatus.pending)
				tasks[tid].status = TaskStatus.active;
			return tid == 2 ? reject!(void, Exception)(new TaskWakeFailed(new Exception("simulated child session startup failure"))) : resolve().then(() => write(null));
		},
		sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content, const(ContentBlock)[] broadcastContent, const(CydoMeta)[] cydoMeta, string nonce, void delegate(TaskData*) commit) {
			assert(tid == 3);
			if (commit !is null) commit(&tasks[tid]);
			tasks[tid].acceptTurn(claim);
			return resolve(SubmissionOutcome());
		},
		emitTaskReload: (int tid, TaskReloadReason reason) {},
		appendTaskDiagnostic: (int tid, string subject, string body) {},
		afterWorkspacesSettled: lookup => resolve().then(lookup),
		taskAlive: (int tid) => false, placementsShareWorkspace: (aWorkspace, aProjectPath, bWorkspace, bProjectPath) => true,
		reactivateTask: (int tid) => resolve(),
		sendKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind, string body) {
			tasks[tid].acceptTurn(claim);
			return resolve(SubmissionOutcome());
		},
		persistAddTaskDep: (int parentTid, int childTid, ulong batchId, size_t ordinal) {},
		persistReplaceTaskDepChild: (ulong, int, int) {},
		persistTaskDepResult: (ulong, int, string) {},
		persistRemoveTaskBatch: (ulong) {},
		loadTaskDeps: () => cast(PersistedBatch[]) null,
		loadQuestions: () => cast(QuestionRecord[]) null,
		persistInsertQuestion: (int, int, string) => ++lastQid,
		persistAnswerQuestion: (int, string) {},
		persistCancelQuestion: (int) {},
		persistRemindQuestion: (int) {},
		persistDeleteQuestion: (int) {},
		broadcastFocusHint: (int fromTid, int toTid) {},
		sendAskUserQuestionPrompt: (int tid, AskQuestion[] questions, string toolUseId, AskUserQuestionDraft draft) {},
		clearAskUserQuestionPrompt: (int tid) {},
		sendPermissionPrompt: (int tid, const PendingPermission pending) {},
		clearPermissionPrompt: (int tid) {},
		broadcastTaskCreated: (TaskCreatedMessage message) {}, permissionSettings: (const TaskData*) => PermissionSettings.init,
		onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
	));

	auto tools = new CydoToolsImpl(backend, "1", new RecordingEnricher, new ToolCallCancellation);
	bool resolved;
	McpResult result;
	async({ return tools.createTasks([TaskSpec("child startup", "child", "trigger child startup failure")]); }).then((McpResult r) { resolved = true; result = r; });
	drainNextTicks();
	assert(resolved);
	assert(result.isError);
	auto batch = parseMailboxIncomingEvent!BatchResultEnvelope(result);
	auto taskResult = jsonParse!TaskResult(batch.tasks[0].json);
	assert(taskResult.status == "error");
	assert(taskResult.summary == "");
	assert(taskResult.error == "simulated child session startup failure");
	assert(tasks[2].projectPath == project);
	tasks[1].pendingContinuation = new PendingContinuation(PendingContinuation.Kind.handoff, "continue", "follow-up");
	backend.spawnContinuation(1);
	assert(tasks[3].projectPath == project);
}

final class WorkflowToolsBackend : ToolsBackend
{
private:
	enum cancelled = "Cancelled by the agent";
	package(cydo) WorkflowToolsHost host_;
	struct PendingAskUserQuestion
	{
		Promise!McpResult promise;
		AskQuestion[] questions;
		string toolUseId;
		AskUserQuestionDraft draft;
		bool dismissed;
	}
	PendingAskUserQuestion[int] pendingAskUserQuestions_;
	AgentDialogs agentDialogs_ = null;
	struct QueuedPermissionPrompt
	{
		PermissionPrompt prompt;
		Duration timeout;
		SysTime deadline;
		Promise!PermissionDecision promise;
		PermissionPromptDraft draft;
		bool dismissed;
	}
	Vec!QueuedPermissionPrompt[int] permissionPromptQueues_;
	/// Only the visible prompt of each task can have a timer.
	TimerTask[int] permissionPromptTimeouts_;
	package(cydo) BatchRegistry batchRegistry_;
	struct Carrier
	{
		ToolCallEnricher call;
		string nativeItemId;
		Nullable!CarrierWait shown;
		void delegate(Exception) withdraw;
		int answeredQid;
		ulong batchId;
		int qid;
	}
	Carrier[][int] carriers_;
	// A new batch is reserved for its Task call until the call leaves awaitEvent.
	bool[ulong] claimedBatches_;

	public string[][int] snapshotParkedToolCalls()
	{
		string[][int] snapshot;
		foreach (tid, carriers; carriers_)
			foreach (ref carrier; carriers)
				if (carrier.nativeItemId.length
					&& host_.liveToolCalls.admittedCall(tid, carrier.nativeItemId) is carrier.call)
					snapshot[tid] ~= carrier.nativeItemId;
		return snapshot;
	}

	CarrierWait[int] shownTaskWait_;
	Mailbox[int] mailboxes_;
	package(cydo) void parkMailbox(int tid)
	{
		auto queue = &mailbox(tid);
		queue.park(queue.pushes);
	}

	package(cydo) ref Mailbox mailbox(int tid)
	{
		if ((tid in mailboxes_) is null) mailboxes_[tid] = Mailbox({ publishWait(tid); });
		return mailboxes_[tid];
	}
	package(cydo) QuestionRecord[int] questions_;
	SubtaskResultDelivery subtaskResultDelivery_;
	Vec!TerminalProcess activeTerminals_;
	private ulong nextUnsandboxedCommandPromptId_;
	private struct HandoffCompletion
	{
		int tid;
		ulong queuedBeforeReservation;
	}
	private HandoffCompletion completingHandoff_;

public:
	this(WorkflowToolsHost host)
	{
		assert(host.resolveTaskAgentChoice !is null);
		host_ = host;
		batchRegistry_ = BatchRegistry(&publishWait, host_.pendingBatchOwnerChanged);
		version (unittest)
		{
			import ae.net.asockets : onNextTick, socketManager;
			if (host_.onNextTick is null)
				host_.onNextTick = (void delegate() cb) { onNextTick(socketManager, cb); };
			if (host_.prepareAttempt is null)
				host_.prepareAttempt = (PreparationAttempt attempt, lazy PreparationRequest makeRequest,
					void delegate(PreparationOutcome) settle) {
					auto cancellation = attempt.check();
					if (cancellation.isNull)
					{
						auto request = makeRequest;
						assert(request.childTid > 0);
						settle(PreparationOutcome.init);
					}
					else
						settle(PreparationOutcome(PreparationOutcome.Kind.cancelled, cancellation: cancellation.get));
					return resolve();
				};
			if (host_.reservePreparation is null)
				host_.reservePreparation = (int tid, Nullable!PreparationCancellation delegate() stale) =>
					new PreparationAttempt(tid, stale, () => false);
			if (host_.preparationReserved is null)
				host_.preparationReserved = (int tid) => false;
			if (host_.applyUnpublishedTaskTransition is null)
				host_.applyUnpublishedTaskTransition = host_.transitionTaskFrom;
			if (host_.assignWorktree is null)
				host_.assignWorktree = (int childTid, int ownerTid) { assert(ownerTid == 0); };

			if (host_.taskTable is null) host_.taskTable = () => null;
			if (host_.resettleIdle is null) host_.resettleIdle = (int) {};
		}
		subtaskResultDelivery_ = new SubtaskResultDelivery(
			SubtaskResultDeliveryHost(
				projectRepo: host_.projectRepo,
				getTask: host_.getTask,
				outputPath: host_.outputPath,
				worktreePath: host_.worktreePath,
				taskProducesCommitOutput: host_.taskProducesCommitOutput,
				transitionTask: host_.transitionTask,
				sendKnownSystemMessage: host_.sendKnownSystemMessage,
				canWrite: host_.canWrite,
				taskAlive: host_.taskAlive,
				onNextTick: host_.onNextTick,
				appendAndBroadcastRecoveryDeliveryDiagnostic:
					host_.appendAndBroadcastRecoveryDeliveryDiagnostic,
			));

	}

	private static McpResult structuredTaskError(string message)
	{
		auto taskResultJson = toJson(TaskResult(
			summary: message,
			error: message,
			status: "error",
		));
		return McpResult.structured(taskResultJson, true);
	}

	private string resolveAllowedTaskAgent(const TaskTypeDef* type, string parentAgent, string workspace)
	{
		auto agent = host_.resolveTaskAgentChoice(type, workspace,
			host_.resolveTaskAgent(type.agent, parentAgent, workspace), TaskAgentCheck.choice);
		return agent;
	}

	private string mainCheckoutChildRefusal(const TaskData* parent, string edgeName,
		const TaskTypeDef* childType, const WorktreeMode* mode)
	{
		if ((mode !is null && !inheritsMainCheckout(parent, *mode))
			|| !writesCheckout(effectiveReadOnly(*childType, TaskOverrides.init), false))
			return null;
		auto message = format!("Edge '%s → %s' would create a writable child in the main checkout. "
			~ "Set worktree to 'fork' or 'require'.")
			(parent.taskType, edgeName);
		if (mode !is null && unavailableWorktreeReason(parent) is null)
			message ~= " You can also call CreateWorktree before using 'inherit'.";
		return message;
	}

	ValidatedTask handleCreateTask(string callerTid, ToolCallEnricher call, int specIndex,
		string description, string taskType, string prompt)
	{
		import std.algorithm : canFind, map;
		import std.array : join;
		import std.conv : to;

		int parentTid;
		try
			parentTid = to!int(callerTid);
		catch (Exception)
			return ValidatedTask(structuredTaskError("Invalid calling task ID"));

		auto parentTd = host_.getTask(parentTid);
		if (parentTd is null)
			return ValidatedTask(structuredTaskError("Calling task not found"));

		if (auto refusal = host_.taskCreationRefusal(parentTd.workspace, parentTd.projectPath))
			return ValidatedTask(structuredTaskError(refusal));

		if (description.length == 0)
			return ValidatedTask(structuredTaskError("Task description must not be empty"));

		auto workspace = parentTd.workspace;
		auto projectPath = parentTd.projectPath;
		auto parentType = parentTd.taskType;
		auto taskTypes = host_.taskTypesForProject(projectPath);
		auto parentTypeDef = taskTypes.byName(parentType);
		string resolvedTaskType = taskType;
		const(CreatableTaskDef)* edge;
		if (parentTypeDef !is null
			&& parentTypeDef.creatable_tasks.length > 0)
		{
			edge = parentTypeDef.creatable_tasks.byName(taskType);
			if (edge is null)
			{
				return ValidatedTask(structuredTaskError(
					"Task type '" ~ taskType
					~ "' is not in creatable_tasks for '"
					~ parentTd.taskType ~ "'. Allowed: "
					~ parentTypeDef.creatable_tasks
						.map!(c => c.name).join(", ")));
			}
			resolvedTaskType = edge.resolvedType;
		}

		auto childTypeDef = taskTypes.byName(resolvedTaskType);
		if (childTypeDef is null)
			return ValidatedTask(structuredTaskError(
				"Unknown task type: " ~ resolvedTaskType));

		string childAgent;
		try
			childAgent = resolveAllowedTaskAgent(childTypeDef, parentTd.agentName, workspace);
		catch (Exception e)
			return ValidatedTask(structuredTaskError(e.msg));

		bool captureHead = childTypeDef.output_type.canFind(OutputType.commit);
		auto taskPromptMsgSubject = taskPromptSubject(edge !is null ? parentType : "", taskType);
		const writableChild = !childTypeDef.read_only;
		bool wouldCreateSharer()
		{
			return writableChild && edge !is null
				&& (edge.worktree == WorktreeMode.require
					|| (edge.worktree == WorktreeMode.inherit
						&& requireTask(parentTid, "Parent task must exist before preparing sub-task").worktreeTid > 0));
		}
		return ValidatedTask(McpResult.init, () {
			requireTask(parentTid, "Parent task must exist before preparing sub-task");
			auto childTid = host_.reserveTask(workspace, projectPath, childAgent);
			host_.persistTaskType(childTid, resolvedTaskType);
			host_.persistWorkflowAssignment(childTid, prompt);
			host_.persistParentTid(childTid, parentTid);
			host_.persistRelationType(childTid, "subtask");
			host_.persistTitle(childTid, description);

			string resultNote;
			string edgeTemplate;
			string preparationError;
			Promise!PreparedWorktree preparation;
			try
			{
				if (edge !is null)
				{
					edgeTemplate = edge.prompt_template;
					resultNote = substituteVars(edge.result_note, ["output_dir": host_.taskDir(parentTid, workspace, projectPath)]);
					preparation = host_.prepareWorktreeForEdge(childTid, parentTid, workspace,
						projectPath, edge.worktree, captureHead);
				}
			}
			catch (Exception e)
				preparationError = e.msg;
			if (preparation is null)
				preparation = resolve(PreparedWorktree.init);

			return preparation.then((PreparedWorktree prepared) {
				LaunchedTask delegate() launch = () {
					auto parent = requireTask(parentTid, "Parent task must exist before launching sub-task");
					auto launchRefusal = host_.taskCreationRefusal(workspace, projectPath);
					host_.registerReservedTask(childTid, workspace, projectPath, childAgent);
					auto childTd = requireTask(childTid, "Registered child task must exist");
					childTd.taskType = resolvedTaskType;
					childTd.description = prompt;
					childTd.firstSubmissionAccepted = true;
					childTd.parentTid = parentTid;
					childTd.relationType = "subtask";
					childTd.title = description;
					childTd.resultNote = resultNote;

					host_.broadcastTaskCreated(TaskCreatedMessage("task_created",
						childTid, workspace, projectPath, parentTid, "subtask"));
					host_.broadcastFocusHint(parentTid, childTid);
					if (childTd.catalogPending)
						childTd.catalogPending = false;
					call.enrich(CydoItemEnrichedEvent(spawned_child: ItemEnrichmentSpawnedChild(specIndex, childTid)));

					auto failure = prepared.failure !is null ? prepared.failure.msg : preparationError;
					if (failure is null)
						host_.assignWorktree(childTid, prepared.ownerTid);
					if (parent.treeKilled)
					{
						childTd.fenceTree();
						failLaunch(childTid, childTd, "Killed with its parent before it started");
						return LaunchedTask(childTid);
					}
					if (launchRefusal !is null || failure !is null)
					{
						failLaunch(childTid, childTd, launchRefusal !is null ? launchRefusal : failure);
						return LaunchedTask(childTid);
					}
					if (prepared.headFailure !is null)
					{
						failLaunch(childTid, childTd, prepared.headFailure.msg);
						return LaunchedTask(childTid);
					}
					if (prepared.head.length > 0)
					{
						childTd.taskStartHead = prepared.head;
						host_.persistTaskStartHead(childTid, prepared.head);
					}

					string renderedPrompt;
					try
					{
						host_.bindTaskAgent(childTid);
						renderedPrompt = frameChildPrompt(childTid, childTd, childTypeDef, prompt, edgeTemplate);
					}
					catch (Exception e)
					{
						failLaunch(childTid, childTd, e.msg);
						return LaunchedTask(childTid);
					}
					auto subtaskMeta = host_.buildKnownSystemMessageMeta(
						KnownSystemMessageKind.taskPrompt,
						taskPromptMsgSubject,
						["task_description": prompt], "task_description", 0);
					submitInitialTaskMessage(childTid, KnownSystemMessageKind.taskPrompt,
						renderedPrompt, taskPromptMsgSubject, [subtaskMeta], (Exception e) {
							auto failed = requireTask(childTid,
								"Created child task must exist when launch fails");
							if (failed.status != TaskStatus.failed)
								failLaunch(childTid, failed, e.msg);
							recordChildTerminal(childTid);
						});

					infof("Task: tid=%d type=%s parent=%d", childTid,
						resolvedTaskType, parentTid);

					return LaunchedTask(childTid);
				};
				return launch;
			});
		}, &wouldCreateSharer, () {
			auto parent = requireTask(parentTid, "Parent task must exist before checking sub-task placement");
			auto refusal = mainCheckoutChildRefusal(parent, taskType, childTypeDef, edge is null ? null : &edge.worktree);
			return refusal is null ? McpResult.init : structuredTaskError(refusal);
		});
	}

	McpResult subtaskBatchEligibility(string callerTid)
	{
		import std.conv : to;

		auto parent = requireTask(callerTid.to!int, "Calling task must exist after acquiring the tree turn");
		if (auto refusal = host_.taskCreationRefusal(parent.workspace, parent.projectPath))
			return structuredTaskError(refusal);
		return McpResult.init;
	}

	bool callerTreeKilled(string callerTid)
	{
		import std.conv : to;
		return requireTask(callerTid.to!int, "Calling task must exist").treeKilled;
	}

	Promise!McpResult acquireTreeTurn(string callerTid)
	{
		import std.conv : to;

		int tid;
		try
			tid = to!int(callerTid);
		catch (Exception)
			return resolve(McpResult("Invalid calling task ID", true));
		if (host_.getTask(tid) is null)
			return resolve(McpResult("Calling task not found", true));
		return acquireTreeTurn(tid, "");
	}

	private Promise!McpResult acquireTreeTurn(int tid, string archivePrefix)
	{
		return host_.acquireTreeTurn(tid).then(() {
			auto task = requireTask(tid, "Calling task must exist after acquiring the tree turn");
			auto error = terminalToolError(task);
			if (error is null)
				if (auto archived = worktreeCallerArchiveError(task))
					error = archivePrefix ~ archived;
			if (error is null)
				return McpResult.init;
			host_.releaseTreeTurn(tid);
			return McpResult(error, true);
		});
	}

	void releaseTreeTurn(string callerTid)
	{
		import std.conv : to;
		host_.releaseTreeTurn(callerTid.to!int);
	}

	private string worktreeCallerArchiveError(const TaskData* caller)
	{
		// Archive removes descendant checkouts but only marks the requested task.
		for (const(TaskData)* task = caller; task !is null;
			task = task.parentTid > 0 ? host_.getTask(task.parentTid) : null)
		{
			if (task.archived)
				return format!"Task %d was archived while this call was waiting"(caller.tid);
		}
		return null;
	}

	private bool taskWritesWorktree(const TaskData* task)
	{
		auto type = host_.taskTypesForProject(task.projectPath).byName(task.taskType);
		return writesWorktree(task, effectiveReadOnly(type is null ? TaskTypeDef.init : *type, task.overrides));
	}

	private bool sharesWorktreeWithWriter(const TaskData* task)
	{
		auto table = host_.taskTable();
		version (unittest)
			if (table is null)
				return false;
		foreach (ref other; *table)
			if (other.tid != task.tid && sharesKey(task, &other)
				&& other.status != TaskStatus.completed && other.status != TaskStatus.failed
				&& !other.archived && !other.treeKilled && taskWritesWorktree(&other))
				return true;
		return false;
	}

	private const(BackgroundWork)[] backgroundBlocksRelease(int tid, bool wouldCreateSharer = false)
	{
		version (unittest)
			if (host_.sessionForTask is null)
				return null;
		auto session = host_.sessionForTask(tid);
		if (session is null || !session.backgroundWorkObservable)
			return null;
		auto running = observedBackgroundWork(session);
		if (!running.length)
			return null;
		auto task = requireTask(tid, "Background release check requires a live task");
		return taskWritesWorktree(task) && (wouldCreateSharer || sharesWorktreeWithWriter(task)) ? running : null;
	}

	private string renderBackgroundReleaseRefusal(int tid, string tool, const(BackgroundWork)[] running)
	{
		import std.algorithm : map;

		return host_.readPromptFile("prompts/background_blocks_wait.md", requireTask(tid,
			"Background refusal requires a live task").projectPath, [
			"tool": tool,
			"background_work": running.map!(work => work.description ~ " (task ID: " ~ work.id ~ ")").join(", "),
		]);
	}

	McpResult backgroundTaskRefusal(string callerTid, bool wouldCreateSharer)
	{
		import std.conv : to;

		auto tid = callerTid.to!int;
		auto running = backgroundBlocksRelease(tid, wouldCreateSharer);
		if (running.length)
			return structuredTaskError(renderBackgroundReleaseRefusal(tid, "Task", running));
		return McpResult.init;
	}

	bool wouldBeWriter(string callerTid, string taskType)
	{
		import std.conv : to;

		int parentTid;
		try
			parentTid = to!int(callerTid);
		catch (Exception)
			return false;

		auto parentTd = host_.getTask(parentTid);
		if (parentTd is null)
			return false;

		auto parentTypeDef = host_.taskTypesForProject(parentTd.projectPath)
			.byName(parentTd.taskType);
		WorktreeMode edgeMode = WorktreeMode.fork;
		string resolvedType = taskType;
		if (parentTypeDef !is null)
			if (auto edge = parentTypeDef.creatable_tasks.byName(taskType))
			{
				edgeMode = edge.worktree;
				resolvedType = edge.resolvedType;
			}

		if (edgeMode == WorktreeMode.fork)
			return false;

		auto treeReadOnly = host_.treeReadOnlyForProject(parentTd.projectPath);
		auto childRO = resolvedType in treeReadOnly;
		return childRO is null || !(*childRO);
	}

	Promise!McpResult handleCreateWorktree(string callerTid)
	{
		import std.conv : to;

		int tid;
		try
			tid = to!int(callerTid);
		catch (Exception)
			return resolve(McpResult("Invalid calling task ID", true));

		auto td = host_.getTask(tid);
		if (td is null)
			return resolve(McpResult("Calling task not found", true));

		auto reason = unavailableWorktreeReason(td);
		if (reason !is null)
			return resolve(McpResult("CreateWorktree: " ~ reason, true));

		auto workspace = td.workspace;
		auto projectPath = td.projectPath;
		return async({
			auto turn = acquireTreeTurn(tid, "CreateWorktree: ").await();
			if (turn.isError)
				return turn;
			scope (exit) host_.releaseTreeTurn(tid);

			auto task = requireTask(tid, "Calling task must exist before preparing a worktree");
			if (task.worktreeTid != 0)
				return McpResult("CreateWorktree: " ~ assignedWorktreeReason(task), true);

			try
			{
				auto prepared = host_.prepareWorktreeForEdge(tid, 0, workspace,
					projectPath, WorktreeMode.require, false).await();
				if (prepared.failure !is null)
					return McpResult("CreateWorktree: " ~ prepared.failure.msg, true);
				task = requireTask(tid, "Calling task must exist before assigning a worktree");
				host_.assignWorktree(tid, prepared.ownerTid);
				host_.linkWorktreeFiles(task);
			}
			catch (Exception e)
				return McpResult("CreateWorktree: " ~ e.msg, true);

			return McpResult("Worktree ready at " ~ host_.worktreePath(task)
				~ " on branch " ~ worktreeBranchName(task.worktreeTid)
				~ ". Your current working directory stays the same. Use `cd` to work in the worktree.");
		});
	}

	private string unavailableWorktreeReason(const TaskData* task)
	{
		if (task.parentTid <= 0 && task.worktreeTid != 0)
			return assignedWorktreeReason(task);
		return createWorktreeUnavailableReason(task, host_.projectRepo(task.projectPath).isGitCheckout, host_.taskTypesForProject(task.projectPath));
	}

	private string assignedWorktreeReason(const TaskData* task)
	{
		return "This task already has a worktree at " ~ host_.worktreePath(task)
			~ " (branch " ~ worktreeBranchName(task.worktreeTid) ~ ")";
	}

	McpResult handleSwitchMode(string callerTid, string continuation)
	{
		import std.algorithm : filter, map;
		import std.array : array, join;
		import std.conv : to;

		int tid;
		try
			tid = to!int(callerTid);
		catch (Exception)
			return McpResult("Invalid calling task ID", true);

		auto td = host_.getTask(tid);
		if (td is null)
			return McpResult("Calling task not found", true);
		if (td.turns.userOwned)
			return McpResult(userSessionContinuationError, true);

		auto typeDef = host_.taskTypesForProject(td.projectPath)
			.byName(td.taskType);
		if (typeDef is null)
			return McpResult("Unknown task type: " ~ td.taskType, true);

		auto contDef = continuation in typeDef.continuations;
		if (contDef is null || !contDef.keep_context)
		{
			auto validModes = typeDef.continuations.byKeyValue
				.filter!(kv => kv.value.keep_context)
				.map!(kv => "'" ~ kv.key ~ "'")
				.array.join(", ");
			return McpResult(
				"Unknown SwitchMode continuation '" ~ continuation
				~ "' for task type '" ~ td.taskType
				~ "'. Available modes: "
				~ (validModes.length > 0 ? validModes : "(none)") ~ ".",
				true);
		}

		if (td.overrides != TaskOverrides.init)
		{
			auto destination = host_.taskTypesForProject(td.projectPath).byName(contDef.task_type);
			if (destination is null)
				return McpResult("Unknown successor task type: " ~ contDef.task_type, true);
			try
			{
				auto dirs = host_.promptSearchPath(td.projectPath);
				prepareContinuationChange(td, *typeDef, *destination, dirs);
			}
			catch (Exception e)
				return McpResult(e.msg, true);
		}

		auto result = McpResult(
			"Mode switch to '" ~ contDef.task_type
			~ "' accepted. Yield your turn IMMEDIATELY — do not call any more tools or generate output. "
			~ "You will receive new instructions when your session resumes.");
		td.pendingContinuation = new PendingContinuation(
			PendingContinuation.Kind.switchMode, continuation, null, result.text);
		infof("SwitchMode: tid=%d continuation=%s (type %s → %s)",
			tid, continuation, td.taskType, contDef.task_type);

		return result;
	}

	McpResult handleHandoff(string callerTid, string continuation, string prompt)
	{
		import std.conv : to;

		int tid;
		try
			tid = to!int(callerTid);
		catch (Exception)
			return McpResult("Invalid calling task ID", true);

		auto td = host_.getTask(tid);
		if (td is null)
			return McpResult("Calling task not found", true);
		if (td.turns.userOwned)
			return McpResult(userSessionContinuationError, true);

		if (auto refusal = host_.taskCreationRefusal(td.workspace, td.projectPath))
			return McpResult(refusal, true);

		auto types = host_.taskTypesForProject(td.projectPath);
		auto typeDef = types.byName(td.taskType);
		if (typeDef is null)
			return McpResult("Unknown task type: " ~ td.taskType, true);

		auto contDef = continuation in typeDef.continuations;
		if (contDef is null || contDef.keep_context)
		{
			return McpResult(
				"Unknown Handoff continuation '" ~ continuation
				~ "' for task type '" ~ td.taskType
				~ "'. Check the available handoffs in the tool description.",
				true);
		}

		if (prompt.length == 0)
		{
			return McpResult(
				"Handoff requires a non-empty prompt for the successor task.",
				true);
		}

		if (auto refusal = outstandingWorkRefusal(tid, "Handoff"))
			return McpResult(refusal, true);

		auto successor = types.byName(contDef.task_type);
		if (successor is null)
			return McpResult("Unknown successor task type: " ~ contDef.task_type, true);
		if (auto refusal = mainCheckoutChildRefusal(td, continuation, successor, &contDef.worktree))
			return McpResult(refusal, true);

		auto result = McpResult(
			"Handoff to '" ~ contDef.task_type
			~ "' accepted. Yield your turn IMMEDIATELY — do not call any more tools or generate output. "
			~ "A new task will be created with your prompt. Your session is ending.");
		td.pendingContinuation = new PendingContinuation(
			PendingContinuation.Kind.handoff, continuation, prompt, result.text);
		infof("Handoff: tid=%d continuation=%s (type %s → %s)",
			tid, continuation, td.taskType, contDef.task_type);

		return result;
	}

	private enum terminalToolRefusal = "Tool call rejected: you already called SwitchMode, Handoff or WaitUntil. " ~
		"Yield your turn immediately — do not make any more tool calls.";

	private static string terminalToolError(const TaskData* task)
	{
		if (task.treeKilled)
			return "Task was killed";
		return task.pendingContinuation is null ? null : terminalToolRefusal;
	}

	private string outstandingWorkRefusal(int tid, string toolName)
	{
		import std.conv : to;

		int pendingChildTid;
		string pendingQuestion;
		int pendingQid;
		if (findPendingChildQuestion(tid, pendingChildTid, pendingQuestion,
			pendingQid))
		{
			return toolName ~ " cannot continue while sub-task question qid="
				~ to!string(pendingQid)
				~ " is waiting for your answer. "
				~ "Use mcp__cydo__Answer(...) first, or mcp__cydo__SwitchMode if you need a different mode before answering.";
		}

		auto wait = describeWait(tid);
		if (wait.batches.length || wait.questions.length)
		{
			string message = toolName ~ " cannot continue while the following are outstanding:\n";
			foreach (batch; wait.batches)
				foreach (child; batch.running)
					message ~= format!"- subtask, tid=%d\n"(child);
			foreach (question; wait.questions)
				message ~= format!"- unanswered question, qid=%d\n"(question.qid);
			return message ~ "End your turn to wait for them first. Do not call " ~ toolName ~ " before these are addressed.";
		}

		return null;
	}

	private string waitUntilOutstandingWorkRefusal(int tid)
	{
		if (auto refusal = outstandingWorkRefusal(tid, "WaitUntil"))
			return refusal;
		return hasOutstandingWork(tid)
			? "WaitUntil cannot continue while workflow results or mailbox messages are outstanding. End your turn to receive them first."
			: null;
	}

	Promise!McpResult handleWaitUntil(string callerTid, string description, string command,
		int interval, int timeout, bool blocking, ToolCallCancellation cancellation)
	{
		return handleWaitUntil(callerTid, description, command, interval, timeout, blocking,
			cancellation, currentPlatform);
	}

	package(cydo) Promise!McpResult handleWaitUntil(string callerTid, string description, string command,
		int interval, int timeout, bool blocking, ToolCallCancellation cancellation, Platform platform)
	{
		import std.algorithm : canFind;
		import std.conv : to;

		int tid;
		try
			requireFeature(Feature.terminal, "WaitUntil", platform);
		catch (Exception e)
			return resolve(McpResult(e.msg, true));
		try
			tid = to!int(callerTid);
		catch (Exception)
			return resolve(McpResult("Invalid caller task ID", true));
		auto task = host_.getTask(tid);
		if (task is null)
			return resolve(McpResult("Task not found", true));
		auto project = task.projectPath;
		if (!waitUntilAllowed(host_.taskTypesForProject(project), host_.entryPointsForProject(project),
			host_.singletonsForProject(project), task.taskType))
			return resolve(McpResult("WaitUntil is not allowed for this task type", true));
		if (description.strip.length == 0 || command.strip.length == 0
			|| description.canFind('\0') || command.canFind('\0'))
			return resolve(McpResult("WaitUntil requires a non-blank description and command without NUL bytes", true));
		if (interval < 0 || timeout < 0)
			return resolve(McpResult("WaitUntil interval and timeout must be non-negative", true));
		if (auto refusal = waitUntilOutstandingWorkRefusal(tid))
			return resolve(McpResult(refusal, true));

		auto waits = host_.conditionWaits();
		auto spec = waits.clampSpec(description, command, interval, timeout, blocking);
		const submissions = task.acceptedSubmissionCount;
		const incarnation = task.sessionIncarnation;
		auto preflight = waits.preflight(tid, spec, cancellation);
		if (preflight is null)
			return resolve(McpResult("A condition check is already running for this task.", true));
		return preflight.then((ConditionCheck check) {
			auto current = host_.getTask(tid);
			if (current is null || current.treeKilled)
				return McpResult("Task was deleted or killed", true);
			if (check.outcome == ConditionCheckOutcome.unmet
				&& (current.acceptedSubmissionCount != submissions || current.turns.submissionPending))
				return McpResult("WaitUntil was not armed because a new message arrived.");
			if (current.pendingContinuation !is null)
				return McpResult(terminalToolRefusal, true);
			if (auto refusal = waitUntilOutstandingWorkRefusal(tid))
				return McpResult(refusal, true);
			final switch (check.outcome)
			{
			case ConditionCheckOutcome.met:
				return McpResult("Condition already met (exit 0):\n" ~ conditionCodeBlock(check.output));
			case ConditionCheckOutcome.error:
				return McpResult("WaitUntil check failed (" ~ conditionCheckExit(check)
					~ "). Fix the command and call WaitUntil again.\n" ~ check.output, true);
			case ConditionCheckOutcome.unmet:
				const raisedInterval = interval > 0 && interval < spec.intervalSeconds;
				auto message = format("Waiting until: %s. ", description);
				if (!spec.blocking)
					message ~= format("CyDo checks every %s seconds", spec.intervalSeconds);
				else
				{
					message ~= "CyDo keeps the command running";
					if (raisedInterval)
						message ~= format(" and restarts it after %s seconds if it exits 1 or fails",
							spec.intervalSeconds);
				}
				if (raisedInterval)
					message ~= format(" (raised from %s seconds; the minimum is %s seconds)", interval, spec.intervalSeconds);
				if (!spec.timeoutSeconds.isNull)
					message ~= format(", giving up after %s seconds", spec.timeoutSeconds.get);
				message ~= ". Yield your turn IMMEDIATELY: do not call any more tools or generate output. " ~
					"Your session will end and resume when the condition is met, the wait times out, or a message arrives.";
				if (cancellation.cancelled || current.sessionIncarnation != incarnation
					|| current.sessionEndPending || current.status == TaskStatus.completed || current.status == TaskStatus.failed)
					return McpResult("WaitUntil was not armed because its tool call ended.", true);
				auto result = raisedInterval
					? McpResult(message)
					: McpResult.structured(`{"status":"armed","message":` ~ toJson(message) ~ `}`);
				current.pendingContinuation = new PendingContinuation(
					PendingContinuation.Kind.waitUntil, null, null, message, spec, result.structuredContent);
				return result;
			}
		});
	}

	Promise!McpResult handleAskUserQuestion(string callerTid,
		AskQuestion[] questions)
	{
		import std.conv : to;

		int tid;
		try
			tid = to!int(callerTid);
		catch (Exception)
			return resolve(McpResult("Invalid calling task ID", true));

		auto td = host_.getTask(tid);
		if (td is null)
			return resolve(McpResult("Task not found", true));

		if (host_.taskTypesForProject(td.projectPath).byName(td.taskType) is null
			|| !isInteractiveTask(td))
		{
			return resolve(McpResult(
				"AskUserQuestion is only available for interactive tasks. "
				~ "This task type (" ~ td.taskType
				~ ") is not interactive.",
				true));
		}

		if (tid in pendingAskUserQuestions_)
		{
			return resolve(McpResult(
				"Another AskUserQuestion is already pending for this task",
				true));
		}

		import std.uuid : randomUUID;

		auto promise = new Promise!McpResult;
		auto toolUseId = "ask_" ~ randomUUID().toString();
		auto draft = AskUserQuestionDraft(new AskUserQuestionDraftAnswer[questions.length]);
		// The JSON writer distinguishes an empty string from a null D string.
		foreach (ref answer; draft.answers)
			answer.customText = "";
		pendingAskUserQuestions_[tid] = PendingAskUserQuestion(promise, questions, toolUseId, draft);
		host_.sendAskUserQuestionPrompt(tid, questions, toolUseId, draft);

		updatePromptAttention(tid, td);
		host_.touchTask(tid);
		host_.persistLastActive(tid, td.lastActive);

		return promise;
	}

	version (linux)
	Promise!McpResult handleBash(string callerTid, string command)
	{
		import std.conv : to;

		int tid;
		try
			tid = to!int(callerTid);
		catch (Exception)
			return resolve(McpResult("Invalid calling task ID", true));

		auto td = host_.getTask(tid);
		if (td is null)
			return resolve(McpResult("Task not found", true));

		import cydo.runtime.launch.invocation : SpawnInvocation, TaskSpawnOptions;

		enforce(td.launch !is null, "Task is missing its Bash launch");

		TerminalProcess terminal;
		try
		{
			requireFeature(Feature.bash, "Bash");
			requireFeature(Feature.terminal, "Bash");
			auto launch = td.launch;
			auto invocation = SpawnInvocation.forTask(launch, ["/bin/sh", "-c", command],
				TaskSpawnOptions(reportBwrapChild: false));
			terminal = new TerminalProcess(invocation, 1024 * 1024);
		}
		catch (Exception e)
			return resolve(McpResult("Failed to start command: " ~ e.msg, true));

		activeTerminals_ ~= terminal;

		auto promise = new Promise!McpResult;
		terminal.onExit = () {
			activeTerminals_.remove((TerminalProcess t) => t is terminal);
			auto failure = terminal.execFailure;
			if (!failure.isNull)
				promise.fulfill(McpResult("Failed to start command: " ~ failure.get.description, true));
			else
				promise.fulfill(McpResult(terminal.output(), terminal.exitCode() != 0));
		};
		return promise;
	}

	else version (Windows)
	Promise!McpResult handleBash(string callerTid, string command)
	{
		import cydo.foundation.platform.features : unsupportedFeatureReason;

		return resolve(McpResult("Failed to start command: "
			~ unsupportedFeatureReason(Feature.bash, "Bash"), true));
	}

	version (linux)
	private static string resolveCommandShell(string shell, scope string delegate() passwdShell)
	{
		import std.path : isAbsolute;
		import cydo.runtime.launch.sandbox : resolveExecutablePath;

		auto source = "SHELL";
		if (shell.length == 0)
		{
			shell = passwdShell();
			source = "the user's passwd login shell (SHELL is unset or empty)";
		}
		enforce(shell.length > 0, "No shell from " ~ source);
		enforce(isAbsolute(shell) && resolveExecutablePath(shell, null).length > 0,
			format("%s does not name an absolute executable file: %s", source, shell));
		return shell;
	}

	version (linux)
	private static string passwdLoginShell()
	{
		import core.sys.posix.pwd : getpwuid;
		import core.sys.posix.unistd : getuid;
		import std.string : fromStringz;

		auto user = getpwuid(getuid());
		return user is null ? null : user.pw_shell.fromStringz.idup;
	}

	version (linux)
	Promise!McpResult handleUnsandboxedCommand(string callerTid, string command,
		string description, string cwd, int timeout, ToolCallCancellation cancellation)
	{
		return handleUnsandboxedCommand(callerTid, command, description, cwd, timeout, cancellation,
			() => passwdLoginShell());
	}

	else version (Windows)
	Promise!McpResult handleUnsandboxedCommand(string callerTid, string command,
		string description, string cwd, int timeout, ToolCallCancellation cancellation)
	{
		import cydo.foundation.platform.features : unsupportedFeatureReason;

		return resolve(McpResult("UnsandboxedCommand: "
			~ unsupportedFeatureReason(Feature.unsandboxedCommand, "UnsandboxedCommand"), true));
	}

	version (linux)
	private Promise!McpResult handleUnsandboxedCommand(string callerTid, string command,
		string description, string cwd, int timeout, ToolCallCancellation cancellation,
		scope string delegate() passwdShell)
	{
		import core.time : seconds;
		import std.algorithm : canFind;
		import std.conv : to;
		import std.file : exists, isDir;
		import std.path : isAbsolute;
		import std.process : environment;

		int tid;
		TaskData* td;
		string shell;
		try
		{
			tid = to!int(callerTid);
			td = host_.getTask(tid);
			enforce(td !is null, "Task not found");
			requireFeature(Feature.unsandboxedCommand, "UnsandboxedCommand");
			requireFeature(Feature.terminal, "UnsandboxedCommand");
			enforce(td.unsandboxedCommandExecution != UnsandboxedCommandExecution.no,
				"UnsandboxedCommand is not available to this task");
			enforce(command.strip.length > 0 && !command.canFind('\0'),
				"command must be non-empty and contain no NUL bytes");
			enforce(description.strip.length > 0, "description must be non-empty");
			enforce(!cwd.canFind('\0') && isAbsolute(cwd) && exists(cwd) && isDir(cwd),
				"cwd must be an absolute path to an existing directory");
			enforce(timeout >= 1, "timeout must be at least one second");
			shell = resolveCommandShell(environment.get("SHELL"), passwdShell);
		}
		catch (Exception e)
			return resolve(McpResult("UnsandboxedCommand: " ~ e.msg, true));

		if (cancellation.cancelled)
			return resolve(McpResult(cancelled, true));

		PermissionSettings settings;
		try
			settings = host_.permissionSettings(td);
		catch (TaskAgentUnavailable e)
		{
			reportUnavailablePermission(td.tid, e.msg);
			return resolve(McpResult(e.msg, true));
		}
		auto id = format("unsandboxed_command_%s_%s", tid, ++nextUnsandboxedCommandPromptId_);
		static struct Input
		{
			string command;
			string description;
			string cwd;
			int timeout;
		}
		auto prompt = PermissionPrompt(id, "UnsandboxedCommand",
			OwnedJSONFragment(toJson(Input(command, description, cwd, timeout))),
			format("Runs outside the sandbox with CyDo's environment · %s", shell),
			"cydo", "mcp", allowForSession: false, denyReason: true);

		auto result = new Promise!McpResult;
		TerminalProcess terminal;
		TimerTask timer;
		bool settled;
		void finish(McpResult output)
		{
			settled = true;
			result.fulfill(output);
		}
		void killGroup(string reason)
		{
			terminal.forceKill();
			finish(McpResult(terminal.output() ~ format(
				"\n[UnsandboxedCommand: %s; process group killed]", reason), true));
		}

		cancellation.onCancel({
			if (settled)
				return;
			if (terminal is null)
			{
				withdraw(tid, id, cancelled);
				return;
			}
			timer.cancel();
			killGroup("cancelled by the agent");
		});
		void run()
		{
			try
			{
				import cydo.runtime.launch.invocation : SpawnInvocation;

				auto invocation = SpawnInvocation.forUnsandboxedCommand([shell, "-c", command], cwd);
				terminal = new TerminalProcess(invocation, 1024 * 1024, ownProcessGroup: true);
			}
			catch (Exception e)
			{
				finish(McpResult("UnsandboxedCommand: " ~ e.msg, true));
				return;
			}
			activeTerminals_ ~= terminal;
			terminal.onExit = () {
				activeTerminals_.remove((TerminalProcess t) => t is terminal);
				if (settled)
					return;
				timer.cancel();
				auto failure = terminal.execFailure;
				if (!failure.isNull)
					finish(McpResult("UnsandboxedCommand: " ~ failure.get.description, true));
				else
					finish(McpResult(terminal.output(),
						terminal.exitCode() != 0 || terminal.exitSignal() !is null));
			};
			timer = setTimeout(() => killGroup(format("timed out after %s s", timeout)),
				timeout.seconds);
		}

		final switch (td.unsandboxedCommandExecution)
		{
			case UnsandboxedCommandExecution.no:
				assert(false, "rejected above");
			case UnsandboxedCommandExecution.yes:
				run();
				break;
			case UnsandboxedCommandExecution.ask:
				promptUserForPermission(tid, prompt, settings.promptTimeout).then(
					(PermissionDecision decision) {
						if (cancellation.cancelled || !decision.allow)
						{
							finish(McpResult(cancellation.cancelled ? cancelled : decision.message, true));
							return;
						}
						run();
					}).except(&failFast).ignoreResult();
				break;
		}
		return result;
	}

	Promise!McpResult registerBatchAndAwait(string callerTidStr, ToolCallEnricher call,
		LaunchedTask[] launchedTasks, ToolCallCancellation cancellation)
	{
		import std.conv : to;

		assert(cancellation !is null, "Task batch registration needs its call cancellation token");

		int parentTid;
		try
			parentTid = to!int(callerTidStr);
		catch (Exception)
			return resolve(makeInternalBatchError(
				"invalid calling task ID for Task batch"));

		auto parent = requireTask(parentTid, "Registered parent must exist");
		if (parent.treeKilled)
			return resolve(McpResult("Task was killed", true));

		int[] childTids = new int[launchedTasks.length];
		foreach (i, ref launchedTask; launchedTasks)
			childTids[i] = launchedTask.childTid;

		BatchHandle handle;
		string batchError;
		if (!batchRegistry_.create(parentTid, childTids, handle, batchError))
			return resolve(makeInternalBatchError(batchError));

		claimedBatches_[handle.batchId] = true;

		foreach (ordinal, childTid; childTids)
		{
			auto child = requireTask(childTid, "Registered child must exist");
			assert(child.status != TaskStatus.pending, "Cannot register an unstarted child");
			host_.persistAddTaskDep(parentTid, childTid, handle.batchId, ordinal);
		}

		// Cancellation identifies an abandoned call even if a replacement turn is active.
		// The status guard covers a stop that arrives ahead of cancellation. If a
		// replacement starts before cancellation is processed, it can still look
		// like the originating turn here.
		if (!cancellation.cancelled && (parent.status == TaskStatus.active || parent.status == TaskStatus.pending))
			host_.transitionTaskFrom(parentTid,
				[TaskStatus.pending, TaskStatus.active], TaskStatus.waiting,
				TaskNotificationChange.preserve);

		foreach (childTid; childTids)
		{
			auto child = requireTask(childTid, "Registered child must exist");
			if (child.status == TaskStatus.completed || child.status == TaskStatus.failed)
				recordChildTerminal(childTid);
		}

		if (cancellation.cancelled)
		{
			releaseBatchClaim(parentTid, handle.batchId);
			return resolve(McpResult(cancelled, true));
		}

		return awaitEvent(parentTid, call, batchId: handle.batchId, cancellation: cancellation);
	}

	private static string workspaceLabel(const TaskData* task)
	{
		if (task.workspace.length > 0)
			return task.workspace;
		if (task.projectPath.length > 0)
			return task.projectPath;
		return "(none)";
	}

	Promise!McpResult handleAsk(string callerTidStr, ToolCallEnricher call, string message,
		int targetTid, ToolCallCancellation cancellation)
	{
		return ask(callerTidStr, call, message, targetTid, targetTid == -1, cancellation, "Ask");
	}

	private Promise!McpResult ask(string callerTidStr, ToolCallEnricher call, string message,
		int targetTid, bool announceTarget, ToolCallCancellation cancellation, string tool,
		bool checkBackground = true)
	{
		import std.conv : to;
		int askerTid;
		try askerTid = to!int(callerTidStr);
		catch (Exception) return resolve(McpResult("Invalid calling task ID", true));
		return host_.afterWorkspacesSettled(() {
			if (cancellation.cancelled)
				return resolve(McpResult(cancelled, true));
			auto asker = host_.getTask(askerTid);
			if (asker is null) return resolve(McpResult("Task not found", true));
			if (asker.treeKilled)
				return resolve(McpResult("Task was killed", true));
			bool explicitTarget = targetTid != -1;
			if (!explicitTarget)
			{
				if (asker.parentTid <= 0)
					return resolve(McpResult("No parent task — tid is required", true));
				targetTid = asker.parentTid;
			}
			auto answerer = host_.getTask(targetTid);
			if (answerer is null)
				return resolve(McpResult("Target task not found: " ~ to!string(targetTid), true));
			if (targetTid == askerTid)
				return resolve(McpResult("Ask target must be a different task", true));
			if (answerer.treeKilled)
				return resolve(McpResult("Target task was killed", true));
			if (!host_.canReceiveAsk(targetTid))
			{
				auto reason = answerer.status == TaskStatus.importable
					? "Cannot Ask importable task " ~ to!string(targetTid) ~ "; import or resume it first"
					: "Task " ~ to!string(targetTid) ~ " cannot receive questions";
				return resolve(McpResult(reason, true));
			}
			if (!answerer.firstSubmissionAccepted)
				return resolve(McpResult("Task " ~ to!string(targetTid)
					~ " has not started yet; it cannot receive questions until its first message is accepted", true));
			if (!host_.placementsShareWorkspace(asker.workspace, asker.projectPath, answerer.workspace, answerer.projectPath))
				return resolve(McpResult("Ask target must be in the same workspace (caller="
					~ workspaceLabel(asker) ~ ", target="
					~ workspaceLabel(answerer) ~ ")", true));
			if (answerer.parentTid == askerTid)
			{
				int pendingQid = presentedQuestionFor(askerTid, targetTid);
				if (pendingQid > 0)
					return resolve(McpResult(
						"Sub-task has a pending question (qid=" ~ to!string(pendingQid)
						~ "). Use Answer(qid, message) instead.", true));
			}
			if (checkBackground)
			{
				auto running = backgroundBlocksRelease(askerTid);
				if (running.length)
					return resolve(McpResult(renderBackgroundReleaseRefusal(askerTid, tool, running), true));
			}
			auto qid = host_.persistInsertQuestion(askerTid, targetTid, message);
			storeQuestion(QuestionRecord(qid, askerTid, targetTid, message));
			mailbox(targetTid).push(MailboxEvent(MailboxEvent.Kind.question, 0, qid));
			releaseCarriersOwingReplies();
			pump(targetTid);
			if (asker.status != TaskStatus.waiting)
				host_.transitionTaskFrom(askerTid,
					[TaskStatus.active, TaskStatus.alive], TaskStatus.waiting,
					TaskNotificationChange.preserve);
			host_.broadcastFocusHint(askerTid, targetTid);
			call.enrich(CydoItemEnrichedEvent(target_tid: announceTarget ? targetTid : 0, qid: qid));
			return awaitEvent(askerTid, call, qid: qid, cancellation: cancellation);
		});
	}

	Promise!McpResult handleAnswer(string callerTidStr, ToolCallEnricher call, int qid,
		string message, ToolCallCancellation cancellation = null)
	{
		import std.conv : to;

		if (cancellation !is null && cancellation.cancelled)
			return resolve(McpResult(cancelled, true));
		int answererTid;
		try answererTid = to!int(callerTidStr);
		catch (Exception) return resolve(McpResult("Invalid calling task ID", true));
		auto answerer = host_.getTask(answererTid);
		if (answerer is null) return resolve(McpResult("Task not found", true));
		auto q = qid in questions_;
		auto unknown = McpResult("Unknown question ID: " ~ to!string(qid), true);
		if (q is null || q.answererTid != answererTid)
			return resolve(unknown);
		final switch (q.state)
		{
		case QuestionState.open:
			if (hasEvent(answererTid, MailboxEvent.Kind.question, qid))
				return resolve(unknown);
			break;
		case QuestionState.answered:
		case QuestionState.failed:
			return resolve(unknown);
		case QuestionState.cancelled:
			return resolve(McpResult(format!"Question %s was cancelled: the asking task has ended"(qid), true));
		}
		auto running = backgroundBlocksRelease(answererTid);
		if (running.length)
			return resolve(McpResult(renderBackgroundReleaseRefusal(answererTid, "Answer", running), true));
		host_.persistAnswerQuestion(qid, message);
		auto answered = *q;
		answered.state = QuestionState.answered;
		answered.answer = message;
		storeQuestion(answered);
		mailbox(q.askerTid).push(MailboxEvent(MailboxEvent.Kind.answer, 0, qid));
		pump(q.askerTid);
		host_.broadcastFocusHint(answererTid, q.askerTid);
		call.enrich(CydoItemEnrichedEvent(target_tid: q.askerTid));
		if (canAnswerWait(answererTid, call))
		{
			if (answerer.status != TaskStatus.waiting)
				host_.transitionTaskFrom(answererTid,
					[TaskStatus.active, TaskStatus.alive], TaskStatus.waiting,
					TaskNotificationChange.preserve);
			return awaitEvent(answererTid, call, answeredQid: qid, cancellation: cancellation);
		}
		return resolve(deliveredAnswer(q.askerTid, qid));
	}

	Promise!McpResult handleRequest(string callerTidStr, ToolCallEnricher call, string target, string message,
		ToolCallCancellation cancellation)
	{
		import std.algorithm : map;
		import std.array : join;
		import std.conv : to;

		int callerTid;
		try
			callerTid = to!int(callerTidStr);
		catch (Exception)
			return resolve(McpResult("Invalid calling task ID", true));
		auto callerTd = host_.getTask(callerTid);
		if (callerTd is null)
			return resolve(McpResult("Task not found", true));

		auto projectPath = callerTd.projectPath;
		auto existing = host_.findExistingSingleton(callerTid, target);
		if (existing == 0)
			if (auto refusal = host_.taskCreationRefusal(callerTd.workspace, projectPath))
				return resolve(McpResult(refusal, true));
		auto offered = singletonsOfferedTo(host_.taskTypesForProject(projectPath),
			host_.entryPointsForProject(projectPath), host_.singletonsForProject(projectPath),
			callerTd.taskType);
		if (offered.byName(target) is null)
		{
			auto valid = offered.map!(s => s.name).join(", ");
			return resolve(McpResult("Singleton '" ~ target
				~ "' is unavailable. Valid targets: " ~ (valid.length ? valid : "(none)"), true));
		}

		auto vars = [
			"message": message,
			"singleton": target,
			"directory": host_.workDirectory(callerTd),
		];
		string request;
		try
			request = host_.readPromptFile("prompts/singleton_request.md", projectPath, vars);
		catch (Exception e)
			return resolve(McpResult(e.msg, true));
		bool checkBackground = true;
		return host_.singletonForTask(callerTid, target, () {
			checkBackground = false;
			auto running = backgroundBlocksRelease(callerTid);
			return running.length
				? new Exception(renderBackgroundReleaseRefusal(callerTid, "Request", running)) : null;
		}).then(
			(int targetTid) {
				if (cancellation.cancelled)
					return resolve(McpResult(cancelled, true));
				return ask(callerTidStr, call, request, targetTid, true, cancellation, "Request", checkBackground);
			},
			(Exception e) => resolve(McpResult(e.msg, true)));
	}

	Promise!McpResult handleCreateUserTask(string callerTidStr, string prompt, string title,
		string entryPoint, string project, bool start, ToolCallCancellation cancellation)
	{
		import std.algorithm : canFind, filter, map;
		import std.array : array, join;
		import std.conv : to;
		import std.path : isAbsolute;

		int callerTid;
		try
			callerTid = to!int(callerTidStr);
		catch (Exception)
			return resolve(McpResult("Invalid calling task ID", true));
		auto caller = host_.getTask(callerTid);
		if (caller is null)
			return resolve(McpResult("Task not found", true));

		Promise!McpResult create(TaskData* task, string projectPath, string workspace)
		{
			if (trimEcmaScript(prompt).length == 0)
				return resolve(McpResult("prompt must not be empty", true));

			auto offered = creatableEntryPointsOf(host_.taskTypesForProject(task.projectPath),
				host_.entryPointsForProject(task.projectPath), task.taskType);
			auto available = offered.map!(entry => entry.edge.name);
			auto name = entryPoint;
			if (!name.length)
			{
				auto defaults = offered.filter!(entry => entry.edge.default_).map!(entry => entry.edge.name).array;
				if (defaults.length == 0)
					return resolve(McpResult("entry_point is required: this task has no default entry point. Available: "
						~ (offered.length ? available.join(", ") : "(none)"), true));
				if (defaults.length > 1)
					return resolve(McpResult("entry_point is required: this task has multiple default entry points: "
						~ defaults.join(", ") ~ ". Available: " ~ available.join(", "), true));
				name = defaults[0];
			}
			else if (!available.canFind(name))
				return resolve(McpResult("Entry point '" ~ name
					~ "' is not available to this task. Available: "
					~ (offered.length ? available.join(", ") : "(none)"), true));

			auto target = host_.entryPointsForProject(projectPath).byName(name);
			if (target is null || target.system)
				return resolve(McpResult("Entry point '" ~ name ~ "' does not exist in project " ~ projectPath, true));
			if (start && workspace != task.workspace)
				return resolve(McpResult("Cannot start a task in workspace '" ~ workspace
					~ "': tasks can be started only in your own workspace ('" ~ task.workspace
					~ "'). Create it as a draft instead (omit `start`).", true));

			string attributedPrompt;
			try
				attributedPrompt = host_.readPromptFile("prompts/created_by_task.md", projectPath, [
					"prompt": prompt,
					"creator_tid": callerTid.to!string,
				]);
			catch (Exception e)
				return resolve(McpResult(e.msg, true));
			int tid;
			try
				tid = host_.createUserTask(UserTaskSpec(workspace, projectPath, name, title,
					start ? "" : attributedPrompt, callerTid));
			catch (Exception e)
				return resolve(structuredTaskError(e.msg));
			if (!start)
				return resolve(McpResult.structured(toJson(CreatedTaskResult(tid, workspace,
					projectPath, name, "draft"))));
			return host_.startUserTask(tid, attributedPrompt).then((SubmissionOutcome outcome) {
				if (outcome.rejection !is null)
					return McpResult(format!"Task %d was created but could not start: %s"(
						tid, outcome.rejection.msg), true);
				return McpResult.structured(toJson(CreatedTaskResult(tid, workspace, projectPath, name, "started")));
			});
		}

		if (project.length == 0)
		{
			if (auto refusal = host_.taskCreationRefusal(caller.workspace, caller.projectPath))
				return resolve(McpResult(refusal, true));
			return create(caller, caller.projectPath, caller.workspace);
		}

		if (!project.isAbsolute)
			return resolve(McpResult("project must be an absolute path: " ~ project, true));
		string projectPath;
		try
			projectPath = canonicalProjectPath(project);
		catch (Exception)
			return resolve(McpResult("Project path must be an existing directory: " ~ project, true));

		if (cancellation.cancelled)
			return resolve(McpResult(cancelled, true));
		return host_.admitProjects([projectPath]).then(() {
			return host_.afterWorkspacesSettled(() {
				if (cancellation.cancelled)
					return resolve(McpResult(cancelled, true));
				auto currentCaller = host_.getTask(callerTid);
				if (currentCaller is null)
					return resolve(McpResult("Task not found", true));
				auto workspace = currentCaller.workspace;
				auto names = host_.workspacesWithProject(projectPath);
				if (names.length == 0)
				{
					if (auto refusal = host_.unresolvedProjectRefusal(projectPath))
						return resolve(McpResult(refusal, true));
					return resolve(McpResult(projectPath ~ " is not a known CyDo project. "
						~ "Pass a project's main checkout path, or omit `project` for your current project", true));
				}
				if (names.canFind(workspace))
				{
					if (auto refusal = host_.taskCreationRefusal(workspace, projectPath))
						return resolve(McpResult(refusal, true));
				}
				else
				{
					string firstRefusal;
					string[] eligible;
					foreach (candidate; names)
					{
						if (auto refusal = host_.taskCreationRefusal(candidate, projectPath))
						{
							if (firstRefusal is null)
								firstRefusal = refusal;
						}
						else
							eligible ~= candidate;
					}
					if (eligible.length == 0)
						return resolve(McpResult(firstRefusal, true));
					if (eligible.length > 1)
						return resolve(McpResult(projectPath ~ " belongs to several workspaces ("
							~ eligible.join(", ") ~ "), none of them yours", true));
					workspace = eligible[0];
				}
				return create(currentCaller, projectPath, workspace);
			});
		}, (Exception e) => resolve(McpResult(e.msg, true)));
	}

	/// Decide a tool call the agent of `tid` asks about after the policy's
	/// first ruling (`decidePreToolUse`): by asking the user, or, for a call
	/// the agent's safety checks flag, by the policy again (as dangerous).
	/// Fulfils with the decision payload (`{"behavior":"allow",…}` /
	/// `{"behavior":"deny",…}`).
	Promise!string decideToolPermission(int tid, PermissionPrompt prompt,
		PermissionEscalation escalation)
	{
		auto td = requireTask(tid, "Tool permission request for a missing task");
		auto policy = policyTask(td);
		PermissionSettings settings;
		try
			settings = host_.permissionSettings(policy);
		catch (TaskAgentUnavailable e)
		{
			reportUnavailablePermission(td.tid, e.msg);
			return resolve(makePermissionDenyJson(e.msg));
		}
		auto askUser()
		{
			return promptUserForPermission(tid, prompt, settings.promptTimeout)
				.then((PermissionDecision decision) => decision.allow
					? makePermissionAllowJson(prompt.input.json, decision.forSession)
					: makePermissionDenyJson(decision.message));
		}
		final switch (escalation)
		{
			case PermissionEscalation.policyAsk:
				// Under `ask`, the host command asks for approval with its own
				// prompt; asking here too would ask twice. Under `yes` it does
				// not, so the policy's prompt is the only one and stays.
				const hostPrompt = prompt.toolServer.length || prompt.toolSource.length
					? prompt.toolName == "UnsandboxedCommand" && prompt.toolServer == "cydo" && prompt.toolSource == "mcp"
					: prompt.toolName == "mcp__cydo__UnsandboxedCommand";
				if (hostPrompt
					&& policy.unsandboxedCommandExecution == UnsandboxedCommandExecution.ask)
					return resolve(makePermissionAllowJson(prompt.input.json));
				return askUser();
			case PermissionEscalation.classifier:
				return askUser();
			case PermissionEscalation.safetyCheck:
				break;
		}
		auto ruling = rulePolicy(td, prompt.toolName, JSONFragment(prompt.input.json), true);
		final switch (ruling.decision)
		{
			case ToolCallDecision.deny:
				return resolve(makePermissionDenyJson(host_.readPromptFile(
					"prompts/dangerous_call_denied.md", policy.projectPath, [
						"denial": ruling.denyReason,
						"reason": prompt.reason,
					])));
			case ToolCallDecision.allow:
				return resolve(makePermissionAllowJson(prompt.input.json));
			case ToolCallDecision.ask:
			// The classifier has had its say already.
			case ToolCallDecision.classifier:
				return askUser();
		}
	}

	/// The workspace policy's ruling on a tool call of `tid`, which stands
	/// before the agent's own permission checks (and its auto mode
	/// classifier) run.
	ToolCallRuling decidePreToolUse(int tid, string toolName, JSONFragment input, bool dangerous = false)
	{
		auto td = requireTask(tid, "Tool call decision for a missing task");
		return rulePolicy(td, toolName, input, dangerous);
	}

	private void reportUnavailablePermission(int tid, string reason)
	{
		warningf("Task %d: Permission denied: %s", tid, reason);
		host_.appendTaskDiagnostic(tid, "Permission denied", reason);
	}

	private ToolCallRuling rulePolicy(TaskData* td, string toolName,
		JSONFragment input, bool dangerous)
	{
		auto policy = policyTask(td);
		PermissionSettings settings;
		try
			settings = host_.permissionSettings(policy);
		catch (TaskAgentUnavailable e)
		{
			reportUnavailablePermission(td.tid, e.msg);
			return ToolCallRuling(ToolCallDecision.deny, e.msg);
		}
		final switch (evaluatePermissionPolicy(settings.policy, settings.autoMode,
			toolName, input.json, dangerous, isInteractiveTask(td)))
		{
			case "allow":
				return ToolCallRuling(ToolCallDecision.allow);
			case "deny":
				return ToolCallRuling(ToolCallDecision.deny, "Permission denied by policy");
			case "ask":
				return ToolCallRuling(ToolCallDecision.ask);
			case "auto":
				if (!settings.autoMode)
					return ToolCallRuling(ToolCallDecision.deny,
						"Permission denied: the policy leaves this call to auto mode, which is not enabled for this workspace");
				return ToolCallRuling(ToolCallDecision.classifier);
		}
	}

	private const(TaskData)* policyTask(const(TaskData)* td)
	{
		return td.resource.isVirtual ? host_.getTask(ownerTid(*td, host_.getTask)) : td;
	}

	/// Whether `td` is of an interactive task type, one a person works in.
	private bool isInteractiveTask(const TaskData* td)
	{
		auto policy = policyTask(td);
		return host_.taskTypesForProject(policy.projectPath).isInteractive(
			host_.entryPointsForProject(policy.projectPath), policy.taskType);
	}

	bool permissionPromptQueued(int tid, string toolUseId)
	{
		auto queue = tid in permissionPromptQueues_;
		return queue && (*queue)[].any!(entry => entry.prompt.toolUseId == toolUseId);
	}

	/// The agent no longer awaits the decision for `toolUseId` (e.g. its turn
	/// was interrupted): take the prompt down.
	void withdrawToolPermissionPrompt(int tid, string toolUseId)
	{
		withdraw(tid, toolUseId, "Permission request withdrawn by the agent");
	}

	private void withdraw(int tid, string toolUseId, string message)
	{
		auto queue = tid in permissionPromptQueues_;
		if (queue is null)
			return;

		foreach (index, entry; (*queue)[])
		{
			if (entry.prompt.toolUseId != toolUseId)
				continue;

			auto decision = PermissionDecision(false, message);
			if (index == 0)
				settleHead(tid, decision);
			else
			{
				queue.remove(index);
				entry.promise.fulfill(decision);
			}
			return;
		}
	}

	void onToolCallDelivered(string callerTidStr, McpResult result)
	{
		if (result.settleDelivery !is null)
			result.settleDelivery(true);

		import std.conv : to;

		int tid;
		try
			tid = to!int(callerTidStr);
		catch (Exception)
			return;

		auto td = host_.getTask(tid);
		if (td is null)
			return;

		if (!td.treeKilled && !td.sessionKilled && td.turns.turnOpen && td.status == TaskStatus.waiting)
			host_.transitionTask(tid, TaskStatus.waiting, TaskStatus.active,
				TaskNotificationChange.preserve);
	}

	void onMcpDeliveryFailed(string callerTidStr, McpResult result)
	{
		if (result.settleDelivery !is null)
			result.settleDelivery(false);

		import std.conv : to;

		int tid;
		try
			tid = to!int(callerTidStr);
		catch (Exception)
			return;

		pump(tid);
	}

	private static void enforceAnswerShape(ref const AskQuestion question,
		const(string)[] labels, bool hasOther)
	{
		import std.algorithm : any, canFind;

		foreach (i, label; labels)
		{
			enforce(question.options.any!(option => option.label == label),
				"AskUserQuestion answer contains an unknown option");
			enforce(!labels[0 .. i].canFind(label),
				"AskUserQuestion answer contains a duplicate option");
		}
		enforce(question.multiSelect || labels.length + hasOther <= 1,
			"AskUserQuestion single-select answer has multiple answers");
	}

	Nullable!AskUserQuestionDraft replaceAskUserDraft(int tid, string toolUseId,
		AskUserQuestionDraft draft)
	{
		auto pending = tid in pendingAskUserQuestions_;
		if (pending is null || pending.toolUseId != toolUseId)
		{
			warningf("Ignoring stale AskUserQuestion draft for task %s: %s", tid, toolUseId);
			return typeof(return).init;
		}

		enforce(draft.answers.length == pending.questions.length,
			"AskUserQuestion draft count must match question count");
		foreach (i, ref answer; draft.answers)
			enforceAnswerShape(pending.questions[i], answer.selectedOptions, answer.other);

		auto oldDraft = pending.draft;
		pending.draft = draft;
		return typeof(return)(oldDraft);
	}

	/// Returns null when the answer settles the open prompt, otherwise why it was not applied.
	string handleAskUserResponse(WsMessage json)
	{
		import std.json : JSONOptions, JSONType, parseJSON;
		import std.string : stripRight;

		enforce(json.tool_use_id.length > 0, "AskUserQuestion response requires a tool_use_id");

		auto tid = json.tid;
		auto td = host_.getTask(tid);
		if (tid < 0 || td is null)
			return "Task does not exist";

		auto pending = tid in pendingAskUserQuestions_;
		if (pending is null || json.tool_use_id != pending.toolUseId)
			return "Question is no longer active";

		auto content = jsonParse!string(json.content.json);
		// Retain duplicate members so the field counts reject them.
		auto raw = parseJSON(content,
			JSONOptions.strictParsing | JSONOptions.preserveObjectOrder);
		auto fields = raw.orderedObject;
		auto members = raw.objectNoRef;
		auto answers = "answers" in members;
		auto errorField = "error" in members;
		auto comment = "comment" in members;
		enforce((errorField !is null && fields.length == 1) ||
			(answers !is null && fields.length == 1 + (comment !is null)),
			"AskUserQuestion response requires error alone or answers with optional comment");
		McpResult result;
		if (errorField !is null)
		{
			auto payload = jsonParse!AskUserQuestionResponse(content);
			enforce(errorField.type == JSONType.string && payload.error.length > 0,
				"AskUserQuestion response error must be a non-empty string");
			result = McpResult(payload.error, true);
		}
		else
		{
			auto payload = jsonParse!AskUserQuestionSubmission(content);
			auto submitted = answers.array;
			enforce(submitted.length == pending.questions.length,
				"AskUserQuestion response count must match question count");

			AskUserQuestionAnswers value;
			if (comment !is null)
			{
				enforce(comment.type == JSONType.string && payload.comment.length > 0,
					"AskUserQuestion response comment must be non-empty when present");
				value.comment = payload.comment;
			}
			value.answers.length = submitted.length;
			foreach (i, ref answer; submitted)
			{
				auto question = &pending.questions[i];
				auto parsed = &payload.answers[i];
				auto answerFields = answer.objectNoRef;
				auto options = "selectedOptions" in answerFields;
				auto custom = "customText" in answerFields;
				enforce(options !is null && answer.orderedObject.length == 1 + (custom !is null),
					"AskUserQuestion answer requires selectedOptions and allows customText");
				enforce(options.type == JSONType.array, "AskUserQuestion selectedOptions must be an array");
				foreach (option; options.array)
					enforce(option.type == JSONType.string, "AskUserQuestion selectedOptions must contain only strings");
				if (custom !is null)
					enforce(custom.type == JSONType.string && parsed.customText.length > 0,
						"AskUserQuestion response customText must be non-empty when present");
				enforceAnswerShape(*question, parsed.selectedOptions, parsed.customText.length != 0);

				value.answers[i] = AskUserQuestionAnswer(question.question,
					parsed.selectedOptions, parsed.customText);
			}
			auto systemGuidance = host_.readPromptFile("prompts/ask_user_question_answered.md",
				td.projectPath, null).stripRight;
			// JSONOptional omits the null initializer by identity.
			value.systemGuidance = systemGuidance.length ? systemGuidance : null;
			result = McpResult.structured(toJson(value));
		}

		auto promise = pending.promise;
		pendingAskUserQuestions_.remove(tid);
		updatePromptAttention(tid, td);

		promise.fulfill(result);
		host_.clearAskUserQuestionPrompt(tid);
		return null;
	}

	Nullable!OwnedJSONFragment replaceAgentDialogDraft(int tid, string dialogId,
		JSONFragment draft)
	{
		auto oldDraft = agentDialogs_ is null ? Nullable!OwnedJSONFragment.init
			: agentDialogs_.replaceDraft(tid, dialogId, draft);
		if (oldDraft.isNull)
			warningf("Ignoring stale agent dialog draft for task %s: %s", tid, dialogId);
		else if (agentDialogs_.stopCountdown(tid, dialogId))
			host_.sendAgentDialog(agentDialogs_.head(tid));
		return oldDraft;
	}

	Nullable!PermissionPromptDraft replacePermissionDraft(int tid, string toolUseId,
		PermissionPromptDraft draft)
	{
		auto queue = tid in permissionPromptQueues_;
		if (queue is null || (*queue)[0].prompt.toolUseId != toolUseId)
		{
			warningf("Ignoring stale permission draft for task %s, tool use %s", tid, toolUseId);
			return typeof(return).init;
		}

		auto head = &(*queue)[0];
		auto oldDraft = head.draft;
		head.draft = draft;
		if (draft.reason.length > 0)
			stopPermissionPromptTimer(tid, *head);
		return typeof(return)(oldDraft);
	}

	void handlePermissionPromptTimeoutCancel(WsMessage json)
	{
		enforce(json.tool_use_id.length > 0, "Permission timeout cancellation requires tool_use_id");
		auto tid = json.tid;
		auto queue = tid in permissionPromptQueues_;
		if (queue is null || (*queue)[0].prompt.toolUseId != json.tool_use_id)
		{
			warningf("Ignoring stale permission timeout cancellation for task %s, tool use %s",
				tid, json.tool_use_id);
			return;
		}

		stopPermissionPromptTimer(tid, (*queue)[0]);
	}

	private void stopPermissionPromptTimer(int tid, ref QueuedPermissionPrompt head)
	{
		if (tid !in permissionPromptTimeouts_)
			return;

		cancelPermissionPromptTimeout(tid);
		head.deadline = SysTime.init;
		host_.notifyPermissionPromptTimeoutCancelled(tid, head.prompt.toolUseId);
	}

	/// Returns null when the answer settles the open prompt, otherwise why it was not applied.
	string handlePermissionPromptResponse(WsMessage json)
	{
		enforce(json.tool_use_id.length > 0, "Permission response requires tool_use_id");
		auto response = jsonParse!PermissionPromptResponse(jsonParse!string(json.content.json));
		auto tid = json.tid;
		auto queue = tid in permissionPromptQueues_;
		if (queue is null || (*queue)[0].prompt.toolUseId != json.tool_use_id)
			return "Permission prompt is no longer active";

		PermissionDecision decision;
		final switch (response.behavior)
		{
		case PermissionPromptBehavior.allow:
			decision = PermissionDecision(true);
			break;
		case PermissionPromptBehavior.deny:
			decision = PermissionDecision(false, response.message.length ? response.message : "User denied permission");
			break;
		case PermissionPromptBehavior.allow_for_session:
			decision = (*queue)[0].prompt.allowForSession
				? PermissionDecision(true, null, forSession: true)
				: PermissionDecision(false, "Invalid response");
			break;
		}

		settleHead(tid, decision);
		return null;
	}

	private void settleHead(int tid, PermissionDecision decision)
	{
		cancelPermissionPromptTimeout(tid);
		auto queue = tid in permissionPromptQueues_;
		auto promise = queue.front.promise;
		queue.popFront();
		if ((*queue).length > 0)
			showHead(tid);
		else
		{
			permissionPromptQueues_.remove(tid);
			clearSettledPermissionPrompt(tid,
				requireTask(tid, "Settled permission prompt for a missing task"));
		}

		promise.fulfill(decision);
	}

	private void clearSettledPermissionPrompt(int tid, TaskData* task)
	{
		if (task !is null)
		{
			updatePromptAttention(tid, task);
		}
		host_.clearPermissionPrompt(tid);

	}

	void dismissClientPromptAttention(int tid, TaskData* task)
	{
		if (auto ask = tid in pendingAskUserQuestions_)
			ask.dismissed = true;
		if (auto queue = tid in permissionPromptQueues_)
			foreach (ref prompt; *queue)
				prompt.dismissed = true;
		if (agentDialogs_ !is null)
			agentDialogs_.dismiss(tid);
		task.needsAttention = false;
		task.notificationBody = "";
		host_.persistNeedsAttention(tid, false);
	}

	/// Also starts the countdown of an agent dialog that became visible.
	/// Returns whether that re-sent the dialog head.
	private bool updatePromptAttention(int tid, TaskData* task)
	{
		auto permissions = tid in permissionPromptQueues_;
		auto question = tid in pendingAskUserQuestions_;
		auto dialog = agentDialogs_ !is null && agentDialogs_.pending(tid);
		task.hasPendingQuestion = permissions !is null || question !is null || dialog;
		bool permissionNotifying;
		if (permissions !is null)
			foreach (ref prompt; *permissions)
				permissionNotifying |= !prompt.dismissed;
		task.needsAttention = permissionNotifying || (question !is null && !question.dismissed)
			|| (dialog && agentDialogs_.notifying(tid));
		task.notificationBody = permissionNotifying ? "Permission requested"
			: task.needsAttention ? "Waiting for your answer" : "";
		host_.persistNeedsAttention(tid, task.needsAttention);

		// Permission prompts and questions are shown before agent dialogs.
		if (!dialog || permissions !is null || question !is null || !agentDialogs_.startCountdown(tid))
			return false;
		host_.sendAgentDialog(agentDialogs_.head(tid));
		return true;
	}

	void attachAgentDialogs(int tid, AgentDialogSession session)
	{
		if (agentDialogs_ is null)
			agentDialogs_ = new AgentDialogs((tid, id) => host_.getTask(tid).history.dialogSourceSeq(id));
		session.onDialogRequested = (AgentDialog dialog) {
			auto task = requireTask(tid, "Agent dialog requires a live task");
			Duration timeout;
			if (dialog.kind == AgentDialogKind.form || dialog.kind == AgentDialogKind.url)
			{
				try
					timeout = host_.permissionSettings(policyTask(task)).promptTimeout;
				catch (TaskAgentUnavailable e)
				{
					warningf("Task %d: MCP request cancelled: %s", tid, e.msg);
					host_.appendTaskDiagnostic(tid, "MCP request cancelled", e.msg);
					session.respondDialog(dialog.id, AgentDialogOutcome(AgentDialogResult.cancelled));
					return;
				}
			}
			const first = !agentDialogs_.pending(tid);
			agentDialogs_.add(tid, session, dialog, timeout);
			const headSent = updatePromptAttention(tid, task);
			host_.touchTask(tid);
			host_.persistLastActive(tid, task.lastActive);
			if (first && !headSent)
				host_.sendAgentDialog(agentDialogs_.head(tid));
		};
		session.onDialogSettled = (string id) {
			const wasHead = agentDialogs_.isHead(tid, id);
			if (!agentDialogs_.remove(tid, id))
				return;
			auto task = host_.getTask(tid);
			if (task is null)
				return;
			const headSent = updatePromptAttention(tid, task);
			if (wasHead && !headSent)
				host_.sendAgentDialog(agentDialogs_.head(tid));
		};
		session.onDialogRejected = (string id, string message) {
			if (agentDialogs_.reject(tid, id, message))
				host_.sendAgentDialog(agentDialogs_.head(tid));
		};
	}

	void handleAgentDialogRequest(WsRequestType type, string raw)
	{
		if (agentDialogs_ is null)
			return;
		if (type == WsRequestType.agent_dialog_response)
		{
			agentDialogs_.respond(jsonParse!AgentDialogResponseRequest(raw));
			return;
		}
		assert(type == WsRequestType.agent_dialog_cancel_timeout);
		auto request = jsonParse!AgentDialogCancelTimeoutRequest(raw);
		if (agentDialogs_.stopCountdown(request.tid, request.dialog_id))
			host_.sendAgentDialog(agentDialogs_.head(request.tid));
	}

	struct PendingClientPrompts
	{
		Nullable!AskUserQuestionPayload askUserQuestion;
		Nullable!PermissionPromptPayload permissionPrompt;
		Nullable!AgentDialogPayload agentDialog;
	}

	PendingClientPrompts pendingClientPrompts(int tid)
	{
		requireTask(tid, "Pending client prompts require live task");
		PendingClientPrompts prompts;

		if (auto pending = tid in pendingAskUserQuestions_)
			prompts.askUserQuestion = AskUserQuestionPayload(pending.toolUseId,
				pending.questions, pending.draft);

		if (auto queue = tid in permissionPromptQueues_)
		{
			auto head = (*queue)[0];
			prompts.permissionPrompt = permissionPromptPayload(
				PendingPermission(head.prompt, head.deadline, head.draft));
		}
		if (agentDialogs_ !is null && agentDialogs_.pending(tid))
			prompts.agentDialog = agentDialogs_.headPayload(tid);
		return prompts;
	}

	bool hasLiveBatchOwner(int tid)
	{
		BatchHandle handle;
		size_t slot;
		return batchRegistry_.findOwnerOfChild(tid, handle, slot);
	}

	int pendingBatchParent(int childTid)
	{
		return batchRegistry_.parentOfChild(childTid);
	}

	int[] pendingBatchChildren() const { return batchRegistry_.pendingChildren(); }

	bool hasBatchChild(int tid)
	{
		return batchRegistry_.hasChild(tid);
	}

	bool hasPendingChildQuestion(int tid)
	{
		int childTid;
		string question;
		int qid;
		return findPendingChildQuestion(tid, childTid, question, qid);
	}

	void failPresentedChildQuestions(int tid, string reason)
	{
		foreach (askerTid; failQuestionsForAnswerer(tid, reason, true))
			pump(askerTid);
	}

	bool withholdToolResult(string tidStr)
	{
		import std.conv : to;

		int parsedTid;
		try
			parsedTid = to!int(tidStr);
		catch (Exception)
			return false;

		auto tdp = host_.getTask(parsedTid);
		if (tdp is null)
			return false;
		if (tdp.treeKilled || tdp.sessionKilled)
			return true;
		if (tdp.pendingContinuation is null)
			return false;

		host_.taskSessionRunner().interruptTask(parsedTid);
		return true;
	}

	private struct McpDispatch
	{
		string tool, tid;
		OwnedJSONFragment args;
	}
	static assert(isOwnedJson!McpDispatch);

	version (unittest) private void delegate(OwnedJSONFragment) observeMcpDispatchArgsForTest;

	/// Dispatch an MCP tool call. Returns a promise that resolves when the
	/// tool completes — immediately for sync tools, later for async tools
	/// (e.g. Task, which awaits the child task's completion in a fiber).
	Promise!McpResult dispatchTool(string tool, string tid, string itemId, JSONFragment args,
		ToolCallCancellation cancellation)
	{
		import std.conv : to;

		// Reject tool calls after a terminal turn action — the agent must yield.
		int parsedTid;
		bool hasParsedTid = true;
		try
			parsedTid = to!int(tid);
		catch (Exception)
			hasParsedTid = false;

		auto task = hasParsedTid ? host_.getTask(parsedTid) : null;
		if (task !is null)
			if (auto error = terminalToolError(task))
				return resolve(McpResult(error, true));

		// Handlers reject an unparsable tid before attempting to enrich the call.
		auto call = hasParsedTid ? host_.liveToolCalls.register(parsedTid, itemId, cancellation,
			itemId.length == 0 && task !is null
				&& cast(UncorrelatedMcpAgent) host_.taskAgent(parsedTid).agent !is null) : null;
		if (call !is null && task !is null && !call.admitted
			&& (task.status == TaskStatus.completed || task.status == TaskStatus.failed))
		{
			host_.liveToolCalls.settle(call);
			return resolve(McpResult("Session ended", true));
		}
		if (call !is null && call.admitted)
		{
			assert(task !is null, "Admitted MCP call requires a live task");
			if (task.status == TaskStatus.sleeping)
				host_.taskSessionRunner().noteAgentActivity(parsedTid);
			// A pending submission already owns processing and supplies the
			// turn purpose on acceptance.
			if (task.turns.quiescent)
				task.observeTurn();
			host_.touchTask(parsedTid);
			host_.persistLastActive(parsedTid, task.lastActive);
			host_.activateRunningTurn(parsedTid);
		}
		// Dispatch runs asynchronously beyond the lifetime of the request body.
		auto dispatch = McpDispatch(tool, tid, ownJson(args));
		return async({
			scope (exit)
				if (call)
					host_.liveToolCalls.settle(call);
			version (unittest)
				if (observeMcpDispatchArgsForTest)
					observeMcpDispatchArgsForTest(dispatch.args);
			auto impl = new CydoToolsImpl(this, dispatch.tid, call, cancellation);
			auto dispatcher = mcpToolDispatcher!CydoTools(impl);
			return dispatcher.dispatch(dispatch.tool, JSONFragment(dispatch.args.json));
		});
	}

	void onTaskTurnCompletedAlive(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		if (!td.hasPendingQuestion && !host_.isSingletonTask(td))
		{
			td.needsAttention = true;
			host_.persistNeedsAttention(tid, true);
			if (td.resultText.length > 0)
				td.notificationBody = truncateTitle(td.resultText, 200);
			else if (td.turns.interrupted)
				td.notificationBody = "Turn interrupted";
			else if (td.turns.failed)
				td.notificationBody = "Turn failed";
			else
				td.notificationBody = "Awaiting input";
		}
		if (td.status != TaskStatus.alive)
			host_.transitionTaskFrom(tid, [TaskStatus.active, TaskStatus.waiting, TaskStatus.completed,
				TaskStatus.failed], TaskStatus.alive,
				TaskNotificationChange.preserve);
	}

	/// Ask an agent that ended its turn with background work running whether
	/// it is waiting for that work or forgot about it.
	void sendBackgroundWorkReminder(int tid, AgentSession target, const(BackgroundWork)[] running)
	{
		import std.algorithm : map;
		import std.array : join;

		auto task = requireTask(tid, "Background reminder requires a live task");
		auto text = host_.readPromptFile("prompts/background_work_reminder.md", task.projectPath, [
			"shares_worktree": sharesWorktreeWithWriter(task) && taskWritesWorktree(task) ? "yes" : "",
			"background_work": running
				.map!(work => "- " ~ work.description ~ " (task ID: " ~ work.id ~ ")")
				.join("\n"),
		]);
		auto runner = host_.taskSessionRunner();
		auto claim = runner.claimTurn(tid, TurnPurpose.aside);
		host_.sendKnownSystemMessage(tid, target, claim, KnownSystemMessageKind.backgroundWorkReminder, text)
			.then((SubmissionOutcome outcome) {
				scope(success) runner.settleClaim(tid, claim, outcome);
				auto e = outcome.rejection;
				if (e is null || outcome.cancelled)
					return;
				// The session is gone, and with it the work and the question.
				warningf("Could not send background work reminder to tid=%d: %s", tid, e.msg);
			}).except(&failFast).ignoreResult();
	}

	void markYieldGateNagged(int tid, string gate)
	{
		auto task = requireTask(tid, "Yield-gate nag requires a live task");
		auto nagged = task.naggedYieldGates;
		nagged.mark(gate);
		host_.persistYieldGatesNagged(tid, nagged);
		task.naggedYieldGates = nagged;
	}

	void requestYieldGateRetry(int tid, GateFinding finding)
	{
		auto task = host_.getTask(tid);
		if (task is null)
			return;
		auto owner = task.turns.endRequested ? host_.sessionForTask(tid) : null;
		auto runner = host_.taskSessionRunner();
		auto claim = runner.claimTurn(tid, TurnPurpose.gate, owner !is null);
		submitThroughWake((int wakeTid, TaskWakeWrite write) =>
			runner.wakeSession(wakeTid, write, owner: owner),
			tid, (AgentSession target) {
			return sendGateMessage(tid, target, claim, finding.message.kind,
				finding.message.template_, finding.message.vars);
		}).then((SubmissionOutcome outcome) {
			scope(success)
				if (owner is null || host_.sessionForTask(tid) is owner)
					runner.settleClaim(tid, claim, outcome);
			auto e = outcome.rejection;
			bool canCloseOwner = owner !is null && !host_.shuttingDown() && runner.canWrite(tid, owner);
			scope(success)
				if (canCloseOwner && e !is null)
					runner.endTask(tid);
			if (e is null || outcome.cancelled || (owner !is null
				&& (!canCloseOwner || !isSubmissionDeliveryFailure(e))))
				return;
			auto failed = enforce(host_.getTask(tid), "Gate retry task disappeared during submission");
			if (failed.status == TaskStatus.failed)
				return;
			assert(failed.status == TaskStatus.active || failed.status == TaskStatus.alive
				|| failed.status == TaskStatus.waiting);
			assert((failed.turns.yielded && hasLiveBatchOwner(tid))
				|| owner !is null);
			runner.settleFailedOutcome(tid, e.msg, finding.failureDiagnostic);
			host_.appendTaskDiagnostic(tid, finding.failureDiagnostic, failed.failureText);
		}).except(&failFast).ignoreResult();
	}

	Promise!SubmissionOutcome requestDiskCleanup(int tid, string[string] delegate() buildVars)
	{
		auto runner = host_.taskSessionRunner();
		auto claim = runner.claimTurn(tid, TurnPurpose.aside);
		return submitThroughWake(host_.wakeSession, tid, (AgentSession target) =>
			sendGateMessage(tid, target, claim, KnownSystemMessageKind.diskCleanupRequest,
				"gates/disk_cleanup.md", buildVars(), activateTurn: true))
			.then((SubmissionOutcome outcome) {
				runner.settleClaim(tid, claim, outcome);
				return outcome;
			});
	}

	Promise!SubmissionOutcome sendScheduledDiskCleanup(int tid, AgentSession owner, string[string] vars)
	{
		auto runner = host_.taskSessionRunner();
		auto claim = runner.claimTurn(tid, TurnPurpose.aside);
		return sendGateMessage(tid, owner, claim, KnownSystemMessageKind.diskCleanupRequest,
			"gates/disk_cleanup.md", vars, activateTurn: true).then((SubmissionOutcome outcome) {
				runner.settleClaim(tid, claim, outcome);
				return outcome;
			});
	}

	private Promise!SubmissionOutcome sendGateMessage(int tid, AgentSession target, TurnClaim claim,
		KnownSystemMessageKind kind, string templatePath, lazy string[string] vars, bool activateTurn = false)
	{
		ContentBlock[] blocks;
		CydoMeta[] meta;
		try
		{
			auto body = host_.readPromptFile(templatePath, requireTask(tid, "Gate message requires a live task").projectPath, vars);
			blocks = [ContentBlock("text", wrapKnownSystemMessage(host_.systemKeyword(), kind, body))];
			meta = [host_.buildKnownSystemMessageMeta(kind, null, null, null, 0)];
		}
		catch (Exception error)
			return resolve(SubmissionOutcome(error));
		if (activateTurn)
			return host_.sendPreparedKnownSystemMessage(tid, target, claim, blocks, meta, null, null);
		return host_.sendTaskMessage(tid, target, claim, blocks, null, meta, null, null);
	}

	bool sendPendingChildAnswerReminder(int tid, AgentSession target)
	{
		return sendAnswerReminder(tid, target, presentedQuestionFor(tid, 0, true));
	}

	private bool sendAnswerReminder(int tid, AgentSession target, int qid)
	{
		import std.conv : to;

		auto task = requireTask(tid, "Reminder target must be a live task");
		if (task.processQueue.deadPending
			|| (target !is null && target.inputClosed))
			return false;
		if (qid == 0)
			return false;

		host_.persistRemindQuestion(qid);
		auto claim = host_.claimTurn(tid, TurnPurpose.aside);
		claim.bindQuestionDelivery();
		auto q = questions_[qid];
		q.reminded = true;
		storeQuestion(q);
		auto childTid = q.askerTid;
		auto question = q.text;
		auto childTd = requireTask(childTid,
			"Pending question must belong to a live asker task");
		auto reminderSubject = subTaskWaitingForAnswerSubject(
			childTd.title, childTid, qid);
		void failReminder(Exception e)
		{
			auto pending = qid in questions_;
			if (pending !is null && pending.state == QuestionState.open)
				pump(failQuestion(qid, "Failed to submit sub-task answer reminder: " ~ e.msg));
		}

		string reminderBody;
		try
			reminderBody = host_.readPromptFile(
				"prompts/sub_task_waiting_for_answer.md",
				task.projectPath,
				["question": question, "qid": to!string(qid)]);
		catch (Exception e)
		{
			observeSubmission(tid, claim, resolve(SubmissionOutcome(e)), &failReminder, {});
			return true;
		}
		auto reminder = wrapKnownSystemMessage(
			host_.systemKeyword(),
			KnownSystemMessageKind.subTaskWaitingForAnswer,
			reminderBody,
			reminderSubject);
		auto askReminderMeta = host_.buildKnownSystemMessageMeta(
			KnownSystemMessageKind.subTaskWaitingForAnswer,
			reminderSubject,
			["question": question], "question", 0);
		observeSubmission(tid, claim, host_.sendTaskMessage(tid, target, claim, [ContentBlock("text", reminder)],
			null, [askReminderMeta], null, null), &failReminder, {});
		return true;
	}

	bool finalizeCompletedSubTask(int tid)
	{
		auto td = requireTask(tid, "Completed sub-task must exist");
		host_.persistResultText(tid, td.resultText);
		host_.transitionTaskFrom(tid,
			[TaskStatus.active, TaskStatus.alive, TaskStatus.waiting],
			TaskStatus.completed, TaskNotificationChange.preserve);
		return recordChildTerminal(tid);
	}

	bool recordChildTerminal(int tid)
	{
		BatchHandle handle;
		size_t slot;
		if (!batchRegistry_.findOwnerOfChild(tid, handle, slot))
			return batchRegistry_.isFinished(tid);
		prepareSlot(handle, slot, tid);
		return true;
	}

	private void prepareSlot(BatchHandle handle, size_t slot, int tid)
	{
		auto pending = subtaskResultDelivery_.taskResult(tid);
		batchRegistry_.claimChild(handle, slot, tid);
		pending.then((TaskResult result) => commitSlot(tid, toJson(result)), (Exception error) {
			BatchHandle owner;
			size_t claimedSlot;
			if (batchRegistry_.findClaimedChild(tid, owner, claimedSlot))
				failFast(error);
		}).except(&failFast).ignoreResult();
	}

	private void commitSlot(int tid, string json)
	{
		BatchHandle handle;
		size_t slot;
		if (!batchRegistry_.findClaimedChild(tid, handle, slot))
			return; // The parent abandoned the batch while the probe was in flight.
		host_.persistTaskDepResult(handle.batchId, tid, json);
		if (batchRegistry_.recordChildDone(handle, slot, tid, recordedResult(json)))
			deliverCompletedBatch(handle);
	}

	void removeDeletedBatchChild(int tid)
	{
		BatchHandle handle;
		auto complete = batchRegistry_.dropPendingChild(tid, handle);
		if (complete)
			deliverCompletedBatch(handle);
	}

	private void deliverCompletedBatch(BatchHandle handle)
	{
		mailbox(handle.parentTid).push(MailboxEvent(
			MailboxEvent.Kind.batch, handle.batchId));
		pump(handle.parentTid);
	}

	Promise!SubmissionOutcome sendSystemRestartNudge(int tid, AgentSession target, TurnClaim claim, bool retryToolCall)
	{
		return subtaskResultDelivery_.sendSystemRestartNudge(tid, target, claim, retryToolCall);
	}

	Promise!SubmissionOutcome sendMemoryKillResume(int tid, AgentSession target, TurnClaim claim,
		string delegate() render)
	{
		return subtaskResultDelivery_.sendRecoveryMessage(tid, target, claim,
			KnownSystemMessageKind.memoryKillResume, "Failed to deliver memory resume message", render);
	}

	void failSessionQuestionsOnExit(int tid, bool plannedContinuation)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		if (!plannedContinuation)
			failPresentedChildQuestions(tid, sessionEnded);
		if (auto askPending = tid in pendingAskUserQuestions_)
		{
			askPending.promise.fulfill(McpResult(
				"Session ended while waiting for user response", true));
			pendingAskUserQuestions_.remove(tid);
			updatePromptAttention(tid, td);
		}
	}

	private void cancelPermissionPromptTimeout(int tid)
	{
		if (auto timer = tid in permissionPromptTimeouts_)
		{
			timer.cancel();
			permissionPromptTimeouts_.remove(tid);
		}
	}

	void failPendingPermissionPromptOnExit(int tid)
	{
		if (auto pending = tid in permissionPromptQueues_)
		{
			auto queue = move(*pending);
			permissionPromptQueues_.remove(tid);
			cancelPermissionPromptTimeout(tid);
			clearSettledPermissionPrompt(tid, host_.getTask(tid));
			foreach (entry; queue[])
				entry.promise.fulfill(PermissionDecision(false, "Task exited"));
		}
	}

	private enum userSessionContinuationError = "This session was reopened by the user for interactive use. It ends only when the user presses End; reply to the user instead.";
	private enum sessionEnded = "Session ended while waiting for Ask response";

	void onTaskTerminal(int tid, bool deleting = false)
	{
		if (auto task = host_.getTask(tid))
		{
			task.setIdleWaitingOnCydo(false);
			++task.mailboxTerminalGeneration;
		}
		Nullable!ulong preserveAfter;
		if (!deleting && completingHandoff_.tid == tid)
			preserveAfter = nullable(completingHandoff_.queuedBeforeReservation);
		auto askers = settleTerminalQuestions(tid, preserveAfter);
		releaseTaskCarriers(tid, new Exception(sessionEnded));
		foreach (askerTid; askers)
			pump(askerTid);
		if (deleting)
		{
			mailboxes_.remove(tid);
			publishWait(tid);
		}
		else
			pump(tid);
	}

	private int[] settleTerminalQuestions(int tid, Nullable!ulong preserveAfter = Nullable!ulong.init)
	{
		cleanUpAskedQuestions(tid, preserveAfter);
		return failQuestionsForAnswerer(tid, sessionEnded, preserveAfter: preserveAfter);
	}

	void spawnContinuation(int tid)
	{
		scope (failure) failPresentedChildQuestions(tid, sessionEnded);
		auto td = requireTask(tid,
			"Continuation spawn requires a live task");
		auto contKey = td.pendingContinuation.key;
		auto hPrompt = td.pendingContinuation.handoffPrompt;
		// The session that made the SwitchMode call ended before the call's
		// result reached its agent.
		bool modeSwitch = td.pendingContinuation.kind == PendingContinuation.Kind.switchMode;
		auto acceptedSwitchMode = modeSwitch
			? td.pendingContinuation.resultText : null;
		td.pendingContinuation = null;

		if (!modeSwitch)
			if (auto refusal = host_.taskCreationRefusal(td.workspace, td.projectPath))
			{
				failContinuation(tid, "Continuation failed", refusal);
				return;
			}
		auto typeDef = host_.taskTypesForProject(td.projectPath)
			.byName(td.taskType);

		if (typeDef is null)
		{
			failContinuation(tid, "Continuation failed",
				format!"Unknown task type '%s'"(td.taskType), modeSwitch);
			return;
		}

		auto contDefP = contKey in typeDef.continuations;
		if (contDefP is null)
		{
			failContinuation(tid, "Continuation failed",
				format!"Unknown continuation '%s' for type '%s'"(contKey, td.taskType), modeSwitch);
			return;
		}

		executeContinuation(tid, *contDefP, hPrompt, contKey,
			acceptedSwitchMode);
	}

	void spawnOnYieldContinuation(int tid)
	{
		scope (failure) failPresentedChildQuestions(tid, sessionEnded);
		auto td = requireTask(tid,
			"Task must exist for on_yield continuation");
		auto onYieldDef = host_.taskTypesForProject(td.projectPath)
			.byName(td.taskType);
		assert(onYieldDef !is null
			&& onYieldDef.on_yield.task_type.length > 0,
			format!"Task %d has no on_yield continuation"(tid));

		executeContinuation(tid, onYieldDef.on_yield, td.resultText,
			"on_yield", onYield: true);
	}

	// Recover the recorded outcome even if a follow-up revived the child
	// or changed its result text.
	// A legacy pending child keeps its slot until it is started manually or
	// deleted. Startup resumes only children that had already started.
	void rebuildWaits()
	{
		assert(carriers_.length == 0, "Restoring waits requires an inactive backend");
		auto batches = host_.loadTaskDeps();
		foreach (batch; batches)
		{
			auto handle = batchRegistry_.rebuild(batch.parentTid, batch.batchId,
				batch.childTids);
			foreach (slot, childTid; batch.childTids)
			{
				auto child = requireTask(childTid, "Persisted batch child must exist");
				auto stored = batch.results[slot];
				if (stored.length)
					batchRegistry_.recordChildDone(handle, slot, childTid, recordedResult(stored));
				else if (child.status == TaskStatus.completed || child.status == TaskStatus.failed)
					prepareSlot(handle, slot, childTid);
			}
		}

		auto questions = host_.loadQuestions();
		foreach (question; questions)
			storeQuestion(question);
		rebuildMailbox(questions, batches);

		// Finish interrupted terminal cleanup before any mailbox can present
		// a question or answer. Open questions for answerers remain queued.
		bool[int] terminalAskers;
		foreach (q; questions)
		{
			auto asker = requireTask(q.askerTid, "Persisted question asker must exist");
			if (asker.status == TaskStatus.completed || asker.status == TaskStatus.failed)
				terminalAskers[q.askerTid] = true;
			if (q.state == QuestionState.cancelled)
			{
				auto answerer = requireTask(q.answererTid, "Persisted question answerer must exist");
				if (answerer.status == TaskStatus.completed || answerer.status == TaskStatus.failed)
					removeQuestion(q.qid);
			}
		}
		foreach (tid; terminalAskers.keys)
			cleanUpAskedQuestions(tid);
	}

	/// Whether the task owns pending requests or has mailbox events to receive.
	bool hasOutstandingWork(int tid)
	{
		auto pending = tid in mailboxes_;
		return hasOutstandingWait(tid) || (pending !is null && !pending.empty);
	}

	void pumpRestoredMailboxes()
	{
		foreach (tid; mailboxes_.keys)
			pump(tid);
	}

	void killActiveTerminals()
	{
		foreach (t; activeTerminals_[])
			t.forceKill();
		activeTerminals_ = null;
	}

private:
	TaskData* requireTask(int tid, string message)
	{
		auto td = host_.getTask(tid);
		assert(td !is null, format!"%s (tid=%d)"(message, tid));
		return td;
	}

	void failFast(Exception e)
	{
		host_.onNextTick({ throw e; });
	}

	void observeSubmission(int tid, TurnClaim claim, Promise!SubmissionOutcome submission,
		void delegate(Exception) rejected, void delegate() cancelled)
	{
		submission.then((SubmissionOutcome outcome) {
			if (outcome.cancelled)
				cancelled();
			else if (outcome.rejection !is null)
				rejected(outcome.rejection);
			host_.settleClaim(tid, claim, outcome);
		}).except(&failFast).ignoreResult();
	}

	package(cydo) void submitInitialTaskMessage(int tid, KnownSystemMessageKind kind, string prompt,
		string subject, const(CydoMeta)[] meta, void delegate(Exception) failed,
		void delegate(AgentSession) accepted = null,
		Promise!void delegate(AgentSession) beforeSubmit = null,
		void delegate() wakeCancelled = null)
	{
		auto claim = host_.claimTurn(tid, TurnPurpose.mainWork);
		bool granted;
		auto submission = submitThroughWake(host_.wakeSession, tid, (AgentSession target) {
			granted = true;
			return resolve().then(() => beforeSubmit is null ? resolve() : beforeSubmit(target)).then(() {
				auto message = wrapKnownSystemMessage(host_.systemKeyword(), kind, prompt, subject);
				return host_.sendTaskMessage(tid, target, claim, [ContentBlock("text", message)],
					null, meta, null, accepted is null ? null : (TaskData*) { accepted(target); });
			}, (Exception e) => resolve(SubmissionOutcome(e)));
		});
		observeSubmission(tid, claim, submission, failed, {
			if (!granted && wakeCancelled !is null)
				wakeCancelled();
		});
	}

	private static McpResult recordedResult(string json)
	{
		return McpResult.structured(json, json.jsonParse!TaskResult.status == "error");
	}

	void rebuildMailbox(QuestionRecord[] questions, PersistedBatch[] batches)
	{
		foreach (q; questions)
			if (q.state == QuestionState.open)
				mailbox(q.answererTid).push(MailboxEvent(MailboxEvent.Kind.question, 0, q.qid));
		foreach (q; questions)
			if (q.state == QuestionState.answered)
				mailbox(q.askerTid).push(MailboxEvent(MailboxEvent.Kind.answer, 0, q.qid));
		foreach (batch; batches)
			if (batchRegistry_.complete(BatchHandle(batch.parentTid, batch.batchId)))
				mailbox(batch.parentTid).push(MailboxEvent(MailboxEvent.Kind.batch, batch.batchId));
	}

	void cleanUpAskedQuestions(int tid, Nullable!ulong preserveAfter = Nullable!ulong.init)
	{
		int[] removeQids;
		foreach (qid, q; questions_)
		{
			if (q.askerTid != tid)
				continue;
			final switch (q.state)
			{
			case QuestionState.open:
				if (removeQuestionEvent(q.answererTid, MailboxEvent.Kind.question, qid))
					removeQids ~= qid;
				else
				{
					host_.persistCancelQuestion(qid);
					q.state = QuestionState.cancelled;
					storeQuestion(q);
				}
				break;
			case QuestionState.answered:
			case QuestionState.failed:
				auto kind = q.state == QuestionState.answered ? MailboxEvent.Kind.answer : MailboxEvent.Kind.failed;
				if (!preserveAfter.isNull && hasEvent(tid, kind, qid, after: preserveAfter))
					break;
				removeQuestionEvent(tid, kind, qid);
				removeQids ~= qid;
				break;
			case QuestionState.cancelled:
				break;
			}
		}
		foreach (qid; removeQids) removeQuestion(qid);
	}

	bool removeQuestionEvent(int tid, MailboxEvent.Kind kind, int qid)
	{
		return mailbox(tid).remove((in MailboxEvent e) => e.kind == kind && e.qid == qid);
	}

	int failQuestion(int qid, string notice)
	{
		auto q = qid in questions_;
		assert(q !is null && q.state == QuestionState.open);
		removeQuestionEvent(q.answererTid, MailboxEvent.Kind.question, qid);
		host_.persistDeleteQuestion(qid);
		auto failed = *q;
		failed.state = QuestionState.failed;
		storeQuestion(failed);
		mailbox(q.askerTid).push(MailboxEvent(MailboxEvent.Kind.failed, 0, qid, notice, q.answererTid));
		return q.askerTid;
	}

	private void storeQuestion(QuestionRecord question)
	{
		questions_[question.qid] = question;
		publishWait(question.askerTid);
		publishWait(question.answererTid);
	}

	void removeQuestion(int qid)
	{
		auto question = questions_[qid];
		if (question.state != QuestionState.failed)
			host_.persistDeleteQuestion(qid);
		questions_.remove(qid);
		publishWait(question.askerTid);
		publishWait(question.answererTid);
	}

	McpResult makeInternalBatchError(string message)
	{
		errorf("batch router error: %s", message);
		return McpResult("Internal batch routing error: " ~ message, true);
	}

	McpResult envelopeResult(BatchHandle handle)
	{
		bool anyError;
		JSONFragment[] items;
		foreach (ref childResult; batchRegistry_.envelope(handle))
		{
			items ~= childResult.structuredContent
				? JSONFragment(childResult.structuredContent.json)
				: JSONFragment(toJson(childResult.text));
			anyError = anyError || childResult.isError;
		}
		return McpResult.structured(toJson(BatchResultEnvelope(items)), anyError);
	}

	bool hasEvent(int tid, MailboxEvent.Kind kind, int qid = 0,
		ulong batchId = 0, Nullable!ulong after = Nullable!ulong.init)
	{
		foreach (event; mailbox(tid).events)
			if (event.kind == kind && event.qid == qid && event.batchId == batchId
				&& (after.isNull || event.seq > after.get))
				return true;
		return false;
	}

	int presentedQuestionFor(int tid, int askerTid = 0, bool unremindedOnly = false)
	{
		int earliest = int.max;
		foreach (qid, q; questions_)
			if (q.answererTid == tid && q.state == QuestionState.open
				&& (askerTid == 0 || q.askerTid == askerTid)
				&& q.presented && (!unremindedOnly || !q.reminded) && qid < earliest)
				earliest = qid;
		return earliest == int.max ? 0 : earliest;
	}

	private bool isHumanDriven(const TaskData* task) =>
		task.turns.userOwned || isInteractiveTask(task);

	public bool awaitsUserAnswer(int tid) =>
		isHumanDriven(requireTask(tid, "User answer check requires a live task"))
			&& presentedQuestionFor(tid) != 0;

	public bool breakWaitCycles(int tid, AgentSession target)
	{
		import std.algorithm : canFind;

		// A human driver can answer questions while the task is waiting.
		auto task = requireTask(tid, "Cycle detection requires a live task");
		if (isHumanDriven(task) || backgroundBlocksRelease(tid).length)
			return false;

		auto wait = describeWait(tid);
		int nextQid = int.max;
		int[] askers;
		foreach (qid, ref q; questions_)
		{
			if (q.answererTid != tid || q.state != QuestionState.open || !q.presented
				|| !wait.batches.any!(b => b.running.canFind(q.askerTid)))
				continue;
			if (q.reminded)
				askers ~= failQuestion(qid, format!(
					"Question %d was not answered: task %d is waiting on you and ended its turn without answering.\n"
					~ "Stop here: park your work, then end your turn with a report of your progress so far. Task %d can resume you with a follow-up question."
				)(qid, tid, tid));
			else if (qid < nextQid)
				nextQid = qid;
		}
		foreach (asker; askers)
			pump(asker);
		return nextQid != int.max && sendAnswerReminder(tid, target, nextQid);
	}

	// Re-blocking would deadlock a dependency waiting for one of our answers.
	// Questions from other tasks can wait until the next event arrives.
	bool owesQuestionToWaitedOn(int tid)
	{
		return owesReplyWithin(tid, directDependencies(tid));
	}

	int[] unrecordedBatchChildren(BatchHandle handle)
	{
		int[] children;
		if (batchRegistry_.exists(handle) && !batchRegistry_.complete(handle))
			foreach (child; batchRegistry_.children(handle))
				if (!batchRegistry_.isFinished(child))
					children ~= child;
		return children;
	}

	int[] directDependencies(int tid)
	{
		int[] dependencies;
		foreach (q; questions_)
			if (q.state == QuestionState.open && q.askerTid == tid)
				dependencies ~= q.answererTid;
		foreach (handle; batchRegistry_.handlesOf(tid))
			dependencies ~= unrecordedBatchChildren(handle);
		return dependencies;
	}

	bool owesReplyWithin(int tid, int[] pending)
	{
		bool[int] visited = [tid: true];
		while (pending.length)
		{
			auto dependency = pending[$ - 1];
			pending.length--;
			if (dependency in visited)
				continue;
			visited[dependency] = true;

			foreach (qid, q; questions_)
			{
				if (q.state != QuestionState.open || q.askerTid != dependency)
					continue;
				if (q.answererTid == tid && !hasEvent(tid, MailboxEvent.Kind.question, qid))
					return true;
				pending ~= q.answererTid;
			}
			foreach (handle; batchRegistry_.handlesOf(dependency))
				pending ~= unrecordedBatchChildren(handle);
		}
		return false;
	}

	public CarrierWait describeWait(int tid)
	{
		CarrierWait wait;
		foreach (handle; batchRegistry_.handlesOf(tid))
		{
			if (batchRegistry_.complete(handle))
				continue;
			auto batch = WaitingBatch(handle.batchId);
			foreach (child; batchRegistry_.children(handle))
				if (batchRegistry_.isFinished(child))
					++batch.finished;
				else
					batch.running ~= child;
			wait.batches ~= batch;
		}
		foreach (qid, ref q; questions_)
			if (q.askerTid == tid && q.state == QuestionState.open)
				wait.questions ~= WaitingQuestion(qid, q.answererTid);
		sort!((a, b) => a.qid < b.qid)(wait.questions);
		if (auto pending = tid in mailboxes_)
			wait.queued_events = cast(int) pending.freeCount;
		return wait;
	}

	private void publishWait(int tid)
	{
		host_.onNextTick({
			host_.resettleIdle(tid);
			publishTaskWaiting(tid);
		});
		auto carriers = tid in carriers_;
		if (carriers is null)
			return;
		auto wait = describeWait(tid);
		foreach (ref carrier; *carriers)
			if (carrier.shown.isNull || carrier.shown.get != wait)
			{
				carrier.call.enrich(CydoItemEnrichedEvent(waiting: Nullable!CarrierWait(wait)));
				carrier.shown = wait;
			}
	}

	public void publishTaskWaiting(int tid, bool historyReset = false)
	{
		auto task = host_.getTask(tid);
		if (historyReset || task is null)
			shownTaskWait_.remove(tid);
		if (task is null || host_.appendTaskWaiting is null)
			return;
		auto wait = task.turns.idleWaitingOnCydo && tid !in carriers_ ? describeWait(tid) : CarrierWait.init;
		if (shownTaskWait_.get(tid, CarrierWait.init) == wait)
			return;
		if (wait == CarrierWait.init)
			shownTaskWait_.remove(tid);
		else
			shownTaskWait_[tid] = wait;
		host_.appendTaskWaiting(tid, CydoTaskWaitingEvent(waiting: wait));
	}

	bool canAnswerWait(int tid, ToolCallEnricher call)
	{
		return !carriers_.get(tid, null).any!(carrier => carrier.call !is call)
			&& hasPendingAnswerWork(tid) && !owesQuestionToWaitedOn(tid);
	}

	bool hasPendingAnswerWork(int tid)
	{
		foreach (handle; batchRegistry_.handlesOf(tid))
			if (!batchRegistry_.complete(handle))
				return true;
		foreach (q; questions_)
			if (q.askerTid == tid && q.state == QuestionState.open)
				return true;
		// Completed work can already belong to a result awaiting delivery settlement.
		return mailbox(tid).events.any!(event => event.kind != MailboxEvent.Kind.question);
	}

	bool hasOutstandingWait(int tid)
	{
		if (batchRegistry_.hasBatches(tid))
			return true;
		foreach (q; questions_)
			if (q.askerTid == tid && q.state != QuestionState.cancelled)
				return true;
		return false;
	}

	bool deliverable(int tid, in MailboxEvent event)
	{
		auto q = event.qid in questions_;
		final switch (event.kind)
		{
		case MailboxEvent.Kind.batch:
			return batchRegistry_.exists(BatchHandle(tid, event.batchId));
		case MailboxEvent.Kind.question:
			return q !is null && q.state == QuestionState.open;
		case MailboxEvent.Kind.answer:
			return q !is null && q.state == QuestionState.answered;
		case MailboxEvent.Kind.failed:
			return q !is null && q.state == QuestionState.failed;
		}
	}

	package(cydo) void abandonTreeWork(int tid)
	{
		abandonBatches(tid);
		foreach (askerTid; settleTerminalQuestions(tid))
			pump(askerTid);
	}

	private void abandonBatches(int tid)
	{
		auto batches = batchRegistry_.handlesOf(tid);
		if (!batches.length)
			return;
		if (auto mailbox = tid in mailboxes_)
			mailbox.remove((in MailboxEvent event) => event.kind == MailboxEvent.Kind.batch);
		foreach (handle; batches)
		{
			host_.persistRemoveTaskBatch(handle.batchId);
			batchRegistry_.remove(handle);
		}
		publishWait(tid);
	}

	void delegate(bool) deliveryAttempt(int tid, MailboxEvent[] taken,
		AgentSession recipient, ulong terminalGeneration)
	{
		int[][ulong] batchChildren;
		foreach (event; taken)
			if (event.kind == MailboxEvent.Kind.batch)
				batchChildren[event.batchId] = batchRegistry_.children(BatchHandle(tid, event.batchId));

		return (bool delivered) {
			assert(taken.length, "Mailbox delivery attempt already settled");
			auto events = taken;
			taken = null;
			if (delivered)
			{
				foreach (event; events)
				{
					final switch (event.kind)
					{
					case MailboxEvent.Kind.batch:
						auto handle = BatchHandle(tid, event.batchId);
						foreach (childTid; batchChildren[event.batchId])
							host_.broadcastFocusHint(childTid, tid);
						host_.persistRemoveTaskBatch(handle.batchId);
						batchRegistry_.remove(handle);
						break;
					case MailboxEvent.Kind.failed:
						host_.broadcastFocusHint(event.answererTid, tid);
						goto case MailboxEvent.Kind.answer;
					case MailboxEvent.Kind.answer:
						if (event.qid in questions_)
							removeQuestion(event.qid);
						break;
					case MailboxEvent.Kind.question:
						if (auto question = event.qid in questions_)
						{
							auto task = host_.getTask(tid);
							bool recipientEnded = task is null || task.mailboxTerminalGeneration != terminalGeneration
								|| (recipient !is null && host_.sessionForTask !is null
									&& host_.sessionForTask(tid) !is recipient);
							auto presented = *question;
							presented.presented = true;
							storeQuestion(presented);
							if (recipientEnded && question.state == QuestionState.open)
								pump(failQuestion(event.qid,
									format!"Question %d: %s"(event.qid, sessionEnded)));
						}
						break;
					}
				}
			}
			else
			{
				import std.algorithm : filter;
				import std.array : array;
				auto pending = events.filter!(e => deliverable(tid, e)).array;
				if (pending.length)
					mailbox(tid).putBack(pending);
			}
		};
	}

	int[] failQuestionsForAnswerer(int tid, string reason, bool presentedOnly = false,
		Nullable!ulong preserveAfter = Nullable!ulong.init)
	{
		int[] askers, removeQids;
		foreach (qid, ref q; questions_)
		{
			if (q.answererTid != tid)
				continue;
			if (presentedOnly && (!q.presented || q.state != QuestionState.open))
				continue;
			final switch (q.state)
			{
			case QuestionState.open:
				if (!preserveAfter.isNull && hasEvent(tid, MailboxEvent.Kind.question, qid, after: preserveAfter))
					break;
				askers ~= failQuestion(qid, format!"Question %d: %s"(qid, reason));
				break;
			case QuestionState.cancelled:
				removeQids ~= qid;
				break;
			case QuestionState.answered:
			case QuestionState.failed:
				break;
			}
		}
		foreach (qid; removeQids) removeQuestion(qid);
		return askers;
	}

public:
	void unparkMailbox(int tid)
	{
		if (auto pending = tid in mailboxes_)
			pending.unpark();
	}

	TaskTypeChange prepareContinuationChange(const TaskData* task, const TaskTypeDef previous,
		const TaskTypeDef destination, string[] dirs)
	{
		auto entry = host_.entryPointsForProject(task.projectPath).byName(task.entryPoint);
		auto entryTemplate = entry is null ? null : entry.prompt_template;
		auto usesPromptTemplate = !task.firstSubmissionAccepted;
		if (!task.overrides.prompt_template.isNull || !task.overrides.system_prompt_template.isNull)
			host_.validateStoredTemplateOverrides(task, task.overrides, usesPromptTemplate);
		auto change = TaskTypeChange(task.overrides, previous, destination, dirs,
			entryTemplate, entryTemplate, usesPromptTemplate);
		host_.validateContinuationLaunch(task, destination, change.carry.kept);
		return change;
	}

	/// Whether a delivery was claimed or a batch is committing and its
	/// completion will pump again.
	bool pump(int tid)
	{
		import std.array : join;
		import std.conv : to;

		if (host_.shuttingDown() || host_.preparationReserved(tid))
			return false;
		auto td = host_.getTask(tid);
		if (td is null || td.treeKilled || !td.firstSubmissionAccepted)
			return false;
		auto session = host_.sessionForTask is null ? null : host_.sessionForTask(tid);
		if (td.paused && session is null)
			return false;
		bool landing = batchRegistry_.hasCommittingBatch(tid);
		if ((mailbox(tid).freeCount == 0 || mailbox(tid).parked) && !landing)
			return false;
		if (td.status != TaskStatus.active && td.status != TaskStatus.alive
			&& td.status != TaskStatus.waiting && td.status != TaskStatus.sleeping
			&& td.status != TaskStatus.completed && td.status != TaskStatus.failed)
			return false;
		// Closed input can precede the ending callback, including on a
		// paused session. Register the retry even before Dead is queued.
		if (td.processQueue.deadPending || (session !is null && session.inputClosed))
		{
			td.processQueue.repumpAfterDead({ pump(tid); });
			return false;
		}
		if (td.turns.busy || td.hasPendingQuestion)
			return false;
		// Completing the batch queues its event and unparks the mailbox.
		if (mailbox(tid).freeCount == 0 || mailbox(tid).parked)
			return true;
		assert(host_.wakeSession !is null
			&& host_.sendPreparedKnownSystemMessage !is null,
			"Mailbox delivery requires wakeSession and send hosts");
		ulong attempted = mailbox(tid).pushes;
		bool wasTerminal = td.status == TaskStatus.completed
			|| td.status == TaskStatus.failed;
		auto claim = host_.claimTurn(tid, TurnPurpose.aside);
		void delegate(bool) settleDelivery;
		void deliveryFailed(Exception e)
		{
			bool shuttingDown = host_.shuttingDown();
			bool terminal = td.status == TaskStatus.completed || td.status == TaskStatus.failed;
			int[] askers;
			if (!shuttingDown && terminal)
				askers = failQuestionsForAnswerer(tid, e.msg);
			mailbox(tid).park(attempted);
			if (settleDelivery !is null)
				settleDelivery(false);
			if (shuttingDown)
				return;
			if (terminal)
			{
				foreach (askerTid; askers)
					pump(askerTid);
				warningf("Cannot wake terminal task %s for mailbox delivery: %s", tid, e.msg);
			}
			else
				subtaskResultDelivery_.recoveryDeliveryFailed(tid, e);
		}
		submitThroughWake(host_.wakeSession, tid, (AgentSession target) {
			if (host_.shuttingDown() || mailbox(tid).freeCount == 0)
				return resolve(SubmissionOutcome());
			attempted = mailbox(tid).pushes;
			auto drained = mailbox(tid).drain();
			if (drained.any!(e => e.kind != MailboxEvent.Kind.question))
				claim.bindPurpose(TurnPurpose.mainWork);
			settleDelivery = deliveryAttempt(tid, drained, target, td.mailboxTerminalGeneration);
			ContentBlock[] blocks;
			string[] nonces;
			CydoMeta[] metas;
			int[] questionAskers;
			foreach (event; drained)
			{
				if (!deliverable(tid, event))
					assert(false, "Drained mailbox event is no longer deliverable");
				KnownSystemMessageKind kind;
				string body, subject, nonce;
				CydoMeta meta;
				final switch (event.kind)
				{
				case MailboxEvent.Kind.batch:
					kind = KnownSystemMessageKind.subTaskResults;
					subject = systemMessageSubject(kind);
					const(char)[][] resultJsons;
					foreach (result; batchRegistry_.envelope(BatchHandle(tid, event.batchId)))
						resultJsons ~= result.structuredContent
							? result.structuredContent.json : toJson(result.text);
					body = renderBatchResults(resultJsons);
					meta = host_.buildKnownSystemMessageMeta(kind, subject, null, null, 0);
					nonce = "batch:" ~ event.batchId.to!string;
					break;
				case MailboxEvent.Kind.question:
					auto q = questions_[event.qid];
					bool followUp = wasTerminal && td.parentTid == q.askerTid;
					kind = followUp ? KnownSystemMessageKind.followUpFromParent
						: KnownSystemMessageKind.questionFromTask;
					subject = followUp ? followUpFromParentSubject(q.qid)
						: questionFromTaskSubject(q.askerTid, q.qid);
					try
						body = host_.readPromptFile(followUp
							? "prompts/follow_up_from_parent.md"
							: "prompts/question_from_task.md", td.projectPath,
							["message": q.text, "qid": q.qid.to!string]);
					catch (Exception e)
						return resolve(SubmissionOutcome(e));
					meta = host_.buildKnownSystemMessageMeta(kind, subject,
						body.length ? ["message": q.text] : null, body.length ? "message" : null, followUp ? q.askerTid : 0);
					nonce = (followUp ? "follow-up:" : "question:")
						~ q.qid.to!string;
					claim.bindQuestionDelivery();
					questionAskers ~= q.askerTid;
					break;
				case MailboxEvent.Kind.answer:
					auto q = questions_[event.qid];
					kind = KnownSystemMessageKind.subTaskResults;
					subject = "Answer to your question " ~ q.qid.to!string;
					body = subject ~ "\n" ~ toJson(AnswerResult("answered",
						q.answererTid, q.qid, null, q.answer, null));
					meta = host_.buildKnownSystemMessageMeta(kind, subject, null, null, q.answererTid);
					nonce = "answer:" ~ q.qid.to!string;
					break;
				case MailboxEvent.Kind.failed:
					kind = KnownSystemMessageKind.subTaskResults;
					subject = systemMessageSubject(kind);
					body = event.error;
					meta = host_.buildKnownSystemMessageMeta(kind, subject, null, null, 0);
					nonce = "failed:" ~ event.qid.to!string;
					break;
				}
				auto wrapped = kind == KnownSystemMessageKind.questionFromTask
					? makeQuestionMessage(host_.systemKeyword(),
						questions_[event.qid].askerTid, event.qid, body)
					: wrapKnownSystemMessage(host_.systemKeyword(), kind, body, subject);
				blocks ~= ContentBlock("text", wrapped);
				if (drained.length > 1)
					meta.text = wrapped;
				metas ~= meta;
				nonces ~= nonce;
			}
			foreach (askerTid; questionAskers)
				host_.broadcastFocusHint(askerTid, tid);
			return host_.sendPreparedKnownSystemMessage(tid, target, claim, blocks,
				metas, nonces.join(";"), (TaskData*) { settleDelivery(true); });
		}).then((SubmissionOutcome outcome) {
			if (outcome.rejection !is null && !outcome.cancelled)
				deliveryFailed(outcome.rejection);
			else if (outcome.cancelled && settleDelivery !is null)
				settleDelivery(false);
			host_.settleClaim(tid, claim, outcome);
			if (outcome.cancelled)
				pump(tid);
		}).except(&failFast).ignoreResult();
		return true;
	}

	public string backgroundCarrier(int tid, ToolCallEnricher call)
	{
		foreach (ref carrier; carriers_.get(tid, null))
		{
			if (carrier.call !is call)
				continue;
			if (host_.shuttingDown())
				return "The server is shutting down";
			if (!host_.canWrite(tid, host_.sessionForTask(tid)))
				return "The task can no longer receive the results later";
			carrier.withdraw(new CarrierBackgrounded);
			return null;
		}
		return "The call is no longer waiting";
	}

private:
	static McpResult deliveredAnswer(int askerTid, int qid)
	{
		return McpResult.structured(toJson(AnswerResult("delivered", askerTid, qid, null, null, null)));
	}

	static final class CarrierReleased : Exception
	{
		this() { super("Carrier released"); }
	}

	bool hasBatchResult(int tid, ulong batchId)
	{
		return mailbox(tid).events.any!(event => event.kind == MailboxEvent.Kind.batch
			&& event.batchId == batchId);
	}

	bool hasAskResult(int tid, int qid)
	{
		return mailbox(tid).events.any!(event => event.qid == qid
			&& (event.kind == MailboxEvent.Kind.answer || event.kind == MailboxEvent.Kind.failed));
	}

	bool carrierOwesReply(int tid, ulong batchId, int qid, int answeredQid)
	{
		if (answeredQid)
			return owesQuestionToWaitedOn(tid);
		if (batchId)
			return owesReplyWithin(tid, unrecordedBatchChildren(BatchHandle(tid, batchId)));
		if (auto question = qid in questions_)
			if (question.state == QuestionState.open)
				return owesReplyWithin(tid, [question.answererTid]);
		// Once a sibling takes an Ask's reply, that Ask can wait on any outstanding result.
		return qid && !hasAskResult(tid, qid) && owesQuestionToWaitedOn(tid);
	}

	void releaseTaskCarriers(int tid, Exception cause)
	{
		auto carriers = carriers_.get(tid, null);
		foreach (carrier; carriers)
			carrier.withdraw(cause);
	}

	void releaseAnswers(int tid)
	{
		auto carriers = carriers_.get(tid, null);
		foreach (carrier; carriers)
			if (carrier.answeredQid)
				carrier.withdraw(new CarrierReleased);
	}

	void releaseCarriersOwingReplies()
	{
		void delegate(Exception)[] release;
		foreach (tid, carriers; carriers_)
			foreach (ref carrier; carriers)
				if (carrierOwesReply(tid, carrier.batchId, carrier.qid, carrier.answeredQid))
					release ~= carrier.withdraw;
		foreach (withdraw; release)
			withdraw(new CarrierReleased);
	}

	void releaseBatchClaim(int tid, ulong batchId)
	{
		auto removed = claimedBatches_.remove(batchId);
		assert(removed);
		if (auto pending = tid in mailboxes_)
			pending.reoffer();
	}

	static final class CarrierCancelled : Exception
	{
		this() { super(cancelled); }
	}

	static final class CarrierBackgrounded : Exception
	{
		this() { super("Carrier backgrounded"); }
	}

	enum interruptedByUser = "This call was manually backgrounded by the user.";
	enum interruptedForReply = "This call returned early so you can reply to a pending question that a task you are waiting on needs.";

	static string laterDelivery(bool plural)
	{
		return "will be returned by a later blocking Ask or Answer call, "
			~ "or delivered to you as a system message when you end your turn. "
			~ "Ending your turn does not end your task while " ~ (plural ? "they are" : "it is") ~ " pending.";
	}

	static string formatBatchChildren(const int[] tasks)
	{
		return tasks.length == 1 ? format!"%s"(tasks[0])
			: format!"%(%s, %) and %s"(tasks[0 .. $ - 1], tasks[$ - 1]);
	}

	Nullable!CallOutcome pendingCarrierOutcome(int tid, ulong batchId, int qid,
		MailboxEvent ev, bool noEvent)
	{
		auto question = qid in questions_;
		auto handle = BatchHandle(tid, batchId);
		bool pendingBatch = batchId && (noEvent || ev.batchId != batchId)
			&& batchRegistry_.exists(handle)
			&& (!batchRegistry_.complete(handle) || hasBatchResult(tid, batchId));
		bool pendingQuestion = question !is null
			&& (question.state == QuestionState.open || hasAskResult(tid, qid))
			&& (noEvent || !(ev.qid == qid
				&& (ev.kind == MailboxEvent.Kind.answer || ev.kind == MailboxEvent.Kind.failed)));
		if (pendingBatch)
		{
			auto tasks = batchRegistry_.children(handle);
			bool complete = batchRegistry_.complete(handle);
			bool plural = tasks.length > 1;
			string note;
			if (tasks.length == 0)
				note = "The sub-tasks of this call were removed. The batch result ";
			else
			{
				note = (plural ? "Sub-tasks " : "Sub-task ") ~ formatBatchChildren(tasks)
					~ (plural ? " have " : " has ") ~ (complete ? "finished." : "started.");
				note ~= plural ? " Their results " : " Its result ";
				if (plural && !complete)
					note ~= "arrive together once all of them have finished, and ";
			}
			return nullable(CallOutcome(tasks: tasks, status: complete ? "complete" : "in_progress",
				note: note ~ laterDelivery(plural)));
		}
		if (pendingQuestion)
		{
			bool complete = question.state != QuestionState.open;
			auto note = format!"Your question was sent to task %s"(question.answererTid)
				~ (complete ? " and its reply has arrived. It " : ". Its answer ") ~ laterDelivery(false);
			return nullable(CallOutcome(qid: question.qid, tid: question.answererTid,
				status: complete ? "complete" : "in_progress", note: note));
		}
		return Nullable!CallOutcome.init;
	}

	Nullable!CallOutcome answerOutcome(int tid, int qid, int askerTid)
	{
		auto note = format!"Your answer was delivered to task %s."(askerTid);
		if (hasPendingAnswerWork(tid))
			note ~= " Results of your other outstanding sub-tasks and questions " ~ laterDelivery(true);
		return nullable(CallOutcome(qid: qid, tid: askerTid, status: "complete", note: note));
	}

	Promise!McpResult awaitEvent(int tid, ToolCallEnricher call, ulong batchId = 0, int qid = 0,
		int answeredQid = 0, ToolCallCancellation cancellation = null)
	{
		auto askerTid = answeredQid ? questions_[answeredQid].askerTid : 0;
		auto recipient = host_.sessionForTask is null ? null : host_.sessionForTask(tid);
		auto terminalGeneration = requireTask(tid, "Mailbox waiter must belong to a task")
			.mailboxTerminalGeneration;
		auto accepts = (in MailboxEvent e) => (e.kind != MailboxEvent.Kind.question
			|| recipient is null || host_.canWrite(tid, recipient))
			&& (e.kind != MailboxEvent.Kind.batch
				|| (batchId ? e.batchId == batchId : e.batchId !in claimedBatches_));
		return async({
			bool claimed = batchId != 0;
			void releaseClaim()
			{
				if (claimed)
				{
					claimed = false;
					releaseBatchClaim(tid, batchId);
				}
			}
			scope (exit) releaseClaim();

			if (cancellation !is null && cancellation.cancelled)
				return McpResult(cancelled, true);
			if (!answeredQid)
				releaseAnswers(tid);

			auto taken = mailbox(tid).takeNow(accepts);
			string endError;
			string interruption;
			if (taken.isNull)
			{
				if (answeredQid && !canAnswerWait(tid, call))
					return deliveredAnswer(askerTid, answeredQid);
				if ((batchId || qid) && carrierOwesReply(tid, batchId, qid, 0))
					interruption = interruptedForReply;
				else
				{
					auto waiter = mailbox(tid).register(accepts);
					bool registered = true;
					void unregister()
					{
						auto carriers = tid in carriers_;
						foreach (i, ref carrier; *carriers)
							if (carrier.call is call)
							{
								*carriers = (*carriers)[0 .. i] ~ (*carriers)[i + 1 .. $];
								if (carriers.length == 0)
									carriers_.remove(tid);
								registered = false;
								return;
							}
						assert(false, "Mailbox carrier is not registered");
					}

					void withdraw(Exception cause)
					{
						unregister();
						mailbox(tid).withdraw(waiter, cause);
						releaseClaim();
						publishTaskWaiting(tid);
					}

					auto liveCall = cast(LiveToolCall) call;
					carriers_[tid] ~= Carrier(call, liveCall is null ? null : liveCall.nativeItemId,
						withdraw: &withdraw, answeredQid: answeredQid, batchId: batchId, qid: qid);
					if (cancellation !is null)
						cancellation.onCancel({
							if (registered)
								withdraw(new CarrierCancelled);
						});
					publishTaskWaiting(tid);
					publishWait(tid);
					while (waiter.rejection is null)
					{
						waiter.wake().await;
						if (waiter.rejection !is null)
							break;
						auto task = host_.getTask(tid);
						if (task is null || task.status == TaskStatus.completed
							|| task.status == TaskStatus.failed)
						{
							withdraw(new Exception(sessionEnded));
							pump(tid);
							break;
						}
						taken = mailbox(tid).claim(waiter);
						if (!taken.isNull)
						{
							unregister();
							publishTaskWaiting(tid);
							break;
						}
						pump(tid);
					}

					if (auto cause = waiter.rejection)
					{
						if (cast(CarrierCancelled) cause)
							return McpResult(cancelled, true);
						if (cast(CarrierReleased) cause)
						{
							if (answeredQid)
								return deliveredAnswer(askerTid, answeredQid);
							interruption = interruptedForReply;
						}
						else if (cast(CarrierBackgrounded) cause)
							interruption = interruptedByUser;
						else
							endError = cause.msg;
					}
				}
			}
			MailboxEvent ev;
			if (!taken.isNull)
			{
				ev = taken.get;
				assert(deliverable(tid, ev));
			}
			bool ended = endError !is null;
			auto outcome = answeredQid ? answerOutcome(tid, answeredQid, askerTid)
				: pendingCarrierOutcome(tid, batchId, qid, ev, ended || interruption !is null);
			if (interruption !is null)
			{
				auto note = outcome.isNull && hasPendingAnswerWork(tid)
					? "Results of your outstanding sub-tasks and questions " ~ laterDelivery(true) : null;
				return McpResult.structured(toJson(CarrierResult(interruption: interruption, result: outcome, note: note)));
			}
			McpResult result;
			if (ended)
				result = McpResult.structured(toJson(FailedQuestionResult(status: "ended", error: endError)), true);
			else final switch (ev.kind)
			{
				case MailboxEvent.Kind.batch:
					result = envelopeResult(BatchHandle(tid, ev.batchId));
					break;
				case MailboxEvent.Kind.question:
				{
					auto q = questions_[ev.qid];
					auto asker = host_.getTask(q.askerTid);
					result = McpResult.structured(toJson(QuestionResult("question",
						q.askerTid, q.qid, asker is null ? Nullable!string.init : nullable(asker.title), q.text)));
					break;
				}
				case MailboxEvent.Kind.answer:
				{
					auto q = questions_[ev.qid];
					auto answerer = host_.getTask(q.answererTid);
					result = McpResult.structured(toJson(AnswerResult("answered",
						q.answererTid, q.qid, answerer is null ? null : answerer.title,
						q.answer, null)));
					break;
				}
				case MailboxEvent.Kind.failed:
					result = McpResult.structured(toJson(FailedQuestionResult(
						"failed", ev.answererTid, ev.qid, ev.error)), true);
					break;
			}
			auto wrapped = CarrierResult(result: outcome, incoming_event: JSONFragment(result.structuredContent.json));
			auto response = McpResult.structured(toJson(wrapped), result.isError);
			if (!ended)
			{
				if (ev.kind != MailboxEvent.Kind.batch)
					releaseCarriersOwingReplies();
				response.settleDelivery = deliveryAttempt(tid, [ev], recipient, terminalGeneration);
			}
			return response;
		});
	}

	Promise!PermissionDecision promptUserForPermission(int tid, PermissionPrompt prompt,
		Duration timeout)
	{
		auto promise = new Promise!PermissionDecision;
		auto queue = &permissionPromptQueues_.require(tid);
		foreach (entry; (*queue)[])
			assert(entry.prompt.toolUseId != prompt.toolUseId, "Duplicate permission prompt ID");
		*queue ~= QueuedPermissionPrompt(prompt, timeout, SysTime.init, promise);
		if (queue.length == 1)
			showHead(tid);
		return promise;
	}

	private void showHead(int tid)
	{
		auto td = requireTask(tid, "Permission prompt target must be a live task");
		auto head = &permissionPromptQueues_[tid][0];
		auto timeout = head.timeout;
		if (timeout > Duration.zero)
		{
			head.deadline = Clock.currTime + timeout;
			auto reason = head.prompt.reason;
			permissionPromptTimeouts_[tid] = setTimeout({
				permissionPromptTimeouts_.remove(tid);
				auto message = format!(
					"Permission denied: nobody answered the permission prompt within %s")(timeout);
				if (reason.length)
					message ~= ". The prompt was raised because: " ~ reason;
				settleHead(tid, PermissionDecision(false, message));
			}, timeout);
		}
		host_.sendPermissionPrompt(tid, PendingPermission(head.prompt, head.deadline, head.draft));

		updatePromptAttention(tid, td);
		host_.touchTask(tid);
		host_.persistLastActive(tid, td.lastActive);
	}

	bool findPendingChildQuestion(int tid, out int childTid,
		out string question, out int qid)
	{
		qid = presentedQuestionFor(tid);
		if (qid == 0) return false;
		auto q = questions_[qid];
		childTid = q.askerTid;
		question = q.text;
		return true;
	}

	void failLaunch(int childTid, TaskData* child, string message, bool publish = true)
	{
		child.recordFailure(message, "Task launch failed");
		auto transition = publish ? host_.transitionTaskFrom : host_.applyUnpublishedTaskTransition;
		transition(childTid,
			[TaskStatus.pending, TaskStatus.active], TaskStatus.failed,
			TaskNotificationChange.preserve);
	}

	string frameChildPrompt(int tid, TaskData* td, const(TaskTypeDef)* typeDef,
		string prompt, string edgeTemplate, string[string] vars = null)
	{
		import std.conv : to;

		auto searchPath = host_.promptSearchPath(td.projectPath);
		vars["tid"] = tid.to!string;
		auto renderedPrompt = renderPrompt(*typeDef, prompt, searchPath,
			host_.outputPath(td), edgeTemplate, vars);
		return prependTaskFraming(renderedPrompt,
			host_.taskSystemPromptForMessage(td, typeDef, td.overrides.system_prompt_template),
			loadProjectMemory(typeDef, host_.projectRepo(td.projectPath).repoPath, searchPath));
	}

	string prepareModeSwitchMessage(int tid, TaskData* td, const(TaskTypeDef)* typeDef,
		ContinuationDef contDef, string edgeName, string acceptedSwitchMode,
		Nullable!string roleOverride,
		out string abortedToolCallCorrection)
	{
		import std.conv : to;

		auto searchPath = host_.promptSearchPath(td.projectPath);
		auto prompt = renderContinuationPrompt(contDef,
			"Continue from where you left off.", searchPath,
			["result_text": td.resultText, "output_dir": host_.taskDir(td.tid, td.workspace, td.projectPath),
				"tid": tid.to!string]);
		auto message = prependTaskFraming(
			"`SwitchMode` to `" ~ edgeName ~ "` successful.\n\n" ~ prompt,
			host_.taskSystemPromptForMessage(td, typeDef, roleOverride),
			loadProjectMemory(typeDef, host_.projectRepo(td.projectPath).repoPath, searchPath));
		if (acceptedSwitchMode.length > 0)
			abortedToolCallCorrection = host_.readPromptFile(
				"prompts/aborted_tool_call_accepted.md", td.projectPath,
				["tool_name": "SwitchMode", "result": acceptedSwitchMode]);
		return message;
	}

	void failContinuation(int tid, string subject, string message, bool modeSwitch = false)
	{
		auto td = requireTask(tid, "Task must exist when continuation fails");
		assert(!td.paused, "A paused task cannot settle a failed continuation");
		failPresentedChildQuestions(tid, sessionEnded);
		if (modeSwitch && td.turns.yielded && hasLiveBatchOwner(tid) && td.status != TaskStatus.failed)
		{
			enum fallback = "Mode switch failed";
			host_.settleFailedOutcome(tid, message, fallback);
			host_.appendTaskDiagnostic(tid, subject, td.failureText);
			return;
		}
		if (td.status != TaskStatus.failed)
		{
			td.recordFailure(message, subject);
			host_.transitionTaskFrom(tid,
				[TaskStatus.pending, TaskStatus.active, TaskStatus.alive,
					TaskStatus.waiting, TaskStatus.completed], TaskStatus.failed,
				TaskNotificationChange.preserve);
			host_.appendTaskDiagnostic(tid, subject, td.failureText);
		}
		recordChildTerminal(tid);
	}

	/// `acceptedSwitchMode`: the result of the SwitchMode call that asked for
	/// this continuation, when the agent's session ended without receiving it.
	void executeContinuation(int tid, ContinuationDef contDef,
		string handoffPrompt, string edgeName,
		string acceptedSwitchMode = null, bool onYield = false)
	{
		auto td = requireTask(tid,
			"Continuation execution requires a live task");
		if (!contDef.keep_context)
			if (auto refusal = host_.taskCreationRefusal(td.workspace, td.projectPath))
			{
				failContinuation(tid, "Continuation failed", refusal);
				return;
			}
		auto types = host_.taskTypesForProject(td.projectPath);
		auto newTypeDef = types.byName(contDef.task_type);
		if (newTypeDef is null)
		{
			failContinuation(tid, "Continuation failed",
				format!"Unknown successor type '%s'"(contDef.task_type), contDef.keep_context);
			return;
		}

		infof("Continuation: tid=%d %s → %s (keep_context=%s)",
			tid, td.taskType, contDef.task_type, contDef.keep_context);

		auto resultText = td.resultText;

		if (contDef.keep_context)
		{
			assert(!td.paused, "Paused task must not wake a continuation");
			string renderedContinuationPrompt, correction;
			TaskTypeChange change;
			auto sourceTaskType = td.taskType;
			try
			{
				host_.resolveTaskAgentChoice(newTypeDef, td.workspace, td.agentName,
					td.firstSubmissionAccepted ? TaskAgentCheck.keep : TaskAgentCheck.choice);
				auto dirs = host_.promptSearchPath(td.projectPath);
				auto previous = types.byName(sourceTaskType);
				change = prepareContinuationChange(td, previous is null ? TaskTypeDef.init : *previous,
					*newTypeDef, dirs);
				renderedContinuationPrompt = prepareModeSwitchMessage(tid, td,
					newTypeDef, contDef, edgeName, acceptedSwitchMode,
					change.carry.kept.system_prompt_template, correction);
			}
			catch (Exception e)
			{
				failContinuation(tid, "Continuation failed", e.msg, true);
				return;
			}

			auto wasActive = td.status == TaskStatus.active;
			void activate()
			{
				if (!wasActive)
					host_.transitionTaskFrom(tid,
						[TaskStatus.pending, TaskStatus.alive, TaskStatus.waiting,
							TaskStatus.completed, TaskStatus.failed], TaskStatus.active,
						TaskNotificationChange.preserve);
			}

			auto modeSwitchMsgSubject = modeSwitchSubject(
				sourceTaskType, edgeName);
			auto reasons = taskTypeChangeResetReasons(change);
			if (reasons.length > 0)
				modeSwitchMsgSubject ~= " reset: " ~ reasons;
			auto contMeta = host_.buildKnownSystemMessageMeta(
				KnownSystemMessageKind.modeSwitch,
				modeSwitchMsgSubject, null, null, 0);
			Promise!void delegate(AgentSession) beforeSubmit;
			if (acceptedSwitchMode.length > 0)
				beforeSubmit = (AgentSession target) => host_.correctAbortedToolCall(tid, target, correction);
			change.commit(td, tid, host_.persistTaskType, host_.persistTaskOverrides, (int id) {
				// A committed SwitchMode starts a new assignment on this task.
				td.startTurnAssignment();
				td.resultText = "";
				if (reasons.length)
					infof("Continuation: tid=%d %s → %s reset overrides: %s",
						id, sourceTaskType, td.taskType, reasons);
				activate();
				host_.emitTaskReload(id, TaskReloadReason.continuation);
				submitInitialTaskMessage(id, KnownSystemMessageKind.modeSwitch,
					renderedContinuationPrompt, modeSwitchMsgSubject, [contMeta],
					(Exception e) { failContinuation(id, "Continuation failed", e.msg, true); },
					(AgentSession target) { sendPendingChildAnswerReminder(id, target); },
					beforeSubmit, {
						if (host_.sessionForTask(id) is null)
							failPresentedChildQuestions(id, sessionEnded);
					});

			});
		}
		else
		{
			failPresentedChildQuestions(tid, sessionEnded);
			string contAgent;
			try
				contAgent = resolveAllowedTaskAgent(newTypeDef, td.agentName, td.workspace);
			catch (Exception e)
			{
				failContinuation(tid, "Continuation failed", e.msg);
				return;
			}

			auto successorPrompt = handoffPrompt.length > 0
				? handoffPrompt
				: td.description;
			auto workspace = td.workspace;
			auto projectPath = td.projectPath;
			auto sourceType = td.taskType;
			auto sourceStatus = td.status;
			auto sourceIncarnation = td.sessionIncarnation;
			auto sourceWake = td.processQueue.wakeGeneration;
			auto queuedBeforeReservation = mailbox(tid).pushes;
			auto title = td.title;
			const(ContinuationDef)* currentEdge(const(TaskData)* current, out const(TaskTypeDef)* targetType)
			{
				auto currentTypes = host_.taskTypesForProject(projectPath);
				auto currentType = currentTypes.byName(current.taskType);
				const(ContinuationDef)* edge;
				if (currentType !is null)
					edge = onYield ? &currentType.on_yield : edgeName in currentType.continuations;
				targetType = currentTypes.byName(contDef.task_type);
				if (current.taskType != sourceType || edge is null || !edge.enabled || edge.keep_context
					|| edge.task_type != contDef.task_type || edge.worktree != contDef.worktree || targetType is null)
					return null;
				return edge;
			}

			auto attempt = host_.reservePreparation(tid, {
				auto current = requireTask(tid, "Handoff origin must exist until preparation settles");
				alias Cause = PreparationCause;
				if (current.sessionIncarnation != sourceIncarnation || current.processQueue.wakeGeneration != sourceWake
					|| current.currentUserWakePending
					|| (onYield && current.turns.userOwned))
					return nullable(PreparationCancellation(Cause.resume));
				if (current.treeKilled || current.status != sourceStatus)
					return nullable(PreparationCancellation(Cause.stop));
				if (current.paused)
					return nullable(PreparationCancellation(Cause.hold));
				for (auto ancestor = current; ancestor !is null;
					ancestor = ancestor.parentTid > 0 ? host_.getTask(ancestor.parentTid) : null)
					if (ancestor.archived)
						return nullable(PreparationCancellation(Cause.invalid, "Task is archived"));
				const(TaskTypeDef)* targetType;
				auto edge = currentEdge(current, targetType);
				if (edge is null)
					return nullable(PreparationCancellation(Cause.invalid,
						"The originating continuation changed while preparing its worktree"));
				if (auto refusal = mainCheckoutChildRefusal(current, edgeName, targetType, &edge.worktree))
					return nullable(PreparationCancellation(Cause.invalid, refusal));
				return Nullable!PreparationCancellation.init;
			});
			assert(attempt !is null, "A live handoff reservation cannot have a second handoff");
			int childTid;

			PreparationRequest reserveSuccessor()
			{
				childTid = host_.reserveTask(workspace, projectPath, contAgent);
				return PreparationRequest(childTid, tid, workspace, projectPath, contDef.worktree);
			}

			void settle(PreparationOutcome outcome)
			{
				scope (success) pump(tid);
				if (outcome.kind == PreparationOutcome.Kind.cancelled)
				{
					if (childTid != 0)
					{
						assert(host_.getTask(childTid) is null, "Cannot discard a registered handoff child");
						host_.discardReservedTask(childTid);
					}
					if (outcome.cancellation.cause == PreparationCause.invalid)
						failContinuation(tid, "Handoff failed", outcome.cancellation.reason);
					return;
				}
				string launchError;
				const(TaskTypeDef)* targetType;
				const(ContinuationDef)* edge;
				if (outcome.failure is null)
				{
					auto current = requireTask(tid, "Handoff origin must exist until preparation settles");
					edge = currentEdge(current, targetType);
					assert(edge !is null, "A prepared handoff requires its checked edge");
					string agent;
					try
						agent = resolveAllowedTaskAgent(targetType, current.agentName, workspace);
					catch (Exception failure)
						launchError = failure.msg;
					if (launchError is null && agent != contAgent)
					{
						host_.persistReservedAgent(childTid, agent);
						contAgent = agent;
					}
				}
				host_.registerReservedTask(childTid, workspace, projectPath, contAgent);
				auto childTd = requireTask(childTid, "Registered continuation task must exist");
				childTd.taskType = contDef.task_type;
				childTd.description = successorPrompt;
				childTd.firstSubmissionAccepted = true;
				childTd.parentTid = tid;
				childTd.relationType = "continuation";
				childTd.title = title;

				host_.persistTaskType(childTid, contDef.task_type);
				host_.persistWorkflowAssignment(childTid, successorPrompt);
				host_.persistParentTid(childTid, tid);
				host_.persistRelationType(childTid, "continuation");
				host_.persistTitle(childTid, title);

				if (outcome.failure is null)
					host_.assignWorktree(childTid, outcome.ownerTid);
				if (outcome.failure !is null)
					launchError = outcome.failure.msg;
				if (launchError is null)
				{
					try
						host_.bindTaskAgent(childTid);
					catch (Exception failure)
					{
						launchError = failure.msg;
						if (outcome.declineCreatedWorktree !is null)
							outcome.declineCreatedWorktree();
					}
				}
				if (launchError !is null)
					failLaunch(childTid, childTd, launchError, false);
				host_.broadcastTaskCreated(TaskCreatedMessage("task_created",
					childTid, workspace, projectPath, tid, "continuation"));
				host_.broadcastFocusHint(tid, childTid);
				if (childTd.catalogPending)
					childTd.catalogPending = false;

				if (launchError !is null)
				{
					failContinuation(tid, "Handoff failed", launchError);
					return;
				}

				string renderedSuccessorPrompt;
				try
					renderedSuccessorPrompt = frameChildPrompt(childTid, childTd,
						targetType, successorPrompt, edge.prompt_template,
						["result_text": resultText]);
				catch (Exception e)
				{
					failLaunch(childTid, childTd, e.msg);
					failContinuation(tid, "Handoff failed", e.msg);
					return;
				}
				auto handoffMsgSubject = handoffSubject(sourceType, edgeName);
				auto handoffMeta = host_.buildKnownSystemMessageMeta(
					KnownSystemMessageKind.handoff,
					handoffMsgSubject,
					["task_description": successorPrompt],
					"task_description", 0);
				submitInitialTaskMessage(childTid, KnownSystemMessageKind.handoff,
					renderedSuccessorPrompt, handoffMsgSubject, [handoffMeta],
					(Exception e) { failContinuation(childTid, "Handoff failed", e.msg); });

				BatchHandle owner;
				size_t slot;
				if (batchRegistry_.findOwnerOfChild(tid, owner, slot))
				{
					batchRegistry_.replaceChild(tid, childTid);
					host_.persistReplaceTaskDepChild(owner.batchId, tid, childTid);
				}

				{
					// Queued mailbox work has yet to reach the origin's next session.
					auto previousHandoff = completingHandoff_;
					completingHandoff_ = HandoffCompletion(tid, queuedBeforeReservation);
					scope (exit) completingHandoff_ = previousHandoff;
					host_.transitionTaskFrom(tid,
						[TaskStatus.pending, TaskStatus.active, TaskStatus.alive,
							TaskStatus.waiting, TaskStatus.failed], TaskStatus.completed,
						TaskNotificationChange.preserve);
				}
				host_.emitTaskReload(tid, TaskReloadReason.continuation);
			}

			host_.prepareAttempt(attempt, reserveSuccessor(),
				&settle).except(&failFast).ignoreResult();
		}
	}
}

unittest
{
	import ae.net.asockets : onNextTick, socketManager;
	import ae.utils.promise : reject;
	import ae.utils.promise.await : async;
	import cydo.domain.task_types.definition : CreatableTaskDef;
	import cydo.protocol : BatchResultEnvelope;
	import cydo.mcp.tools : CydoToolsImpl, TaskSpec;
	import cydo.runtime.config : SandboxConfig;
	import std.conv : to;
	import std.algorithm.searching : canFind;
	import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.process : execute;
	import std.string : strip;
import std.typecons : Nullable, nullable;

	import cydo.foundation.testing : drainNextTicks;

	auto gitEnv = testGitEnvironment();

	TaskTypeDef parentType;
	parentType.name = "parent";
	parentType.agent = "fake";
	CreatableTaskDef edge;
	edge.name = "child";
	edge.worktree = WorktreeMode.fork;
	parentType.creatable_tasks = [edge];

	TaskTypeDef childType;
	childType.name = "child";
	childType.agent = "fake";
	ContinuationDef continuation;
	continuation.task_type = "child";
	parentType.continuations["continue"] = continuation;
	auto taskTypes = [parentType, childType];

	auto scratch = TestDir("be");
	auto taskRoot = buildPath(scratch.path, "cydo-task-start-head-capture");
	mkdirRecurse(taskRoot);
	scope(exit) rmdirRecurse(taskRoot);

	TaskTable tasks;
	tasks[1] = TaskData(1, "local", taskRoot);
	tasks[1].taskType = "parent";
	tasks[1].agentName = "fake";
	int nextTid = 2;
	import cydo.domain.storage.persistence : Persistence;
	auto persistence = Persistence(":memory:", Durability.fast);
	string persistedTaskStartHead;
	int launchCalls;
	bool producesCommitOutput = true;
	taskTypes[1].output_type = [OutputType.commit];
	bool assignWorktree = true;
	string expectedTaskStartHead;

	int lastQid;
	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		validateContinuationLaunch: (const TaskData*, const TaskTypeDef, const TaskOverrides) {},
		validateStoredTemplateOverrides: (const TaskData*, const TaskOverrides, bool) {},
		getTask: (int tid) {
			auto td = tid in tasks;
			return withTestProcessQueue(td);
		},
		createTask: (string workspace, string projectPath, string agentName) {
			auto tid = nextTid++;
			tasks[tid] = TaskData(tid, workspace, projectPath);
			tasks[tid].agentName = agentName;
			return tid;
		},
		reserveTask: (string workspace, string projectPath, string agentName) => nextTid++,
		registerReservedTask: (int tid, string workspace, string projectPath, string agentName) {
			tasks[tid] = TaskData(tid, workspace, projectPath);
			tasks[tid].agentName = agentName;
		},
		persistTaskType: (int tid, string taskType) {},
		persistWorkflowAssignment: (int tid, string description) {},
		persistParentTid: (int tid, int parentTid) {},
		persistRelationType: (int tid, string relationType) {},
		persistTitle: (int tid, string title) {},
		transitionTask: (int tid, TaskStatus expectedFrom, TaskStatus to,
			TaskNotificationChange notification) {
			assert(tasks[tid].status == expectedFrom);
			tasks[tid].status = to;
		},
		transitionTaskFrom: (int tid, TaskStatus[] expectedFrom, TaskStatus to,
			TaskNotificationChange notification) {
			bool expected;
			foreach (from; expectedFrom)
				expected = expected || tasks[tid].status == from;
			assert(expected);
			tasks[tid].status = to;
		},
		persistNeedsAttention: (int tid, bool needsAttention) {},
		persistLastActive: (int tid, long lastActive) {},
		persistResultText: (int tid, string resultText) {},
		persistTaskStartHead: (int tid, string taskStartHead) {
			persistedTaskStartHead = taskStartHead;
		},
		touchTask: (int tid) {},
		taskTypesForProject: (string projectPath) => taskTypes,
		entryPointsForProject: (string projectPath) => cast(const(UserEntryPointDef)[]) null,
		promptSearchPath: (string projectPath) => cast(string[]) null,
		treeReadOnlyForProject: (string projectPath) => cast(bool[string]) null,
		resolveTaskAgent: (DjinjaTemplate requestedAgent, string parentAgent, string workspace) => "fake",
		resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) => agent,
		taskSystemPromptForMessage: (const TaskData* task, const(TaskTypeDef)* typeDef, Nullable!string sourceOverride) => "",
		readPromptFile: (string relativePath, string projectPath,
			string[string] vars) => "",
		buildKnownSystemMessageMeta: (KnownSystemMessageKind kind,
			string subject, string[string] vars, string bodyVar, int sourceTid) => CydoMeta.init,
		systemKeyword: () => "SYSTEM",
		taskDir: (int tid, string workspace, string projectPath) => buildPath(taskRoot,
			"tasks", tid.to!string),
		outputPath: (const TaskData* td) => buildPath(taskRoot,
			"tasks", td.tid.to!string, "output.md"),
		worktreePath: (const TaskData* td) => buildPath(taskRoot,
			"tasks", td.tid.to!string, "worktree"),
		taskProducesCommitOutput: (string projectPath, string taskTypeName) => producesCommitOutput,
		prepareWorktreeForEdge: (int childTid, int parentTid, string workspace, string projectPath,
			WorktreeMode mode, bool captureHead) {
			auto worktree = buildPath(taskRoot, "tasks", childTid.to!string, "worktree");
			mkdirRecurse(worktree);
			auto allocator = new WorktreeAllocator(WorktreeAllocatorHost.init, new TreeTurns,
				(PreparedWorktree delegate() job) => resolve(job()));
			return allocator.prepare(WorktreePlan(assignWorktree ? childTid : 0, worktree), captureHead);
		},
		assignWorktree: (int childTid, int ownerTid) { tasks[childTid].worktreeTid = ownerTid; },
		linkWorktreeFiles: (const TaskData* td) {},
		shuttingDown: () => false,
		wakeSession: (int tid, TaskWakeWrite write) {
			if (tid == 1)
				return resolve().then(() => write(null));
			launchCalls++;
			tasks[tid].status = TaskStatus.active;
			if (tid == 4)
			{
				assert(tasks[tid].taskStartHead == expectedTaskStartHead);
				assert(persistedTaskStartHead == expectedTaskStartHead);
			}
			return reject!(void, Exception)(new TaskWakeFailed(new Exception("process launch should not run")));
		},

		sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
			const(ContentBlock)[] broadcastContent, const(CydoMeta)[] cydoMeta, string nonce, void delegate(TaskData*) commit) {
			assert(tid == 3,
				"startup failure should prevent sending the subtask prompt");
			if (commit !is null) commit(&tasks[tid]);
			tasks[tid].acceptTurn(claim);
			return resolve(SubmissionOutcome());
		},
		emitTaskReload: (int tid, TaskReloadReason reason) {},
		appendTaskDiagnostic: (int tid, string subject, string body) {},
		appendAndBroadcastRecoveryDeliveryDiagnostic: (int tid, string subject, string body) {
			assert(0, "recovery delivery must not fail in this test: " ~ subject ~ ": " ~ body);
		},
		taskAlive: (int tid) => false,
		afterWorkspacesSettled: lookup => resolve().then(lookup),
		placementsShareWorkspace: (aWorkspace, aProjectPath, bWorkspace, bProjectPath) => true,
		reactivateTask: (int tid) => resolve(),
		sendKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind,
			string body) {
			tasks[tid].acceptTurn(claim);
			return resolve(SubmissionOutcome());
		},
		sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
			const(CydoMeta)[] cydoMeta, string nonce, void delegate(TaskData*) commit) {
			assert(0, "results must reach the parent through its awaiting Task call, not a system message");
			return resolve(SubmissionOutcome());
		},
		persistAddTaskDep: &persistence.addTaskDep,
		persistReplaceTaskDepChild: (ulong, int, int) {},
		persistTaskDepResult: (ulong, int, string) {},
		persistRemoveTaskBatch: (ulong) {},
		loadTaskDeps: () => cast(PersistedBatch[]) null,
		loadQuestions: () => cast(QuestionRecord[]) null,
		persistInsertQuestion: (int, int, string) => ++lastQid,
		persistAnswerQuestion: (int, string) {},
		persistCancelQuestion: (int) {},
		persistRemindQuestion: (int) {},
		persistDeleteQuestion: (int) {},

		broadcastFocusHint: (int fromTid, int toTid) {},
		sendAskUserQuestionPrompt: (int tid, AskQuestion[] questions,
			string toolUseId, AskUserQuestionDraft draft) {},
		clearAskUserQuestionPrompt: (int tid) {},
		sendPermissionPrompt: (int tid, const PendingPermission pending) {},
		clearPermissionPrompt: (int tid) {},
		broadcastTaskCreated: (TaskCreatedMessage message) {
			foreach (batch; persistence.loadTaskDeps())
				assert(!batch.childTids.canFind(message.tid));
		},
		permissionSettings: (const TaskData*) => PermissionSettings.init,
		onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
	));

	auto makeTools = () => new CydoToolsImpl(backend, "1", new RecordingEnricher, new ToolCallCancellation);
	bool resolved;
	McpResult result;
	async({
		return makeTools().createTasks([
			TaskSpec("child startup", "child", "trigger child startup failure"),
		]);
	}).then((McpResult r) {
		resolved = true;
		result = r;
	});

	drainNextTicks();

	assert(resolved,
		"Task MCP call stayed pending after child session startup failure");
	assert(result.isError);
	auto batch = parseMailboxIncomingEvent!BatchResultEnvelope(result);
	assert(batch.tasks.length == 1);
	auto taskResult = jsonParse!TaskResult(batch.tasks[0].json);
	assert(taskResult.status == "error");
	assert(taskResult.summary == "");
	assert(taskResult.error.canFind("Failed to capture task start HEAD"));
	assert(tasks[2].status == "failed");
	assert(tasks[2].failureText.canFind("status"));
	assert(launchCalls == 0);
	assert(persistedTaskStartHead.length == 0);

	producesCommitOutput = false;
	taskTypes[1].output_type = [];
	assignWorktree = false;
	resolved = false;
	async({
		return makeTools().createTasks([
			TaskSpec("no worktree", "child", "launch without worktree"),
		]);
	}).then((McpResult r) {
		resolved = true;
		result = r;
	});
	drainNextTicks();
	assert(resolved);
	assert(launchCalls == 1);
	assert(tasks[3].taskStartHead.length == 0);
	assert(persistedTaskStartHead.length == 0);

	producesCommitOutput = true;
	taskTypes[1].output_type = [OutputType.commit];
	assignWorktree = true;
	auto worktree = buildPath(taskRoot, "tasks", nextTid.to!string, "worktree");
	mkdirRecurse(worktree);
	initTestRepo(gitEnv, worktree);
	checkedTestGit(["-C", worktree, "commit", "--allow-empty", "-qm", "base"]);
	expectedTaskStartHead = checkedTestGit(["-C", worktree, "rev-parse", "HEAD"]).strip;
	resolved = false;
	async({
		return makeTools().createTasks([
			TaskSpec("successful capture", "child", "launch with worktree"),
		]);
	}).then((McpResult r) {
		resolved = true;
		result = r;
	});
	drainNextTicks();
	assert(resolved);
	assert(tasks[4].taskStartHead == expectedTaskStartHead);
}

unittest
{
	import cydo.agent.resolver : resolveTaskAgentPolicy;
	import cydo.runtime.config : AgentConfig, CydoConfig;

	CydoConfig config;
	config.agents["work-claude"] = AgentConfig.init;
	config.agents["excluded"] = AgentConfig.init;
	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/tmp/project");
	tasks[1].taskType = "parent";
	tasks[1].agentName = "work-claude";

	TaskTypeDef parent;
	parent.name = "parent";
	parent.model_class = "large";
	parent.creatable_tasks = [CreatableTaskDef("child", "child",
		WorktreeMode.inherit, "", "", "")];

	TaskTypeDef child;
	child.name = "child";
	child.model_class = "large";
	child.agent = "{{ parent_agent_type }}";
	child.read_only = true;
	child.allowed_agents = typeof(child.allowed_agents)(["work-claude"], true);

	WorkflowToolsHost host;
	host.getTask = (int tid) {
		auto task = tid in tasks;
		return task is null ? null : &tasks[tid];
	};
	host.taskTypesForProject = (string projectPath) => [parent, child];
	host.resolveTaskAgent = (DjinjaTemplate requestedAgent, string parentAgent, string workspace) {
		return resolveAgent(requestedAgent, parentAgent, workspace);
	};
	host.resolveTaskAgentChoice = (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) {
		return resolveTaskAgentPolicy(config, type, workspace).typeAgent(agent, check);
	};

	auto backend = makeTestWorkflowToolsBackend(host);
	auto validated = backend.handleCreateTask("1", new RecordingEnricher, 0, "Child task", "child",
		"Implement it");
	assert(validated.prepare !is null);
	assert(!validated.error.isError);

	foreach (agent; ["", "unknown", "excluded"])
	{
		child.agent = format("{{ '%s' }}", agent);
		validated = backend.handleCreateTask("1", new RecordingEnricher, 0, "Child task", "child",
			"Implement it");
		assert(validated.prepare is null);
		assert(validated.error.isError && validated.error.structuredContent.json !is null);
		assert(validated.error.text.canFind(format("cannot use agent '%s'", agent)));
		assert(validated.error.text.canFind("allowed agents: [work-claude]"));
	}
	child.agent = "{{ undefined_agent_variable }}";
	validated = backend.handleCreateTask("1", new RecordingEnricher, 0, "Child task", "child",
		"Implement it");
	assert(validated.prepare is null);
	assert(validated.error.isError && validated.error.structuredContent.json !is null);
	assert(validated.error.text.canFind("undefined_agent_variable")
		&& validated.error.text.canFind("task type 'child' in workspace 'local'")
		&& validated.error.text.canFind("allowed agents: [work-claude]"));
}

version (unittest)
{
	import ae.net.asockets : onNextTick, socketManager;
	import ae.utils.promise : reject;
	import ae.utils.promise.await : async;
	import cydo.domain.storage.persistence : Persistence;
	import std.algorithm.searching : canFind;

	import cydo.foundation.testing : drainNextTicks;

	private CydoItemEnrichedEvent waitingEnrichment(CarrierWait waiting)
	{
		return CydoItemEnrichedEvent(waiting: Nullable!CarrierWait(waiting));
	}

	final class RecordingEnricher : ToolCallEnricher
	{
		CydoItemEnrichedEvent[] events;

		void enrich(CydoItemEnrichedEvent event)
		{
			assert(event.item_id.length == 0);
			events ~= event;
		}
	}

	final class BatchInvariantFixture
	{
		string projectPath;
		TaskTable ownedTasks;
		TaskTable* taskTable;
		@property ref TaskTable tasks() { return *taskTable; }
		Persistence persistence;
		TaskTypeDef[] taskTypes;
		SingletonDef[] singletons;
		UserEntryPointDef[][string] entryPointsByProject;
		string[][string] projectWorkspaces;
		UserTaskSpec[] createdUserTasks;
		int[] startedUserTids;
		string[] startedUserPrompts;
		Promise!SubmissionOutcome userTaskStartGate;
		size_t singletonForTaskCalls;
		int waitingToActiveTransitions;
		int activeToWaitingTransitions;
		int nextTid = 3;
		size_t sendCalls;
		int[] sentTids;
		int[] acceptedPreparedTids;
		bool failEnsure;
		bool shuttingDown;
		int integratorTid;
		size_t wakeCalls;
		int[2][] focusHints;
		Promise!void wakeGate;
		Promise!SubmissionOutcome preparedSendGate;
		string[] sentBodies;
		int[] sentSourceTids;
		string sendFailure;
		string[] diagnosticSubjects;
		string[] diagnosticBodies;
		int[] recoveryDiagnosticTids;
		string[] recoveryDiagnosticSubjects;
		string[] recoveryDiagnosticBodies;
		int reloadTid = -1;
		TaskReloadReason reloadReason;
		Promise!void reactivationGate;

		this(string root)
		{
			taskTable = &ownedTasks;
			projectPath = root ~ "/project";
			persistence = Persistence(":memory:", Durability.fast);
			TaskTypeDef parentType;
			parentType.name = "parent";
			parentType.agent = "fake";
			CreatableTaskDef childEdge;
			childEdge.name = "child";
			parentType.creatable_tasks = [childEdge];
			ContinuationDef handoff;
			handoff.task_type = "child";
			parentType.continuations["continue"] = handoff;
			ContinuationDef keepContext;
			keepContext.task_type = "child";
			keepContext.keep_context = true;
			parentType.continuations["keep"] = keepContext;
			TaskTypeDef childType;
			childType.name = "child";
			childType.agent = "fake";
			childType.read_only = true;
			taskTypes = [parentType, childType];

			tasks[1] = TaskData(1, "local", projectPath);
			tasks[1].taskType = "parent";
			tasks[1].agentName = "fake";
			tasks[1].status = TaskStatus.active;
			tasks[1].firstSubmissionAccepted = true;
			tasks[2] = TaskData(2, "local", projectPath);
			tasks[2].taskType = "child";
			tasks[2].agentName = "fake";
			tasks[2].parentTid = 1;
			tasks[2].status = TaskStatus.active;
			tasks[2].firstSubmissionAccepted = true;

		}

		void offerUserEntryPoint(bool default_ = true)
		{
			taskTypes[0].creatable_entry_points = [CreatableEntryPointDef("review", default_: default_)];
			entryPointsByProject[tasks[1].projectPath] = [
				UserEntryPointDef("review", "child", "Review"),
				UserEntryPointDef("other", "child", "Other"),
			];
		}

		// Seed a held batch without registering an awaiting MCP call.
		BatchHandle createHeldBatch(WorkflowToolsBackend backend, int parentTid, int[] childTids)
		{
			BatchHandle handle;
			string error;
			assert(backend.batchRegistry_.create(parentTid, childTids, handle, error), error);
			foreach (ordinal, tid; childTids)
				persistence.addTaskDep(parentTid, tid, handle.batchId, ordinal);
			return handle;
		}

		WorkflowToolsBackend makeBackend()
		{
			import cydo.workflow.system_message_normalizer : SystemMessageNormalizer, SystemMessageNormalizerHost;

			auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);
			WorkflowToolsBackend backend;
			backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
				canReceiveAsk: (int tid) => tasks[tid].status != TaskStatus.importable,
				validateContinuationLaunch: (const TaskData*, const TaskTypeDef, const TaskOverrides) {},
				validateStoredTemplateOverrides: (const TaskData*, const TaskOverrides, bool) {},
				taskTable: () => taskTable,
				getTask: (int tid) {
					auto task = tid in tasks;
					return withTestProcessQueue(task);
				},
				createTask: (string workspace, string projectPath, string agentName) {
					auto tid = nextTid++;
					tasks[tid] = TaskData(tid, workspace, projectPath);
					tasks[tid].agentName = agentName;
					return tid;
				},
				reserveTask: (string workspace, string projectPath, string agentName) => nextTid++,
				registerReservedTask: (int tid, string workspace, string projectPath, string agentName) {
					tasks[tid] = TaskData(tid, workspace, projectPath);
					tasks[tid].agentName = agentName;
				},
				persistTaskType: (int tid, string taskType) {},
				persistWorkflowAssignment: (int tid, string description) {},
				persistParentTid: (int tid, int parentTid) {},
				persistRelationType: (int tid, string relationType) {},
				persistTitle: (int tid, string title) {},
				persistNeedsAttention: (int tid, bool needsAttention) {},
				persistLastActive: (int tid, long lastActive) {},
				taskTypesForProject: (string projectPath) => taskTypes,
				entryPointsForProject: (string projectPath) => entryPointsByProject.get(projectPath, null),
				afterWorkspacesSettled: lookup => resolve().then(lookup),
				workspacesWithProject: (string projectPath) => projectWorkspaces.get(projectPath, null),
				createUserTask: (UserTaskSpec spec) {
					createdUserTasks ~= spec;
					return nextTid++;
				},
				startUserTask: (int tid, string prompt) {
					assert(userTaskStartGate !is null, "Unexpected startUserTask call");
					startedUserTids ~= tid;
					startedUserPrompts ~= prompt;
					return userTaskStartGate;
				},
				singletonsForProject: (string projectPath) => singletons,
				promptSearchPath: (string projectPath) => cast(string[]) null,
				treeReadOnlyForProject: (string projectPath) => cast(bool[string]) null,
				resolveTaskAgent: (DjinjaTemplate requestedAgent, string parentAgent, string workspace) => "fake",
				resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) => agent,
				taskSystemPromptForMessage: (const TaskData* task, const(TaskTypeDef)* typeDef, Nullable!string sourceOverride) => "",
				placementsShareWorkspace: (aWorkspace, aProjectPath, bWorkspace, bProjectPath) => true,
				systemKeyword: () => "SYSTEM",
				readPromptFile: (string relativePath, string projectPath,
					string[string] vars) {
					if (relativePath == "prompts/created_by_task.md")
						return vars["prompt"] ~ "\n\n---\nThis task description was written by another task "
							~ "(`tid` " ~ vars["creator_tid"] ~ ") using mcp__cydo__CreateTask, not by the user.\n";
					if (relativePath == "prompts/aborted_tool_call_accepted.md")
						return vars["result"];
					return vars[relativePath == "prompts/sub_task_waiting_for_answer.md"
						? "question" : "message"];
				},
				buildKnownSystemMessageMeta: &normalizer.buildKnownSystemMessageMeta,
				taskDir: (int tid, string workspace, string projectPath) => "",
				outputPath: (const TaskData* task) => "",
				worktreePath: (const TaskData* task) => "",
				taskProducesCommitOutput: (string projectPath, string taskType) => false,
				linkWorktreeFiles: (const TaskData* td) {},
				shuttingDown: () => shuttingDown,
				workDirectory: (const TaskData* task) => task.projectPath,
				singletonForTask: (int tid, string name, Exception delegate() beforeWrite) {
					singletonForTaskCalls++;
					assert(tid == 1 && name == "integrator");
					return resolve(integratorTid);
				},
				wakeSession: (int tid, TaskWakeWrite write) {
					wakeCalls++;
						if (tasks[tid].status == TaskStatus.pending)
						tasks[tid].status = TaskStatus.active;
					if (failEnsure)
						return reject!(void, Exception)(new TaskWakeFailed(new Exception("wake failed")));
					if (wakeGate !is null) return wakeGate.then(() => write(null));
					return resolve().then(() => write(null));
				},

				sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
					const(ContentBlock)[] broadcastContent,
					const(CydoMeta)[] cydoMeta, string nonce, void delegate(TaskData*) commit) {
					sendCalls++;
					if (sendFailure.length > 0)
						return resolve(SubmissionOutcome(new Exception(sendFailure)));
					if (commit !is null) commit(&tasks[tid]);
					tasks[tid].acceptTurn(claim);
					return resolve(SubmissionOutcome());
				},
				emitTaskReload: (int tid, TaskReloadReason reason) {
					reloadTid = tid;
					reloadReason = reason;
				},
				appendTaskDiagnostic: (int tid, string subject, string body) {
					diagnosticSubjects ~= subject;
					diagnosticBodies ~= body;
				},
				appendAndBroadcastRecoveryDeliveryDiagnostic:
					(int tid, string subject, string body) {
						recoveryDiagnosticTids ~= tid;
						recoveryDiagnosticSubjects ~= subject;
						recoveryDiagnosticBodies ~= body;
					},
				transitionTask: (int tid, TaskStatus expectedFrom,
					TaskStatus to,
					TaskNotificationChange notification) {
					assert(tasks[tid].status == expectedFrom);
					if (expectedFrom == TaskStatus.waiting
						&& to == TaskStatus.active)
						waitingToActiveTransitions++;
					if (expectedFrom == TaskStatus.active && to == TaskStatus.waiting)
						activeToWaitingTransitions++;
					tasks[tid].status = to;
				},
				transitionTaskFrom: (int tid, TaskStatus[] expectedFrom,
					TaskStatus to,
					TaskNotificationChange notification) {
					bool allowed;
					foreach (from; expectedFrom)
						allowed = allowed || tasks[tid].status == from;
					assert(allowed);
					tasks[tid].status = to;
				},
				persistResultText: (int tid, string resultText) {},
				persistTaskStartHead: (int tid, string taskStartHead) {},
				touchTask: (int tid) {},
				taskAlive: (int tid) => (tid in tasks) !is null,
				broadcastFocusHint: (int fromTid, int toTid) {
					focusHints ~= [fromTid, toTid];
				},

				persistAddTaskDep: &persistence.addTaskDep,
				persistReplaceTaskDepChild: &persistence.replaceTaskDepChild,
				persistTaskDepResult: &persistence.setTaskDepResult,
				persistRemoveTaskBatch: &persistence.removeTaskBatch,
				loadTaskDeps: &persistence.loadTaskDeps,
				loadQuestions: &persistence.loadQuestions,
				persistInsertQuestion: &persistence.insertQuestion,
				persistAnswerQuestion: &persistence.answerQuestion,
				persistCancelQuestion: &persistence.cancelQuestion,
				persistRemindQuestion: &persistence.remindQuestion,
				persistDeleteQuestion: &persistence.deleteQuestion,
				broadcastTaskCreated: (TaskCreatedMessage message) {},
				sendKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind,
					string body) {
					tasks[tid].acceptTurn(claim);
					return resolve(SubmissionOutcome());
				},
				sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim,
					const(ContentBlock)[] blocks, const(CydoMeta)[] cydoMeta, string nonce, void delegate(TaskData*) commit) {
					sendCalls++;
					sentTids ~= tid;
					foreach (block; blocks) sentBodies ~= block.text;
					foreach (ref meta; cydoMeta) sentSourceTids ~= meta.tid;
					return (preparedSendGate is null ? resolve(SubmissionOutcome()) : preparedSendGate).then((SubmissionOutcome outcome) {
						auto mapping = backend.host_.sessionForTask;
						bool ownsTarget = (mapping is null ? null : mapping(tid)) is target;
						if (outcome.rejection is null && ownsTarget)
							acceptedPreparedTids ~= tid;
						return receiveForTest(&tasks[tid], claim, outcome, ownsTarget, commit);
					});
				},
				sendAskUserQuestionPrompt: (int tid, AskQuestion[] questions,
					string toolUseId, AskUserQuestionDraft draft) {},
				clearAskUserQuestionPrompt: (int tid) {},
				sendPermissionPrompt: (int tid, const PendingPermission pending) {},
				clearPermissionPrompt: (int tid) {},
				permissionSettings: (const TaskData*) => PermissionSettings.init,
				onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
			));
			return backend;
		}
	}
}

version (unittest) WorkflowToolsBackend makeTestWorkflowToolsBackend(WorkflowToolsHost host)
{
	if (host.admitProjects is null)
		host.admitProjects = paths => resolve();
	if (host.projectRepo is null)
		host.projectRepo = path => path.length ? probeProjectRepo(path) : ProjectRepoResolution("", false);
	if (host.liveToolCalls is null)
		host.liveToolCalls = new LiveToolCalls(LiveToolCallsHost(
			appendTaskEvent: (int, TranslatedEvent) {},
			historyGeneration: (int) => 0,
		));
	if (host.taskAgent is null)
		host.taskAgent = (int) => TaskAgent.init;
	if (host.activateRunningTurn is null)
		host.activateRunningTurn = (int) => false;
	if (host.bindTaskAgent is null)
		host.bindTaskAgent = (int) {};
	if (host.validateContinuationLaunch is null)
		host.validateContinuationLaunch = (const TaskData*, const TaskTypeDef, const TaskOverrides) {};
	if (host.resolveTaskAgentChoice is null)
		host.resolveTaskAgentChoice = (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) => agent;
	if (host.acquireTreeTurn is null)
	{
		auto turns = new TreeTurns;
		host.acquireTreeTurn = &turns.acquire;
		host.releaseTreeTurn = &turns.release;
	}
	if (host.prepareWorktreeForEdge is null)
		host.prepareWorktreeForEdge = (int childTid, int parentTid, string workspace, string projectPath, WorktreeMode mode, bool captureHead) => resolve(PreparedWorktree.init);
	if (host.assignWorktree is null)
		host.assignWorktree = (int, int ownerTid) { assert(ownerTid == 0); };
	if (host.taskCreationRefusal is null)
		host.taskCreationRefusal = (string workspace, string projectPath) => null;
	if (host.unresolvedProjectRefusal is null)
		host.unresolvedProjectRefusal = (string projectPath) => null;
	if (host.findExistingSingleton is null)
		host.findExistingSingleton = (int callerTid, string name) => 0;
	if (host.outputPath is null)
		host.outputPath = (const TaskData*) => null;
	if (host.claimTurn is null)
		host.claimTurn = (int tid, TurnPurpose purpose) => host.getTask(tid).claimTurn(purpose);
	auto backend = new WorkflowToolsBackend(host);
	if (host.settleClaim is null)
		backend.host_.settleClaim = (int tid, TurnClaim claim, SubmissionOutcome outcome) {
			auto task = host.getTask(tid);
			if (task is null || claim.accepted || !task.releaseTurn(claim))
				return;
			backend.pump(tid);
		};
	return backend;
}

version (unittest) LaunchedTask delegate() prepareTestTask(ValidatedTask validated)
{
	LaunchedTask delegate() launch;
	validated.prepare().then((LaunchedTask delegate() ready) { launch = ready; });
	drainNextTicks();
	assert(launch !is null);
	return launch;
}

version (unittest) package(cydo) T parseMailboxIncomingEvent(T)(McpResult result)
{
	return result.text.jsonParse!CarrierResult.incoming_event.json.jsonParse!T;
}

version (unittest) package(cydo) void advanceSubtaskResultToDelivery()
{
	import ae.net.asockets : socketManager;

	// Advance assembly and commit, leaving the carrier's result callback queued.
	auto handlers = &__traits(getMember, socketManager, "nextTickHandlers");
	handlers.drain();
	handlers.drain();
}

version (unittest) private final class GatedBatchProbes
{
	import cydo.workflow.tasks.subtask_delivery : SubtaskResultFacts;

	private Promise!void[] gates;
	int[] persistedChildren;
	Exception probeFailure;

	this(WorkflowToolsBackend backend)
	{
		backend.subtaskResultDelivery_ = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
			projectRepo: backend.host_.projectRepo,
			getTask: backend.host_.getTask,
			outputPath: backend.host_.outputPath,
			worktreePath: backend.host_.worktreePath,
			taskProducesCommitOutput: backend.host_.taskProducesCommitOutput,
			runProbe: (SubtaskResultFacts delegate() job) {
				auto gate = new Promise!void;
				gates ~= gate;
				return gate.then(() {
					try
						return job();
					catch (Exception error)
					{
						probeFailure = error;
						throw error;
					}
				});
			},
		));
		auto persist = backend.host_.persistTaskDepResult;
		backend.host_.persistTaskDepResult = (ulong batchId, int tid, string json) {
			persistedChildren ~= tid;
			persist(batchId, tid, json);
		};
	}

	size_t started() const { return gates.length; }

	void release(size_t probe)
	{
		gates[probe].fulfill();
		drainNextTicks();
	}
}

version (unittest) private void addBatchProbeSibling(BatchInvariantFixture f, TaskStatus status)
{
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.tasks[3].parentTid = 1;
	f.tasks[3].status = status;
	f.tasks[3].resultText = "third task";
}

version (unittest) private JSONFragment[] readBatchProbeEnvelope(WorkflowToolsBackend b, BatchHandle handle)
{
	assert(b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, handle.batchId)]);
	McpResult delivered;
	b.awaitEvent(1, new RecordingEnricher)
		.then((McpResult result) { delivered = result; }).ignoreResult();
	drainNextTicks();
	assert(!delivered.isError);
	return parseMailboxIncomingEvent!BatchResultEnvelope(delivered).tasks;
}

@("An idle parent waits for a committing batch without claiming a turn")
unittest
{
	import cydo.workflow.sessions.task_runner : DeferredExitTestSession;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	auto b = f.makeBackend();
	auto probes = new GatedBatchProbes(b);
	AgentSession session = new DeferredExitTestSession;
	b.host_.sessionForTask = (int tid) => tid == 1 ? session : null;
	b.host_.wakeSession = (int tid, TaskWakeWrite write) {
		assert(tid == 1 && !session.inputClosed);
		++f.wakeCalls;
		return resolve().then(() => write(session));
	};
	f.createHeldBatch(b, 1, [2]);
	assert(!b.pump(1));
	f.tasks[2].resultText = "gated batch result";
	assert(b.finalizeCompletedSubTask(2));
	assert(probes.started == 1 && probes.persistedChildren.length == 0);

	f.tasks[1].observeTurn();
	assert(!b.pump(1));
	f.tasks[1].closeTurnForTest();
	f.tasks[1].treeKilled = true;
	assert(!b.pump(1));
	f.tasks[1].treeKilled = false;
	assert(b.pump(1));
	assert(f.tasks[1].turns.quiescent && b.mailbox(1).empty);
	assert(f.wakeCalls == 0 && f.sendCalls == 0);

	probes.release(0);
	assert(probes.persistedChildren == [2]);
	assert(f.wakeCalls == 1 && f.sendCalls == 1 && f.acceptedPreparedTids == [1]);
	assert(f.tasks[1].turns.turnOpen && f.sentBodies[0].canFind("gated batch result"));
	assert(f.persistence.loadTaskDeps().length == 0);
}

@("Batch probes may finish out of order while results keep registration order")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[2].status = TaskStatus.completed;
	f.tasks[2].resultText = "second task";
	addBatchProbeSibling(f, TaskStatus.completed);
	auto b = f.makeBackend();
	auto probes = new GatedBatchProbes(b);
	auto handle = f.createHeldBatch(b, 1, [2, 3]);

	assert(b.recordChildTerminal(2));
	assert(b.recordChildTerminal(3));
	assert(probes.started == 2 && probes.persistedChildren.length == 0);
	probes.release(1);
	assert(b.mailbox(1).empty && !b.batchRegistry_.complete(handle));
	assert(b.describeWait(1).batches == [WaitingBatch(handle.batchId, null, 2)]);
	assert(probes.persistedChildren == [3]);

	probes.release(0);
	assert(probes.persistedChildren == [3, 2]);
	auto deps = f.persistence.loadTaskDeps();
	assert(deps.length == 1 && deps[0].childTids == [2, 3]);
	auto results = readBatchProbeEnvelope(b, handle);
	assert(results.length == 2);
	foreach (slot, tid; [2, 3])
	{
		assert(results[slot].json == deps[0].results[slot]);
		assert(results[slot].json.jsonParse!TaskResult.tid == tid);
	}
}

@("Repeated terminal notifications share one pending batch probe")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[2].status = TaskStatus.completed;
	f.tasks[2].resultText = "completed";
	auto b = f.makeBackend();
	auto probes = new GatedBatchProbes(b);
	auto handle = f.createHeldBatch(b, 1, [2]);

	assert(b.recordChildTerminal(2));
	assert(b.recordChildTerminal(2));
	drainNextTicks();
	assert(probes.started == 1 && probes.persistedChildren.length == 0);

	probes.release(0);
	assert(probes.started == 1 && probes.persistedChildren == [2]);
	assert(b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, handle.batchId)]);
}

@("Batch registration awaits probes for children that already finished")
unittest
{
	foreach (mixed; [false, true])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		f.tasks[2].status = TaskStatus.completed;
		f.tasks[2].resultText = "completed before registration";
		auto launched = [LaunchedTask(2)];
		if (mixed)
		{
			addBatchProbeSibling(f, TaskStatus.active);
			f.tasks[3].firstSubmissionAccepted = true;
			launched ~= LaunchedTask(3);
		}
		auto b = f.makeBackend();
		auto probes = new GatedBatchProbes(b);
		auto handle = BatchHandle(1, 2);
		McpResult[] delivered;
		b.registerBatchAndAwait("1", new RecordingEnricher, launched, new ToolCallCancellation)
			.then((McpResult result) { delivered ~= result; }).ignoreResult();
		drainNextTicks();
		assert(probes.started == 1);
		assert(delivered.length == 0 && !b.batchRegistry_.complete(handle));

		if (mixed)
		{
			assert(b.finalizeCompletedSubTask(3));
			assert(probes.started == 2);
			probes.release(1);
			assert(probes.persistedChildren == [3]);
			assert(delivered.length == 0 && !b.batchRegistry_.complete(handle));
		}

		probes.release(0);
		assert(delivered.length == 1 && !delivered[0].isError);
		auto envelope = parseMailboxIncomingEvent!BatchResultEnvelope(delivered[0]);
		assert(envelope.tasks.length == launched.length);
		foreach (slot, child; launched)
		{
			auto result = envelope.tasks[slot].json.jsonParse!TaskResult;
			assert(result.tid == child.childTid);
			assert(result.summary == f.tasks[child.childTid].resultText);
		}
	}
}

@("A batch probe delivers the summary captured when its child finished")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[2].resultText = "terminal summary";
	auto b = f.makeBackend();
	auto probes = new GatedBatchProbes(b);
	McpResult delivered;
	b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation)
		.then((McpResult result) { delivered = result; }).ignoreResult();

	assert(b.finalizeCompletedSubTask(2));
	assert(probes.started == 1 && probes.persistedChildren.length == 0);
	f.tasks[2].resultText = "updated summary";
	probes.release(0);

	assert(!delivered.isError);
	auto envelope = parseMailboxIncomingEvent!BatchResultEnvelope(delivered);
	assert(envelope.tasks.length == 1);
	assert(envelope.tasks[0].json.jsonParse!TaskResult.summary == "terminal summary");
}

@("A pending batch probe cannot persist or deliver after abandonment")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[2].status = TaskStatus.completed;
	f.tasks[2].resultText = "completed before abandonment";
	auto b = f.makeBackend();
	auto probes = new GatedBatchProbes(b);
	f.createHeldBatch(b, 1, [2]);

	assert(b.recordChildTerminal(2));
	assert(probes.started == 1 && probes.persistedChildren.length == 0);
	b.abandonTreeWork(1);
	probes.release(0);

	assert(probes.persistedChildren.length == 0);
	assert(b.mailbox(1).empty);
	assert(f.persistence.loadTaskDeps().length == 0);
}

@("Archiving after subtree Kill discards a failed result probe")
unittest
{
	import cydo.foundation.client : Client;
	import cydo.workflow.sessions.task_runner : MemoryExitFixture;
	import cydo.workflow.workspace.archive_manager :
		ArchiveManager, ArchiveManagerHost, ArchiveQueueFixture, ArchiveTaskSnapshot, archiveTaskSnapshot;
	import std.file : exists;
	import std.string : startsWith;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("claimed-archive");
	auto checkout = new ArchiveQueueFixture(gitEnv, scratch.path);
	checkout.addTask(2, 1);
	auto path = checkout.worktreePath(2);
	auto start = checkedTestGit(["-C", path, "rev-parse", "HEAD"]).strip;
	checkedTestGit(["-C", path, "switch", "-c", "cydo/2"]);
	checkedTestGit(["-C", path, "commit", "--allow-empty", "-qm", "child commit"]);

	auto f = new BatchInvariantFixture(scratch.path);
	auto sessions = new MemoryExitFixture(scratch.path, TaskStatus.active,
		"parent-session", false, false, f.taskTable);
	f.tasks[1].projectPath = checkout.repoDir;
	f.tasks[2].projectPath = checkout.repoDir;
	f.tasks[2].worktreeTid = 2;
	f.tasks[2].taskStartHead = start;
	f.tasks[2].resultText = "terminal success";
	auto b = f.makeBackend();
	b.host_.worktreePath = (const TaskData* task) => path;
	b.host_.taskProducesCommitOutput = (string projectPath, string taskType) => true;
	auto probes = new GatedBatchProbes(b);
	f.createHeldBatch(b, 1, [2]);
	assert(b.finalizeCompletedSubTask(2));
	assert(probes.started == 1 && b.pendingBatchParent(2) == 1);
	assert(exists(path));

	string[] errors;
	auto manager = new ArchiveManager(ArchiveManagerHost(
		sharedTmpBase: scratch.path,
		tryGetTask: (int tid, out ArchiveTaskSnapshot task) {
			task = archiveTaskSnapshot(f.tasks[tid], false);
			return true;
		},
		snapshotTasks: () {
			ArchiveTaskSnapshot[int] tasks;
			foreach (tid; [1, 2])
				tasks[tid] = archiveTaskSnapshot(f.tasks[tid], false);
			return tasks;
		},
		tryTaskDir: (int tid, string workspace, string projectPath) => checkout.taskDirs[tid],
		updateTaskState: (int tid, bool archived, bool archiving) {
			f.tasks[tid].archived = archived;
			f.tasks[tid].archiving = archiving;
			return true;
		},
		persistArchived: (int tid, bool archived) {},

		sendAsyncError: (Client _, int tid, string message) { errors ~= message; },
		markArchiveQueued: (int tid, bool goal) { f.tasks[tid].archiving = true; },
		pendingBatchParent: &b.pendingBatchParent,
	), new TreeTurns);
	manager.handleSetArchived(null, 2, true);
	drainNextTicks();
	assert(errors.length == 1 && errors[0].canFind("has not received its result"));
	assert(exists(path) && !f.tasks[2].archived);
	errors = null;

	auto runner = sessions.runner;
	runner.host_.snapshotTaskIds = () => [1, 2];
	runner.host_.abandonTreeWork = &b.abandonTreeWork;
	runner.host_.hasLiveBatchOwner = &b.hasLiveBatchOwner;
	runner.host_.recordChildTerminal = &b.recordChildTerminal;
	assert(runner.killTaskTree(1, (int) => true).length == 0);
	drainNextTicks();
	assert(f.tasks[1].treeKilled && f.tasks[2].treeKilled);
	assert(f.persistence.loadTaskDeps().length == 0 && b.pendingBatchParent(2) == 0);

	manager.handleSetArchived(null, 2, true);
	socketManager.loop();
	assert(errors.length == 0 && f.tasks[2].archived && !exists(path));
	probes.release(0);
	assert(probes.probeFailure !is null
		&& probes.probeFailure.msg.startsWith("Failed to collect commits for task 2 (git status 128): "));
	assert(probes.persistedChildren.length == 0 && b.mailbox(1).empty && f.sentTids.length == 0);
	assert(f.persistence.loadTaskDeps().length == 0);
}

@("A failed result probe for a claimed child fails fast")
unittest
{
	import std.exception : collectException;
	import std.file : mkdirRecurse;
	import std.string : startsWith;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("claimed-probe");
	auto f = new BatchInvariantFixture(scratch.path);
	mkdirRecurse(f.projectPath);
	initTestRepo(gitEnv, f.projectPath);
	checkedTestGit(["-C", f.projectPath, "commit", "--allow-empty", "-qm", "base"]);
	f.tasks[2].worktreeTid = 2;
	f.tasks[2].taskStartHead = "missing-start-object";
	auto b = f.makeBackend();
	b.host_.worktreePath = (const TaskData*) => f.projectPath;
	b.host_.taskProducesCommitOutput = (string projectPath, string taskType) => true;
	auto probes = new GatedBatchProbes(b);
	f.createHeldBatch(b, 1, [2]);
	assert(b.finalizeCompletedSubTask(2));

	auto failure = collectException(probes.release(0));
	assert(failure !is null && failure is probes.probeFailure);
	assert(failure.msg.startsWith("Failed to collect commits for task 2 (git status 128): "));
	assert(b.pendingBatchParent(2) == 1 && b.mailbox(1).empty);
	assert(probes.persistedChildren.length == 0);
}

@("Deleting a pending sibling keeps a claimed result pending after its slot shifts")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[2].status = TaskStatus.completed;
	f.tasks[2].resultText = "surviving child";
	addBatchProbeSibling(f, TaskStatus.pending);
	auto b = f.makeBackend();
	auto probes = new GatedBatchProbes(b);
	// Put the legacy pending child first so deletion moves the claimed slot.
	auto handle = f.createHeldBatch(b, 1, [3, 2]);

	assert(b.recordChildTerminal(2));
	assert(probes.started == 1);
	assert(b.pendingBatchParent(2) == 1 && !b.hasLiveBatchOwner(2));
	b.removeDeletedBatchChild(3);
	drainNextTicks();
	assert(!b.hasBatchChild(3) && b.pendingBatchParent(2) == 1);
	assert(b.mailbox(1).empty && !b.batchRegistry_.complete(handle));

	probes.release(0);
	assert(probes.persistedChildren == [2]);
	auto results = readBatchProbeEnvelope(b, handle);
	assert(results.length == 1);
	auto slot = results[0].json.jsonParse!TaskResult;
	assert(slot.tid == 2 && slot.summary == "surviving child");
}

@("Startup reuses stored results and probes terminal children with unrecorded results")
unittest
{
	import cydo.workflow.tasks.subtask_delivery : parseRecoveredBatchResults;

	foreach (restart; [false, true])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].status = TaskStatus.waiting;
		f.tasks[2].status = TaskStatus.completed;
		f.tasks[2].resultText = "changed since recording";
		addBatchProbeSibling(f, TaskStatus.completed);
		auto handle = BatchHandle(1, 2);
		auto stored = TaskResult(summary: "original stored summary", tid: 2);
		auto storedJson = toJson(stored);
		f.persistence.addTaskDep(1, 2, handle.batchId, 0);
		f.persistence.addTaskDep(1, 3, handle.batchId, 1);
		f.persistence.setTaskDepResult(handle.batchId, 2, storedJson);
		f.wakeGate = new Promise!void;

		auto b = f.makeBackend();
		auto probes = new GatedBatchProbes(b);
		b.rebuildWaits();
		b.pumpRestoredMailboxes();
		drainNextTicks();
		assert(probes.started == 1 && probes.persistedChildren.length == 0);
		assert(b.mailbox(1).empty && !b.batchRegistry_.complete(handle));
		assert(f.wakeCalls == 0);
		assert(f.persistence.loadTaskDeps()[0].results == [storedJson, ""]);

		auto interrupted = probes;
		if (restart)
		{
			// A process restart discards the original in-flight callback.
			b = f.makeBackend();
			probes = new GatedBatchProbes(b);
			b.rebuildWaits();
			b.pumpRestoredMailboxes();
			drainNextTicks();
			assert(probes.started == 1 && probes.persistedChildren.length == 0);
			assert(b.mailbox(1).empty && !b.batchRegistry_.complete(handle));
			assert(f.wakeCalls == 0);
		}

		probes.release(0);
		assert(probes.persistedChildren == [3]);
		if (restart)
			assert(interrupted.persistedChildren.length == 0);
		assert(f.wakeCalls == 1);
		assert(b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, handle.batchId)]);
		auto deps = f.persistence.loadTaskDeps();
		assert(deps.length == 1 && deps[0].childTids == [2, 3]);
		assert(deps[0].results[0] == storedJson);
		auto recorded = deps[0].results[1].jsonParse!TaskResult;
		assert(recorded.tid == 3 && recorded.summary == "third task");

		f.wakeGate.fulfill();
		drainNextTicks();
		assert(f.sentTids == [1] && f.sentBodies.length == 1);
		assert(parseRecoveredBatchResults(f.sentBodies[0]) == [stored, recorded]);
	}
}

version (unittest) private auto mailboxIncomingEvent(McpResult result)
{
	import std.json : parseJSON;

	return parseJSON(result.text)["incoming_event"];
}

@("Overlapping Task calls each return their own batch")
unittest
{
	foreach (completionOrder; [[2, 3], [3, 2]])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		auto b = f.makeBackend();

		McpResult[][2] results;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation)
			.then((McpResult result) { results[0] ~= result; }).ignoreResult();
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(3)], new ToolCallCancellation)
			.then((McpResult result) { results[1] ~= result; }).ignoreResult();
		drainNextTicks();
		assert(results[0].length == 0 && results[1].length == 0 && b.describeWait(1).batches.length == 2);

		foreach (completedBefore, tid; completionOrder)
		{
			f.tasks[tid].resultText = "batch reaches its own carrier";
			assert(b.finalizeCompletedSubTask(tid));
			drainNextTicks();
			assert(results[0].length + results[1].length == completedBefore + 1);
			auto delivered = results[tid - 2];
			assert(delivered.length == 1 && !delivered[0].isError);
			assert(mailboxIncomingEvent(delivered[0])["tasks"][0]["tid"].integer == tid);
			auto carrier = delivered[0].text.jsonParse!CarrierResult;
			assert(carrier.result.isNull && carrier.note is null && carrier.interruption is null);
			b.onToolCallDelivered("1", delivered[0]);
			assert(f.persistence.loadTaskDeps().length == 1 - completedBefore);
		}
	}
}

@("A woken carrier's note says a multi-task batch's results arrive together")
unittest
{
	import std.json : parseJSON;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	f.tasks[4] = TaskData(4, "local", f.projectPath);
	f.tasks[4].status = TaskStatus.active;
	f.tasks[4].firstSubmissionAccepted = true;
	auto b = f.makeBackend();

	McpResult[] first, second;
	b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2), LaunchedTask(3)],
		new ToolCallCancellation).then((McpResult result) { first ~= result; }).ignoreResult();
	b.handleAsk("4", new RecordingEnricher, "wake parent", 1, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(first.length == 1);
	auto payload = parseJSON(first[0].text);
	assert(payload.object.length == 2);
	assert(payload["result"].object.length == 3);
	assert(payload["result"]["tasks"] == parseJSON(`[2,3]`));
	assert(payload["result"]["status"].str == "in_progress");
	assert(payload["result"]["note"].str ==
		"Sub-tasks 2 and 3 have started. Their results arrive together once all of them have finished, and will be returned by a later blocking Ask or Answer call, "
		~ "or delivered to you as a system message when you end your turn. "
		~ "Ending your turn does not end your task while they are pending.");
	b.onToolCallDelivered("1", first[0]);

	b.handleAnswer("1", new RecordingEnricher, parseMailboxIncomingEvent!QuestionResult(first[0]).qid, "reply")
		.then((McpResult result) { second ~= result; }).ignoreResult();
	f.tasks[2].resultText = "first of the pair";
	assert(b.finalizeCompletedSubTask(2));
	f.tasks[3].resultText = "second of the pair";
	assert(b.finalizeCompletedSubTask(3));
	drainNextTicks();
	assert(second.length == 1 && !second[0].isError, second.length ? second[0].text : "no result");
	assert(mailboxIncomingEvent(second[0])["tasks"].array.length == 2);
	b.onToolCallDelivered("1", second[0]);
	assert(f.persistence.loadTaskDeps().length == 0);
}

@("A later Task call does not return an earlier batch's result")
unittest
{
	foreach (idleDelivery; [false, true])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		auto b = f.makeBackend();
		auto earlier = f.createHeldBatch(b, 1, [2]);

		McpResult taskResult, nextResult;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(3)], new ToolCallCancellation)
			.then((McpResult result) { taskResult = result; }).ignoreResult();
		drainNextTicks();
		f.tasks[2].resultText = "earlier batch result";
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		assert(taskResult.text is null);
		assert(b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, earlier.batchId)]);

		if (!idleDelivery)
		{
			b.awaitEvent(1, new RecordingEnricher)
				.then((McpResult result) { nextResult = result; }).ignoreResult();
			drainNextTicks();
			assert(!nextResult.isError && mailboxIncomingEvent(nextResult)["tasks"][0]["tid"].integer == 2);
			b.onToolCallDelivered("1", nextResult);
		}
		else
		{
			assert(f.sendCalls == 0 && b.batchRegistry_.exists(earlier));
			f.tasks[1].closeTurnForTest();
			assert(b.pump(1));
			drainNextTicks();
			assert(f.sendCalls == 1 && f.sentBodies[0].canFind("earlier batch result"));
			assert(taskResult.text is null);
		}

		f.tasks[3].resultText = "later batch result";
		assert(b.finalizeCompletedSubTask(3));
		drainNextTicks();
		assert(!taskResult.isError && mailboxIncomingEvent(taskResult)["tasks"][0]["tid"].integer == 3);
		b.onToolCallDelivered("1", taskResult);
		assert(b.mailbox(1).empty && !b.batchRegistry_.hasBatches(1));
	}
}

@("Ask result can be ready after its own answer races behind a failed batch")
unittest
{
	import std.json : parseJSON;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	auto b = f.makeBackend();
	f.createHeldBatch(b, 1, [2]);

	McpResult[] asked, follow;
	McpResult question;
	b.handleAsk("1", new RecordingEnricher, "speech — 東京?", 3, new ToolCallCancellation)
		.then((McpResult result) { asked ~= result; }).ignoreResult();
	b.awaitEvent(3, new RecordingEnricher)
		.then((McpResult result) { question = result; }).ignoreResult();
	drainNextTicks();
	auto qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
	b.onToolCallDelivered("3", question);
	assert(asked.length == 0);
	f.tasks[2].status = TaskStatus.failed;
	f.tasks[2].resultText = "failed batch first";
	assert(b.recordChildTerminal(2));
	advanceSubtaskResultToDelivery();
	b.handleAnswer("3", new RecordingEnricher, qid, "own answer second").ignoreResult();
	drainNextTicks();
	assert(asked.length == 1 && asked[0].isError);
	auto payload = parseJSON(asked[0].text);
	assert(payload["incoming_event"]["tasks"][0]["status"].str == "error");
	assert(payload.object.length == 2);
	assert(payload["result"].object.length == 4);
	assert(payload["result"]["qid"].integer == qid && payload["result"]["tid"].integer == 3);
	assert(payload["result"]["status"].str == "complete");
	assert(payload["result"]["note"].str ==
		"Your question was sent to task 3 and its reply has arrived. It "
		~ "will be returned by a later blocking Ask or Answer call, "
		~ "or delivered to you as a system message when you end your turn. "
		~ "Ending your turn does not end your task while it is pending.");
	b.onToolCallDelivered("1", asked[0]);
	b.awaitEvent(1, new RecordingEnricher)
		.then((McpResult result) { follow ~= result; }).ignoreResult();
	drainNextTicks();
	assert(follow.length == 1 && !follow[0].isError);
	assert(parseJSON(follow[0].text).object.length == 1);
	assert(parseMailboxIncomingEvent!AnswerResult(follow[0]).message == "own answer second");
	b.onToolCallDelivered("1", follow[0]);
	assert(!b.hasOutstandingWork(1));
}

@("Overlapping Ask and Request carriers omit already delivered questions")
unittest
{
	foreach (request; [false, true])
	{
		import cydo.domain.task_types.definition : SingletonAudience;
		import std.json : parseJSON;

		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
		f.integratorTid = 3;
		auto b = f.makeBackend();

		McpResult[] askResults, secondResults;
		McpResult askQuestion, secondQuestion;
		b.awaitEvent(2, new RecordingEnricher)
			.then((McpResult result) { askQuestion = result; }).ignoreResult();
		b.awaitEvent(3, new RecordingEnricher)
			.then((McpResult result) { secondQuestion = result; }).ignoreResult();
		drainNextTicks();
		b.handleAsk("1", new RecordingEnricher, "first", 2, new ToolCallCancellation)
			.then((McpResult result) { askResults ~= result; }).ignoreResult();
		drainNextTicks();
		auto secondCall = new RecordingEnricher;
		auto cancellation = new ToolCallCancellation;
		auto second = request
			? b.handleRequest("1", secondCall, "integrator", "second", cancellation)
			: b.handleAsk("1", secondCall, "second", 3, cancellation);
		second.then((McpResult result) { secondResults ~= result; }).ignoreResult();
		drainNextTicks();
		assert(askResults.length == 0 && secondResults.length == 0);
		auto askQid = parseMailboxIncomingEvent!QuestionResult(askQuestion).qid;
		auto secondQid = parseMailboxIncomingEvent!QuestionResult(secondQuestion).qid;
		b.onToolCallDelivered("2", askQuestion);
		b.onToolCallDelivered("3", secondQuestion);

		b.handleAnswer("3", new RecordingEnricher, secondQid, "second answer reaches first carrier").ignoreResult();
		drainNextTicks();
		assert(askResults.length == 1 && secondResults.length == 0 && !askResults[0].isError);
		auto askPayload = parseJSON(askResults[0].text);
		assert(askPayload["incoming_event"]["qid"].integer == secondQid);
		auto outcome = askPayload["result"];
		assert(outcome["qid"].integer == askQid && outcome["tid"].integer == 2);
		assert(outcome["status"].str == "in_progress");
		assert(outcome["note"].str == "Your question was sent to task 2. Its answer "
			~ "will be returned by a later blocking Ask or Answer call, "
			~ "or delivered to you as a system message when you end your turn. "
			~ "Ending your turn does not end your task while it is pending.");
		b.onToolCallDelivered("1", askResults[0]);
		auto questions = f.persistence.loadQuestions();
		assert(questions.length == 1 && questions[0].qid == askQid);

		b.handleAnswer("2", new RecordingEnricher, askQid, "first answer reaches second carrier").ignoreResult();
		drainNextTicks();
		assert(secondResults.length == 1 && !secondResults[0].isError);
		auto secondPayload = parseJSON(secondResults[0].text);
		assert(secondPayload["incoming_event"]["qid"].integer == askQid);
		b.onToolCallDelivered("1", secondResults[0]);
		assert(f.persistence.loadQuestions().length == 0 && !b.hasOutstandingWork(1));
		assert(secondPayload.object.length == 1,
			"The request's own reply was delivered and removed before this result: " ~ secondResults[0].text);
	}
}

version (unittest) Promise!McpResult awaitTestMailboxEvent(WorkflowToolsBackend backend, int tid)
{
	return backend.awaitEvent(tid, new RecordingEnricher);
}

version (unittest) import cydo.domain.task_types.definition : CreatableEntryPointDef, parsePromptTemplateText;

version (unittest) private McpResult awaitCreateTaskResult(Promise!McpResult pending)
{
	McpResult[] results;
	pending.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(results.length == 1);
	return results[0];
}

@("MCP dispatch owns the arguments captured by its async handler")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost.init);
	enum payload = `{"message":"original"}`;
	enum prefix = `{"args":`;
	const(char)[] frame = prefix ~ payload ~ `,"padding":"`
		~ 'x'.repeat(1024 * 1024).array.idup ~ `"}`;
	auto args = JSONFragment(frame[prefix.length .. prefix.length + payload.length]);
	auto frameBlock = GC.addrOf(frame.ptr);
	assert(frameBlock !is null && GC.addrOf(args.json.ptr) is frameBlock);

	OwnedJSONFragment captured;
	backend.observeMcpDispatchArgsForTest = (OwnedJSONFragment value) { captured = value; };
	auto result = awaitCreateTaskResult(backend.dispatchTool("Unknown", "test", null,
		args, new ToolCallCancellation));
	assert(result.isError && result.text == "Unknown tool: Unknown");
	assert(captured.json == payload);
	auto capturedBlock = GC.addrOf(captured.json.ptr);
	assert(capturedBlock is captured.json.ptr && capturedBlock !is frameBlock);
}

@("The mailbox pump will not deliver already-queued work to an unaccepted task")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	auto backend = f.makeBackend();
	f.tasks[2].observeTurn();
	backend.handleAsk("1", new RecordingEnricher, "queued for task 2", 2, new ToolCallCancellation)
		.ignoreResult();
	drainNextTicks();
	assert(backend.describeWait(2).queued_events == 1 && f.wakeCalls == 0);

	f.tasks[2].firstSubmissionAccepted = false;
	f.tasks[2].closeTurnForTest();
	assert(!backend.pump(2));
	drainNextTicks();
	assert(backend.describeWait(2).queued_events == 1 && f.wakeCalls == 0);

	f.tasks[2].firstSubmissionAccepted = true;
	assert(backend.pump(2));
	drainNextTicks();
	assert(f.wakeCalls == 1 && f.sendCalls == 1);
}

unittest
{
	auto batchScratch = TestDir("a");
	auto f = new BatchInvariantFixture(batchScratch.path);
	auto backend = f.makeBackend();
	backend.host_.canReceiveAsk = (int tid) {
		assert(tid == 2);
		return false;
	};
	auto call = new RecordingEnricher;
	McpResult result;
	backend.handleAsk("1", call, "question", 2, new ToolCallCancellation).then((McpResult r) {
		result = r;
	}).ignoreResult();
	drainNextTicks();

	assert(result.isError && result.text == "Task 2 cannot receive questions");
	assert(f.persistence.loadQuestions().length == 0);
	assert(f.tasks[1].status == TaskStatus.active);
	assert(f.wakeCalls == 0 && f.sendCalls == 0);
}

unittest
{
	import std.file : exists, tempDir;
	import std.path : buildPath;

	auto gitEnv = testGitEnvironment();

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.offerUserEntryPoint(false);
	auto backend = f.makeBackend();
	auto project = canonicalProjectPath(batchScratch.path);
	auto missing = buildPath(project, "cydo-create-task-nonexistent-project");
	assert(!exists(missing));

	void assertRejected(string expected, string prompt = "Review this",
		string entryPoint = "", string target = "", bool start = false)
	{
		auto result = awaitCreateTaskResult(
			backend.handleCreateUserTask("1", prompt, "", entryPoint, target, start, new ToolCallCancellation));
		assert(result.isError && result.text == expected, result.text);
		assert(f.createdUserTasks.length == 0 && f.startedUserTids.length == 0);
	}

	assertRejected("prompt must not be empty", " \t\n");
	assertRejected("prompt must not be empty", "\uFEFF");
	assertRejected("prompt must not be empty", "\u00A0");
	assertRejected("Entry point 'other' is not available to this task. Available: review",
		"Review this", "other");
	assertRejected("entry_point is required: this task has no default entry point. Available: review");
	assertRejected("project must be an absolute path: relative", "Review this", "review", "relative");
	assertRejected("Project path must be an existing directory: " ~ missing,
		"Review this", "review", missing);
	import cydo.workflow.workspace.task_path_resolver : TaskPathResolver;

	auto local = f.tasks[1].projectPath;
	import std.file : mkdir;
	mkdir(local);
	auto remoteScratch = TestDir("create-task-remote");
	auto remote = canonicalProjectPath(remoteScratch.path);
	auto roots = ["local": local, "remote": remote, "shared": remote];
	enum outsideRoot = "Tasks cannot be started for projects outside their configured workspace. Add or update a workspace in config.yaml.";
	backend.host_.taskCreationRefusal = (string workspace, string path) =>
		TaskPathResolver.pathIsUnderRoot(path, roots[workspace]) ? null : outsideRoot;
	backend.host_.unresolvedProjectRefusal = (string path) {
		foreach (workspace; roots.byKey)
			if (backend.host_.taskCreationRefusal(workspace, path) is null)
				return cast(string) null;
		return outsideRoot;
	};
	assertRejected(outsideRoot, "Review this", "review", project);
	foreach (undiscovered; [canonicalProjectPath(local), remote])
		assertRejected(undiscovered ~ " is not a known CyDo project. "
			~ "Pass a project's main checkout path, or omit `project` for your current project",
			"Review this", "review", undiscovered);

	project = remote;
	f.projectWorkspaces[project] = ["remote", "shared"];
	assertRejected(project ~ " belongs to several workspaces (remote, shared), none of them yours",
		"Review this", "review", project);
	backend.host_.taskCreationRefusal = (string workspace, string path) => null;
	f.projectWorkspaces[project] = ["remote"];
	auto unavailable = "Entry point 'review' does not exist in project " ~ project;
	assertRejected(unavailable, "Review this", "review", project);
	f.entryPointsByProject[project] = [UserEntryPointDef("review", "child", "Review",
		"", WorktreeMode.inherit, true)];
	assertRejected(unavailable, "Review this", "review", project);
	f.entryPointsByProject[project][0].system = false;
	assertRejected("Cannot start a task in workspace 'remote': tasks can be started only in your own workspace "
		~ "('local'). Create it as a draft instead (omit `start`).", "Review this", "review", project, true);

	backend.host_.taskCreationRefusal = (string workspace, string path) =>
		path == project ? outsideRoot : null;
	assertRejected(outsideRoot, "Review this", "review", project, true);

	f.projectWorkspaces[project] = [""];
	f.entryPointsByProject[project] = [];
	assertRejected(outsideRoot, "Review this", "review", project, true);

	backend.host_.taskCreationRefusal = (string workspace, string path) => outsideRoot;
	assertRejected(outsideRoot, "Review this", "unavailable");
	backend.host_.taskCreationRefusal = (string workspace, string path) => null;

	f.taskTypes[0].creatable_entry_points = [
		CreatableEntryPointDef("other", default_: true),
		CreatableEntryPointDef("review", default_: true),
	];
	assertRejected("entry_point is required: this task has multiple default entry points: other, review. "
		~ "Available: other, review");
}

version (unittest) private void assertCreatedTaskResult(McpResult result, int tid,
	string workspace, string project, string status)
{
	import std.json : parseJSON;

	assert(!result.isError && result.structuredContent);
	assert(result.text == result.structuredContent.json);
	auto payload = parseJSON(result.text);
	assert(payload["tid"].integer == tid);
	assert(payload["workspace"].str == workspace);
	assert(payload["project_path"].str == project);
	assert(payload["entry_point"].str == "review");
	assert(payload["status"].str == status);
}

version (unittest) private enum createTaskAttribution =
	"\n\n---\nThis task description was written by another task (`tid` 1) "
	~ "using mcp__cydo__CreateTask, not by the user.\n";

unittest // An explicit project waits for discovery while a draft in the caller's project can proceed.
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.offerUserEntryPoint();
	auto backend = f.makeBackend();
	auto settled = new Promise!void;
	backend.host_.afterWorkspacesSettled = lookup => settled.then(lookup);
	auto project = canonicalProjectPath(scratch.path);
	string[] lookups;
	backend.host_.workspacesWithProject = (string path) {
		lookups ~= path;
		return f.projectWorkspaces.get(path, null);
	};

	McpResult[] results;
	backend.handleCreateUserTask("1", "Review this", "", "", project, false, new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(lookups.length == 0 && results.length == 0 && f.createdUserTasks.length == 0);

	auto localTid = f.nextTid;
	auto local = awaitCreateTaskResult(
		backend.handleCreateUserTask("1", "Review locally", "", "", "", false, new ToolCallCancellation));
	assertCreatedTaskResult(local, localTid, "local", f.projectPath, "draft");
	assert(lookups.length == 0 && results.length == 0 && f.createdUserTasks.length == 1);

	auto discoveredTid = f.nextTid;
	f.projectWorkspaces[project] = ["remote"];
	f.entryPointsByProject[project] = [UserEntryPointDef("review", "child", "Review")];
	settled.fulfill();
	drainNextTicks();
	assert(lookups == [project] && results.length == 1 && f.createdUserTasks.length == 2);
	assertCreatedTaskResult(results[0], discoveredTid, "remote", project, "draft");
}

unittest // Ask checks workspace membership after discovery settles.
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	auto backend = f.makeBackend();
	auto settled = new Promise!void;
	backend.host_.afterWorkspacesSettled = lookup => settled.then(lookup);
	size_t workspaceChecks;
	f.tasks[2].projectPath = scratch.path ~ "/caller";
	backend.host_.placementsShareWorkspace = (string aWorkspace, string aProjectPath, string bWorkspace, string bProjectPath) {
		assert(aWorkspace == "local" && aProjectPath == f.tasks[2].projectPath);
		assert(bWorkspace == "local" && bProjectPath == f.tasks[1].projectPath);
		workspaceChecks++;
		return false;
	};

	McpResult[] results;
	backend.handleAsk("2", new RecordingEnricher, "Question", 1, new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(workspaceChecks == 0 && results.length == 0);

	settled.fulfill();
	drainNextTicks();
	assert(workspaceChecks == 1 && results.length == 1);
	assert(results[0].isError && results[0].text
		== "Ask target must be in the same workspace (caller=local, target=local)");
}

@("Cancelling Ask during discovery leaves no queued or persisted question")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[2].observeTurn();
	auto backend = f.makeBackend();
	auto settled = new Promise!void;
	backend.host_.afterWorkspacesSettled = lookup => settled.then(lookup);
	auto cancellation = new ToolCallCancellation;

	McpResult[] results;
	dispatchBatchFixtureTool(backend, "Ask", `{"tid":2,"message":"Question"}`, cancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(results.length == 0 && f.persistence.loadQuestions().length == 0);

	cancellation.cancel();
	settled.fulfill();
	drainNextTicks();

	assert(f.persistence.loadQuestions().length == 0);
	assert(backend.mailbox(2).empty);
	assert(f.tasks[1].status == TaskStatus.active);
	assert(results.length == 1 && results[0].isError && results[0].text == "Cancelled by the agent");
}

@("Cancelling CreateTask during discovery leaves no draft")
unittest
{
	import std.json : JSONValue;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.offerUserEntryPoint();
	auto project = canonicalProjectPath(scratch.path);
	f.projectWorkspaces[project] = ["remote"];
	f.entryPointsByProject[project] = [UserEntryPointDef("review", "child", "Review")];
	auto backend = f.makeBackend();
	auto settled = new Promise!void;
	backend.host_.afterWorkspacesSettled = lookup => settled.then(lookup);
	auto cancellation = new ToolCallCancellation;
	auto args = JSONValue(["prompt": JSONValue("Review this"), "project": JSONValue(project)]);

	McpResult[] results;
	dispatchBatchFixtureTool(backend, "CreateTask", args.toString(), cancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(results.length == 0 && f.createdUserTasks.length == 0);

	cancellation.cancel();
	settled.fulfill();
	drainNextTicks();

	assert(f.createdUserTasks.length == 0);
	assert(results.length == 1 && results[0].isError && results[0].text == "Cancelled by the agent");
}

unittest
{
	import std.file : tempDir;
	import std.path : buildPath;

	auto gitEnv = testGitEnvironment();

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.offerUserEntryPoint();
	f.taskTypes[0].creatable_entry_points = [CreatableEntryPointDef("other")]
		~ f.taskTypes[0].creatable_entry_points;
	auto backend = f.makeBackend();
	enum prompt = "\uFEFF  Review this  \u00A0";
	enum title = "Review";
	auto project = canonicalProjectPath(batchScratch.path);
	auto readPromptFile = backend.host_.readPromptFile;
	backend.host_.readPromptFile = (string path, string projectPath, string[string] vars) {
		if (path == "prompts/created_by_task.md" && projectPath == project)
			return vars["prompt"] ~ "\n\nProject attribution for task " ~ vars["creator_tid"] ~ ".\n";
		return readPromptFile(path, projectPath, vars);
	};

	void assertDraft(string target, string workspace, string expectedProject, string expectedPrompt)
	{
		auto tid = f.nextTid;
		auto countBefore = f.createdUserTasks.length;
		auto result = awaitCreateTaskResult(
			backend.handleCreateUserTask("1", prompt, title, "", target, false, new ToolCallCancellation));
		assert(f.createdUserTasks.length == countBefore + 1);
		assert(f.createdUserTasks[$ - 1] == UserTaskSpec(
			workspace, expectedProject, "review", title, expectedPrompt, 1));
		assert(f.startedUserTids.length == 0);
		assertCreatedTaskResult(result, tid, workspace, expectedProject, "draft");
	}

	assertDraft("", "local", f.tasks[1].projectPath, prompt ~ createTaskAttribution);
	f.entryPointsByProject[project] = [UserEntryPointDef("review", "child", "Review")];
	f.projectWorkspaces[project] = ["remote", "local"];
	enum projectPrompt = prompt ~ "\n\nProject attribution for task 1.\n";
	assertDraft(buildPath(project, "."), "local", project, projectPrompt);
	f.projectWorkspaces[project] = ["remote"];
	assertDraft(project, "remote", project, projectPrompt);
}

unittest
{
	import std.conv : to;

	auto gitEnv = testGitEnvironment();

	foreach (fail; [false, true])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.offerUserEntryPoint();
		f.userTaskStartGate = new Promise!SubmissionOutcome;
		auto tid = f.nextTid;
		enum prompt = "Review this";
		auto pending = f.makeBackend().handleCreateUserTask("1", prompt, "", "review", "", true, new ToolCallCancellation);
		McpResult[] results;
		pending.then((McpResult result) { results ~= result; }).ignoreResult();
		drainNextTicks();
		assert(results.length == 0);
		assert(f.createdUserTasks == [UserTaskSpec("local", f.tasks[1].projectPath,
			"review", "", "", 1)]);
		assert(f.startedUserTids == [tid]);
		assert(f.startedUserPrompts == [prompt ~ createTaskAttribution]);

		if (fail)
			f.userTaskStartGate.fulfill(SubmissionOutcome(new Exception("boom")));
		else
			f.userTaskStartGate.fulfill(SubmissionOutcome());
		drainNextTicks();
		assert(results.length == 1);
		if (fail)
			assert(results[0].isError && results[0].text
				== "Task " ~ tid.to!string ~ " was created but could not start: boom");
		else
			assertCreatedTaskResult(results[0], tid, "local", f.tasks[1].projectPath, "started");
		assert(f.createdUserTasks.length == 1 && f.startedUserTids == [tid]);
	}
}

// A broken attribution template is a tool error and creates no task.
unittest
{
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.offerUserEntryPoint();
	auto backend = f.makeBackend();
	backend.host_.readPromptFile = (string path, string projectPath, string[string] vars) {
		assert(path == "prompts/created_by_task.md");
		throw new Exception("broken attribution template");
	};

	auto result = awaitCreateTaskResult(
		backend.handleCreateUserTask("1", "Review this", "", "review", "", true, new ToolCallCancellation));
	assert(result.isError && result.text == "broken attribution template", result.text);
	assert(f.createdUserTasks.length == 0 && f.startedUserTids.length == 0);
}

@("Failed destination rendering preserves the report, type and overrides")
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;

	foreach (message; ["Destination role render failed", ""])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		assert(f.persistence.createTask() == 1);
		f.persistence.setTaskType(1, "parent");
		enum report = "source report";
		f.tasks[1].resultText = report;
		f.persistence.setResultText(1, report);
		TaskOverrides updatedOverrides = f.tasks[1].overrides;
		updatedOverrides.system_prompt_template = "{{ default }}";
		updatedOverrides.prompt_template = "Replacement to drop on a successful switch";
		f.tasks[1].overrides = updatedOverrides;
		auto original = f.tasks[1].overrides;
		f.persistence.setOverrides(1, toJson(original));
		auto b = f.makeBackend();
		auto lifecycle = TaskLifecycle(getTask: b.host_.getTask, persistStatus: &f.persistence.setLifecycleStatus);
		b.host_.transitionTaskFrom = &lifecycle.applyTransition;
		b.host_.persistTaskType = &f.persistence.setTaskType;
		b.host_.persistTaskOverrides = (int tid, TaskOverrides overrides) {
			f.persistence.setOverrides(tid, toJson(overrides));
		};
		b.host_.taskSystemPromptForMessage = (const TaskData* task, const(TaskTypeDef)* typeDef, Nullable!string sourceOverride) {
			assert(sourceOverride.isNull);
			throw new Exception(message);
		};

		assert(!b.handleSwitchMode("1", "keep").isError);
		b.spawnContinuation(1);
		assert(f.tasks[1].status == TaskStatus.failed && f.sendCalls == 0);
		auto stored = f.persistence.loadTasks()[0];
		auto expectedFailure = message.length ? message : "Continuation failed";
		assert(f.tasks[1].resultText == report && f.tasks[1].failureText == expectedFailure);
		assert(stored.status == "failed" && stored.resultText == report && stored.failureText == expectedFailure);
		assert(f.tasks[1].taskType == "parent" && stored.taskType == "parent");
		assert(f.tasks[1].overrides == original && stored.overrides.jsonParse!TaskOverrides == original);
		assert(f.diagnosticSubjects == ["Continuation failed"]);
		assert(f.diagnosticBodies == [expectedFailure]);
	}
}

@("User-reopened sessions refuse SwitchMode and Handoff")
unittest
{
	import std.algorithm.searching : canFind;

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[1].reopenTurnForUser();
	auto backend = f.makeBackend();

	foreach (result; [backend.handleSwitchMode("1", "keep"),
		backend.handleHandoff("1", "continue", "successor prompt")])
	{
		assert(result.isError);
		assert(result.text.canFind("It ends only when the user presses End"));
	}
	assert(f.tasks[1].pendingContinuation is null);
}

unittest // An exit-driven keep-context refusal settles the child and releases its parent.
{
	import configy.attributes : SetInfo;
	import cydo.agent.resolver : PrivilegedTaskOverrideRefusal, privilegedTaskOverrideError, taskOverrideLabel;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, WorkspaceConfig;
	import cydo.workflow.sessions.task_runner : resolveCheckedTaskSandboxPolicy;

	foreach (field; ["system_prompt_template", "isolate_environment"])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.taskTypes[1].on_yield = ContinuationDef(task_type: "parent", keep_context: true);
		assert(f.persistence.createTask() == 1);
		assert(f.persistence.createTask() == 2);
		f.persistence.setTaskType(2, "child");
		auto child = &f.tasks[2];
		child.firstSubmissionAccepted = true;
		enum report = "original child report";
		child.resultText = report;
		f.persistence.setResultText(2, report);
		if (field == "system_prompt_template")
			{
				TaskOverrides updatedOverrides = child.overrides;
				updatedOverrides.system_prompt_template = "Stored role";
				child.overrides = updatedOverrides;
			}
		else
			{
				TaskOverrides updatedOverrides = child.overrides;
				updatedOverrides.isolate_environment = false;
				child.overrides = updatedOverrides;
			}
		auto original = child.overrides;
		f.persistence.setOverrides(2, toJson(original));

		CydoConfig config;
		config.agents["fake"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
		config.workspaces = [WorkspaceConfig(name: "local")];
		auto backend = f.makeBackend();
		auto lifecycle = TaskLifecycle(getTask: backend.host_.getTask, persistStatus: &f.persistence.setLifecycleStatus);
		backend.host_.transitionTaskFrom = &lifecycle.applyTransition;
		backend.host_.validateStoredTemplateOverrides = (const TaskData* task, const TaskOverrides overrides, bool usesPromptTemplate) {
			auto error = privilegedTaskOverrideError(overrides, task.agentName, task.workspace,
				false, usesPromptTemplate: usesPromptTemplate);
			if (error !is null)
				throw new PrivilegedTaskOverrideRefusal(error);
		};
		backend.host_.validateContinuationLaunch = (const TaskData* task, const TaskTypeDef destination, const TaskOverrides overrides) {
			resolveCheckedTaskSandboxPolicy(config, task, resolveTaskAgentName(config, task.tid, task.agentName, task.agentBound), destination, overrides, false, false);
		};
		backend.host_.persistResultText = &f.persistence.setResultText;

		McpResult outcome;
		backend.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation)
			.then((McpResult result) { outcome = result; }).ignoreResult();
		backend.spawnOnYieldContinuation(2);
		drainNextTicks();

		assert(child.status == TaskStatus.failed && child.taskType == "child");
		auto row = f.persistence.loadTasks()[1];
		assert(child.overrides == original && row.overrides.jsonParse!TaskOverrides == original);
		assert(outcome.isError);
		auto result = parseMailboxIncomingEvent!BatchResultEnvelope(outcome).tasks[0].json.jsonParse!TaskResult;
		assert(result.tid == 2 && result.status == "error" && result.summary == report);
		assert(result.error.canFind(taskOverrideLabel(field))
			&& result.error.canFind("sandbox.allow_privileged_task_overrides"), result.error);
		assert(child.resultText == report && child.failureText == result.error);
		assert(row.status == "failed" && row.resultText == report && row.failureText == result.error);
		assert(f.diagnosticSubjects == ["Continuation failed"]);
		assert(f.diagnosticBodies == [result.error]);
		assert(f.sendCalls == 0 && f.wakeCalls == 0);
	}
}


unittest
{
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[1].observeTurn();
	auto backend = f.makeBackend();
	McpResult incoming;
	McpResult[] answers;
	backend.awaitEvent(1, new RecordingEnricher).then((McpResult result) { incoming = result; }).ignoreResult();
	backend.handleAsk("2", new RecordingEnricher, "question for the successor", 1, new ToolCallCancellation)
		.then((McpResult result) { answers ~= result; }).ignoreResult();
	drainNextTicks();
	auto qid = parseMailboxIncomingEvent!QuestionResult(incoming).qid;
	backend.onToolCallDelivered("1", incoming);
	assert(backend.questions_[qid].presented);
	assert(!backend.handleSwitchMode("1", "keep").isError);
	backend.failSessionQuestionsOnExit(1, true);
	assert(answers.length == 0 && backend.questions_[qid].state == QuestionState.open);
	f.failEnsure = true;
	backend.spawnContinuation(1);
	drainNextTicks();
	assert(f.wakeCalls == 1 && f.tasks[1].status == TaskStatus.failed);
	assert(answers.length == 1 && answers[0].isError
		&& answers[0].text.canFind("Session ended while waiting for Ask response"));
	backend.onToolCallDelivered("2", answers[0]);
	assert(backend.questions_.length == 0);
}

// An accepted SwitchMode waits for queue preparation and history correction.
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;

	auto gitEnv = testGitEnvironment();

	foreach (failure; ["", "rejected", "thrown"])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		assert(f.persistence.createTask() == 1);
		f.tasks[1].resultText = "source assignment report";
		f.persistence.setResultText(1, f.tasks[1].resultText);
		f.wakeGate = new Promise!void;
		auto correctionGate = new Promise!void;
		auto b = f.makeBackend();
		auto lifecycle = TaskLifecycle(getTask: b.host_.getTask, persistStatus: &f.persistence.setLifecycleStatus);
		b.host_.transitionTaskFrom = &lifecycle.applyTransition;
		auto accepted = b.handleSwitchMode("1", "keep");
		assert(!accepted.isError);

		b.host_.readPromptFile = (string path, string projectPath, string[string] vars) {
			assert(path == "prompts/aborted_tool_call_accepted.md");
			assert(projectPath == f.tasks[1].projectPath);
			assert(vars["tool_name"] == "SwitchMode");
			assert(vars["result"] == accepted.text);
			return "accepted mode switch correction";
		};
		string[] corrections;
		b.host_.correctAbortedToolCall = (int tid, AgentSession target, string correction) {
			assert(tid == 1);
			corrections ~= correction;
			if (failure == "thrown")
				throw new Exception("history correction thrown");
			return correctionGate;
		};
		string[] prompts;
		b.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
			const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
			assert(tid == 1 && content.length == 1);
			prompts ~= content[0].text;
			if (commit !is null) commit(&f.tasks[tid]);
			f.tasks[tid].acceptTurn(claim);
			return resolve(SubmissionOutcome());
		};

		b.spawnContinuation(1);
		drainNextTicks();
		assert(f.wakeCalls == 1 && corrections.length == 0 && prompts.length == 0);
		assert(f.tasks[1].resultText == "");

		f.wakeGate.fulfill();
		drainNextTicks();
		assert(corrections == ["accepted mode switch correction"]);
		assert(prompts.length == 0);

		if (failure.length)
		{
			if (failure == "rejected")
				correctionGate.reject(new Exception("history correction rejected"));
			drainNextTicks();
			assert(f.tasks[1].status == TaskStatus.failed);
			auto expectedFailure = "history correction " ~ failure;
			assert(f.tasks[1].resultText == "" && f.tasks[1].failureText == expectedFailure);
			auto row = f.persistence.loadTasks()[0];
			assert(row.status == "failed" && row.resultText == "" && row.failureText == expectedFailure);
			assert(f.diagnosticSubjects == ["Continuation failed"]);
			assert(f.diagnosticBodies == ["history correction " ~ failure]);
			assert(prompts.length == 0);
		}
		else
		{
			correctionGate.fulfill();
			drainNextTicks();
			assert(f.tasks[1].status == TaskStatus.active);
			assert(prompts.length == 1 && prompts[0].canFind("Continue from where you left off."));
		}
	}
}


version (unittest) import cydo.workflow.sessions.task_runner : TaskSessionRunner, TaskSessionRunnerHost;

version (unittest) package(cydo) final class RestartRoutingTestRunner : TaskSessionRunner
{
	private SessionBinding route;

	this(TaskSessionRunnerHost host)
	{
		import cydo.agent.drivers.codex : CodexAgent, makeCodexSubmissionSessionForTest;
		super(withTestAdmissionDefaults(host));
		void delegate(int) replyThenExit;
		route = SessionBinding(makeCodexSubmissionSessionForTest(1, replyThenExit),
			new CodexAgent);
	}

	override SessionBinding* sessionBinding(int tid) { return &route; }
}

@("refusing a first child prompt closes the idle failed session")
unittest
{
	auto batchScratch = TestDir("bi");
	auto fixture = new BatchInvariantFixture(batchScratch.path);
	auto backend = fixture.makeBackend();
	auto runner = new RestartRoutingTestRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid in fixture.tasks,
		hasLiveBatchOwner: &backend.hasLiveBatchOwner,
		pump: &backend.pump,
		shuttingDown: () => false,
		catalogChanged: (int tid) {},
	));
	backend.host_.settleClaim = &runner.settleClaim;
	backend.host_.wakeSession = (int tid, TaskWakeWrite write) {
		auto child = tid in fixture.tasks;
		assert(child.status == TaskStatus.pending);
		child.status = TaskStatus.active;
		child.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
		return runner.wakeSession(tid, write);
	};
	fixture.sendFailure = "the child prompt was refused";

	auto validation = backend.handleCreateTask("1", new RecordingEnricher, 0, "child", "child", "first prompt");
	assert(validation.prepare !is null, validation.error.text);
	auto launched = prepareTestTask(validation)();
	drainNextTicks();

	auto child = launched.childTid in fixture.tasks;
	assert(child !is null && child.status == TaskStatus.failed);
	assert(child.resultText == "" && child.failureText == fixture.sendFailure && fixture.sendCalls == 1);
	assert(child.turns.quiescent && child.processQueue.deadPending);
}

unittest
{
		import cydo.domain.tasks.model : ProcessState;
	import cydo.workflow.sessions.task_runner : TaskSessionRunner, TaskSessionRunnerHost;

	auto gitEnv = testGitEnvironment();

	WorkflowToolsBackend assertRestart(BatchInvariantFixture f, int[] taskIds, int[] expectedNudges, int[] expectedRetries)
	{
		auto b = f.makeBackend();
		b.rebuildWaits();
		foreach (tid; taskIds)
			f.tasks[tid].installProcessQueue(new TaskProcessQueue(
				(ProcessState goal) => resolve(goal), ProcessState.Dead));
		int[] nudged, retries;
		auto runner = new RestartRoutingTestRunner(TaskSessionRunnerHost(
			getTask: (int tid) => tid in f.tasks,
			snapshotTaskIds: () => taskIds,
			catalogChanged: (int tid) {},
			isSingletonTask: (const TaskData* td) => false,
			hasOutstandingWork: &b.hasOutstandingWork,
			unparkMailbox: (int) {},
			sendSystemRestartNudge: (int tid, AgentSession target, TurnClaim claim, bool retryToolCall) {
				nudged ~= tid;
				if (retryToolCall)
					retries ~= tid;
				f.tasks[tid].acceptTurn(claim);
				return resolve(SubmissionOutcome());
			},
		));
		runner.resumeInFlightTasks();
		drainNextTicks();
		foreach (tid; taskIds)
			assert(!f.tasks[tid].processQueue.alivePending && !f.tasks[tid].processQueue.deadPending);
		assert(nudged == expectedNudges);
		assert(retries == expectedRetries);
		return b;
	}

	// Restart on either side of batch registration.
	enum ParentWait { beforeRegistration, waitingBatch, activeBatch, activeAsk }
	foreach (wait; [ParentWait.beforeRegistration, ParentWait.waitingBatch,
		ParentWait.activeBatch, ParentWait.activeAsk])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		auto first = prepareTestTask(b.handleCreateTask("1", new RecordingEnricher, 0, "first", "child", "first prompt"))();
		auto second = prepareTestTask(b.handleCreateTask("1", new RecordingEnricher, 1, "second", "child", "second prompt"))();
		final switch (wait)
		{
		case ParentWait.beforeRegistration:
			break;
		case ParentWait.activeBatch:
		case ParentWait.waitingBatch:
			b.registerBatchAndAwait("1", new RecordingEnricher, [first, second], new ToolCallCancellation).ignoreResult();
			if (wait == ParentWait.activeBatch)
				f.tasks[1].status = TaskStatus.active;
			break;
		case ParentWait.activeAsk:
			f.persistence.insertQuestion(1, 2, "still waiting for this answer");
			break;
		}
		f.tasks[1].closeTurnForTest();
		assertRestart(f, [1, 3, 4],
			wait == ParentWait.waitingBatch ? [3, 4] : [1, 3, 4],
			wait == ParentWait.beforeRegistration ? [1, 3, 4] : [3, 4]);
	}

	// Restore fresh task data as on startup. The unrecorded child slot
	// suppresses a restart nudge even though no native carrier survives.
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		assert(f.persistence.createTask("local", f.projectPath) == 1);
		assert(f.persistence.createTask("local", f.projectPath) == 2);
		f.persistence.setStatus(1, "waiting");
		f.persistence.setStatus(2, "active");
		f.persistence.recordFirstSubmission(1, "parent prompt");
		f.persistence.recordFirstSubmission(2, "child prompt");
		f.createHeldBatch(f.makeBackend(), 1, [2]);
		foreach (tid; f.tasks.keys)
			f.tasks.remove(tid);
		foreach (row; f.persistence.loadTasks())
		{
			f.tasks[row.tid] = TaskData(row.tid, row.workspace, row.projectPath);
			f.tasks[row.tid].status = cast(TaskStatus) row.status;
			f.tasks[row.tid].firstSubmissionAccepted = row.firstSubmissionAccepted;
		}
		auto b = assertRestart(f, [1], [], []);
		assert(f.tasks[1].status == TaskStatus.waiting && f.tasks[1].turns.quiescent);
		f.tasks[2].resultText = "result after restart";
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		assert(f.sentTids == [1] && f.sentBodies[0].canFind("result after restart"));
		assert(f.tasks[1].turns.turnPurpose == TurnPurpose.mainWork);
	}

	enum HandoffOutcome { started, startFailure }
	foreach (outcome; [HandoffOutcome.started, HandoffOutcome.startFailure])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = TaskStatus.waiting;
		f.tasks[2].taskType = "parent";
		f.tasks[2].pendingContinuation = new PendingContinuation(
			PendingContinuation.Kind.handoff, "continue", "successor prompt");
		f.persistence.addTaskDep(1, 2, 2, 0);
		auto b = f.makeBackend();
		b.rebuildWaits();
		b.host_.persistReplaceTaskDepChild = (ulong batchId, int source, int successor) {
			assert(f.tasks[source].status == TaskStatus.active);
			assert(f.tasks[successor].status == TaskStatus.active);
			f.persistence.replaceTaskDepChild(batchId, source, successor);
		};
		if (outcome == HandoffOutcome.startFailure)
			b.host_.wakeSession = (int tid, TaskWakeWrite write) {
				if (tid == 1)
					return resolve().then(() => write(null));
				f.tasks[tid].status = TaskStatus.active;
				return reject!(void, Exception)(new TaskWakeFailed(new Exception("successor failed to start")));
			};

		b.spawnContinuation(2);
		assert(f.tasks[2].status == TaskStatus.completed);
		assert(f.persistence.loadTaskDeps() == [PersistedBatch(1, 2, [3], [""])]);

		if (outcome == HandoffOutcome.started)
		{
			assertRestart(f, [1, 3], [3], [3]);
			b = f.makeBackend();
			b.rebuildWaits();
			f.tasks[3].status = TaskStatus.completed;
			f.tasks[3].resultText = "successor result";
			assert(b.recordChildTerminal(3));
		}
		drainNextTicks();

		assert(f.sentTids == [1]);
		assert(f.sentBodies[0].canFind(outcome == HandoffOutcome.started
			? "successor result" : "successor failed to start"));
		assert(f.persistence.loadTaskDeps().length == 0);
	}
}

unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.domain.task_types.definition : SingletonAudience;
	import cydo.workflow.tasks.subtask_delivery : parseRecoveredBatchResults;

	auto gitEnv = testGitEnvironment();

	// Rebuild preparation failures and record early runtime failures from their actual artifacts.
	foreach (artifacts; ["none", "worktree", "worktree and output", "output directory", "detached", "other branch", "commits"])
	{
		import std.file : mkdirRecurse, write;
		import std.path : buildPath;

		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = TaskStatus.waiting;
		auto child = &f.tasks[2];
		const materialized = artifacts != "none";
		const hasOutput = artifacts == "worktree and output";
		string commit;
		child.worktreeTid = 2;
		auto worktree = buildPath(batchScratch.path, "worktree");
		auto output = buildPath(batchScratch.path, "output.md");
		child.resultNote = "Read the output file for findings.";
		enum report = "partial report";
		const reason = materialized ? "Process exited unexpectedly" : "unresolvable launch path";
		if (materialized)
		{
			child.resultText = report;
			child.recordFailure(reason, "Task failed");
			mkdirRecurse(child.projectPath);
			initTestRepo(gitEnv, child.projectPath);
			checkedTestGit(["-C", child.projectPath, "commit", "--allow-empty", "-qm", "base"]);
			checkedTestGit(["-C", child.projectPath, "worktree", "add", "-b", "cydo/2", worktree]);
			if (hasOutput)
				write(output, "Findings written before the first prompt was saved.\n");
			if (artifacts == "output directory")
				mkdirRecurse(output);
			if (artifacts == "detached")
				checkedTestGit(["-C", worktree, "switch", "--detach"]);
			if (artifacts == "other branch")
				checkedTestGit(["-C", worktree, "switch", "-c", "another-branch"]);
			if (artifacts == "commits")
			{
				child.taskStartHead = checkedTestGit(["-C", worktree, "rev-parse", "HEAD"]).strip;
				checkedTestGit(["-C", worktree, "commit", "--allow-empty", "-qm", "partial work"]);
				commit = checkedTestGit(["-C", worktree, "rev-parse", "HEAD"]).strip;
			}
		}
		else
		{
			assert(f.persistence.createTask() == 1);
			assert(f.persistence.createTask(child.workspace, child.projectPath, child.agentName) == 2);
			f.persistence.setParentTid(2, 1);
			f.persistence.setTaskType(2, "child");
			f.persistence.setWorktreeTid(2, 2);
			f.persistence.setLifecycleStatus(2, "failed", report, reason);
			auto row = f.persistence.loadTasks()[1];
			f.tasks[2] = loadedTask(row, null);
		}

		f.persistence.addTaskDep(1, 2, 2, 0);
		assert(f.persistence.loadTaskDeps()[0].results == [""]);
		auto b = f.makeBackend();
		b.subtaskResultDelivery_ = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
			projectRepo: path => path.length ? probeProjectRepo(path) : ProjectRepoResolution("", false),
			getTask: b.host_.getTask,
			outputPath: (const TaskData* task) => output,
			worktreePath: (const TaskData* task) => worktree,
			taskProducesCommitOutput: (string project, string taskType) => true,
		));
		b.rebuildWaits();
		if (materialized)
		{
			assert(child.agentSessionId.length == 0);
			child.status = TaskStatus.failed;
			assert(b.recordChildTerminal(2));
		}
		McpResult result;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { result = r; }).ignoreResult();
		drainNextTicks();
		assert(result.isError);
		auto json = parseMailboxIncomingEvent!BatchResultEnvelope(result).tasks[0].json;
		auto slot = json.jsonParse!TaskResult;
		assert(slot.tid == 2 && slot.status == "error");
		assert(slot.summary == report);
		assert(slot.error == reason);
		assert(slot.worktree == (materialized ? worktree : null));
		assert(slot.output_file == (hasOutput ? output : null));
		assert(slot.commits == (commit.length > 0 ? [commit] : null));
		const worktreeNote = artifacts == "detached" || artifacts == "other branch"
			? "The worktree is included." : "The worktree is included, on branch `cydo/2`.";
		string note = hasOutput ? "Read the output file. " ~ worktreeNote
			: materialized ? worktreeNote : null;
		if (commit.length > 0)
			note ~= " To cherry-pick the commits: git cherry-pick " ~ commit ~ ".";
		assert(slot.note == note);
		assert(f.persistence.loadTaskDeps()[0].results[0] == json);
	}

	// Startup delivers incoming questions, recorded answers, then completed batches.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		foreach (tid; [3, 4])
			f.tasks[tid] = TaskData(tid, "local", f.tasks[1].projectPath);
		f.tasks[3].status = TaskStatus.completed;
		f.tasks[4].status = TaskStatus.completed;
		f.tasks[3].resultText = "first batch result";
		f.tasks[4].resultText = "second batch result";
		f.persistence.addTaskDep(1, 4, 4, 0);
		f.persistence.addTaskDep(1, 3, 3, 0);
		foreach (tid; [3, 4])
			f.persistence.setTaskDepResult(tid, tid, toJson(TaskResult(tid: tid, summary: f.tasks[tid].resultText)));

		auto firstAnswer = f.persistence.insertQuestion(1, 2, "first outgoing Ask");
		f.persistence.insertQuestion(2, 1, "first incoming question");
		auto cancelled = f.persistence.insertQuestion(2, 1, "cancelled question");
		auto secondAnswer = f.persistence.insertQuestion(1, 2, "second outgoing Ask");
		f.persistence.insertQuestion(2, 1, "second incoming question");
		f.persistence.cancelQuestion(cancelled);
		f.persistence.answerQuestion(secondAnswer, "second restored answer");
		f.persistence.answerQuestion(firstAnswer, "first restored answer");

		auto b = f.makeBackend();
		b.rebuildWaits();
		assert(f.wakeCalls == 0 && b.mailbox(1).events.length == 6);
		b.pumpRestoredMailboxes();
		assert(f.wakeCalls == 1 && f.sentTids.length == 0);
		drainNextTicks();

		assert(f.sentTids == [1]);
		string[] messages = ["first incoming question", "second incoming question",
			"first restored answer", "second restored answer",
			"first batch result", "second batch result"];
		assert(f.sentBodies.length == messages.length);
		foreach (i, message; messages)
			assert(f.sentBodies[i].canFind(message), f.sentBodies[i]);
	}

	// A restored Handoff successor's result belongs to the batch owner.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = TaskStatus.waiting;
		f.tasks[1].resultText = "existing failed result";
		f.tasks[2].status = TaskStatus.completed;
		f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
		f.tasks[3].parentTid = 2;
		f.tasks[3].status = TaskStatus.completed;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[3].resultText = "successor result";
		f.persistence.addTaskDep(1, 2, 2, 0);
		f.persistence.replaceTaskDepChild(2, 2, 3);
		f.preparedSendGate = new Promise!SubmissionOutcome;

		auto b = f.makeBackend();
		b.host_.persistResultText = (int tid, string result) {
			assert(false, "Rejected recovery must leave the recorded failure intact");
		};
		b.host_.transitionTask = (int tid, TaskStatus from, TaskStatus to,
			TaskNotificationChange change) {
			assert(false, "Rejected recovery must not transition a failed owner");
		};
		f.shuttingDown = true;
		b.rebuildWaits();
		drainNextTicks();
		assert(f.wakeCalls == 0 && b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, 2)]);
		f.shuttingDown = false;
		b.pumpRestoredMailboxes();
		assert(f.wakeCalls == 1);
		drainNextTicks();
		assert(f.wakeCalls == 1 && f.sentTids == [1]);
		auto results = parseRecoveredBatchResults(f.sentBodies[0]);
		assert(results.length == 1 && results[0].tid == 3
			&& results[0].status == "success" && results[0].summary == "successor result");
		auto deps = f.persistence.loadTaskDeps();
		assert(deps.length == 1 && deps[0].parentTid == 1 && deps[0].batchId == 2
			&& deps[0].childTids == [3]);

		f.tasks[1].status = TaskStatus.failed;
		f.preparedSendGate.fulfill(SubmissionOutcome(new Exception("restored batch submission rejected")));
		drainNextTicks();
		assert(f.tasks[1].status == TaskStatus.failed
			&& f.tasks[1].resultText == "existing failed result");
		assert(f.tasks[2].status == TaskStatus.completed);
		assert(f.tasks[3].status == TaskStatus.completed && f.tasks[3].parentTid == 2);
		assert(f.waitingToActiveTransitions == 0 && f.activeToWaitingTransitions == 0);
		assert(f.recoveryDiagnosticTids.length == 0 && f.diagnosticSubjects.length == 0);
		assert(b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, 2)]);
		assert(f.persistence.loadTaskDeps() == deps);
	}

	// Startup discards outgoing questions and undelivered answers for terminal askers.
	foreach (answered; [false, true])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = answered ? TaskStatus.completed : TaskStatus.failed;
		auto qid = f.persistence.insertQuestion(1, 2, "question before asker ended");
		if (answered)
			f.persistence.answerQuestion(qid, "answer before asker ended");

		auto b = f.makeBackend();
		b.rebuildWaits();
		b.pumpRestoredMailboxes();
		drainNextTicks();

		auto state = answered ? "answered" : "unanswered";
		assert(f.wakeCalls == 0, state ~ " question woke a task");
		assert(f.sendCalls == 0, state ~ " question caused a delivery");
		assert(b.presentedQuestionFor(2) == 0);
		assert(f.persistence.loadQuestions().length == 0,
			state ~ " question survived startup cleanup");
	}

	// A live asker's question can still be presented to a terminal answerer.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = TaskStatus.waiting;
		f.tasks[2].status = TaskStatus.completed;
		auto qid = f.persistence.insertQuestion(1, 2, "question for terminal answerer");

		auto b = f.makeBackend();
		b.rebuildWaits();
		b.pumpRestoredMailboxes();
		drainNextTicks();

		assert(f.wakeCalls == 1 && f.sentTids == [2]);
		assert(f.sentBodies[0].canFind("question for terminal answerer"));
		assert(b.presentedQuestionFor(2) == qid);
	}

	// A completed batch can still deliver its result to a terminal parent.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = TaskStatus.failed;
		f.tasks[2].status = TaskStatus.completed;
		f.tasks[2].resultText = "late batch result";
		f.persistence.addTaskDep(1, 2, 2, 0);

		auto b = f.makeBackend();
		f.shuttingDown = true;
		b.rebuildWaits();
		drainNextTicks();
		assert(f.wakeCalls == 0 && b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, 2)]);
		f.shuttingDown = false;
		b.pumpRestoredMailboxes();
		assert(f.wakeCalls == 1);
		drainNextTicks();

		assert(f.wakeCalls == 1 && f.sentTids == [1]);
		assert(f.sentBodies[0].canFind("late batch result"));
		assert(f.persistence.loadTaskDeps().length == 0);
	}

	// Late Answer still reports cancellation after startup.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = TaskStatus.failed;
		auto qid = f.persistence.insertQuestion(1, 2, "cancelled before restart");
		f.persistence.cancelQuestion(qid);
		auto b = f.makeBackend();
		b.rebuildWaits();

		McpResult result;
		b.handleAnswer("2", new RecordingEnricher, qid, "late answer").then((McpResult r) {
			result = r;
		}).ignoreResult();
		drainNextTicks();
		assert(result.isError && result.text.canFind("was cancelled"));
	}

	// Startup retires persisted cancelled questions for terminal answerers.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = TaskStatus.failed;
		f.tasks[2].status = TaskStatus.completed;
		auto qid = f.persistence.insertQuestion(1, 2, "cancelled before restart");
		f.persistence.cancelQuestion(qid);
		auto b = f.makeBackend();
		b.rebuildWaits();

		assert(f.persistence.loadQuestions().length == 0);
		McpResult result;
		b.handleAnswer("2", new RecordingEnricher, qid, "late answer").then((McpResult r) {
			result = r;
		}).ignoreResult();
		drainNextTicks();
		assert(result.isError && result.text.canFind("Unknown question ID"));
	}

	// Answer becomes available once startup re-presents the question.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = TaskStatus.waiting;
		auto qid = f.persistence.insertQuestion(1, 2, "unanswered before restart");
		auto b = f.makeBackend();
		b.rebuildWaits();

		McpResult early, accepted;
		b.handleAnswer("2", new RecordingEnricher, qid, "early answer").then((McpResult r) {
			early = r;
		}).ignoreResult();
		drainNextTicks();
		assert(early.isError && early.text.canFind("Unknown question ID"));

		b.pumpRestoredMailboxes();
		drainNextTicks();
		assert(f.sentTids == [2] && f.sentBodies[0].canFind("unanswered before restart"));
		b.handleAnswer("2", new RecordingEnricher, qid, "answer after restart").then((McpResult r) {
			accepted = r;
		}).ignoreResult();
		drainNextTicks();
		assert(!accepted.isError && accepted.text.jsonParse!AnswerResult.status == "delivered");
		assert(f.sentTids == [2, 1] && f.sentBodies[1].canFind("answer after restart"));
		assert(f.sentSourceTids == [1, 2]);
	}

	// Classify rebuilt waits at the runner's actual resume/nudge boundary.
	{
		import cydo.domain.tasks.model : ProcessState;
		import cydo.workflow.sessions.task_runner : TaskSessionRunner, TaskSessionRunnerHost;

		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		enum batchParent = 1, runningChild = 2, waitingAsker = 3,
			lostNoticeAsker = 4, failedAnswerer = 5, completeBatchParent = 6, completedChild = 7,
			cancelledAsker = 8;
		foreach (tid; [waitingAsker, lostNoticeAsker, failedAnswerer, completeBatchParent, completedChild, cancelledAsker])
			f.tasks[tid] = TaskData(tid, "local", f.tasks[batchParent].projectPath);
		int[] waitingTasks = [batchParent, waitingAsker, lostNoticeAsker, completeBatchParent, cancelledAsker];
		foreach (tid; waitingTasks)
		{
			f.tasks[tid].status = TaskStatus.waiting;
			f.tasks[tid].installProcessQueue(new TaskProcessQueue(
				(ProcessState goal) => resolve(goal), ProcessState.Dead));
		}
		f.persistence.addTaskDep(batchParent, runningChild, runningChild, 0);
		f.tasks[completedChild].status = TaskStatus.completed;
		f.tasks[completedChild].resultText = "completed before restart";
		f.persistence.addTaskDep(completeBatchParent, completedChild, completedChild, 0);
		f.persistence.insertQuestion(waitingAsker, runningChild, "still unanswered");
		auto cancelledQid = f.persistence.insertQuestion(cancelledAsker, runningChild, "cancelled");
		f.persistence.cancelQuestion(cancelledQid);
		auto lostQid = f.persistence.insertQuestion(lostNoticeAsker, failedAnswerer,
			"answerer will fail");

		// Leave the failure notice queued in the old backend when it shuts down.
		auto beforeRestart = f.makeBackend();
		beforeRestart.rebuildWaits();
		f.shuttingDown = true;
		drainNextTicks();
		auto result = f.persistence.loadTaskDeps()[1].results[0].jsonParse!TaskResult;
		assert(result.tid == completedChild && result.status == "success"
			&& result.summary == "completed before restart");
		f.tasks[failedAnswerer].status = TaskStatus.failed;
		beforeRestart.onTaskTerminal(failedAnswerer);
		assert(beforeRestart.mailbox(lostNoticeAsker).events.array ==
			[MailboxEvent(MailboxEvent.Kind.failed, 0, lostQid,
				format!"Question %d: Session ended while waiting for Ask response"(lostQid),
				failedAnswerer)]);
		f.shuttingDown = false;

		auto b = f.makeBackend();
		b.rebuildWaits();
		int[] nudged;
		auto runner = new RestartRoutingTestRunner(TaskSessionRunnerHost(
			getTask: (int tid) => &f.tasks[tid],
			snapshotTaskIds: () => waitingTasks,
			catalogChanged: (int tid) {},
			isSingletonTask: (const TaskData* td) => false,
			hasOutstandingWork: &b.hasOutstandingWork,
			unparkMailbox: (int) {},
			sendSystemRestartNudge: (int tid, AgentSession target, TurnClaim claim, bool retryToolCall) {
				assert(retryToolCall);
				nudged ~= tid;
				f.tasks[tid].acceptTurn(claim);
				return resolve(SubmissionOutcome());
			},
		));
		runner.resumeInFlightTasks();
		drainNextTicks();
		foreach (tid; waitingTasks)
			assert(!f.tasks[tid].processQueue.alivePending && !f.tasks[tid].processQueue.deadPending);
		assert(nudged == [lostNoticeAsker, cancelledAsker], format!"Unexpected restart nudges: %s"(nudged));
	}

	// An implicit Ask announces its parent while the call is still pending.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto b = f.makeBackend();
		bool returned;
		auto call = new RecordingEnricher;
		b.handleAsk("2", call, "question", -1, new ToolCallCancellation).then((McpResult r) {
			returned = true;
		}).ignoreResult();
		drainNextTicks();

		assert(!returned);
		auto qid = f.persistence.loadQuestions()[0].qid;
		assert(call.events.array == [
			CydoItemEnrichedEvent(target_tid: 1, qid: qid),
			waitingEnrichment(CarrierWait(null, [WaitingQuestion(qid, 1)], 0)),
		]);
	}

	// An implicit Ask from a top-level task is rejected without enrichment.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto b = f.makeBackend();
		McpResult result;
		auto call = new RecordingEnricher;
		b.handleAsk("1", call, "question", -1, new ToolCallCancellation).then((McpResult r) {
			result = r;
		}).ignoreResult();
		drainNextTicks();

		assert(result.isError && result.text.canFind("No parent task"));
		assert(call.events.length == 0);
	}

	// An Answer to an unknown question is rejected without enrichment.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto b = f.makeBackend();
		McpResult result;
		auto call = new RecordingEnricher;
		b.handleAnswer("1", call, 999, "reply").then((McpResult r) {
			result = r;
		}).ignoreResult();
		drainNextTicks();

		assert(result.isError && result.text.canFind("Unknown question ID: 999"));
		assert(call.events.length == 0);
	}

	// A batch can release an Ask or Request while its own question remains open.
	foreach (request; [false, true])
	{
		import std.json : parseJSON;

		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
		f.integratorTid = 3;
		auto b = f.makeBackend();
		f.createHeldBatch(b, 1, [2]);

		McpResult[] results;
		auto call = new RecordingEnricher;
		auto cancellation = new ToolCallCancellation;
		auto pending = request
			? b.handleRequest("1", call, "integrator", "review this", cancellation)
			: b.handleAsk("1", call, "review this", 3, cancellation);
		pending.then((McpResult r) { results ~= r; }).ignoreResult();
		drainNextTicks();
		auto qid = f.persistence.loadQuestions()[0].qid;
		assert(results.length == 0);

		f.tasks[2].resultText = "batch finished first";
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		assert(results.length == 1 && !results[0].isError);
		auto payload = parseJSON(results[0].text);
		assert(payload.object.length == 2 && payload["result"]["note"].str.length > 0);
		auto outcome = payload["result"];
		outcome.object.remove("note");
		assert(outcome == parseJSON(format!(`{"qid":%d,"tid":3,"status":"in_progress"}`)(qid)));
		auto batch = parseMailboxIncomingEvent!BatchResultEnvelope(results[0]);
		assert(batch.tasks.length == 1);
		assert(batch.tasks[0].json.jsonParse!TaskResult.summary == "batch finished first");
	}

	// Request releases the asker at Answer while the integrator's turn continues.
	foreach (status; [TaskStatus.active, TaskStatus.waiting])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
		f.integratorTid = 2;
		f.tasks[2].parentTid = 0;
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		McpResult requested, presented, delivered;
		f.tasks[1].observeTurn();
		auto requestCall = new RecordingEnricher;
		b.handleRequest("1", requestCall, "integrator", "land this", new ToolCallCancellation).then((McpResult r) {
			requested = r;
		}).ignoreResult();
		drainNextTicks();
		assert(f.singletonForTaskCalls == 1);
		auto qid = f.persistence.loadQuestions()[0].qid;
		auto target = CydoItemEnrichedEvent(target_tid: 2, qid: qid);
		auto waiting = waitingEnrichment(CarrierWait(null, [WaitingQuestion(qid, 2)], 0));
		assert(requestCall.events.array == [target, waiting]);
		assert(f.tasks[1].status == TaskStatus.waiting && requested.text.length == 0);
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { presented = r; }).ignoreResult();
		drainNextTicks();
		auto question = parseMailboxIncomingEvent!QuestionResult(presented);
		assert(question.message == "land this");
		assert(f.persistence.loadQuestions() == [b.questions_[question.qid]]);
		f.tasks[2].status = status;
		auto answerCall = new RecordingEnricher;
		b.handleAnswer("2", answerCall, question.qid, "landed").then((McpResult r) {
			delivered = r;
		}).ignoreResult();
		drainNextTicks();

		assert(!requested.isError && parseMailboxIncomingEvent!AnswerResult(requested).message == "landed");
		import std.json : parseJSON;
		assert(parseJSON(requested.text).object.length == 1);
		assert(!delivered.isError && delivered.text.jsonParse!AnswerResult.status == "delivered");
		assert(f.focusHints[$ - 1] == [2, 1]);
		assert(requestCall.events.array == [target, waiting, waitingEnrichment(CarrierWait.init)]);
		assert(answerCall.events.array == [CydoItemEnrichedEvent(target_tid: 1)]);
		assert(b.questions_[question.qid].state == QuestionState.answered);
		assert(f.persistence.loadQuestions() == [b.questions_[question.qid]]);
		b.onToolCallDelivered("1", requested);
		assert(f.persistence.loadQuestions().length == 0);
		assert(f.tasks[1].status == TaskStatus.active && b.questions_.length == 0);
		assert(f.tasks[2].status == status && f.tasks[2].turns.busy);
	}

	// Request describes the checkout of a root that created its worktree after launch.
	{
		import std.file : mkdir;
		import std.path : buildPath;
		import cydo.domain.tasks.model : defaultTaskDirTemplate;
		import cydo.runtime.config : WorkspaceConfig;
		import cydo.workflow.workspace.task_path_resolver : TaskPathResolver, TaskPathResolverHost;

		auto scratch = TestDir("request-directory");
		auto f = new BatchInvariantFixture(scratch.path);
		f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
		f.integratorTid = 2;
		f.tasks[2].parentTid = 0;
		f.tasks[2].observeTurn();
		auto caller = &f.tasks[1];
		mkdir(caller.projectPath);
		caller.worktreeTid = caller.tid;
		caller.entryPoint = "start";
		f.entryPointsByProject[caller.projectPath] = [
			UserEntryPointDef(name: "start", task_type: "parent", worktree: WorktreeMode.inherit),
		];
		auto resolver = new TaskPathResolver(TaskPathResolverHost(
			projectRepo: path => ProjectRepoResolution(path, false),
			getTask: (int tid) => tid in f.tasks,
			workspaces: () => [WorkspaceConfig(name: "local", root: scratch.path)],
			dataDir: () => buildPath(scratch.path, "data"),
			taskDirTemplate: () => parsePromptTemplateText(defaultTaskDirTemplate),
			entryPointsForProject: (string path) => f.entryPointsByProject[path],
		));
		assert(resolver.effectiveCwd(caller) == caller.projectPath);
		auto backend = f.makeBackend();
		backend.host_.workDirectory = &resolver.workDirectory;
		backend.host_.readPromptFile = (string path, string project, string[string] vars) {
			assert(path == "prompts/singleton_request.md");
			return vars["directory"];
		};
		backend.handleRequest("1", new RecordingEnricher, "integrator", "land this",
			new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		McpResult presented;
		backend.awaitEvent(2, new RecordingEnricher).then((McpResult result) {
			presented = result;
		}).ignoreResult();
		drainNextTicks();
		assert(!presented.isError);
		assert(parseMailboxIncomingEvent!QuestionResult(presented).message
			== buildPath(scratch.path, "data", "tasks", "local", "1", "worktree"));
	}

	// Unknown and unoffered targets are rejected before starting a singleton.
	foreach (target; ["unknown", "reviewer"])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.singletons = [
			SingletonDef("integrator", "child", "", "", SingletonAudience.all),
			SingletonDef("reviewer", "child"),
		];
		auto b = f.makeBackend();
		McpResult result;
		auto call = new RecordingEnricher;
		b.handleRequest("1", call, target, "review this", new ToolCallCancellation).then((McpResult r) {
			result = r;
		}).ignoreResult();
		drainNextTicks();

		assert(result.isError);
		assert(result.text == "Singleton '" ~ target
			~ "' is unavailable. Valid targets: integrator");
		assert(f.singletonForTaskCalls == 0);
		assert(call.events.length == 0);
	}

	// List audience: unlisted interactive caller is refused; listed autonomous caller succeeds.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.taskTypes ~= TaskTypeDef(name: "listed");
		f.entryPointsByProject[f.tasks[1].projectPath] = [UserEntryPointDef("start", "parent")];
		f.singletons = [
			SingletonDef("integrator", "child", "", "", SingletonAudience(SingletonAudience.Kind.types, ["listed"])),
		];
		auto b = f.makeBackend();
		McpResult refused;
		b.handleRequest("1", new RecordingEnricher, "integrator", "help", new ToolCallCancellation).then((McpResult r) {
			refused = r;
		}).ignoreResult();
		drainNextTicks();
		assert(refused.isError && refused.text == "Singleton 'integrator' is unavailable. Valid targets: (none)", refused.text);
		assert(f.singletonForTaskCalls == 0);

		f.tasks[1].taskType = "listed";
		b.handleRequest("1", new RecordingEnricher, "integrator", "help", new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		assert(f.singletonForTaskCalls == 1);
	}

	// Steward offered_to [plan_mode, oversee] refuses Request from write_mode and plan.
	foreach (callerType; ["write_mode", "plan"])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.taskTypes = [
			TaskTypeDef(name: "write_mode"),
			TaskTypeDef(name: "plan"),
			TaskTypeDef(name: "plan_mode"),
			TaskTypeDef(name: "oversee"),
			TaskTypeDef(name: "steward"),
		];
		f.entryPointsByProject[f.tasks[1].projectPath] = [
			UserEntryPointDef("direct", "write_mode"),
			UserEntryPointDef("plan_mode", "plan_mode"),
		];
		f.singletons = [
			SingletonDef("docs_steward", "steward", "prompts/steward.md", "Documentation steward",
				SingletonAudience(SingletonAudience.Kind.types, ["plan_mode", "oversee"]),
				"", "User-facing docs."),
		];
		f.tasks[1].taskType = callerType;
		auto b = f.makeBackend();
		McpResult refused;
		b.handleRequest("1", new RecordingEnricher, "docs_steward", "check docs", new ToolCallCancellation)
			.then((McpResult r) { refused = r; }).ignoreResult();
		drainNextTicks();
		assert(refused.isError && refused.text.canFind("Singleton 'docs_steward' is unavailable"), refused.text);
		assert(f.singletonForTaskCalls == 0);
	}

	// A Request keeps its own enrichment destination across singleton startup.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		auto singleton = new Promise!int;
		b.host_.singletonForTask = (int tid, string name, Exception delegate() beforeWrite) => singleton;
		auto call = new RecordingEnricher;
		b.handleRequest("1", call, "integrator", "land this", new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		assert(call.events.length == 0);
		singleton.fulfill(2);
		drainNextTicks();
		auto qid = f.persistence.loadQuestions()[0].qid;
		assert(call.events.array == [
			CydoItemEnrichedEvent(target_tid: 2, qid: qid),
			waitingEnrichment(CarrierWait(null, [WaitingQuestion(qid, 2)], 0)),
		]);
	}

	// A cancelled Request must have no question side effects when startup finishes.
	{
		import cydo.mcp : ToolCallCancellation;
		import cydo.protocol : TranslatedEvent;
		import cydo.workflow.tools.live_calls : LiveToolCalls, LiveToolCallsHost;

		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		auto singleton = new Promise!int;
		b.host_.singletonForTask = (int tid, string name, Exception delegate() beforeWrite) => singleton;
		int[] appendedTids;
		auto calls = new LiveToolCalls(LiveToolCallsHost(
			appendTaskEvent: (int tid, TranslatedEvent event) { appendedTids ~= tid; },
			historyGeneration: (int tid) => 1UL,
		));
		calls.openTask(1);
		calls.toolStarted(1, "r", 1);
		auto cancellation = new ToolCallCancellation;
		auto call = calls.register(1, "r", cancellation);
		b.handleRequest("1", call, "integrator", "land this", cancellation).ignoreResult();
		drainNextTicks();
		assert(!cancellation.cancelled);
		assert(f.persistence.loadQuestions().length == 0);
		assert(f.tasks[1].status == TaskStatus.active);
		assert(appendedTids.length == 0);
		calls.closeTask(1);
		assert(cancellation.cancelled);
		calls.openTask(1);
		calls.toolStarted(1, "r", 1);
		string deliveredQuestion;
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { deliveredQuestion = r.text; }).ignoreResult();
		drainNextTicks();
		assert(deliveredQuestion.length == 0);
		singleton.fulfill(2);
		drainNextTicks();
		const persisted = f.persistence.loadQuestions().length;
		const callerStatus = f.tasks[1].status;
		assert(persisted == 0 && deliveredQuestion.length == 0 && callerStatus == TaskStatus.active,
			format!"Cancelled Request after singleton startup: persisted=%s, delivered=%s, caller status=%s"
				(persisted, deliveredQuestion, callerStatus));
		assert(appendedTids.length == 0);
		calls.settle(call);
	}

	// Recovered batch rows survive until submission is accepted, including during retry.
	enum RecoveredSubmission { accepted, asynchronousRejection, terminalRejection }
	foreach (outcome; [RecoveredSubmission.accepted,
		RecoveredSubmission.asynchronousRejection, RecoveredSubmission.terminalRejection])
	{
		const caseName = format!"Recovered batch: %s"(outcome);
		enum firstResult = "first recovered result", secondResult = "second recovered result";
		enum failureSubject = "Failed to deliver recovered sub-task results";
		const failureReason = caseName ~ " from prepared send";
		const initialStatus = outcome == RecoveredSubmission.asynchronousRejection
			? TaskStatus.active : TaskStatus.waiting;
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = initialStatus;
		f.tasks[2].status = TaskStatus.completed;
		f.tasks[2].resultText = firstResult;
		f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
		f.tasks[3].status = TaskStatus.completed;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[3].resultText = secondResult;
		f.persistence.addTaskDep(1, 2, 2, 0);
		f.persistence.addTaskDep(1, 3, 2, 1);

		auto b = f.makeBackend();
		auto send = b.host_.sendPreparedKnownSystemMessage;
		auto gate = new Promise!SubmissionOutcome;
		string offeredBody;
		int[] offeredTids;
		int activations;
		b.host_.sendPreparedKnownSystemMessage =
			(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
				offeredTids ~= tid;
				assert(blocks.length == 1, caseName);
				offeredBody = blocks[0].text;
				return gate.then((SubmissionOutcome submission) {
					if (submission.rejection !is null)
						return submission;
					assert(f.tasks[tid].status == TaskStatus.waiting, caseName);
					activations++;
					f.tasks[tid].status = TaskStatus.active;
					if (commit !is null) commit(&f.tasks[tid]);
					f.tasks[tid].acceptTurn(claim);
					return submission;
				});
			};
		f.shuttingDown = true;
		f.wakeGate = new Promise!void;
		b.rebuildWaits();
		drainNextTicks();
		f.shuttingDown = false;
		assert(b.pump(1), caseName);
		auto deps = f.persistence.loadTaskDeps();
		assert(deps.length == 1 && deps[0].childTids == [2, 3], caseName);
		assert(deps[0].results[0].jsonParse!TaskResult.summary == firstResult
			&& deps[0].results[1].jsonParse!TaskResult.summary == secondResult, caseName);
		assert(f.wakeCalls == 1 && offeredTids.length == 0, caseName);
		f.wakeGate.fulfill();
		f.wakeGate = null;
		drainNextTicks();
		assert(offeredTids == [1], caseName);
		assert(offeredBody.canFind(firstResult) && offeredBody.canFind(secondResult), caseName);
		assert(f.persistence.loadTaskDeps() == deps, caseName);
		assert(activations == 0, caseName);

		assert(f.tasks[1].status == initialStatus && f.tasks[1].turns.busy && !f.tasks[1].turns.turnOpen, caseName);
		assert(!b.pump(1), caseName);
		if (outcome == RecoveredSubmission.accepted)
		{
			gate.fulfill(SubmissionOutcome());
			drainNextTicks();
			assert(f.tasks[1].status == TaskStatus.active && f.tasks[1].turns.busy, caseName);
			assert(activations == 1 && offeredTids == [1], caseName);
			assert(f.persistence.loadTaskDeps().length == 0, caseName);
			assert(f.recoveryDiagnosticTids.length == 0 && b.mailbox(1).empty, caseName);
			continue;
		}

		if (outcome == RecoveredSubmission.terminalRejection)
		{
			f.tasks[1].status = TaskStatus.failed;
			f.tasks[1].resultText = "runner-owned failure";
		}
		gate.fulfill(SubmissionOutcome(new Exception(failureReason)));
		drainNextTicks();
		assert(!f.tasks[1].turns.busy && activations == 0 && offeredTids == [1], caseName);
		assert(f.persistence.loadTaskDeps() == deps, caseName);
		assert(b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, 2)], caseName);
		assert(f.activeToWaitingTransitions
			== (outcome == RecoveredSubmission.asynchronousRejection ? 1 : 0), caseName);
		if (outcome == RecoveredSubmission.terminalRejection)
		{
			assert(f.tasks[1].status == TaskStatus.failed, caseName);
			assert(f.tasks[1].resultText == "runner-owned failure", caseName);
			assert(f.recoveryDiagnosticTids.length == 0, caseName);
			continue;
		}

		assert(f.tasks[1].status == TaskStatus.waiting, caseName);
		assert(f.recoveryDiagnosticTids == [1], caseName);
		assert(f.recoveryDiagnosticSubjects == [failureSubject], caseName);
		assert(f.recoveryDiagnosticBodies == [failureReason], caseName);
		b.host_.sendPreparedKnownSystemMessage = send;
		assert(!b.pump(1), caseName);
		f.tasks[4] = TaskData(4, "local", f.tasks[1].projectPath);
		f.tasks[4].status = TaskStatus.active;
		f.tasks[4].firstSubmissionAccepted = true;
		f.createHeldBatch(b, 1, [4]);
		f.tasks[4].resultText = "new result after refusal";
		assert(b.finalizeCompletedSubTask(4), caseName);
		drainNextTicks();
		assert(f.acceptedPreparedTids == [1] && f.sentBodies.length == 2, caseName);
		assert(f.sentBodies[0] == offeredBody && f.sentBodies[1].canFind("new result after refusal"), caseName);
		assert(f.persistence.loadTaskDeps().length == 0, caseName);
		assert(b.mailbox(1).empty && !b.pump(1), caseName);
		assert(f.recoveryDiagnosticTids == [1], caseName);
	}

	// New mail gets one attempt. A single send merges the refused batch with the new batch.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.preparedSendGate = new Promise!SubmissionOutcome;
		auto b = f.makeBackend();
		auto first = f.createHeldBatch(b, 1, [2]);
		auto second = f.createHeldBatch(b, 1, [3]);
		f.tasks[2].resultText = "first result";
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		assert(f.sendCalls == 1 && b.mailbox(1).empty);
		f.tasks[3].resultText = "second result";
		assert(b.finalizeCompletedSubTask(3));
		drainNextTicks();
		assert(f.sendCalls == 1 && !b.pump(1));

		enum refusal = "native mailbox refusal";
		auto rejected = f.preparedSendGate;
		f.preparedSendGate = null;
		rejected.fulfill(SubmissionOutcome(new Exception(refusal)));
		drainNextTicks();
		assert(f.sendCalls == 2 && f.tasks[1].turns.turnOpen);
		assert(f.acceptedPreparedTids == [1]);
		assert(f.sentBodies[0].canFind("first result") && f.sentBodies[2].canFind("second result")
			&& f.sentBodies[1].canFind("first result"));
		assert(f.recoveryDiagnosticSubjects == ["Failed to deliver recovered sub-task results"]);
		assert(f.recoveryDiagnosticBodies == [refusal]);
		assert(b.mailbox(1).empty);
		assert(!b.batchRegistry_.exists(first) && !b.batchRegistry_.exists(second));
	}

	// Also retry when a new push went straight to a waiter, and preserve
	// parking when an old event reappears through putBack without a push.
	foreach (pushToWaiter; [true, false])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.preparedSendGate = new Promise!SubmissionOutcome;
		auto b = f.makeBackend();
		auto batch = f.createHeldBatch(b, 1, [2]);
		f.tasks[2].resultText = "batch result";
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		assert(f.sendCalls == 1 && b.mailbox(1).empty);
		if (pushToWaiter)
		{
			bool received;
			auto waiter = b.mailbox(1).register((in MailboxEvent e) => true);
			waiter.wake().then({ received = !b.mailbox(1).claim(waiter).isNull; }).ignoreResult();
			b.mailbox(1).push(MailboxEvent(MailboxEvent.Kind.failed));
			drainNextTicks();
			assert(received && b.mailbox(1).empty);
		}
		else
		{
			b.questions_[1] = QuestionRecord(1, 2, 1, "put-back question");
			b.deliveryAttempt(1, [MailboxEvent(MailboxEvent.Kind.question, 0, 1)], null, 0)(false);
		}
		auto gate = f.preparedSendGate;
		f.preparedSendGate = null;
		gate.fulfill(SubmissionOutcome(new Exception("refused")));
		drainNextTicks();
		if (!pushToWaiter)
		{
			assert(f.sendCalls == 1 && b.mailbox(1).parked && !b.pump(1));
			b.questions_[2] = QuestionRecord(2, 2, 1, "fresh question");
			b.mailbox(1).push(MailboxEvent(MailboxEvent.Kind.question, 0, 2));
			assert(b.pump(1));
			drainNextTicks();
			assert(f.sentBodies.join("\n").canFind("put-back question"));
		}
		assert(f.sendCalls == 2 && f.recoveryDiagnosticBodies.length == 1);
		assert(!b.batchRegistry_.exists(batch) && !b.pump(1));
	}

	// Shutdown leaves a held live batch available for a later delivery attempt.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();

		auto handle = f.createHeldBatch(b, 1, [2]);
		f.tasks[2].resultText = "completed before shutdown";
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		f.tasks[1].closeTurnForTest();

		f.shuttingDown = true;
		assert(!b.pump(1));
		assert(f.wakeCalls == 0 && f.sendCalls == 0);
		assert(b.mailbox(1).events.length == 1 && b.batchRegistry_.exists(handle));

		f.shuttingDown = false;
		assert(b.pump(1));
		assert(f.wakeCalls == 1);
		f.shuttingDown = true;
		drainNextTicks();
		assert(!f.tasks[1].turns.busy && f.sendCalls == 0);
		assert(b.mailbox(1).events.length == 1 && b.batchRegistry_.exists(handle));

		f.shuttingDown = false;
		assert(b.pump(1));
		drainNextTicks();
		assert(f.wakeCalls == 2 && f.sendCalls == 1);
		assert(f.sentBodies[0].canFind("completed before shutdown"));
		assert(b.mailbox(1).empty && !b.batchRegistry_.exists(handle));
	}

	// Shutdown also preserves held results reconstructed at startup.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = TaskStatus.waiting;
		f.tasks[2].status = TaskStatus.completed;
		f.tasks[2].resultText = "completed before shutdown";
		f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
		f.tasks[3].status = TaskStatus.failed;
		f.tasks[3].resultText = "failed before shutdown";
		f.persistence.addTaskDep(1, 2, 2, 0);
		f.persistence.addTaskDep(1, 3, 2, 1);
		auto handle = BatchHandle(1, 2);
		auto b = f.makeBackend();
		b.rebuildWaits();
		f.shuttingDown = true;
		drainNextTicks();
		auto deps = f.persistence.loadTaskDeps();
		assert(!b.pump(1));
		assert(f.wakeCalls == 0 && f.sendCalls == 0);
		assert(b.mailbox(1).events.length == 1 && b.batchRegistry_.exists(handle));
		assert(f.persistence.loadTaskDeps() == deps);

		f.shuttingDown = false;
		assert(b.pump(1));
		assert(f.wakeCalls == 1);
		f.shuttingDown = true;
		drainNextTicks();
		assert(!f.tasks[1].turns.busy && f.sendCalls == 0);
		assert(b.mailbox(1).events.length == 1 && b.batchRegistry_.exists(handle));
		assert(f.persistence.loadTaskDeps() == deps);

		f.shuttingDown = false;
		assert(b.pump(1));
		drainNextTicks();
		assert(f.wakeCalls == 2 && f.sendCalls == 1);
		assert(f.sentBodies[0].canFind("completed before shutdown"));
		assert(f.sentBodies[0].canFind("failed before shutdown"));
		assert(f.persistence.loadTaskDeps().length == 0);
		assert(b.mailbox(1).empty && !b.batchRegistry_.exists(handle));
	}

	// Shutdown after submission starts preserves the drained FIFO on rejection.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].status = TaskStatus.completed;
		f.tasks[2].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[4] = TaskData(4, "local", f.projectPath);
		f.tasks[4].status = TaskStatus.active;
		f.tasks[4].firstSubmissionAccepted = true;
		f.preparedSendGate = new Promise!SubmissionOutcome;
		auto b = f.makeBackend();
		bool firstResolved, secondResolved;
		b.handleAsk("1", new RecordingEnricher, "first held question", 2, new ToolCallCancellation).then((McpResult r) {
			firstResolved = true;
		}).ignoreResult();
		drainNextTicks();
		auto handle = f.createHeldBatch(b, 2, [4]);
		f.tasks[4].resultText = "held batch result";
		assert(b.finalizeCompletedSubTask(4));
		drainNextTicks();
		b.handleAsk("3", new RecordingEnricher, "second held question", 2, new ToolCallCancellation).then((McpResult r) {
			secondResolved = true;
		}).ignoreResult();
		drainNextTicks();
		auto held = b.mailbox(2).events.array;
		assert(held.length == 3);
		f.tasks[2].closeTurnForTest();
		assert(b.pump(2));
		drainNextTicks();
		assert(b.mailbox(2).empty && f.sentTids == [2]);

		f.shuttingDown = true;
		f.preparedSendGate.fulfill(SubmissionOutcome(new SessionSubmissionCancelled("shutdown during submission")));
		drainNextTicks();
		assert(f.acceptedPreparedTids.length == 0);
		assert(!f.tasks[2].turns.busy && f.tasks[2].status == TaskStatus.completed);
		assert(!firstResolved && !secondResolved);
		assert(b.questions_.length == 2 && b.batchRegistry_.exists(handle));
		assert(b.mailbox(2).events.array == held);

		f.shuttingDown = false;
		f.preparedSendGate = null;
		assert(b.pump(2));
		drainNextTicks();
		assert(f.acceptedPreparedTids == [2] && f.sentBodies.length == 6);
		assert(f.sentBodies[3 .. $] == f.sentBodies[0 .. 3]);
		assert(f.sentBodies[3].canFind("first held question"));
		assert(f.sentBodies[4].canFind("held batch result"));
		assert(f.sentBodies[5].canFind("second held question"));
		assert(!firstResolved && !secondResolved);
		assert(b.mailbox(2).empty && !b.batchRegistry_.exists(handle));
		assert(!b.pump(2));
	}

	// A partial mixed batch emits no hint. Reject the first delivery
	// attempt and verify the retry emits exactly one hint per child.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		McpResult outcome, retry;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2), LaunchedTask(3)], new ToolCallCancellation).then((McpResult r) {
			outcome = r;
		}).ignoreResult();
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		assert(f.focusHints.length == 0 && outcome.settleDelivery is null);
		f.tasks[3].status = TaskStatus.failed;
		assert(b.recordChildTerminal(3));
		drainNextTicks();
		assert(outcome.isError && f.focusHints.length == 0);
		b.onMcpDeliveryFailed("1", outcome);
		assert(f.focusHints.length == 0);
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { retry = r; }).ignoreResult();
		drainNextTicks();
		assert(outcome.text == retry.text);
		b.onToolCallDelivered("1", retry);
		assert(f.focusHints == [[2, 1], [3, 1]]);
	}

	// The parent can become terminal between sending the failure result
	// and running the deferred delivery callback.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		McpResult outcome;
		b.handleAsk("1", new RecordingEnricher, "question", 2, new ToolCallCancellation).then((McpResult r) {
			outcome = r;
		}).ignoreResult();
		drainNextTicks();
		McpResult question;
		b.awaitEvent(2, new RecordingEnricher).then((McpResult result) { question = result; }).ignoreResult();
		drainNextTicks();
		b.onToolCallDelivered("2", question);
		f.tasks[2].status = TaskStatus.failed;
		b.onTaskTerminal(2);
		drainNextTicks();
		assert(outcome.isError && outcome.settleDelivery !is null);
		f.tasks[1].status = TaskStatus.completed;
		b.onTaskTerminal(1);
		b.onToolCallDelivered("1", outcome);
		assert(f.focusHints == [[1, 2], [2, 1]],
			"Accepted failed Ask loses return hint if its asker ends before settlement");
	}

	// Settling a completed or failed batch emits one hint, even if the
	// runner tries to record the same terminal child before delivery.
	foreach (failed; [false, true])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto b = f.makeBackend();
		McpResult outcome;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation).then((McpResult r) {
			outcome = r;
		}).ignoreResult();
		if (failed)
		{
			f.tasks[2].status = TaskStatus.failed;
			assert(b.recordChildTerminal(2));
		}
		else
			assert(b.finalizeCompletedSubTask(2));
		assert(b.recordChildTerminal(2));
		drainNextTicks();
		assert(f.focusHints.length == 0 && outcome.isError == failed);
		b.onToolCallDelivered("1", outcome);
		assert(f.focusHints == [[2, 1]]);
	}

	// Each outcome returns focus exactly once across turn end and the
	// production session-exit callback, after the original batch is gone.
	enum FollowUpOutcome { answered, unanswered, failed, failedOnYield }
	foreach (outcome; [FollowUpOutcome.answered, FollowUpOutcome.unanswered,
		FollowUpOutcome.failed, FollowUpOutcome.failedOnYield])
	{
		import std.algorithm : filter;
		import std.range : array;
		import cydo.workflow.sessions.task_runner : TaskSessionRunnerHost, finishFollowUpSession;

		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto answer = outcome == FollowUpOutcome.answered;
		auto onYield = outcome == FollowUpOutcome.failedOnYield;
		auto failed = onYield || outcome == FollowUpOutcome.failed;
		f.tasks[2].relationType = "subtask";
		f.tasks[2].resultText = "original batch result";
		auto b = f.makeBackend();
		McpResult batchResult, askResult, answerResult;
		int batchOutcomes, askOutcomes, reminders, onYieldCalls;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation).then((McpResult r) {
			batchResult = r;
			batchOutcomes++;
		}).ignoreResult();
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		assert(!batchResult.isError
			&& parseMailboxIncomingEvent!BatchResultEnvelope(batchResult).tasks.length == 1);
		auto originalBatchResult = batchResult.text;
		assert(originalBatchResult.canFind("original batch result"));
		b.onToolCallDelivered("1", batchResult);
		assert(!b.hasLiveBatchOwner(2) && !b.hasBatchChild(2));

		auto firstFollowUpHint = f.focusHints.length;
		if (failed)
			f.tasks[2].observeTurn();
		b.handleAsk("1", new RecordingEnricher, "follow up", 2, new ToolCallCancellation).then((McpResult r) {
			askResult = r;
			askOutcomes++;
		}).ignoreResult();
		McpResult otherAskResult;
		int otherQid, otherAskOutcomes;
		if (failed)
		{
			f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
			f.tasks[3].status = TaskStatus.active;
			f.tasks[3].firstSubmissionAccepted = true;
			b.handleAsk("3", new RecordingEnricher, "parallel follow up", 2, new ToolCallCancellation).then((McpResult r) {
				otherAskResult = r;
				otherAskOutcomes++;
			}).ignoreResult();
			drainNextTicks();
			f.tasks[2].closeTurnForTest();
			assert(b.pump(2));
			drainNextTicks();
			otherQid = b.presentedQuestionFor(2, 3);
			assert(otherQid > 0);
		}
		drainNextTicks();
		auto qid = b.presentedQuestionFor(2);
		assert(qid > 0);
		assert(f.sentTids == [2] && f.sentBodies.length == (failed ? 2 : 1)
			&& f.sentBodies[0].canFind(followUpFromParentSubject(qid)));
		assert(f.sentSourceTids[0] == f.tasks[2].parentTid);
		assert(f.tasks[2].turns.busy && askResult.text.length == 0);
		f.tasks[2].status = TaskStatus.active;
		if (answer)
		{
			b.handleAnswer("2", new RecordingEnricher, qid, "follow-up answer").then((McpResult r) {
				answerResult = r;
			}).ignoreResult();
			drainNextTicks();
			assert(!askResult.isError && parseMailboxIncomingEvent!AnswerResult(askResult).message == "follow-up answer");
			assert(!answerResult.isError && answerResult.text.jsonParse!AnswerResult.status == "delivered");
			assert(f.focusHints[firstFollowUpHint .. $].filter!(hint => hint == [2, 1]).array == [[2, 1]]);
		}
		assert(f.tasks[2].status == TaskStatus.active && f.tasks[2].turns.busy);

		finishFollowUpSession(gitEnv, (2 in f.tasks), TaskSessionRunnerHost(
			getTask: (int tid) => tid in f.tasks,
			hasLiveBatchOwner: &b.hasLiveBatchOwner,
			hasPendingChildQuestion: &b.hasPendingChildQuestion,
			failPresentedChildQuestions: &b.failPresentedChildQuestions,
			sendPendingChildAnswerReminder: (int tid, AgentSession target) {
				auto hintsBeforeReminder = f.focusHints.length;
				auto sent = b.sendPendingChildAnswerReminder(tid, target);
				assert(f.focusHints.length == hintsBeforeReminder);
				if (sent)
				{
					assert(askOutcomes == 0);
					reminders++;
				}
				return sent;
			},
			recordChildTerminal: (int tid) {
				auto recorded = b.recordChildTerminal(tid);
				assert(!recorded, "Follow-up recorded another batch terminal result");
				return recorded;
			},
			spawnOnYieldContinuation: (int tid) {
				assert(tid == 2 && onYield);
				onYieldCalls++;
			},
			transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to,
				TaskNotificationChange notification) {
				b.host_.transitionTaskFrom(tid, from, to, notification);
				b.onTaskTerminal(tid);
			},
		), failed, onYield);
		drainNextTicks();
		if (!answer)
			b.onToolCallDelivered("1", askResult);
		assert(f.focusHints[firstFollowUpHint .. $].filter!(hint => hint == [2, 1]).array == [[2, 1]]);
		assert(askOutcomes == 1 && reminders == (outcome == FollowUpOutcome.unanswered ? 1 : 0));
		if (failed)
		{
			assert(askResult.isError && mailboxIncomingEvent(askResult)["error"].str == format!"Question %d: first detail\nπ second detail"(qid));
			assert(otherAskOutcomes == 1 && otherAskResult.isError
				&& mailboxIncomingEvent(otherAskResult)["error"].str == format!"Question %d: first detail\nπ second detail"(otherQid));
			b.onToolCallDelivered("3", otherAskResult);
			assert(!b.hasPendingChildQuestion(2) && b.mailbox(3).empty);
		}
		else if (!answer)
			assert(askResult.isError
				&& askResult.text.canFind("Session ended while waiting for Ask response"));
		assert(batchOutcomes == 1 && !batchResult.isError && batchResult.text == originalBatchResult);
		assert(!b.hasBatchChild(2) && b.mailbox(1).empty);
		assert(onYieldCalls == (onYield ? 1 : 0));
	}

	// A batch rebuilt from storage sends its hint when the pump delivers it.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].status = TaskStatus.waiting;
		f.tasks[2].status = TaskStatus.completed;
		f.persistence.addTaskDep(1, 2, 2, 0);
		f.tasks[2].resultText = "completed before restart";
		f.preparedSendGate = new Promise!SubmissionOutcome;
		auto b = f.makeBackend();
		f.shuttingDown = true;
		b.rebuildWaits();
		drainNextTicks();
		assert(f.wakeCalls == 0 && b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, 2)]);
		auto result = f.persistence.loadTaskDeps()[0].results[0].jsonParse!TaskResult;
		assert(result.tid == 2 && result.status == "success"
			&& result.summary == "completed before restart");
		f.shuttingDown = false;
		b.pumpRestoredMailboxes();
		assert(f.wakeCalls == 1);
		drainNextTicks();
		assert(f.sentTids == [1] && f.focusHints.length == 0);
		f.preparedSendGate.fulfill(SubmissionOutcome());
		drainNextTicks();
		assert(f.focusHints == [[2, 1]]);
		assert(!b.hasBatchChild(2));
	}

	// A grandchild question reaches the grandparent's Task carrier.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].parentTid = 2;
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		auto b = f.makeBackend();
		bool grandparentDone, parentDone, askDone, answerDone;
		McpResult grandparentResult, parentResult, askResult, answerResult;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation).then((McpResult r) {
			grandparentDone = true; grandparentResult = r;
		}).ignoreResult();
		b.registerBatchAndAwait("2", new RecordingEnricher, [LaunchedTask(3)], new ToolCallCancellation).then((McpResult r) {
			parentDone = true; parentResult = r;
		}).ignoreResult();
		auto call = new RecordingEnricher;
		b.handleAsk("3", call, "skip-level question", 1, new ToolCallCancellation).then((McpResult r) {
			askDone = true; askResult = r;
		}).ignoreResult();
		drainNextTicks();
		assert(grandparentDone && !parentDone && !askDone);
		auto q = parseMailboxIncomingEvent!QuestionResult(grandparentResult);
		assert(q.tid == 3 && q.qid > 0);
		assert(call.events.array == [
			CydoItemEnrichedEvent(qid: q.qid),
			waitingEnrichment(CarrierWait(null, [WaitingQuestion(q.qid, 1)], 0)),
		]);
		auto answerCall = new RecordingEnricher;
		b.handleAnswer("1", answerCall, q.qid, "reply").then((McpResult r) {
			answerDone = true; answerResult = r;
		}).ignoreResult();
		drainNextTicks();
		assert(askDone && !answerDone);
		assert(answerCall.events.array == [
			CydoItemEnrichedEvent(target_tid: 3),
			waitingEnrichment(CarrierWait([WaitingBatch(2, [2], 0)], null, 0)),
		]);
		assert(parseMailboxIncomingEvent!AnswerResult(askResult).qid == q.qid);
		f.tasks[3].resultText = "grandchild done";
		assert(b.finalizeCompletedSubTask(3));
		drainNextTicks();
		assert(parentDone && !answerDone);
		assert(parseMailboxIncomingEvent!BatchResultEnvelope(parentResult).tasks[0]
			.json.jsonParse!TaskResult.tid == 3);
		f.tasks[2].resultText = "child done";
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		assert(answerDone);
		assert(parseMailboxIncomingEvent!BatchResultEnvelope(answerResult).tasks[0]
			.json.jsonParse!TaskResult.tid == 2);
	}

	// A presented question is cancelled when its asker ends.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto b = f.makeBackend();
		McpResult askResult, presented, late;
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { presented = r; }).ignoreResult();
		b.handleAsk("1", new RecordingEnricher, "question", 2, new ToolCallCancellation).then((McpResult r) {
			askResult = r;
		}).ignoreResult();
		drainNextTicks();
		assert(presented.text.length > 0);
		b.onTaskTerminal(1);
		drainNextTicks();
		assert(askResult.isError);
		b.handleAnswer("2", new RecordingEnricher, parseMailboxIncomingEvent!QuestionResult(presented).qid,
			"late").then((McpResult r) { late = r; }).ignoreResult();
		drainNextTicks();
		assert(late.isError && late.text.canFind("cancelled"));
	}

	// Held question and batch events remain FIFO across carrier calls.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		b.handleAsk("3", new RecordingEnricher, "first", 1, new ToolCallCancellation).ignoreResult();
		drainNextTicks();

		auto handle = f.createHeldBatch(b, 1, [2]);
		f.tasks[2].resultText = "done";
		assert(b.finalizeCompletedSubTask(2));
		McpResult first, second;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { first = r; }).ignoreResult();
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { second = r; }).ignoreResult();
		drainNextTicks();
		assert(parseMailboxIncomingEvent!QuestionResult(first).status == "question");
		assert(parseMailboxIncomingEvent!BatchResultEnvelope(second).tasks.length == 1);
	}

	// Answer acknowledges immediately without an obligation and carries while
	// the answerer still owns a batch.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		b.handleAsk("1", new RecordingEnricher, "direct", 2, new ToolCallCancellation).ignoreResult();
		McpResult presented, delivered;
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { presented = r; }).ignoreResult();
		drainNextTicks();
		auto qid = parseMailboxIncomingEvent!QuestionResult(presented).qid;
		b.handleAnswer("2", new RecordingEnricher, qid, "reply").then((McpResult r) {
			delivered = r;
		}).ignoreResult();
		drainNextTicks();
		assert(delivered.text.jsonParse!AnswerResult.status == "delivered");
		assert(delivered.text.jsonParse!AnswerResult.qid == qid);
	}
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[1].observeTurn();
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();

		auto handle = f.createHeldBatch(b, 2, [3]);
		b.handleAsk("1", new RecordingEnricher, "blocked", 2, new ToolCallCancellation).ignoreResult();
		McpResult presented, answerResult;
		bool answerDone;
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { presented = r; }).ignoreResult();
		drainNextTicks();
		b.handleAnswer("2", new RecordingEnricher, parseMailboxIncomingEvent!QuestionResult(presented).qid,
			"reply").then((McpResult r) {
			answerDone = true; answerResult = r;
		}).ignoreResult();
		drainNextTicks();
		assert(!answerDone);
		f.tasks[3].resultText = "done";
		assert(b.finalizeCompletedSubTask(3));
		drainNextTicks();
		assert(answerDone && parseMailboxIncomingEvent!BatchResultEnvelope(answerResult).tasks.length == 1);
	}

	// A busy answerer can answer only after the idle pump delivers the question.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		enum qid = 1;
		McpResult askResult, earlyAnswer, answerResult;
		b.handleAsk("1", new RecordingEnricher, "held question", 2, new ToolCallCancellation).then((McpResult r) {
			askResult = r;
		}).ignoreResult();
		b.handleAnswer("2", new RecordingEnricher, qid, "early").then((McpResult r) {
			earlyAnswer = r;
		}).ignoreResult();
		drainNextTicks();
		assert(earlyAnswer.isError && earlyAnswer.text.canFind("Unknown question ID"));
		assert(askResult.text.length == 0 && f.sendCalls == 0);

		f.tasks[2].closeTurnForTest();
		assert(b.pump(2));
		drainNextTicks();
		// The send was accepted, so the claim no longer owns the mailbox.
		f.tasks[2].closeTurnForTest();
		assert(!b.pump(2));
		drainNextTicks();
		assert(f.sentTids == [2] && f.sentBodies.length == 1);
		assert(f.sentBodies[0].canFind("held question"));

		b.handleAnswer("2", new RecordingEnricher, qid, "reply").then((McpResult r) {
			answerResult = r;
		}).ignoreResult();
		drainNextTicks();
		assert(!answerResult.isError);
		assert(answerResult.text.jsonParse!AnswerResult.status == "delivered");
		assert(parseMailboxIncomingEvent!AnswerResult(askResult).qid == qid);
	}

	// Idle pump sends held question and batch in one accepted message.
	{
		import cydo.protocol : ItemStartedEvent;
		import cydo.protocol.user_event : UserEventInput;
		import cydo.workflow.system_message_normalizer : SystemMessageNormalizer, SystemMessageNormalizerHost;

		auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
			systemKeyword: () => "SYSTEM",
			projectPathForTask: (int tid) => "",
			loadTemplateText: (string path, string project) => "{{ message }}"));
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		b.host_.buildKnownSystemMessageMeta = &normalizer.buildKnownSystemMessageMeta;
		auto send = b.host_.sendPreparedKnownSystemMessage;
		b.host_.sendPreparedKnownSystemMessage =
			(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
				const(CydoMeta)[] metas, string nonce, void delegate(TaskData*) commit) {
				assert(metas.length == 2 && blocks.length == 2);
				assert(metas[0].label == "Question from task" && metas[1].label == "Sub-task results");
				assert(metas[0].vars["message"] == "held question");
				assert(metas[0].tid == 3 && metas[1].tid == 0);
				foreach (index, ref meta; metas)
					assert(meta.text == blocks[index].text);
				auto event = ItemStartedEvent(item_type: "user_message", content: blocks.dup);
				auto input = jsonParse!UserEventInput(toJson(event));
				assert(normalizer.replayMetaJson(input, tid) == toJson(metas));
				return send(tid, target, claim, blocks, metas, nonce, commit);
			};
		b.handleAsk("3", new RecordingEnricher, "held question", 1, new ToolCallCancellation).ignoreResult();
		drainNextTicks();

		auto handle = f.createHeldBatch(b, 1, [2]);
		f.tasks[2].resultText = "held result";
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		assert(f.sendCalls == 0);
		f.tasks[1].closeTurnForTest();
		f.tasks[1].hasPendingQuestion = true;
		assert(!b.pump(1));
		f.tasks[1].hasPendingQuestion = false;
		assert(b.pump(1));
		drainNextTicks();
		assert(f.sendCalls == 1 && f.sentBodies.length == 2);
		assert(f.sentBodies[0].canFind("held question"));
		assert(f.sentBodies[1].canFind("held result"));
	}

	// A question from the parent counts once presented, while a held
	// question does not become an idle reminder.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		McpResult presented;
		b.handleAsk("1", new RecordingEnricher, "parent asks child", 2, new ToolCallCancellation).ignoreResult();
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { presented = r; }).ignoreResult();
		drainNextTicks();
		assert(parseMailboxIncomingEvent!QuestionResult(presented).status == "question");
		b.onToolCallDelivered("2", presented);
		assert(b.hasPendingChildQuestion(2));
		b.handleAsk("3", new RecordingEnricher, "held question", 2, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		assert(b.hasPendingChildQuestion(2));
		b.onTaskTerminal(1);
		assert(!b.hasPendingChildQuestion(2));
	}

	// The answerer's exit deletes a cancelled question without waking the
	// asker that already terminated.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		McpResult presented;
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { presented = r; }).ignoreResult();
		b.handleAsk("1", new RecordingEnricher, "question", 2, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		auto qid = parseMailboxIncomingEvent!QuestionResult(presented).qid;
		f.tasks[1].status = TaskStatus.failed;
		b.onTaskTerminal(1);
		assert((qid in b.questions_) !is null);
		assert(b.questions_[qid].state == QuestionState.cancelled);
		assert(f.persistence.loadQuestions() == [b.questions_[qid]]);
		auto sendCalls = f.sendCalls;
		f.tasks[2].status = TaskStatus.failed;
		b.onTaskTerminal(2);
		drainNextTicks();
		assert((qid in b.questions_) is null);
		assert(f.persistence.loadQuestions().length == 0);
		assert(b.mailbox(1).empty && !b.mailbox(1).hasWaiter);
		assert(f.sendCalls == sendCalls);
		assert(f.tasks[1].status == TaskStatus.failed);
	}

	// A question stays held during a terminal target's wake. If the asker
	// ends first, neither a successful nor a failed wake presents it.
	foreach (rejectWake; [false, true])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].status = TaskStatus.completed;
		f.wakeGate = new Promise!void;
		auto b = f.makeBackend();
		b.handleAsk("1", new RecordingEnricher, "question during wake", 2, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		assert(b.mailbox(2).events.length == 1);
		assert(f.tasks[2].turns.busy && !f.tasks[2].turns.turnOpen);
		assert(!b.pump(2));
		f.tasks[1].status = TaskStatus.failed;
		b.onTaskTerminal(1);
		assert(b.questions_.length == 0 && b.mailbox(2).empty);
		if (rejectWake)
			f.wakeGate.reject(new TaskWakeFailed(new Exception("wake failed")));
		else
			f.wakeGate.fulfill();
		drainNextTicks();
		assert(!f.tasks[2].turns.busy);
		assert(f.sendCalls == 0 && b.mailbox(1).empty);
	}

	// A question cancelled after the wake but before send confirmation is
	// discarded when delivery fails, without failing it back to its asker.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].status = TaskStatus.completed;
		f.wakeGate = new Promise!void;
		f.preparedSendGate = new Promise!SubmissionOutcome;
		auto b = f.makeBackend();
		b.handleAsk("1", new RecordingEnricher, "question during send", 2, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		f.wakeGate.fulfill();
		drainNextTicks();
		assert(f.sendCalls == 1 && b.mailbox(2).empty);
		f.tasks[1].status = TaskStatus.failed;
		b.onTaskTerminal(1);
		assert(b.questions_[1].state == QuestionState.cancelled);
		f.preparedSendGate.fulfill(SubmissionOutcome(new Exception("send failed")));
		drainNextTicks();
		assert(b.questions_.length == 0);
		assert(b.mailbox(1).empty && !b.mailbox(1).hasWaiter);
		assert(f.sentTids == [2]);
		assert(!f.tasks[2].turns.busy);
	}

	// A presented Ask can fail when the answerer's reminder is rejected.
	{
		import std.format : format;

		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto b = f.makeBackend();
		McpResult presented;
		McpResult[] failures;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { presented = r; }).ignoreResult();
		b.handleAsk("2", new RecordingEnricher, "question awaiting an answer", 1, new ToolCallCancellation).then((McpResult r) {
			failures ~= r;
		}).ignoreResult();
		drainNextTicks();
		assert(!presented.isError && parseMailboxIncomingEvent!QuestionResult(presented).qid > 0);
		b.onToolCallDelivered("1", presented);
		assert(b.hasPendingChildQuestion(1));
		assert(f.focusHints == [[2, 1]]);
		auto submission = new Promise!SubmissionOutcome;
		b.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
			const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
			f.sendCalls++;
			return submission;
		};
		auto claimed = b.sendPendingChildAnswerReminder(1, null);
		auto claimedAgain = b.sendPendingChildAnswerReminder(1, null);
		assert(claimed && !claimedAgain && f.sendCalls == 1);
		assert(failures.length == 0);
		enum rejection = "injected answer-reminder rejection";
		submission.fulfill(SubmissionOutcome(new Exception(rejection)));
		drainNextTicks();
		assert(failures.length == 1);
		auto failure = failures[0];
		assert(failure.isError);
		import std.json : parseJSON;
		auto payload = parseJSON(failure.text);
		assert(payload.object.length == 1);
		auto event = payload["incoming_event"];
		assert(event["status"].str == "failed" && event["tid"].integer == 1
			&& event["qid"].integer == mailboxIncomingEvent(presented)["qid"].integer
			&& event["error"].str.canFind(rejection));
		assert(!b.hasPendingChildQuestion(1));
		b.onToolCallDelivered("2", failure);
		assert(b.questions_.length == 0 && f.persistence.loadQuestions().length == 0);
		assert(b.mailbox(2).empty);
		assert(f.focusHints == [[2, 1], [1, 2]],
			format!"reminder failure delivered to asker, focus hints were %s"(f.focusHints));
	}

	// A failed wake still returns one error to a live asker.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].status = TaskStatus.completed;
		f.wakeGate = new Promise!void;
		auto b = f.makeBackend();
		McpResult failed;
		b.handleAsk("1", new RecordingEnricher, "live question", 2, new ToolCallCancellation).then((McpResult r) {
			failed = r;
		}).ignoreResult();
		f.wakeGate.reject(new TaskWakeFailed(new Exception("wake failed")));
		drainNextTicks();
		assert(failed.isError && failed.text.canFind("wake failed"));
		b.onToolCallDelivered("1", failed);
		assert(b.questions_.length == 0 && b.mailbox(1).empty);
	}

	// A task that ends during startup releases its wake once and keeps its batch.
	foreach (terminalStatus; [TaskStatus.failed, TaskStatus.completed])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[4] = TaskData(4, "local", f.projectPath);
		f.tasks[4].status = TaskStatus.active;
		f.tasks[4].firstSubmissionAccepted = true;
		f.tasks[2].observeTurn();
		f.wakeGate = new Promise!void;
		auto b = f.makeBackend();

		auto handle = f.createHeldBatch(b, 2, [4]);
		f.tasks[4].resultText = "batch result";
		assert(b.finalizeCompletedSubTask(4));
		drainNextTicks();
		f.tasks[2].closeTurnForTest();

		McpResult[] first, second;
		b.handleAsk("1", new RecordingEnricher, "question during startup", 2, new ToolCallCancellation).then((McpResult r) {
			first ~= r;
		}).ignoreResult();
		drainNextTicks();
		assert(f.tasks[2].turns.busy && !f.tasks[2].turns.turnOpen && f.sendCalls == 0);

		f.tasks[2].status = terminalStatus;
		b.onTaskTerminal(2);
		f.wakeGate.reject(new TaskWakeFailed(new Exception("startup failed")));
		drainNextTicks();
		assert(first.length == 1 && first[0].isError
			&& first[0].text.canFind("Session ended"));
		assert(f.tasks[2].turns.quiescent);
		assert(f.wakeCalls == 1 && !f.tasks[2].turns.busy,
			"A failed wake releases once and leaves the batch queued for a later trigger");
		assert(b.mailbox(2).events.length == 1);
		assert(b.mailbox(2).events[0].kind == MailboxEvent.Kind.batch);
		assert(b.mailbox(2).events[0].batchId == handle.batchId);

		f.failEnsure = true;
		b.handleAsk("3", new RecordingEnricher, "question after startup failure", 2, new ToolCallCancellation).then((McpResult r) {
			second ~= r;
		}).ignoreResult();
		drainNextTicks();
		assert(second.length == 1 && second[0].isError
			&& second[0].text.canFind("wake failed"));
		assert(f.wakeCalls == 2 && !f.tasks[2].turns.busy);
		assert(f.sendCalls == 0);
		b.onToolCallDelivered("1", first[0]);
		b.onToolCallDelivered("3", second[0]);
		assert(b.questions_.length == 0);
		assert(b.mailbox(1).empty && !b.mailbox(1).hasWaiter);
		assert(b.mailbox(3).empty && !b.mailbox(3).hasWaiter);
		assert(b.mailbox(2).events.length == 1 && !b.mailbox(2).hasWaiter);
		assert(b.mailbox(2).events[0].kind == MailboxEvent.Kind.batch);
		assert(b.mailbox(2).events[0].batchId == handle.batchId);
	}

	// A target ending during send fails the drained asks and puts back the batch once.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[4] = TaskData(4, "local", f.projectPath);
		f.tasks[4].status = TaskStatus.active;
		f.tasks[4].firstSubmissionAccepted = true;
		f.tasks[2].status = TaskStatus.completed;
		f.tasks[2].observeTurn();
		f.wakeGate = new Promise!void;
		f.preparedSendGate = new Promise!SubmissionOutcome;
		auto b = f.makeBackend();

		auto handle = f.createHeldBatch(b, 2, [4]);
		f.tasks[4].resultText = "batch result";
		assert(b.finalizeCompletedSubTask(4));
		drainNextTicks();
		f.tasks[2].closeTurnForTest();

		McpResult[] first, second;
		b.handleAsk("1", new RecordingEnricher, "first drained question", 2, new ToolCallCancellation).then((McpResult r) {
			first ~= r;
		}).ignoreResult();
		b.handleAsk("3", new RecordingEnricher, "second drained question", 2, new ToolCallCancellation).then((McpResult r) {
			second ~= r;
		}).ignoreResult();
		drainNextTicks();
		f.tasks[2].status = TaskStatus.active;
		f.wakeGate.fulfill();
		drainNextTicks();
		assert(f.sentTids == [2] && f.sentBodies.length == 3);
		assert(b.mailbox(2).empty);
		assert(first.length == 0 && second.length == 0);

		f.tasks[2].status = TaskStatus.failed;
		b.onTaskTerminal(2);
		f.preparedSendGate.fulfill(SubmissionOutcome(new Exception("send failed")));
		drainNextTicks();
		assert(first.length == 1 && first[0].isError
			&& first[0].text.canFind("Session ended"));
		assert(second.length == 1 && second[0].isError
			&& second[0].text.canFind("Session ended"));
		b.onToolCallDelivered("1", first[0]);
		b.onToolCallDelivered("3", second[0]);
		assert(b.questions_.length == 0);
		assert(b.mailbox(1).empty && !b.mailbox(1).hasWaiter);
		assert(b.mailbox(3).empty && !b.mailbox(3).hasWaiter);
		assert(b.mailbox(2).events.length == 1);
		assert(b.mailbox(2).events[0].kind == MailboxEvent.Kind.batch);
		assert(b.mailbox(2).events[0].batchId == handle.batchId);
	}

	// Terminal answerer fails both presented and still-held questions.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		foreach (tid; [3, 4])
		{
			f.tasks[tid] = TaskData(tid, "local", f.projectPath);
			f.tasks[tid].status = TaskStatus.active;
			f.tasks[tid].firstSubmissionAccepted = true;
			f.tasks[tid].observeTurn();
		}
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		McpResult first, second, presented;
		b.handleAsk("3", new RecordingEnricher, "first", 2, new ToolCallCancellation).then((McpResult r) { first = r; }).ignoreResult();
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { presented = r; }).ignoreResult();
		b.handleAsk("4", new RecordingEnricher, "second", 2, new ToolCallCancellation).then((McpResult r) { second = r; }).ignoreResult();
		drainNextTicks();
		assert(parseMailboxIncomingEvent!QuestionResult(presented).message == "first");
		b.onToolCallDelivered("2", presented);
		f.tasks[2].status = TaskStatus.completed;
		b.onTaskTerminal(2);
		drainNextTicks();
		assert(first.isError && second.isError);
		assert(first.text.canFind("Question 1") && second.text.canFind("Question 2"));
		b.onToolCallDelivered("3", first);
		b.onToolCallDelivered("4", second);
		assert(b.questions_.length == 0);
	}

	// A rejected MCP result remains first when a later question arrives.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		auto b = f.makeBackend();

		auto handle = f.createHeldBatch(b, 1, [2]);
		f.tasks[2].resultText = "older batch";
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		auto older = b.mailbox(1).events[0];
		McpResult first;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { first = r; }).ignoreResult();
		drainNextTicks();
		assert(first.text.canFind("older batch") && b.mailbox(1).empty);
		b.handleAsk("3", new RecordingEnricher, "newer question", 1, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		auto newer = b.mailbox(1).events[0];
		assert(newer.kind == MailboxEvent.Kind.question);
		f.shuttingDown = true;
		b.onMcpDeliveryFailed("1", first);
		assert(b.mailbox(1).events.array == [older, newer],
			"Rejected MCP delivery reordered FIFO: " ~
			format!"expected %s then %s, got %s"(older, newer, b.mailbox(1).events));
	}

	// A transport failure must not requeue an already confirmed question.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		auto b = f.makeBackend();
		b.handleAsk("1", new RecordingEnricher, "already presented", 2, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		McpResult result;
		auto first = b.mailbox(2).events[0];
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { result = r; }).ignoreResult();
		drainNextTicks();
		b.onToolCallDelivered("2", result);
		assert(b.presentedQuestionFor(2) == first.qid);
		b.handleAsk("3", new RecordingEnricher, "current carrier", 2, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		auto second = b.mailbox(2).events[0];
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { result = r; }).ignoreResult();
		drainNextTicks();
		f.shuttingDown = true;
		b.onMcpDeliveryFailed("2", result);
		assert(b.mailbox(2).events.array == [second],
			format!"MCP rejection replayed a confirmed question: %s"(b.mailbox(2).events));
	}

	// A rejected prepared delivery must not replay an accepted question.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		auto b = f.makeBackend();
		b.handleAsk("1", new RecordingEnricher, "accepted question", 2, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		assert(f.acceptedPreparedTids == [2] && b.mailbox(2).empty);
		auto acceptedQid = b.presentedQuestionFor(2);
		assert(acceptedQid > 0);
		f.tasks[2].closeTurnForTest();
		f.preparedSendGate = new Promise!SubmissionOutcome;
		b.handleAsk("3", new RecordingEnricher, "rejected question", 2, new ToolCallCancellation).ignoreResult();
		MailboxEvent[] expected;
		b.host_.onNextTick({
			expected = b.mailbox(2).events.array;
			assert(expected.length == 1 && expected[0].qid != acceptedQid);
		});
		drainNextTicks();
		assert(b.mailbox(2).empty && f.sentTids == [2, 2]);
		f.shuttingDown = true;
		f.preparedSendGate.fulfill(SubmissionOutcome(new SessionSubmissionCancelled("shutdown during submission")));
		drainNextTicks();
		assert(b.mailbox(2).events.array == expected,
			format!"Prepared rejection replayed a confirmed question: %s"(b.mailbox(2).events));
	}

	// An unconfirmed batch is put back after MCP transport failure.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();

		auto handle = f.createHeldBatch(b, 1, [2]);
		f.tasks[2].resultText = "result";
		assert(b.finalizeCompletedSubTask(2));
		McpResult first, second;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { first = r; }).ignoreResult();
		drainNextTicks();
		f.shuttingDown = true;
		b.onMcpDeliveryFailed("1", first);
		assert(b.mailbox(1).events.length == 1 && f.wakeCalls == 0);
		f.shuttingDown = false;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { second = r; }).ignoreResult();
		drainNextTicks();
		assert(first.text == second.text && b.mailbox(1).empty);
		b.onToolCallDelivered("1", second);
		assert(!b.batchRegistry_.hasBatches(1));
	}

	// Each in-flight carrier settles only the batch it returned.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		auto b = f.makeBackend();

		auto firstBatch = f.createHeldBatch(b, 1, [2]);
		auto secondBatch = f.createHeldBatch(b, 1, [3]);
		f.tasks[2].resultText = "first batch result";
		f.tasks[3].resultText = "second batch result";
		assert(b.finalizeCompletedSubTask(2));
		assert(b.finalizeCompletedSubTask(3));

		McpResult first, second, retry;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { first = r; }).ignoreResult();
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { second = r; }).ignoreResult();
		drainNextTicks();
		assert(first.text.canFind("first batch result"));
		assert(second.text.canFind("second batch result"));
		assert(b.mailbox(1).empty);

		b.onToolCallDelivered("1", first);
		assert(!b.batchRegistry_.exists(firstBatch));
		assert(b.batchRegistry_.exists(secondBatch));
		f.shuttingDown = true;
		b.onMcpDeliveryFailed("1", second);
		f.shuttingDown = false;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { retry = r; }).ignoreResult();
		drainNextTicks();
		assert(retry.text == second.text);
		b.onToolCallDelivered("1", retry);
		assert(b.mailbox(1).empty && !b.batchRegistry_.exists(secondBatch));
	}

	// An error notice survives a rejected carrier result.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		McpResult first, retry;
		b.handleAsk("1", new RecordingEnricher, "question", 2, new ToolCallCancellation).then((McpResult r) {
			first = r;
		}).ignoreResult();
		drainNextTicks();
		McpResult question;
		b.awaitEvent(2, new RecordingEnricher).then((McpResult result) { question = result; }).ignoreResult();
		drainNextTicks();
		b.onToolCallDelivered("2", question);
		f.tasks[2].status = TaskStatus.failed;
		b.onTaskTerminal(2);
		drainNextTicks();
		assert(first.isError && first.text.canFind("Session ended"));

		f.shuttingDown = true;
		b.onMcpDeliveryFailed("1", first);
		f.shuttingDown = false;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { retry = r; }).ignoreResult();
		drainNextTicks();
		assert(retry.isError && retry.text == first.text);
		b.onToolCallDelivered("1", retry);
		assert(b.mailbox(1).empty);
	}

	// A rejected carrier does not requeue a question cancelled in flight.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		b.handleAsk("1", new RecordingEnricher, "question", 2, new ToolCallCancellation).ignoreResult();
		McpResult question;
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { question = r; }).ignoreResult();
		drainNextTicks();
		assert(parseMailboxIncomingEvent!QuestionResult(question).message == "question");
		assert(b.mailbox(2).empty);

		f.tasks[1].status = TaskStatus.failed;
		b.onTaskTerminal(1);
		f.shuttingDown = true;
		b.onMcpDeliveryFailed("2", question);
		assert(b.mailbox(2).empty);
	}

	// An answer held by a failing carrier is obsolete after its asker ends.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		b.questions_[1] = QuestionRecord(1, 1, 2, "asked", "answered", QuestionState.answered);
		b.mailbox(1).push(MailboxEvent(MailboxEvent.Kind.answer, 0, 1));
		McpResult result;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { result = r; }).ignoreResult();
		drainNextTicks();
		assert(result.text.canFind("answered") && b.mailbox(1).empty);
		f.shuttingDown = true;
		f.tasks[1].status = TaskStatus.failed;
		b.onTaskTerminal(1);
		assert(b.questions_.length == 0);
		b.onMcpDeliveryFailed("1", result);
		assert(b.mailbox(1).empty, "Put-back restored an answer with no owning record");
	}

	// An existing waiter receives an older event directly on put-back.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto b = f.makeBackend();
		f.shuttingDown = true;
		b.questions_[1] = QuestionRecord(1, 1, 2, "older", null, QuestionState.failed);
		b.questions_[2] = QuestionRecord(2, 1, 2, "newer", null, QuestionState.failed);
		auto front = MailboxEvent(MailboxEvent.Kind.failed, 0, 1, "older");
		auto back = MailboxEvent(MailboxEvent.Kind.failed, 0, 2, "newer");
		McpResult result;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { result = r; }).ignoreResult();
		drainNextTicks();
		assert(b.mailbox(1).hasWaiter);
		b.deliveryAttempt(1, [front, back], null, 0)(false);
		drainNextTicks();
		assert(mailboxIncomingEvent(result)["error"].str == "older", "Put-back did not wake an existing carrier");
		assert(!b.mailbox(1).hasWaiter && b.mailbox(1).events.array == [back]);
		b.onToolCallDelivered("1", result);
	}

	// A carrier result can be settled only once.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		b.handleAsk("1", new RecordingEnricher, "question", 2, new ToolCallCancellation).ignoreResult();
		McpResult question;
		b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { question = r; }).ignoreResult();
		drainNextTicks();
		assert(parseMailboxIncomingEvent!QuestionResult(question).message == "question");
		b.onToolCallDelivered("2", question);
		f.shuttingDown = true;
		assertThrown!AssertError(b.onMcpDeliveryFailed("2", question));
		assert(b.mailbox(2).empty);
	}

	// An exception during settlement still consumes the attempt.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();

		auto handle = f.createHeldBatch(b, 1, [2]);
		f.tasks[2].resultText = "accepted batch";
		assert(b.finalizeCompletedSubTask(2));
		McpResult result;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { result = r; }).ignoreResult();
		drainNextTicks();
		b.host_.persistRemoveTaskBatch = (ulong) {
			throw new Exception("dependency removal failed");
		};
		assertThrown!Exception(b.onToolCallDelivered("1", result));
		assertThrown!AssertError(b.onMcpDeliveryFailed("1", result));
		assert(b.mailbox(1).empty);
	}

	// A terminal target that cannot be re-woken fails the question back to
	// its asker while retaining other mailbox work.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[3].observeTurn();
		f.tasks[1].status = TaskStatus.completed;
		f.tasks[1].observeTurn();
		f.failEnsure = true;
		auto b = f.makeBackend();
		McpResult askResult;
		b.handleAsk("3", new RecordingEnricher, "wake question", 1, new ToolCallCancellation).then((McpResult r) {
			askResult = r;
		}).ignoreResult();
		drainNextTicks();

		auto handle = f.createHeldBatch(b, 1, [2]);
		f.tasks[2].resultText = "batch result";
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		f.tasks[1].closeTurnForTest();
		assert(b.pump(1));
		drainNextTicks();
		assert(askResult.isError && askResult.text.canFind("wake failed"));
		b.onToolCallDelivered("3", askResult);
		assert(b.questions_.length == 0);
		assert(b.mailbox(1).events.length == 1);
		assert(b.mailbox(1).events[0].kind == MailboxEvent.Kind.batch);
		assert(!f.tasks[1].turns.busy);
	}
	void addThirdTask(BatchInvariantFixture f)
	{
		f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[3].observeTurn();
	}

	McpResult present(WorkflowToolsBackend b, int tid)
	{
		import std.conv : to;
		McpResult result;
		b.awaitEvent(tid, new RecordingEnricher).then((McpResult r) { result = r; }).ignoreResult();
		drainNextTicks();
		assert(!result.isError && result.text.length, "Expected a presented question");
		b.onToolCallDelivered(tid.to!string, result);
		return result;
	}

	void assertDelivered(WorkflowToolsBackend b, int qid)
	{
		McpResult result;
		b.handleAnswer("3", new RecordingEnricher, qid, "x").then((McpResult r) { result = r; }).ignoreResult();
		drainNextTicks();
		assert(!result.isError && result.text.length, "Answer remained blocked or returned an error");
		assert(result.text.jsonParse!AnswerResult.status == "delivered");
		assert(!b.mailbox(3).hasWaiter);
	}

	void liveAnswer()
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		addThirdTask(f);
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		b.handleAsk("3", new RecordingEnricher, "outgoing", 2, new ToolCallCancellation).ignoreResult();
		present(b, 2);
		f.tasks[3].status = TaskStatus.failed;
		b.onTaskTerminal(3);
		assert(b.questions_.length == 1 && f.persistence.loadQuestions().length == 1);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].observeTurn();
		b.handleAsk("1", new RecordingEnricher, "incoming", 3, new ToolCallCancellation).ignoreResult();
		auto question = parseMailboxIncomingEvent!QuestionResult(present(b, 3));
		assertDelivered(b, question.qid);
	}

	// T2: The Answer after a restart wake likewise has nothing left to wait for.
	void restoredAnswer()
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		addThirdTask(f);
		f.tasks[3].status = TaskStatus.failed;
		f.tasks[3].closeTurnForTest();
		f.tasks[1].status = TaskStatus.waiting;
		auto cancelled = f.persistence.insertQuestion(3, 2, "outgoing");
		f.persistence.cancelQuestion(cancelled);
		auto incoming = f.persistence.insertQuestion(1, 3, "incoming");
		auto b = f.makeBackend();
		b.rebuildWaits();
		b.pumpRestoredMailboxes();
		drainNextTicks();
		assert(f.acceptedPreparedTids == [3]);
		// The fixture's wake callback leaves terminal status unchanged.
		f.tasks[3].status = TaskStatus.active;
		assertDelivered(b, incoming);
	}

	void rejectedFailure(bool revive)
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		McpResult failure;
		b.handleAsk("1", new RecordingEnricher, "question", 2, new ToolCallCancellation).then((McpResult r) { failure = r; }).ignoreResult();
		present(b, 2);
		f.tasks[2].status = TaskStatus.failed;
		b.onTaskTerminal(2);
		drainNextTicks();
		assert(failure.isError && failure.text.canFind("Session ended"));
		f.tasks[1].status = TaskStatus.failed;
		b.onTaskTerminal(1);
		if (revive)
		{
			f.tasks[1].status = TaskStatus.active;
			f.tasks[1].observeTurn();
		}
		b.onMcpDeliveryFailed("1", failure);
		assert(b.mailbox(1).empty, "Rejected carrier restored the retired failure");
		drainNextTicks();
		assert(f.wakeCalls == 0 && f.sentTids.length == 0);
		assert(b.questions_.length == 0);
	}

	void heldFailure()
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		addThirdTask(f);
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();

		auto handle = f.createHeldBatch(b, 1, [2]);
		McpResult batch;
		b.handleAsk("1", new RecordingEnricher, "question", 3, new ToolCallCancellation).then((McpResult r) { batch = r; }).ignoreResult();
		assert(b.finalizeCompletedSubTask(2));
		drainNextTicks();
		assert(batch.structuredContent && !batch.isError);
		b.onToolCallDelivered("1", batch);
		present(b, 3);
		f.tasks[3].status = TaskStatus.failed;
		b.onTaskTerminal(3);
		assert(!b.mailbox(1).hasWaiter && b.mailbox(1).events.length == 1);
		assert(b.mailbox(1).events[0].kind == MailboxEvent.Kind.failed);
		f.tasks[1].status = TaskStatus.failed;
		f.tasks[1].closeTurnForTest();
		b.onTaskTerminal(1);
		drainNextTicks();
		assert(b.mailbox(1).empty);
		assert(f.wakeCalls == 0 && f.sentTids.length == 0, "Failure woke the terminal asker");
		assert(b.questions_.length == 0);
	}

	void rejectedReminder(bool answered)
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		McpResult response;
		b.handleAsk("2", new RecordingEnricher, "question", -1, new ToolCallCancellation).then((McpResult r) { response = r; }).ignoreResult();
		auto question = parseMailboxIncomingEvent!QuestionResult(present(b, 1));
		f.sendFailure = "reminder rejected";
		b.sendPendingChildAnswerReminder(1, null);
		assert(f.sendCalls == 1);
		if (answered)
			b.handleAnswer("1", new RecordingEnricher, question.qid, "actual answer").ignoreResult();
		else
		{
			f.tasks[2].status = TaskStatus.failed;
			f.tasks[2].closeTurnForTest();
			b.onTaskTerminal(2);
		}
		drainNextTicks();
		if (answered)
		{
			assert(!response.isError && response.text.length);
			assert(parseMailboxIncomingEvent!AnswerResult(response).message == "actual answer");
			assert(b.mailbox(2).empty, "Reminder failure followed the answer");
			b.onToolCallDelivered("2", response);
		}
		else
		{
			assert(b.mailbox(2).empty);
			assert(f.wakeCalls == 0, "Reminder failure woke the terminal asker");
			McpResult late;
			b.handleAnswer("1", new RecordingEnricher, question.qid, "late").then((McpResult r) { late = r; }).ignoreResult();
			drainNextTicks();
			assert(late.isError && late.text.canFind("was cancelled"));
		}
	}

	void acceptedPump()
	{
		import std.exception : collectException;
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto b = f.makeBackend();

		auto handle = f.createHeldBatch(b, 1, [2]);
		auto failure = new Exception("dependency removal failed");
		b.host_.persistRemoveTaskBatch = (ulong) { throw failure; };
		assert(b.finalizeCompletedSubTask(2));
		assert(collectException(drainNextTicks()) is failure);
		assert(f.acceptedPreparedTids == [1]);
		assert(f.recoveryDiagnosticBodies.length == 0 && b.mailbox(1).empty);
		auto settle = b.deliveryAttempt(1, [MailboxEvent(MailboxEvent.Kind.batch, handle.batchId)], null, 0);
		assertThrown!Exception(settle(true));
		assertThrown!AssertError(settle(false));
	}

	liveAnswer();
	restoredAnswer();
	rejectedFailure(false);
	heldFailure();
	rejectedFailure(true);
	rejectedReminder(false);
	rejectedReminder(true);
	acceptedPump();

}

// The CLI's safety checks flag a call: under the default policy a person
// confirms it in an interactive task, while one nobody watches is denied at
// once, saying why, instead of waiting out a prompt.
unittest
{
	import ae.net.asockets : socketManager;
	import std.algorithm.searching : canFind;

	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/tmp/project");
	tasks[1].taskType = "conversation";
	tasks[2] = TaskData(2, "local", "/tmp/project");
	tasks[2].taskType = "worker";

	TaskTypeDef conversation;
	conversation.name = "conversation";
	TaskTypeDef worker;
	worker.name = "worker";
	UserEntryPointDef entryPoint;
	entryPoint.name = "conversation";

	int[] prompted;
	string[string] promptVars;
	WorkflowToolsHost host;
	host.resolveTaskAgentChoice = (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) => agent;
	host.getTask = (int tid) => &tasks[tid];
	host.taskTypesForProject = (string projectPath) => [conversation, worker];
	host.entryPointsForProject = (string projectPath) => [entryPoint];
	host.permissionSettings = (const TaskData*) => PermissionSettings.init;
	host.sendPermissionPrompt = (int tid, const PendingPermission pending) { prompted ~= tid; };
	host.persistNeedsAttention = (int tid, bool needsAttention) {};
	host.touchTask = (int tid) {};
	host.persistLastActive = (int tid, long lastActive) {};

	host.readPromptFile = (string relativePath, string projectPath, string[string] vars) {
		assert(relativePath == "prompts/dangerous_call_denied.md");
		promptVars = vars;
		return "denied: " ~ vars["reason"];
	};
	auto backend = makeTestWorkflowToolsBackend(host);

	auto prompt = PermissionPrompt("toolu_1", "Bash",
		OwnedJSONFragment(`{"command":"rm -rf /"}`), "Dangerous rm operation",
		allowForSession: false, denyReason: true);
	string[int] decisions;
	foreach (tid; [1, 2])
		backend.decideToolPermission(tid, prompt, PermissionEscalation.safetyCheck)
			.then((string decision) { decisions[tid] = decision; });
	socketManager.loop();

	assert(prompted == [1]);
	assert((1 in decisions) is null);
	assert(decisions[2].canFind(`"behavior":"deny"`));
	assert(decisions[2].canFind("denied: Dangerous rm operation"));
	assert(promptVars["denial"] == "Permission denied by policy");
}

version (unittest) private class CreateWorktreeTestFixture
{
	import cydo.workflow.workspace.worktree_allocator : WorktreeAllocator, WorktreeAllocatorHost;
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;

	private TestDir scratch;
	string root;
	string worktree;
	TaskData task;
	TaskTypeDef[] types;
	WorkflowToolsBackend backend;
	int allocationCalls;
	int linkCalls;
	int[int] persisted;

	this(scope ref const(ScopedEnv) gitEnv, string name, WorktreeAllocator.Runner runner = null)
	{
		scratch = TestDir("wt");
		root = scratch.path;
		auto repo = buildPath(root, "repo");
		mkdirRecurse(repo);
		initTestRepo(gitEnv, repo);
		checkedTestGit(["-C", repo, "commit", "--allow-empty", "-qm", "init"]);
		write(buildPath(repo, "local.md"), "local instructions");
		auto taskDir = buildPath(root, "task-1");
		worktree = buildPath(taskDir, "worktree");

		task = TaskData(1, "local", repo);
		task.taskType = "parent";
		types = [
			TaskTypeDef(name: "parent", creatable_tasks: [
				CreatableTaskDef("child", "child", WorktreeMode.require),
			]),
			TaskTypeDef(name: "child"),
		];
		auto turns = new TreeTurns;
		auto allocator = new WorktreeAllocator(WorktreeAllocatorHost(
			getTask: &getTask,
			persistWorktreeTid: (int tid, int owner) { persisted[tid] = owner; },
			findRootTid: (int tid) => tid,
			taskDirFor: (int tid, string workspace, string projectPath) => taskDir,
			worktreePath: (const TaskData* td) => worktree,
		), turns, runner);
		backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			validateContinuationLaunch: (const TaskData*, const TaskTypeDef, const TaskOverrides) {},
			validateStoredTemplateOverrides: (const TaskData*, const TaskOverrides, bool) {},
			getTask: &getTask,
			taskTypesForProject: (string projectPath) => types,
			worktreePath: (const TaskData* td) => worktree,
			prepareWorktreeForEdge: (int tid, int parentTid, string workspace, string projectPath,
				WorktreeMode mode, bool captureHead) {
				++allocationCalls;
				assert(tid == 1 && parentTid == 0 && mode == WorktreeMode.require);
				return allocator.prepare(allocator.plan(parentTid, tid, workspace, projectPath, mode), captureHead);
			},
			assignWorktree: &allocator.assign,
			acquireTreeTurn: &turns.acquire,
			releaseTreeTurn: &turns.release,
			linkWorktreeFiles: (const TaskData* td) {
				import cydo.workflow.workspace.worktree : linkCheckoutFiles;

				++linkCalls;
				assert(td.worktreeTid == td.tid);
				linkCheckoutFiles(repo, worktree, ["local.md"]);
			},
		));
	}

	void cleanup()
	{
		destroy(scratch);
	}

	private TaskData* getTask(int tid)
	{
		assert(tid == 1);
		return &task;
	}
}

version (unittest) private McpResult awaitCreateWorktreeResult(Promise!McpResult pending)
{
	import ae.net.asockets : socketManager;

	McpResult[] results;
	pending.then((McpResult result) { results ~= result; });
	socketManager.loop();
	assert(results.length == 1);
	return results[0];
}

unittest
{
	import std.file : readLink;
	import std.path : buildPath;
	import std.string : strip;
import std.typecons : Nullable, nullable;

	auto gitEnv = testGitEnvironment();

	auto f = new CreateWorktreeTestFixture(gitEnv, "success");
	scope (exit) f.cleanup();

	auto result = awaitCreateWorktreeResult(f.backend.handleCreateWorktree("1"));
	assert(!result.isError, result.text);
	assert(result.text.canFind(f.worktree));
	assert(result.text.canFind("cydo/1"));
	assert(f.task.worktreeTid == 1 && f.persisted[1] == 1);
	assert(f.allocationCalls == 1 && f.linkCalls == 1);
	auto branch = checkedTestGit(["-C", f.worktree, "rev-parse", "--abbrev-ref", "HEAD"]);
	assert(branch.strip == "cydo/1");
	assert(readLink(buildPath(f.worktree, "local.md")) == buildPath(f.task.projectPath, "local.md"));

	auto repeated = awaitCreateWorktreeResult(f.backend.handleCreateWorktree("1"));
	assert(repeated.isError);
	assert(repeated.text.canFind(f.worktree));
	assert(repeated.text.canFind("cydo/1"));
	assert(f.allocationCalls == 1 && f.linkCalls == 1);
}

unittest
{
	import std.file : exists;

	auto gitEnv = testGitEnvironment();

	auto f = new CreateWorktreeTestFixture(gitEnv, "ineligible");
	scope (exit) f.cleanup();

	f.task.parentTid = 5;
	auto child = awaitCreateWorktreeResult(f.backend.handleCreateWorktree("1"));
	assert(child.isError && child.text.canFind("top-level tasks"));
	assert(f.allocationCalls == 0 && f.linkCalls == 0);

	f.task.parentTid = 0;
	f.types[0].creatable_tasks[0].worktree = WorktreeMode.fork;
	auto forkOnly = awaitCreateWorktreeResult(f.backend.handleCreateWorktree("1"));
	assert(forkOnly.isError && forkOnly.text.canFind("has no workflow that uses a worktree"));
	assert(f.allocationCalls == 0 && f.linkCalls == 0);
	assert(!exists(f.worktree));
}

unittest
{
	import std.file : exists;

	auto gitEnv = testGitEnvironment();

	auto f = new CreateWorktreeTestFixture(gitEnv, "allocator-failure");
	scope (exit) f.cleanup();
	f.backend.host_.prepareWorktreeForEdge = (int childTid, int parentTid, string workspace, string projectPath, WorktreeMode mode, bool captureHead) {
		return resolve(PreparedWorktree(failure: new WorktreePreparationFailure(
			new Exception("worktree allocation failed"))));
	};

	auto result = awaitCreateWorktreeResult(f.backend.handleCreateWorktree("1"));
	assert(result.isError && result.text.canFind("worktree allocation failed"));
	assert(f.task.worktreeTid == 0 && f.persisted.length == 0);
	assert(f.linkCalls == 0 && !exists(f.worktree));
}

unittest
{
	import cydo.mcp.tools : CydoToolsImpl, TaskSpec;
	import cydo.workflow.workspace.worktree_allocator : WorktreeAllocator, WorktreeAllocatorHost;
	import std.file : exists, mkdirRecurse, rmdirRecurse, write, tempDir;
	import std.path : buildPath;
	import std.conv : to;

	auto gitEnv = testGitEnvironment();

	auto scratch = TestDir("be");
	auto root = buildPath(scratch.path, "cydo-task-worktree-failure");
	assert(!exists(root));
	mkdirRecurse(root);
	scope(exit) rmdirRecurse(root);
	auto repo = buildPath(root, "repo");
	mkdirRecurse(repo);
	initTestRepo(gitEnv, repo);
	checkedTestGit(["-C", repo, "commit", "--allow-empty", "-m", "init"]);
	string taskDir(const TaskData* td) { return buildPath(root, td.tid.to!string); }
	string worktreePath(const TaskData* td) { return buildPath(root, td.worktreeTid.to!string, "worktree"); }

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[1].projectPath = repo;
	f.tasks[1].observeTurn();
	f.taskTypes[0].creatable_tasks[0].worktree = WorktreeMode.fork;
	mkdirRecurse(buildPath(root, "4", "worktree"));
	write(buildPath(root, "4", "worktree", "collision"), "keep");
	auto b = f.makeBackend();
	auto allocator = new WorktreeAllocator(WorktreeAllocatorHost(
		getTask: b.host_.getTask,
		taskDirFor: (int tid, string workspace, string projectPath) => buildPath(root, tid.to!string),
		worktreePath: &worktreePath,
		persistWorktreeTid: (int, int) {},
	), new TreeTurns, (PreparedWorktree delegate() job) => resolve(job()));
	b.host_.prepareWorktreeForEdge = (int childTid, int parentTid, string workspace, string projectPath,
		WorktreeMode mode, bool captureHead) => allocator.prepare(
			allocator.plan(parentTid, childTid, workspace, projectPath, mode), captureHead);
	b.host_.assignWorktree = &allocator.assign;
	int[] sent;
	b.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
		const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
			sent ~= tid;
			if (commit !is null) commit(&f.tasks[tid]);
			f.tasks[tid].acceptTurn(claim);
			return resolve(SubmissionOutcome());
		};
	auto tools = new CydoToolsImpl(b, "1", new RecordingEnricher, new ToolCallCancellation);
	McpResult[] results;
	async({
		return tools.createTasks([TaskSpec("one", "child", "first"),
			TaskSpec("two", "child", "second")]);
	}).then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(f.tasks[3].worktreeTid == 3 && f.tasks[3].status == TaskStatus.active);
	assert(f.tasks[4].worktreeTid == 0 && f.tasks[4].status == TaskStatus.failed);
	assert(sent == [3]);
	auto deps = f.persistence.loadTaskDeps();
	assert(deps.length == 1 && deps[0].parentTid == 1 && deps[0].batchId == 3
		&& deps[0].childTids == [3, 4]);
	f.tasks[3].resultText = "first agent returned";
	assert(b.finalizeCompletedSubTask(3));
	drainNextTicks();
	assert(results.length == 1 && results[0].isError);
	auto batch = parseMailboxIncomingEvent!BatchResultEnvelope(results[0]);
	auto first = batch.tasks[0].json.jsonParse!TaskResult;
	auto second = batch.tasks[1].json.jsonParse!TaskResult;
	assert(first.status == "success" && first.summary == "first agent returned");
	assert(second.status == "error" && second.error.canFind("already exists"));

	import std.exception : collectException;
	auto ownerFailure = new Exception("worktree ownership write failed");
	auto failingAllocator = new WorktreeAllocator(WorktreeAllocatorHost(
		getTask: b.host_.getTask,
		taskDirFor: (int tid, string workspace, string projectPath) => buildPath(root, tid.to!string),
		worktreePath: &worktreePath,
		persistWorktreeTid: (int, int) { throw ownerFailure; },
	), new TreeTurns);
	b.host_.assignWorktree = &failingAllocator.assign;
	auto launch = b.handleCreateTask("1", new RecordingEnricher, 0, "write failure", "child", "prompt");
	assert(collectException(prepareTestTask(launch)()) is ownerFailure);
	assert(f.tasks[5].status == TaskStatus.pending && f.tasks[5].worktreeTid == 0);
}

unittest
{
	import cydo.foundation.text.template_functions : PromptConfigException;
	import cydo.mcp.tools : CydoToolsImpl, TaskSpec;

	auto gitEnv = testGitEnvironment();

	enum Failure { none, prompt, outputPath, submission, commit, persist }
	foreach (failure; [Failure.none, Failure.prompt, Failure.outputPath, Failure.submission, Failure.commit, Failure.persist])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.taskTypes[0].creatable_tasks[0].worktree = WorktreeMode.fork;
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		b.host_.persistAddTaskDep = (int parent, int child, ulong batch, size_t ordinal) {
			assert(f.tasks[child].status == ((failure == Failure.prompt || failure == Failure.outputPath) && child == 4
				? TaskStatus.failed : TaskStatus.active));
			f.persistence.addTaskDep(parent, child, batch, ordinal);
		};
		if (failure == Failure.prompt)
			b.host_.taskSystemPromptForMessage = (const TaskData* task, const(TaskTypeDef)* typeDef, Nullable!string sourceOverride) {
				if (task.tid == 4)
				{
					assert(f.tasks[3].status == TaskStatus.active);
					throw new Exception("second child system prompt unavailable");
				}
				return "";
			};

		if (failure == Failure.outputPath)
			b.subtaskResultDelivery_ = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
				projectRepo: path => path.length ? probeProjectRepo(path) : ProjectRepoResolution("", false),
				getTask: b.host_.getTask,
				outputPath: b.host_.outputPath = (const TaskData* task) {
					if (task.tid == 4)
						throw new PromptConfigException("second child output path unavailable");
					return "";
				},
				taskProducesCommitOutput: b.host_.taskProducesCommitOutput,
			));
		auto commitFailure = new Exception("accepted submission publication failed");
		auto persistFailure = new Exception("could not persist rejected child failure");
		if (failure == Failure.persist)
		{
			auto transition = b.host_.transitionTaskFrom;
			b.host_.transitionTaskFrom = (int tid, TaskStatus[] from, TaskStatus to,
				TaskNotificationChange change) {
				if (to == TaskStatus.failed)
				{
					assert(tid == 4 && f.tasks[tid].resultText == ""
						&& f.tasks[tid].failureText == "second child submission rejected");
					throw persistFailure;
				}
				transition(tid, from, to, change);
			};
		}
		if (failure == Failure.submission || failure == Failure.commit || failure == Failure.persist)
			b.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
				const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
				if (tid == 3)
				{
					if (commit !is null) commit(&f.tasks[tid]);
					f.tasks[tid].acceptTurn(claim);
					return resolve(SubmissionOutcome());
				}
				return failure != Failure.commit
					? resolve(SubmissionOutcome(new Exception("second child submission rejected")))
					: reject!SubmissionOutcome(commitFailure);
			};

		auto tools = new CydoToolsImpl(b, "1", new RecordingEnricher, new ToolCallCancellation);
		McpResult[] results;
		async({
			return tools.createTasks([
				TaskSpec("first", "child", "first prompt"),
				TaskSpec("second", "child", "second prompt"),
			]);
		}).then((McpResult result) { results ~= result; }).ignoreResult();
		if (failure == Failure.commit || failure == Failure.persist)
		{
			import std.exception : collectException;
			auto expected = failure == Failure.commit ? commitFailure : persistFailure;
			assert(collectException(drainNextTicks()) is expected);
			assert(results.length == 0 && b.hasBatchChild(4) && !b.batchRegistry_.isFinished(4));
			assert(f.tasks[4].status == TaskStatus.active);
			continue;
		}
		drainNextTicks();
		assert(results.length == 0, results.length ? results[0].text : null);
		assert(f.tasks[3].title == "first" && f.tasks[4].title == "second");
		assert(f.tasks[1].status == TaskStatus.waiting);
		auto deps = f.persistence.loadTaskDeps();
		assert(deps.length == 1 && deps[0].parentTid == 1 && deps[0].batchId == 3
			&& deps[0].childTids == [3, 4]);

		if (failure == Failure.none)
		{
			f.tasks[4].resultText = "second child result";
			assert(b.finalizeCompletedSubTask(4));
		}
		f.tasks[3].resultText = "first child result";
		assert(b.finalizeCompletedSubTask(3));
		drainNextTicks();
		assert(results.length == 1 && results[0].isError == (failure != Failure.none));
		auto batch = parseMailboxIncomingEvent!BatchResultEnvelope(results[0]);
		assert(batch.tasks.length == 2);
		auto first = batch.tasks[0].json.jsonParse!TaskResult;
		auto second = batch.tasks[1].json.jsonParse!TaskResult;
		assert(first.tid == 3 && first.summary == "first child result");
		assert(second.tid == 4);
		final switch (failure)
		{
		case Failure.none: assert(second.summary == "second child result"); break;
		case Failure.prompt: assert(second.error == "second child system prompt unavailable"); break;
		case Failure.outputPath: assert(second.error == "second child output path unavailable"); break;
		case Failure.submission:
			assert(f.tasks[4].status == TaskStatus.failed);
			assert(second.error == "second child submission rejected");
			break;
		case Failure.commit, Failure.persist: assert(0);
		}
		b.onToolCallDelivered("1", results[0]);
		assert(f.persistence.loadTaskDeps().length == 0);
	}

	// The launch phase leaves no dependency until registry creation succeeds.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto b = f.makeBackend();
		auto first = prepareTestTask(b.handleCreateTask("1", new RecordingEnricher, 0, "first", "child", "first prompt"))();
		auto second = prepareTestTask(b.handleCreateTask("1", new RecordingEnricher, 1, "second", "child", "second prompt"))();
		assert(f.tasks[first.childTid].status == TaskStatus.active);
		assert(f.tasks[second.childTid].status == TaskStatus.active);
		assert(f.tasks[1].status == TaskStatus.active);
		assert(f.persistence.loadTaskDeps().length == 0);

		McpResult result;
		b.registerBatchAndAwait("1", new RecordingEnricher, [first, first], new ToolCallCancellation).then((McpResult r) {
			result = r;
		}).ignoreResult();
		drainNextTicks();
		assert(result.isError && result.text.canFind("duplicate child"));
		assert(f.tasks[1].status == TaskStatus.active);
		assert(f.persistence.loadTaskDeps().length == 0);
	}
}

// Interleaved child launches announce each child to its own call.
unittest
{
	auto gitEnv = testGitEnvironment();

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	auto b = f.makeBackend();
	auto firstCall = new RecordingEnricher;
	auto secondCall = new RecordingEnricher;
	auto first = b.handleCreateTask("1", firstCall, 0, "first", "child", "first prompt");
	auto second = b.handleCreateTask("1", secondCall, 0, "second", "child", "second prompt");
	auto third = b.handleCreateTask("1", firstCall, 1, "third", "child", "third prompt");
	assert(firstCall.events.length == 0 && secondCall.events.length == 0);

	auto firstChild = prepareTestTask(first)().childTid;
	auto secondChild = prepareTestTask(second)().childTid;
	auto thirdChild = prepareTestTask(third)().childTid;
	assert(firstCall.events.array == [
		CydoItemEnrichedEvent(spawned_child: ItemEnrichmentSpawnedChild(0, firstChild)),
		CydoItemEnrichedEvent(spawned_child: ItemEnrichmentSpawnedChild(1, thirdChild)),
	]);
	assert(secondCall.events.array == [
		CydoItemEnrichedEvent(spawned_child: ItemEnrichmentSpawnedChild(0, secondChild)),
	]);
}

// A question handed to an answerer whose session ends fails the Ask once.
unittest
{
	auto gitEnv = testGitEnvironment();

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[2].observeTurn();
	auto b = f.makeBackend();
	McpResult[] carrier, asker;
	b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { carrier ~= r; }).ignoreResult();
	drainNextTicks();
	assert(b.mailbox(2).hasWaiter);

	b.handleAsk("1", new RecordingEnricher, "handed-off question", 2, new ToolCallCancellation)
		.then((McpResult r) { asker ~= r; }).ignoreResult();
	b.host_.onNextTick({
		assert(b.mailbox(2).hasWaiter && b.mailbox(2).events.length == 1);
		assert(carrier.length == 0);

		f.shuttingDown = true;
		f.tasks[2].status = TaskStatus.failed;
		b.onTaskTerminal(2);
	});
	drainNextTicks();

	assert(carrier.length == 1 && carrier[0].isError);
	auto ended = mailboxIncomingEvent(carrier[0]);
	assert(ended["status"].str == "ended"
		&& ended["error"].str == "Session ended while waiting for Ask response");
	assert(asker.length == 1 && asker[0].isError
		&& asker[0].text.canFind("Session ended while waiting for Ask response"));
	b.onToolCallDelivered("1", asker[0]);
	assert(b.mailbox(1).empty && b.questions_.length == 0);
	assert(f.sendCalls == 0);
}

// An answer handed to an asker whose session ends loses its owning record.
unittest
{
	auto gitEnv = testGitEnvironment();

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[1].observeTurn();
	f.tasks[2].observeTurn();
	auto b = f.makeBackend();
	McpResult question;
	McpResult[] carrier;
	b.handleAsk("1", new RecordingEnricher, "question to answer", 2, new ToolCallCancellation)
		.then((McpResult r) { carrier ~= r; }).ignoreResult();
	b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { question = r; }).ignoreResult();
	drainNextTicks();
	auto qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
	b.onToolCallDelivered("2", question);
	assert(b.mailbox(1).hasWaiter);

	b.handleAnswer("2", new RecordingEnricher, qid, "handed-off answer").ignoreResult();
	assert(b.mailbox(1).hasWaiter && b.mailbox(1).events.length == 1);
	assert(carrier.length == 0);

	f.shuttingDown = true;
	f.tasks[1].status = TaskStatus.failed;
	b.onTaskTerminal(1);
	drainNextTicks();

	assert(carrier.length == 1 && carrier[0].isError
		&& mailboxIncomingEvent(carrier[0])["error"].str == "Session ended while waiting for Ask response");
	assert((qid in b.questions_) is null && b.mailbox(1).empty);
}

// A completed batch survives the end of the carrier's session.
unittest
{
	auto gitEnv = testGitEnvironment();

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[1].observeTurn();
	auto b = f.makeBackend();

	auto handle = f.createHeldBatch(b, 1, [2]);
	McpResult[] carrier, nextCarrier;
	b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { carrier ~= r; }).ignoreResult();
	drainNextTicks();
	assert(b.mailbox(1).hasWaiter);

	f.tasks[2].resultText = "handed-off batch result";
	assert(b.finalizeCompletedSubTask(2));
	advanceSubtaskResultToDelivery();
	assert(b.mailbox(1).hasWaiter && b.mailbox(1).events.length == 1);
	assert(carrier.length == 0);

	f.shuttingDown = true;
	f.tasks[1].status = TaskStatus.failed;
	b.onTaskTerminal(1);
	drainNextTicks();

	assert(carrier.length == 1 && carrier[0].isError
		&& mailboxIncomingEvent(carrier[0])["error"].str == "Session ended while waiting for Ask response");
	assert(b.batchRegistry_.exists(handle));

	f.shuttingDown = false;
	f.tasks[1].status = TaskStatus.active;
	b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { nextCarrier ~= r; }).ignoreResult();
	drainNextTicks();
	assert(nextCarrier.length == 1 && !nextCarrier[0].isError
		&& nextCarrier[0].text.canFind("handed-off batch result"));
	b.onToolCallDelivered("1", nextCarrier[0]);
	assert(!b.batchRegistry_.exists(handle) && b.mailbox(1).empty);
	assert(f.sendCalls == 0);
}

@("A killed caller cannot resume when its MCP result is acknowledged")
unittest
{
	auto scratch = TestDir("killed-tool-delivery");
	auto f = new BatchInvariantFixture(scratch.path);
	auto b = f.makeBackend();

	foreach (subtree; [false, true])
	{
		auto task = &f.tasks[1];
		task.status = TaskStatus.waiting;
		if (!task.turns.turnOpen)
			task.observeTurn();
		task.sessionKilled = !subtree;
		if (subtree)
			task.fenceTree();

		b.onToolCallDelivered("1", McpResult("Tool result", false));
		assert(task.status == TaskStatus.waiting);
	}
	assert(f.waitingToActiveTransitions == 0);
}

@("Backgrounding Task returns a running batch and preserves its later result")
unittest
{
	import std.json : parseJSON;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	auto b = f.makeBackend();
	b.host_.sessionForTask = (int tid) => null;
	b.host_.canWrite = (int tid, AgentSession target) => true;
	CydoTaskWaitingEvent[] waits;
	b.host_.appendTaskWaiting = (int tid, CydoTaskWaitingEvent event) { waits ~= event; };

	auto call = new RecordingEnricher;
	McpResult result;
	b.registerBatchAndAwait("1", call, [LaunchedTask(2)], new ToolCallCancellation)
		.then((McpResult r) { result = r; }).ignoreResult();
	drainNextTicks();
	assert(b.mailbox(1).hasWaiter && f.tasks[1].status == TaskStatus.waiting);

	assert(b.backgroundCarrier(1, call) is null);
	assert(!b.mailbox(1).hasWaiter);
	assert(b.backgroundCarrier(1, call).canFind("no longer waiting"));
	drainNextTicks();

	assert(!result.isError && result.settleDelivery is null);
	auto payload = parseJSON(result.text);
	assert(payload.object.length == 2);
	assert(payload["interruption"].str == "This call was manually backgrounded by the user.");
	assert(payload["result"].object.length == 3);
	assert(payload["result"]["tasks"] == parseJSON(`[2]`));
	assert(payload["result"]["status"].str == "in_progress");
	assert(payload["result"]["note"].str == "Sub-task 2 has started. Its result will be returned by a later blocking Ask or Answer call, "
		~ "or delivered to you as a system message when you end your turn. "
		~ "Ending your turn does not end your task while it is pending.");
	assert(1 !in b.carriers_ && !b.mailbox(1).hasWaiter);
	b.onToolCallDelivered("1", result);
	b.publishTaskWaiting(1);
	assert(f.tasks[1].status == TaskStatus.active && f.waitingToActiveTransitions == 1);
	assert(waits.length == 0);

	f.tasks[2].resultText = "backgrounded child result";
	assert(b.finalizeCompletedSubTask(2));
	drainNextTicks();
	assert(b.mailbox(1).events.length == 1);
	auto event = b.mailbox(1).events[0];
	assert(event.kind == MailboxEvent.Kind.batch && b.deliverable(1, event));

	McpResult next;
	b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { next = r; }).ignoreResult();
	drainNextTicks();
	assert(!next.isError && next.settleDelivery !is null);
	assert(mailboxIncomingEvent(next).toString().canFind("backgrounded child result"));
	b.onToolCallDelivered("1", next);
	assert(b.mailbox(1).empty && !b.hasOutstandingWork(1));
}

@("Backgrounding Ask preserves the open question for later delivery")
unittest
{
	import std.json : parseJSON;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[2].observeTurn();
	auto b = f.makeBackend();
	b.host_.sessionForTask = (int tid) => null;
	b.host_.canWrite = (int tid, AgentSession target) => true;
	auto call = new RecordingEnricher;
	McpResult ask, question;
	b.handleAsk("1", call, "question to background", 2, new ToolCallCancellation)
		.then((McpResult r) { ask = r; }).ignoreResult();
	b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { question = r; }).ignoreResult();
	drainNextTicks();
	auto qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
	b.onToolCallDelivered("2", question);

	assert(b.backgroundCarrier(1, call) is null);
	drainNextTicks();
	assert(!ask.isError && ask.settleDelivery is null);
	auto payload = parseJSON(ask.text);
	assert(payload.object.length == 2);
	assert(payload["interruption"].str == "This call was manually backgrounded by the user.");
	assert(payload["result"].object.length == 4);
	assert(payload["result"]["qid"].integer == qid && payload["result"]["tid"].integer == 2);
	assert(payload["result"]["status"].str == "in_progress");
	assert(payload["result"]["note"].str == "Your question was sent to task 2. Its answer will be returned by a later blocking Ask or Answer call, "
		~ "or delivered to you as a system message when you end your turn. "
		~ "Ending your turn does not end your task while it is pending.");
	b.onToolCallDelivered("1", ask);

	b.handleAnswer("2", new RecordingEnricher, qid, "answer after backgrounding").ignoreResult();
	drainNextTicks();
	assert(b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.answer, qid: qid)]);

	McpResult next;
	b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { next = r; }).ignoreResult();
	drainNextTicks();
	assert(parseMailboxIncomingEvent!AnswerResult(next).message == "answer after backgrounding");
	b.onToolCallDelivered("1", next);
}

@("Backgrounding a re-blocked Answer reports the answer already delivered")
unittest
{
	import std.json : parseJSON;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[2].observeTurn();
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.tasks[3].parentTid = 2;
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	auto b = f.makeBackend();
	b.host_.sessionForTask = (int tid) => null;
	b.host_.canWrite = (int tid, AgentSession target) => true;
	f.createHeldBatch(b, 2, [3]);

	McpResult ask, question, answer;
	b.handleAsk("1", new RecordingEnricher, "question for a busy answerer", 2, new ToolCallCancellation)
		.then((McpResult r) { ask = r; }).ignoreResult();
	b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { question = r; }).ignoreResult();
	drainNextTicks();
	auto qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
	b.onToolCallDelivered("2", question);

	auto call = new RecordingEnricher;
	b.handleAnswer("2", call, qid, "already delivered")
		.then((McpResult r) { answer = r; }).ignoreResult();
	drainNextTicks();
	assert(parseMailboxIncomingEvent!AnswerResult(ask).message == "already delivered");
	b.onToolCallDelivered("1", ask);
	assert(b.mailbox(2).hasWaiter && answer.text.length == 0);

	assert(b.backgroundCarrier(2, call) is null);
	drainNextTicks();
	assert(!answer.isError && answer.settleDelivery is null);
	auto payload = parseJSON(answer.text);
	assert(payload.object.length == 2);
	assert(payload["interruption"].str == "This call was manually backgrounded by the user.");
	assert(payload["result"].object.length == 4);
	assert(payload["result"]["qid"].integer == qid && payload["result"]["tid"].integer == 1);
	assert(payload["result"]["status"].str == "complete");
	assert(payload["result"]["note"].str == "Your answer was delivered to task 1. "
		~ "Results of your other outstanding sub-tasks and questions will be returned by a later blocking Ask or Answer call, "
		~ "or delivered to you as a system message when you end your turn. "
		~ "Ending your turn does not end your task while they are pending.");
}

@("Backgrounding an offered batch leaves it ready for the next call")
unittest
{
	foreach (siblingTakesBatch; [false, true])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		b.host_.sessionForTask = (int tid) => null;
		b.host_.canWrite = (int tid, AgentSession target) => true;
		auto call = new RecordingEnricher;
		McpResult result;
		b.registerBatchAndAwait("1", call, [LaunchedTask(2)], new ToolCallCancellation)
			.then((McpResult r) { result = r; }).ignoreResult();
		drainNextTicks();
		assert(b.mailbox(1).hasWaiter);

		f.tasks[2].resultText = "child finished first";
		assert(b.finalizeCompletedSubTask(2));
		advanceSubtaskResultToDelivery();
		assert(result.text.length == 0 && b.mailbox(1).hasWaiter && b.mailbox(1).freeCount == 0);
		assert(b.backgroundCarrier(1, call) is null);
		assert(1 !in b.carriers_ && !b.mailbox(1).hasWaiter && b.mailbox(1).freeCount == 1);
		McpResult next;
		void takeBatch()
		{
			b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { next = r; }).ignoreResult();
		}
		if (siblingTakesBatch)
			takeBatch();
		drainNextTicks();
		assert(!result.isError && result.settleDelivery is null);
		auto carrier = result.text.jsonParse!CarrierResult;
		assert(carrier.incoming_event.json is null && carrier.note is null);
		assert(carrier.interruption == "This call was manually backgrounded by the user.");
		if (siblingTakesBatch)
			assert(carrier.result.isNull, result.text);
		else
		{
			auto outcome = carrier.result.get;
			assert(outcome.tasks == [2] && outcome.status == "complete");
			assert(outcome.note == "Sub-task 2 has finished. Its result will be returned by a later blocking Ask or Answer call, "
				~ "or delivered to you as a system message when you end your turn. "
				~ "Ending your turn does not end your task while it is pending.");
			takeBatch();
			drainNextTicks();
		}
		assert(!next.isError && next.settleDelivery !is null);
		assert(mailboxIncomingEvent(next).toString().canFind("child finished first"));
		b.onToolCallDelivered("1", next);
	}
}

@("Refused background requests leave a pending carrier blocked")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	auto b = f.makeBackend();
	bool writable = true;
	b.host_.sessionForTask = (int tid) => null;
	b.host_.canWrite = (int tid, AgentSession target) => writable;
	auto call = new RecordingEnricher;
	McpResult result;
	b.registerBatchAndAwait("1", call, [LaunchedTask(2)], new ToolCallCancellation)
		.then((McpResult r) { result = r; }).ignoreResult();
	drainNextTicks();
	assert(b.mailbox(1).hasWaiter);

	assert(b.backgroundCarrier(1, new RecordingEnricher).canFind("no longer waiting"));
	assert(b.mailbox(1).hasWaiter);
	writable = false;
	assert(b.backgroundCarrier(1, call).canFind("can no longer receive"));
	assert(b.mailbox(1).hasWaiter);
	writable = true;
	f.shuttingDown = true;
	assert(b.backgroundCarrier(1, call) !is null);
	assert(b.mailbox(1).hasWaiter);
	drainNextTicks();
	assert(result.text.length == 0);

	f.shuttingDown = false;
	assert(b.finalizeCompletedSubTask(2));
	drainNextTicks();
	assert(!result.isError && result.settleDelivery !is null);
	b.onToolCallDelivered("1", result);
}

@("Ended Task reports its outstanding batch whether running or ready")
unittest
{
	import std.json : parseJSON;

	foreach (completeBeforeEnd; [false, true])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		McpResult ended;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation)
			.then((McpResult r) { ended = r; }).ignoreResult();
		drainNextTicks();
		assert(ended.text.length == 0 && b.describeWait(1).batches[0].running == [2]);
		if (completeBeforeEnd)
		{
			f.tasks[2].resultText = "child completes just before parent ends";
			assert(b.finalizeCompletedSubTask(2));
			advanceSubtaskResultToDelivery();
			assert(b.mailbox(1).hasWaiter && b.mailbox(1).events.length == 1);
		}
		f.shuttingDown = true;
		f.tasks[1].status = TaskStatus.failed;
		b.onTaskTerminal(1);
		drainNextTicks();
		auto payload = parseJSON(ended.text);
		assert(ended.isError && ended.settleDelivery is null && payload["incoming_event"] == parseJSON(
			`{"status":"ended","error":"Session ended while waiting for Ask response"}`));
		const batch = f.persistence.loadTaskDeps();
		assert(batch.length == 1 && batch[0].childTids == [2] && b.hasOutstandingWork(1));
		assert((batch[0].results[0].length > 0) == completeBeforeEnd);
		const expectedStatus = completeBeforeEnd ? "complete" : "in_progress";
		assert(payload.object.length == 2 && payload["result"]["note"].str.length > 0);
		auto outcome = payload["result"];
		outcome.object.remove("note");
		assert(outcome == parseJSON(format!(`{"tasks":[2],"status":"%s"}`)(expectedStatus)));
		assert(b.mailbox(1).events.length == (completeBeforeEnd ? 1 : 0));
	}
}

// A live carrier skips a cancelled handoff and returns the next question.
unittest
{
	auto gitEnv = testGitEnvironment();

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[2].observeTurn();
	f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	auto b = f.makeBackend();
	McpResult[] results;
	b.awaitEvent(2, new RecordingEnricher).then((McpResult r) { results ~= r; }).ignoreResult();
	drainNextTicks();
	assert(b.mailbox(2).hasWaiter);
	b.handleAsk("1", new RecordingEnricher, "cancel this handoff", 2, new ToolCallCancellation).ignoreResult();
	b.host_.onNextTick({
		assert(b.mailbox(2).hasWaiter && b.mailbox(2).events.length == 1);
		f.tasks[1].status = TaskStatus.failed;
		b.onTaskTerminal(1);
		assert(f.tasks[2].status == TaskStatus.active);
		b.handleAsk("3", new RecordingEnricher, "deliver this live question", 2, new ToolCallCancellation).ignoreResult();
	});
	drainNextTicks();
	assert(results.length == 1 && !results[0].isError
		&& results[0].text.canFind("deliver this live question"),
		"live carrier must skip cancelled question and take the next event");
}

// Archive remains blocked until the parent receives the batch results.
unittest
{
	import cydo.foundation.client : Client;
	import cydo.workflow.workspace.archive_manager :
		ArchiveManager, ArchiveManagerHost, ArchiveTaskSnapshot;

	auto gitEnv = testGitEnvironment();

	// Exercise the child directly and through its enclosing subtree.
	foreach (requestedTid; [2, 1])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
		f.tasks[3].parentTid = 1;
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		auto b = f.makeBackend();

		auto handle = f.createHeldBatch(b, 1, [2, 3]);

		// Keep the live-task guard out of the way while the sibling slot is pending.
		ArchiveTaskSnapshot[int] tasks;
		tasks[1] = ArchiveTaskSnapshot(1, 0, false, false, false, "ws", "/repo");
		tasks[2] = ArchiveTaskSnapshot(2, 1, false, false, false, "ws", "/repo");
		tasks[3] = ArchiveTaskSnapshot(3, 1, false, false, false, "ws", "/repo");
		int[] archiveGoals;
		int[] persistedTasks;
		string[] errors;

		auto sharedTmp = TestDir("st");
		auto host = ArchiveManagerHost(
			sharedTmpBase: sharedTmp.path,
			tryGetTask: (int tid, out ArchiveTaskSnapshot task) {
				task = tasks[tid];
				return true;
			},
			snapshotTasks: () => tasks.dup,
			tryTaskDir: (int tid, string workspace, string projectPath) => "",
			updateTaskState: (int tid, bool archived, bool archiving) {
				tasks[tid].archived = archived;
				tasks[tid].archiving = archiving;
				return true;
			},
			persistArchived: (int tid, bool archived) {
				assert(archived);
				persistedTasks ~= tid;
			},
			sendAsyncError: (Client ws, int tid, string message) {
				assert(tid == requestedTid);
				errors ~= message;
			},
			markArchiveQueued: (int tid, bool goal) { tasks[tid].archiving = true; },
			pendingBatchParent: &b.pendingBatchParent,
		);
		auto manager = new ArchiveManager(host, new TreeTurns, (plan) {
			archiveGoals ~= plan.transitionTid;
			assert(plan.goal == ArchiveState.Archived);
			return resolve(plan.goal);
		});

		void assertArchiveRefused()
		{
			errors = null;
			manager.handleSetArchived(null, requestedTid, true);
			drainNextTicks();

			assert(errors.length == 1);
			assert(errors[0] == "Task 2 cannot be archived yet: its parent task 1 has not received its result."
				|| (requestedTid == 1
					&& errors[0] == "Task 3 cannot be archived yet: its parent task 1 has not received its result."));
			assert(!tasks[requestedTid].archived);
			assert(!tasks[requestedTid].archiving);
			assert(persistedTasks.length == 0);
			assert(archiveGoals.length == 0);
		}

		McpResult[] carriers;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult r) { carriers ~= r; }).ignoreResult();
		drainNextTicks();

		f.tasks[2].resultText = "first child result";
		assert(b.finalizeCompletedSubTask(2));
		assertArchiveRefused();
		assert(carriers.length == 0);

		f.tasks[3].resultText = "second child result";
		assert(b.finalizeCompletedSubTask(3));
		drainNextTicks();
		assert(carriers.length == 1 && !carriers[0].isError && carriers[0].structuredContent);
		assertArchiveRefused();

		b.onToolCallDelivered("1", carriers[0]);
		errors = null;
		manager.handleSetArchived(null, requestedTid, true);
		drainNextTicks();

		assert(errors.length == 0);
		assert(tasks[requestedTid].archived);
		assert(!tasks[requestedTid].archiving);
		assert(persistedTasks == [requestedTid]);
		assert(archiveGoals == [requestedTid]);
	}
}

unittest
{
	auto gitEnv = testGitEnvironment();

	// An earlier parent-to-child question does not prevent a second Ask.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].observeTurn();
		auto b = f.makeBackend();
		QuestionResult[] presented;
		foreach (message; ["first question", "second question"])
		{
			b.handleAsk("1", new RecordingEnricher, message, 2, new ToolCallCancellation).ignoreResult();
			b.awaitEvent(2, new RecordingEnricher).then((McpResult r) {
				presented ~= parseMailboxIncomingEvent!QuestionResult(r);
				b.onToolCallDelivered("2", r);
			}).ignoreResult();
			drainNextTicks();
		}
		assert(presented.length == 2);
		assert(presented[0].message == "first question");
		assert(presented[1].message == "second question");
		assert(presented[0].qid != presented[1].qid);
	}

	// The refusal names the target child's question, even if the parent
	// received another task's question first.
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		f.tasks[2].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		auto b = f.makeBackend();
		QuestionResult[] presented;
		McpResult childAnswer;
		foreach (caller; ["3", "2"])
		{
			b.handleAsk(caller, new RecordingEnricher, "question for parent", 1, new ToolCallCancellation).then((McpResult r) {
				childAnswer = r;
			}).ignoreResult();
			b.awaitEvent(1, new RecordingEnricher).then((McpResult r) {
				presented ~= parseMailboxIncomingEvent!QuestionResult(r);
				b.onToolCallDelivered("1", r);
			}).ignoreResult();
			drainNextTicks();
		}
		assert(presented.length == 2 && presented[1].tid == 2);
		auto qid = presented[1].qid;
		McpResult refused, answered;
		b.handleAsk("1", new RecordingEnricher, "parent follow-up", 2, new ToolCallCancellation).then((McpResult r) {
			refused = r;
		}).ignoreResult();
		drainNextTicks();
		assert(refused.isError && refused.text.canFind(format!"qid=%d"(qid)));
		b.handleAnswer("1", new RecordingEnricher, qid, "parent answer").then((McpResult r) {
			answered = r;
		}).ignoreResult();
		drainNextTicks();
		assert(!answered.isError && answered.text.jsonParse!AnswerResult.status == "delivered");
		assert(!childAnswer.isError && parseMailboxIncomingEvent!AnswerResult(childAnswer).message == "parent answer");
	}
}

version (unittest)
private final class AskUserResponseTest
{
	enum tid = 1;
	enum project = "/tmp/project";

	TaskData task;
	WorkflowToolsBackend backend;
	string shown;
	AskUserQuestionDraft shownDraft;
	int clears;
	bool answered;
	McpResult result;

	this(string systemGuidance = "", string firstOption = "East, Central")
	{
		task = TaskData(tid, "local", project);
		task.taskType = "conversation";
		WorkflowToolsHost host;
		host.resolveTaskAgentChoice = (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) => agent;
		host.getTask = (int id) {
			assert(id == tid);
			return &task;
		};
		host.taskTypesForProject = (string path) => [TaskTypeDef(name: "conversation")];
		host.entryPointsForProject = (string path) => [UserEntryPointDef("chat", "conversation")];
		host.readPromptFile = (string path, string projectPath, string[string] vars) {
			assert(path == "prompts/ask_user_question_answered.md");
			assert(projectPath == project && vars is null);
			return systemGuidance;
		};
		host.sendAskUserQuestionPrompt = (int id, AskQuestion[] questions, string toolUseId, AskUserQuestionDraft draft) {
			assert(id == tid);
			shown = toolUseId;
			shownDraft = draft;
		};
		host.clearAskUserQuestionPrompt = (int id) {
			assert(id == tid);
			clears++;
		};
		host.persistNeedsAttention = (int id, bool needsAttention) {};
		host.touchTask = (int id) {};
		host.persistLastActive = (int id, long lastActive) {};

		backend = makeTestWorkflowToolsBackend(host);
		open(firstOption);
	}

	void open(string firstOption = "East, Central")
	{
		import cydo.protocol : AskOption;

		answered = false;
		backend.handleAskUserQuestion("1", [
			AskQuestion("Regions", "Which regions?", [AskOption(firstOption), AskOption("West")], true),
			AskQuestion("Timing", "When?", [AskOption("Now"), AskOption("Later")]),
		]).then((McpResult value) {
			answered = true;
			result = value;
		}).ignoreResult();
		drainNextTicks();
		assert(!answered && task.hasPendingQuestion);
		assert(shown.length != 0 && backend.pendingAskUserQuestions_[tid].toolUseId == shown);
	}

	AskUserQuestionPayload replay()
	{
		return backend.pendingClientPrompts(tid).askUserQuestion.get;
	}

	void respond(string content)
	{
		assert(respond(content, shown) is null);
	}

	string respond(string content, string toolUseId)
	{
		WsMessage response;
		response.type = WsRequestType.ask_user_response;
		response.tid = tid;
		response.tool_use_id = toolUseId;
		response.content = JSONFragment(toJson(content));
		auto error = backend.handleAskUserResponse(response);
		drainNextTicks();
		return error;
	}

	void assertCompleted()
	{
		assert(answered && clears == 1);
		assert(!task.hasPendingQuestion && (tid in backend.pendingAskUserQuestions_) is null);
	}
}

unittest
{
	import std.exception : assertThrown;

	auto f = new AskUserResponseTest;
	auto firstId = f.shown;
	f.respond(`{"error":"Dismissed"}`);
	f.assertCompleted();

	f.open();
	assert(f.shown != firstId);
	assert(f.respond(`{"error":"Dismissed"}`, firstId) == "Question is no longer active");
	assert(!f.answered && f.clears == 1 && f.task.hasPendingQuestion);
	assertThrown(f.respond(`{"error":"Dismissed"}`, ""));
	assert(!f.answered && f.clears == 1 && f.task.hasPendingQuestion);
	f.respond(`{"error":"Dismissed"}`);
	assert(f.answered && f.clears == 2 && !f.task.hasPendingQuestion);
}

unittest
{
	import std.exception : assertThrown;

	auto f = new AskUserResponseTest("", "");
	assertThrown(f.respond(`{"answers":[{"selectedOptions":[null]},{"selectedOptions":[]}]}`));
	assert(!f.answered && f.task.hasPendingQuestion);
	f.respond(`{"answers":[{"selectedOptions":[""]},{"selectedOptions":[]}]}`);
	f.assertCompleted();
}

unittest
{
	import std.json : JSONOptions, parseJSON;

	auto f = new AskUserResponseTest("Follow the custom text.\n");
	f.respond(`{"answers":[{"selectedOptions":["East, Central","West"],"customText":"Exclude \"West\". Then:\n\n- first\n- second"},{"selectedOptions":[]}],"comment":"Also check \"X\".\n- y"}`);
	f.assertCompleted();
	assert(!f.result.isError);
	assert(f.result.structuredContent.json == f.result.text);
	assert(f.result.text.jsonParse!AskUserQuestionAnswers == AskUserQuestionAnswers(
		"ask_user_question_answers", [
			AskUserQuestionAnswer("Which regions?", ["East, Central", "West"],
				"Exclude \"West\". Then:\n\n- first\n- second"),
			AskUserQuestionAnswer("When?", []),
		], "Also check \"X\".\n- y", "Follow the custom text."));
	auto ordered = parseJSON(f.result.text, JSONOptions.preserveObjectOrder);
	import std.algorithm : map;
	import std.array : array;
	assert(ordered.orderedObject.map!(field => field.key).array ==
		["type", "answers", "comment", "systemGuidance"]);
	auto json = parseJSON(f.result.text);
	assert(json["type"].str == "ask_user_question_answers");
	auto unanswered = json["answers"][1];
	assert(unanswered["selectedOptions"].array.length == 0);
	assert(("customText" in unanswered) is null);
}

unittest // A comment can complete a prompt with every question unanswered.
{
	auto f = new AskUserResponseTest;
	f.respond(`{"answers":[{"selectedOptions":[]},{"selectedOptions":[]}],"comment":"Rethink"}`);
	f.assertCompleted();
	assert(!f.result.isError);
	assert(f.result.text.jsonParse!AskUserQuestionAnswers == AskUserQuestionAnswers(
		"ask_user_question_answers", [
			AskUserQuestionAnswer("Which regions?", []),
			AskUserQuestionAnswer("When?", []),
		], "Rethink"));
}

unittest
{
	import std.exception : assertThrown;

	foreach (content; [
		`{"answers":null,"answers":[{"selectedOptions":[]},{"selectedOptions":[]}]}`,
		`{"answers":[{"selectedOptions":null,"selectedOptions":[]},{"selectedOptions":[]}]}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":[]}],}`,
		`{"answers":null}`,
		`{"error":null}`,
		`{"error":""}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":[]}],"error":null}`,
		`{"answers":[{"selectedOptions":null},{"selectedOptions":[]}]}`,
		`{"answers":[{"selectedOptions":[null]},{"selectedOptions":[]}]}`,
		`{"answers":[{"selectedOptions":[],"customText":null},{"selectedOptions":[]}]}`,
		`{"answers":{"Q":"A"}}`,
		`{"answers":[{"selectedOptions":["Unknown"]},{"selectedOptions":[]}]}`,
		`{"answers":[{"selectedOptions":["West","West"]},{"selectedOptions":[]}]}`,
		`{"answers":[{"selectedOptions":["West"]}]}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":["Now","Later"]}]}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":["Now"],"customText":"Tomorrow"}]}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":[],"customText":""}]}`,
		`{"answers":[{"selectedOptions":["West"]},{"selectedOptions":[]}],"error":"Refused"}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":[]}],"comment":""}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":[]}],"comment":null}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":[]}],"comment":1}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":[]}],"comment":"first","comment":"second"}`,
		`{"comment":"x"}`,
		`{"error":"Refused","comment":"x"}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":[]}],"extra":1}`,
		`{"answers":[{"selectedOptions":[]},{"selectedOptions":[]}],"error":"Refused","comment":"x"}`,
		`{}`,
	])
	{
		auto f = new AskUserResponseTest;
		assertThrown(f.respond(content), content);
		drainNextTicks();
		assert(!f.answered && f.clears == 0, content);
		assert(f.backend.pendingAskUserQuestions_[f.tid].toolUseId == f.shown && f.task.hasPendingQuestion, content);

		f.respond(`{"answers":[{"selectedOptions":["West"]},{"selectedOptions":[]}]}`);
		f.assertCompleted();
		assert(!f.result.isError, content);
	}
}

unittest
{
	auto f = new AskUserResponseTest;
	f.respond(`{"error":"User refused to answer questions"}`);
	f.assertCompleted();
	assert(f.result.isError && f.result.text == "User refused to answer questions");
	assert(f.result.structuredContent.json.length == 0);
}

unittest
{
	import std.json : parseJSON;

	auto f = new AskUserResponseTest;
	f.respond(`{"answers":[{"selectedOptions":["West"]},{"selectedOptions":[]}]}`);
	f.assertCompleted();
	assert(!f.result.isError);
	auto json = parseJSON(f.result.text);
	assert(("comment" in json) is null, f.result.text);
	assert(("systemGuidance" in json) is null, f.result.text);
}

unittest // A valid edit replaces the draft and is included in replay.
{
	auto f = new AskUserResponseTest;
	auto empty = AskUserQuestionDraft([AskUserQuestionDraftAnswer.init, AskUserQuestionDraftAnswer.init]);
	assert(f.shownDraft == empty);
	assert(f.replay().draft.answers[0].customText !is null);
	assert(f.replay().draft.comment !is null);

	auto draft = AskUserQuestionDraft([
		AskUserQuestionDraftAnswer(["West"], true, "Remote"),
		jsonParse!AskUserQuestionDraftAnswer(`{"selectedOptions":["Now"],"other":false,"customText":""}`),
	], "Draft comment");
	auto old = f.backend.replaceAskUserDraft(f.tid, f.shown, draft);
	assert(!old.isNull && old.get == empty);
	auto replayed = f.replay();
	assert(replayed.tool_use_id == f.shown && replayed.draft == draft);
	assert(replayed.draft.answers[1].customText !is null && replayed.draft.answers[1].customText.length == 0);
}

unittest // Stale edits cannot change the pending draft or recreate a resolved prompt.
{
	auto f = new AskUserResponseTest;
	auto draft = AskUserQuestionDraft([
		AskUserQuestionDraftAnswer(["West"]), AskUserQuestionDraftAnswer.init,
	], "Draft comment");
	f.backend.replaceAskUserDraft(f.tid, f.shown, draft);
	assert(f.backend.replaceAskUserDraft(f.tid, "different-id", f.shownDraft).isNull);
	assert(f.replay().draft == draft);

	f.respond(`{"answers":[{"selectedOptions":["West"]},{"selectedOptions":[]}]}`);
	f.assertCompleted();
	assert(f.backend.replaceAskUserDraft(f.tid, f.shown, draft).isNull);
	assert(f.backend.pendingClientPrompts(f.tid).askUserQuestion.isNull);
}

unittest // Invalid edits leave the accepted draft intact.
{
	import std.exception : assertThrown;

	auto f = new AskUserResponseTest;
	auto draft = AskUserQuestionDraft([
		AskUserQuestionDraftAnswer(["West"]), AskUserQuestionDraftAnswer.init,
	], "Draft comment");
	f.backend.replaceAskUserDraft(f.tid, f.shown, draft);
	foreach (invalid; [
		[AskUserQuestionDraftAnswer(["Unknown"]), AskUserQuestionDraftAnswer.init],
		[AskUserQuestionDraftAnswer(["West", "West"]), AskUserQuestionDraftAnswer.init],
		[AskUserQuestionDraftAnswer.init, AskUserQuestionDraftAnswer(["Now"], true, "Later")],
		[AskUserQuestionDraftAnswer.init],
	])
	{
		assertThrown(f.backend.replaceAskUserDraft(f.tid, f.shown, AskUserQuestionDraft(invalid, "Rejected comment")));
		assert(f.replay().draft == draft);
	}
}

unittest // A follow-up prompt starts with an empty draft after an answer or exit.
{
	foreach (exit; [false, true])
	{
		auto f = new AskUserResponseTest;
		auto id = f.shown;
		f.backend.replaceAskUserDraft(f.tid, id, AskUserQuestionDraft([
			AskUserQuestionDraftAnswer(["West"]), AskUserQuestionDraftAnswer.init,
		], "Previous comment"));
		if (exit)
		{
			f.backend.failSessionQuestionsOnExit(f.tid, false);
			drainNextTicks();
			assert(f.answered && f.result.isError);
		}
		else
		{
			f.respond(`{"answers":[{"selectedOptions":["West"]},{"selectedOptions":[]}]}`);
			f.assertCompleted();
		}
		f.open();
		assert(f.shown != id);
		assert(f.shownDraft == AskUserQuestionDraft([AskUserQuestionDraftAnswer.init, AskUserQuestionDraftAnswer.init]));
	}
}

version (unittest)
package(cydo) final class PermissionQueueTest
{
	enum tid = 1;

	TaskData task;
	WorkflowToolsBackend backend;
	string[] shown;
	const(PermissionPrompt)[] prompts;
	string policy = "ask";
	SysTime[] deadlines;
	PermissionPromptDraft[] drafts;
	string[] cancelledTimers;
	int clears;
	string[string] decisions;

	this(Duration timeout = Duration.zero, bool enqueueExamples = true)
	{
		task = TaskData(tid, "local", "/tmp/project");
		task.agentName = "claude";
		WorkflowToolsHost host;
		host.resolveTaskAgentChoice = (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) => agent;
		host.getTask = (int id) {
			assert(id == tid);
			return &task;
		};
		host.permissionSettings = (const TaskData*) =>
			PermissionSettings(policy, false, timeout);
		host.taskTypesForProject = (string projectPath) => TaskTypeDef[].init;
		host.entryPointsForProject = (string projectPath) => UserEntryPointDef[].init;
		host.sendPermissionPrompt = (int id, const PendingPermission pending) {
			assert(id == tid);
			shown ~= pending.prompt.toolUseId;
			prompts ~= pending.prompt;
			deadlines ~= pending.deadline;
			drafts ~= pending.draft;
		};
		host.notifyPermissionPromptTimeoutCancelled = (int id, string toolUseId) {
			assert(id == tid);
			cancelledTimers ~= toolUseId;
		};
		host.clearPermissionPrompt = (int id) {
			assert(id == tid);
			clears++;
		};
		host.persistNeedsAttention = (int id, bool needsAttention) {};
		host.touchTask = (int id) {};
		host.persistLastActive = (int id, long lastActive) {};

		backend = makeTestWorkflowToolsBackend(host);

		if (enqueueExamples)
			foreach (id; ["first", "second"])
				request(id);
	}

	package(cydo) void request(string id, string reason = "", bool allowForSession = false)
	{
		auto prompt = PermissionPrompt(id, "Bash", OwnedJSONFragment(toJson([
			"command": "echo " ~ id,
		])), reason, allowForSession: allowForSession, denyReason: !allowForSession);
		backend.decideToolPermission(tid, prompt, PermissionEscalation.policyAsk)
			.then((string decision) { decisions[id] = decision; });
	}

	void respond(string id, string content = `{"behavior":"allow"}`, string expectedError = null)
	{
		WsMessage response;
		response.type = WsRequestType.permission_prompt_response;
		response.tid = tid;
		response.tool_use_id = id;
		response.content = JSONFragment(toJson(content));
		assert(backend.handlePermissionPromptResponse(response) == expectedError);
	}

	void cancelTimeout(string id)
	{
		WsMessage message;
		message.type = WsRequestType.permission_prompt_cancel_timeout;
		message.tid = tid;
		message.tool_use_id = id;
		backend.handlePermissionPromptTimeoutCancel(message);
	}

	string[] replay()
	{
		auto prompt = backend.pendingClientPrompts(tid).permissionPrompt;
		return prompt.isNull ? [] : [prompt.get.tool_use_id];
	}
}

unittest // Answering permission prompts advances the queue in FIFO order.
{
	import ae.net.asockets : socketManager;

	auto t = new PermissionQueueTest;
	socketManager.loop();
	assert(t.shown == ["first"]);
	assert(t.decisions.length == 0);

	t.respond("first");
	socketManager.loop();
	assert(t.shown == ["first", "second"]);
	assert(t.clears == 0);
	assert(t.decisions["first"] == makePermissionAllowJson(`{"command":"echo first"}`));
	assert(("second" in t.decisions) is null);

	t.respond("second", `{"behavior":"deny","message":"Second call denied"}`);
	socketManager.loop();
	assert(t.decisions["second"] == makePermissionDenyJson("Second call denied"));
	assert(t.clears == 1);
}

unittest // Session approval is forwarded for a prompt that offers it.
{
	import ae.net.asockets : socketManager;
	import cydo.protocol : PermissionAllow;

	auto t = new PermissionQueueTest(enqueueExamples: false);
	t.request("command", allowForSession: true);
	socketManager.loop();
	t.respond("command", `{"behavior":"allow_for_session"}`);
	socketManager.loop();

	auto decision = jsonParse!PermissionAllow(t.decisions["command"]);
	assert(decision.behavior == "allow" && decision.forSession);
	assert(decision.updatedInput.json == `{"command":"echo command"}`);
	assert(t.clears == 1);
}

unittest // Session approval is denied when the current prompt does not offer it.
{
	import ae.net.asockets : socketManager;

	auto t = new PermissionQueueTest;
	socketManager.loop();
	t.respond("first", `{"behavior":"allow_for_session"}`);
	socketManager.loop();
	assert(t.decisions["first"] == makePermissionDenyJson("Invalid response"));
	assert(t.shown == ["first", "second"]);
}

unittest // Invalid responses leave the head pending.
{
	import ae.net.asockets : socketManager;
	import std.exception : assertThrown;

	foreach (content; [
		"{",
		"{}",
		`{"behavior":"allow","extra":true}`,
		`{"behavior":"unknown","message":"declined"}`,
	])
	{
		auto t = new PermissionQueueTest;
		socketManager.loop();
		assert(t.shown == ["first"]);

		assertThrown(t.respond("first", content));
		socketManager.loop();
		assert(t.decisions.length == 0 && t.clears == 0);
		assert(t.shown == ["first"] && t.replay() == ["first"]);

		t.respond("first");
		socketManager.loop();
		assert(t.decisions["first"] == makePermissionAllowJson(`{"command":"echo first"}`));
		assert(t.shown == ["first", "second"]);

		t.respond("second");
		socketManager.loop();
		assert(t.clears == 1);
	}
}

unittest // An answer for a queued prompt cannot settle either request.
{
	import ae.net.asockets : socketManager;

	auto t = new PermissionQueueTest;
	t.respond("second", expectedError: "Permission prompt is no longer active");
	socketManager.loop();
	assert(t.shown == ["first"]);
	assert(t.clears == 0);
	assert(t.decisions.length == 0);
}

unittest // Every permission response must identify the prompt it answers.
{
	import std.exception : assertThrown;

	auto t = new PermissionQueueTest;
	assertThrown(t.respond(""));
}

unittest // Withdrawing the queued request leaves the visible prompt in place.
{
	import ae.net.asockets : socketManager;

	auto t = new PermissionQueueTest;
	t.backend.withdrawToolPermissionPrompt(t.tid, "second");
	socketManager.loop();
	assert(t.shown == ["first"]);
	assert(t.clears == 0);
	assert(("first" in t.decisions) is null);
	assert(t.decisions["second"] == makePermissionDenyJson("Permission request withdrawn by the agent"));

	t.respond("first");
	assert(t.shown == ["first"]);
	assert(t.clears == 1);
}

unittest // Withdrawing the visible request shows the next prompt.
{
	import ae.net.asockets : socketManager;

	auto t = new PermissionQueueTest;
	t.backend.withdrawToolPermissionPrompt(t.tid, "first");
	socketManager.loop();
	assert(t.shown == ["first", "second"]);
	assert(t.clears == 0);
	assert(t.decisions["first"] == makePermissionDenyJson("Permission request withdrawn by the agent"));
	assert(("second" in t.decisions) is null);
}

unittest // Each prompt gets its full timeout once visible.
{
	import ae.net.asockets : socketManager;
	import core.time : MonoTime, msecs;

	enum timeout = 50.msecs;
	enum reason = "The command requires approval";
	auto started = MonoTime.currTime;
	auto t = new PermissionQueueTest(timeout, false);
	t.request("first");
	t.request("second", reason);
	assert(t.shown == ["first"]);
	socketManager.loop();

	assert(t.shown == ["first", "second"]);
	assert(t.clears == 1);
	assert(t.deadlines[0] != SysTime.init);
	assert(t.deadlines[1] >= t.deadlines[0] + timeout);
	assert(MonoTime.currTime - started >= timeout * 2);
	auto message = format!("Permission denied: nobody answered the permission prompt within %s")(timeout);
	assert(t.decisions["first"] == makePermissionDenyJson(message));
	assert(t.decisions["second"] == makePermissionDenyJson(message ~ ". The prompt was raised because: " ~ reason));
}

unittest // Cancelling the timeout notifies subscribers once and clears the replayed deadline.
{
	import cydo.foundation.testing : hangTimeout;

	auto t = new PermissionQueueTest(hangTimeout);
	assert(t.deadlines[0] != SysTime.init);
	auto timer = t.backend.permissionPromptTimeouts_[t.tid];
	assert(timer.isWaiting());
	t.cancelTimeout("first");
	t.cancelTimeout("first");
	assert(!timer.isWaiting());
	assert(t.tid !in t.backend.permissionPromptTimeouts_);
	assert(t.decisions.length == 0);
	assert(t.shown == ["first"]);
	assert(t.cancelledTimers == ["first"]);

	auto replayed = t.backend.pendingClientPrompts(t.tid).permissionPrompt.get;
	assert(replayed.tool_use_id == "first");
	assert(replayed.expires_at == 0);
}

unittest // Permission drafts belong to the visible prompt and survive replay.
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : hangTimeout;

	auto t = new PermissionQueueTest(hangTimeout);
	auto draft = jsonParse!PermissionPromptDraft(`{"reasonOpen":true,"reason":""}`);
	assert(t.backend.replacePermissionDraft(t.tid, "second", draft).isNull);
	auto previous = t.backend.replacePermissionDraft(t.tid, "first", draft);
	assert(!previous.isNull);
	assert(previous.get == PermissionPromptDraft.init);

	t.cancelTimeout("first");
	assert(t.shown == ["first"]);
	assert(t.cancelledTimers == ["first"]);

	auto replayed = t.backend.pendingClientPrompts(t.tid).permissionPrompt.get;
	assert(replayed.tool_use_id == "first");
	assert(replayed.draft == draft);
	assert(replayed.draft.reason !is null && replayed.draft.reason.length == 0);

	t.respond("first");
	assert(t.shown == ["first", "second"]);
	assert(t.drafts[1] == PermissionPromptDraft.init);
	t.respond("second");
	socketManager.loop();
}

unittest // Saving a deny reason stops only the visible prompt's timer.
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : hangTimeout;

	auto t = new PermissionQueueTest(hangTimeout);
	auto noReason = PermissionPromptDraft(true, "");
	auto reason = PermissionPromptDraft(true, "Review the output path");
	assert(t.backend.replacePermissionDraft(t.tid, "second", reason).isNull);
	assert(!t.backend.replacePermissionDraft(t.tid, "first", noReason).isNull);
	assert(t.shown == ["first"]);
	assert(t.tid in t.backend.permissionPromptTimeouts_);

	auto previous = t.backend.replacePermissionDraft(t.tid, "first", reason);
	assert(previous.get == noReason);
	assert(t.shown == ["first"]);
	assert(t.cancelledTimers == ["first"]);
	assert(t.tid !in t.backend.permissionPromptTimeouts_);

	auto replayed = t.backend.pendingClientPrompts(t.tid).permissionPrompt.get;
	assert(replayed.tool_use_id == "first");
	assert(replayed.expires_at == 0 && replayed.draft == reason);
	t.backend.replacePermissionDraft(t.tid, "first", reason);
	assert(t.shown == ["first"]);
	assert(t.cancelledTimers == ["first"]);
	t.respond("first");
	assert(t.shown == ["first", "second"]);
	assert(t.deadlines[1] != SysTime.init);
	t.respond("second");
	socketManager.loop();
}

unittest // The cancelled prompt stays pending and the next prompt still times out.
{
	import ae.net.asockets : socketManager;
	import core.time : msecs;
	import std.algorithm.searching : canFind;

	enum timeout = 50.msecs;
	auto t = new PermissionQueueTest(timeout);
	t.cancelTimeout("first");
	setTimeout(() {}, timeout * 2);
	socketManager.loop();
	assert(t.decisions.length == 0);
	assert(t.shown == ["first"]);
	assert(t.cancelledTimers == ["first"]);
	assert(t.clears == 0);

	t.respond("first");
	assert(t.shown == ["first", "second"]);
	assert(t.deadlines[1] != SysTime.init);
	socketManager.loop();
	assert(t.decisions["first"] == makePermissionAllowJson(`{"command":"echo first"}`));
	assert(t.decisions["second"].canFind("nobody answered the permission prompt"));
}

unittest // Cancelling with a queued prompt's ID leaves the visible timer running.
{
	import ae.net.asockets : socketManager;
	import core.time : msecs;
	import std.algorithm.searching : canFind;

	auto t = new PermissionQueueTest(50.msecs);
	t.cancelTimeout("second");
	assert(t.shown == ["first"]);
	socketManager.loop();
	assert(t.decisions["first"].canFind("nobody answered the permission prompt"));
}

unittest // Reconnecting clients see only the current prompt.
{
	auto t = new PermissionQueueTest;
	assert(t.replay() == ["first"]);
	t.respond("first");
	assert(t.replay() == ["second"]);
}

unittest // Exit denies every queued request without showing another prompt.
{
	import ae.net.asockets : socketManager;

	auto t = new PermissionQueueTest;
	t.backend.failPendingPermissionPromptOnExit(t.tid);
	socketManager.loop();
	assert(t.shown == ["first"]);
	assert(t.replay().length == 0);
	assert(t.decisions["first"] == makePermissionDenyJson("Task exited"));
	assert(t.decisions["second"] == makePermissionDenyJson("Task exited"));
}

version (linux) version (unittest)
private final class UnsandboxedCommandTest
{
	import cydo.foundation.testing : hangTimeout;
	import std.file : mkdir, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.process : environment;
	import std.uuid : randomUUID;

	PermissionQueueTest queue;
	private TestDir scratch;
	string cwd;
	McpResult[string] results;
	enum description = "Check the host execution context outside the task sandbox";

	this(Duration promptTimeout = Duration.zero)
	{
		queue = new PermissionQueueTest(promptTimeout, false);
		queue.task.unsandboxedCommandExecution = UnsandboxedCommandExecution.ask;
		scratch = TestDir("cmd");
		cwd = scratch.path;
	}

	void cleanup()
	{
		destroy(scratch);
	}

	void call(string id, string command = "printf ran > marker",
		int timeout = cast(int) hangTimeout.total!"seconds",
		ToolCallCancellation cancellation = null)
	{
		queue.backend.handleUnsandboxedCommand("1", command, description, cwd, timeout,
			cancellation is null ? new ToolCallCancellation : cancellation)
			.then((McpResult result) { results[id] = result; });
	}

	void assertDidNotRun()
	{
		import std.file : exists;

		assert(!exists(buildPath(cwd, "marker")));
	}
}

version (linux) unittest // A task without access cannot prompt or execute.
{
	import ae.net.asockets : socketManager;
	import std.algorithm.searching : canFind;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	t.queue.task.unsandboxedCommandExecution = UnsandboxedCommandExecution.no;
	t.call("disabled");
	socketManager.loop();
	assert(t.results["disabled"].isError);
	assert(t.results["disabled"].text.canFind("not available"));
	assert(t.queue.shown.length == 0);
	t.assertDidNotRun();
}

version (linux) unittest // `yes` runs the command without a prompt.
{
	import ae.net.asockets : socketManager;
	import std.file : exists, readText;
	import std.path : buildPath;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	t.queue.task.unsandboxedCommandExecution = UnsandboxedCommandExecution.yes;
	t.call("trusted");
	socketManager.loop();
	assert(t.queue.shown.length == 0);
	assert(!t.results["trusted"].isError, t.results["trusted"].text);
	assert(readText(buildPath(t.cwd, "marker")) == "ran");

	t.call("trusted-timeout", "printf partial; sleep 30", 1);
	socketManager.loop();
	assert(t.queue.shown.length == 0);
	assert(t.results["trusted-timeout"].isError);
}

version (linux) unittest // Approval runs the exact command with the host environment, cwd and shell.
{
	import ae.net.asockets : socketManager;
	import std.file : chdir, getcwd;
	import std.json : parseJSON;
	import std.process : environment;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	enum variable = "CYDO_UT_UNSANDBOXED_MARKER";
	auto env = ScopedEnv([variable: "host-marker"]);

	enum command = `printf '%s:%s:' "$CYDO_UT_UNSANDBOXED_MARKER" "$0"; pwd -P`;
	t.call("approved", command, 10);
	socketManager.loop();
	assert(t.results.length == 0);
	assert(t.queue.prompts.length == 1);
	auto prompt = t.queue.prompts[0];
	assert(prompt.toolName == "UnsandboxedCommand");
	auto payload = t.queue.backend.pendingClientPrompts(t.queue.tid).permissionPrompt.get;
	assert(!payload.allow_for_session && payload.deny_reason);
	assert(prompt.reason.length > 0);
	assert(parseJSON(prompt.input.json) == parseJSON(format(
		`{"command":%s,"description":%s,"cwd":%s,"timeout":10}`,
		toJson(command), toJson(t.description), toJson(t.cwd))));

	t.queue.respond(prompt.toolUseId);
	socketManager.loop();
	assert(!t.results["approved"].isError, t.results["approved"].text);
	auto originalCwd = getcwd();
	chdir(t.cwd);
	auto physicalCwd = getcwd();
	chdir(originalCwd);
	assert(t.results["approved"].text.strip == "host-marker:/bin/sh:" ~ physicalCwd);
}

version (linux) unittest // An approved command can fail and still return its output.
{
	import ae.net.asockets : socketManager;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	t.call("failed", "printf failure; exit 7");
	t.queue.respond(t.queue.shown[0]);
	socketManager.loop();
	assert(t.results["failed"].isError);
	assert(t.results["failed"].text == "failure");
}

version (linux) unittest // Concurrent calls prompt in order and a denied call never runs.
{
	import ae.net.asockets : socketManager;
	import std.file : exists;
	import std.path : buildPath;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	t.call("first");
	t.call("second", "printf ran > second-marker");
	socketManager.loop();
	assert(t.queue.shown.length == 1);
	assert(t.results.length == 0);

	auto first = t.queue.shown[0];
	t.queue.respond(first, `{"behavior":"deny","message":"Keep this on the sandbox"}`);
	socketManager.loop();
	assert(t.results["first"].isError);
	assert(t.results["first"].text == "Keep this on the sandbox");
	t.assertDidNotRun();
	assert(t.queue.shown.length == 2);
	assert(t.queue.shown[1] != first);
	assert(("second" in t.results) is null);
	assert(!exists(buildPath(t.cwd, "second-marker")));

	t.queue.respond(t.queue.shown[1]);
	socketManager.loop();
	assert(!t.results["second"].isError);
	assert(exists(buildPath(t.cwd, "second-marker")));
}

version (linux) unittest // An unanswered prompt times out without running the command.
{
	import ae.net.asockets : socketManager;
	import core.time : msecs;
	import std.algorithm.searching : canFind;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest(50.msecs);
	scope (exit) t.cleanup();
	t.call("expired");
	socketManager.loop();
	assert(t.queue.shown.length == 1);
	assert(t.queue.clears == 1);
	assert(t.results["expired"].isError);
	assert(t.results["expired"].text.canFind("nobody answered the permission prompt"));
	t.assertDidNotRun();
}

version (linux) unittest // Invalid arguments and an invalid configured shell fail before prompting.
{
	import ae.net.asockets : socketManager;
	import std.algorithm.searching : canFind;
	import std.file : write;
	import std.path : buildPath;
	import std.process : environment;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	auto file = buildPath(t.cwd, "file");
	write(file, "");
	void check(string command, string description, string cwd, int timeout, string error)
	{
		McpResult[] results;
		t.queue.backend.handleUnsandboxedCommand("1", command, description, cwd, timeout,
			new ToolCallCancellation).then((McpResult result) { results ~= result; });
		socketManager.loop();
		assert(results.length == 1);
		assert(results[0].isError && results[0].text.canFind(error), results[0].text);
		assert(t.queue.shown.length == 0);
		t.assertDidNotRun();
	}
	foreach (cwd; ["relative", buildPath(t.cwd, "missing"), file, t.cwd ~ "\0ignored"])
		check("printf ran > marker", t.description, cwd, 5, "cwd");
	foreach (command; ["", " \t\n", "printf ran > marker\0ignored"])
		check(command, t.description, t.cwd, 5, "command");
	foreach (description; ["", " \t\n"])
		check("printf ran > marker", description, t.cwd, 5, "description");
	check("printf ran > marker", t.description, t.cwd, 0, "timeout");
	environment["SHELL"] = file;
	check("printf ran > marker", t.description, t.cwd, 5, "SHELL");
}

version (linux) unittest // Shell resolution precedes prompting, and the approved call uses that shell.
{
	import ae.net.asockets : socketManager;
	import std.algorithm.searching : canFind;
	import std.process : environment;

	foreach (configured; [true, false])
	{
		auto shellEnv = ScopedEnv(["SHELL": configured ? "/bin/sh" : null]);
		auto t = new UnsandboxedCommandTest;
		scope (exit) t.cleanup();
		bool lookedUpPasswd;
		McpResult[] results;
		enum command = `printf '%s' "$0"; printf ran > marker`;
		t.queue.backend.handleUnsandboxedCommand("1", command, t.description, t.cwd, 5,
			new ToolCallCancellation, () {
				lookedUpPasswd = true;
				return configured ? null : "/bin/sh";
			}).then((McpResult result) { results ~= result; });

		assert(lookedUpPasswd == !configured);
		assert(t.queue.shown.length == 1);
		assert(t.queue.prompts[$ - 1].reason.canFind("/bin/sh"));
		assert(results.length == 0);
		t.assertDidNotRun();
		t.queue.respond(t.queue.shown[$ - 1]);
		socketManager.loop();

		assert(results.length == 1);
		assert(!results[0].isError, results[0].text);
		assert(results[0].text == "/bin/sh");
	}
}

version (linux) unittest // An absent SHELL and passwd login shell fail before prompting.
{
	import ae.net.asockets : socketManager;
	import std.algorithm.searching : canFind;
	import std.process : environment;

	auto shellEnv = ScopedEnv(["SHELL": cast(string) null]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();

	bool lookedUpPasswd;
	McpResult[] results;
	t.queue.backend.handleUnsandboxedCommand("1", "printf ran > marker", t.description, t.cwd, 5,
		new ToolCallCancellation, () {
			lookedUpPasswd = true;
			return "";
		}).then((McpResult result) { results ~= result; });
	socketManager.loop();

	assert(lookedUpPasswd);
	assert(results.length == 1 && results[0].isError);
	assert(results[0].text.canFind("No shell from the user's passwd login shell"));
	assert(results[0].text.canFind("SHELL is unset or empty"));
	assert(t.queue.shown.length == 0);
	assert(t.queue.replay().length == 0);
	t.assertDidNotRun();
}

version (linux) unittest // Cancelling the visible call clears its prompt without executing.
{
	import ae.net.asockets : socketManager;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	auto token = new ToolCallCancellation;
	t.call("visible", "printf ran > marker", 5, token);
	assert(t.queue.shown.length == 1);
	token.cancel();
	socketManager.loop();
	assert(t.queue.clears == 1);
	assert(t.queue.replay().length == 0);
	assert(t.results["visible"].isError);
	assert(t.results["visible"].text == "Cancelled by the agent");
	t.assertDidNotRun();
}

version (linux) unittest // Cancelling a queued call leaves the visible request in place.
{
	import ae.net.asockets : socketManager;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	t.call("visible");
	auto token = new ToolCallCancellation;
	t.call("queued", "printf ran > marker", 5, token);
	token.cancel();
	socketManager.loop();
	assert(t.queue.shown.length == 1);
	assert(t.queue.replay() == t.queue.shown);
	assert(t.queue.clears == 0);
	assert(("visible" in t.results) is null);
	assert(t.results["queued"].isError);
	assert(t.results["queued"].text == "Cancelled by the agent");

	t.queue.respond(t.queue.shown[0], `{"behavior":"deny","message":"Denied"}`);
	socketManager.loop();
	assert(t.queue.shown.length == 1);
	assert(t.queue.clears == 1);
	t.assertDidNotRun();
}

version (linux) unittest // A call that arrives already cancelled never prompts or executes.
{
	import ae.net.asockets : socketManager;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	auto token = new ToolCallCancellation;
	token.cancel();
	t.call("cancelled", "printf ran > marker", 5, token);
	socketManager.loop();
	assert(t.queue.shown.length == 0);
	assert(t.results["cancelled"].isError);
	assert(t.results["cancelled"].text == "Cancelled by the agent");
	t.assertDidNotRun();
}

version (linux) unittest // Cancellation after approval is dequeued prevents the deferred spawn.
{
	import ae.net.asockets : socketManager;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	auto token = new ToolCallCancellation;
	t.call("approved", "printf ran > marker", 5, token);
	t.queue.respond(t.queue.shown[0]);
	assert(t.queue.clears == 1);
	assert(t.queue.replay().length == 0);
	assert(t.results.length == 0);

	token.cancel();
	socketManager.loop();

	t.assertDidNotRun();
	assert(t.results["approved"].isError);
	assert(t.results["approved"].text == "Cancelled by the agent");
	assert(t.queue.backend.activeTerminals_.length == 0);
}

version (linux) version (unittest)
private void checkUnsandboxedProcessGroup(void delegate(ToolCallCancellation) cancel = null)
{
	import ae.net.asockets : socketManager;
	import ae.sys.timing : mainTimer, setInterval;
	import core.stdc.errno : ENOENT, ESRCH;
	import core.sys.posix.signal : kill, SIGKILL;
	import core.time : MonoTime, msecs, seconds;
	import cydo.foundation.testing : drainNextTicks, HangGuard, hangTimeout;
	import std.algorithm : canFind, filter;
	import std.array : array;
	import std.conv : to;
	import std.exception : collectException;
	import std.file : exists, FileException, readText, write;
	import std.path : buildPath;
	import std.string : lastIndexOf, split;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto t = new UnsandboxedCommandTest;
	scope (exit) t.cleanup();
	auto token = new ToolCallCancellation;
	auto pidFile = buildPath(t.cwd, "child.pid");
	auto release = buildPath(t.cwd, "release");
	enum command = `
		printf 'partial\n'
		sleep infinity >/dev/null 2>&1 &
		child=$!
		printf '%s %s\n' "$$" "$child" > child.tmp
		mv child.tmp child.pid
		while [ ! -e release ]; do sleep 0.01; done
		kill "$child"
		wait
	`;
	int group, pid;
	bool released, descendantStopped;
	TimerTask executionTimer;
	void parkCancellationTimer()
	{
		if (cancel && executionTimer !is null && executionTimer.isWaiting())
			executionTimer.restart(MonoTime.currTime + 2 * hangTimeout);
	}

	void releaseFixture()
	{
		if (released || descendantStopped)
			return;
		released = true;
		// Keep the timer cancellable by terminal.onExit while the fixture
		// reaps. The scheduler may already be dispatching overdue tasks.
		parkCancellationTimer();
		if (group > 0)
			kill(-group, SIGKILL);
		else
			collectException(write(release, ""));
	}

	// Run after the polling timers and guards have been cancelled. The
	// terminal exit handler reaps the shell and cancels its execution timer.
	scope (failure)
	{
		releaseFixture();
		socketManager.loop();
	}

	enum Checkpoint
	{
		pidPublication,
		partialOutput,
		trigger,
		resultSettlement,
	}
	Checkpoint checkpoint;
	TimerTask readiness;
	Throwable observationError;
	HangGuard* guard;
	void awaitCheckpoint(Checkpoint next, string name)
	{
		if (guard !is null)
			guard.cancel();
		checkpoint = next;
		guard = new HangGuard("UnsandboxedCommand " ~ name, {
			if (readiness.isWaiting())
				readiness.cancel();
			releaseFixture();
		});
		parkCancellationTimer();
	}
	awaitCheckpoint(Checkpoint.pidPublication, "PID publication");
	scope (exit) guard.cancel();

	auto pending = mainTimer.pendingTasks().array;
	t.call("running", command, cancel ? cast(int) hangTimeout.total!"seconds" : 1, token);
	t.queue.respond(t.queue.shown[0]);

	// Run the approval continuation without dispatching timers or I/O. Park
	// the execution timer until the PID file and partial output are visible.
	drainNextTicks();
	auto added = mainTimer.pendingTasks().filter!(task => !pending.canFind(task)).array;
	assert(added.length == 1, "Expected one UnsandboxedCommand execution timer");
	executionTimer = added[0];
	// In the cancel case only the guard can expire. Each checkpoint
	// pushes the incidental timer past its new guard deadline.
	if (cancel)
		parkCancellationTimer();
	else
		executionTimer.restart(MonoTime.currTime + hangTimeout);

	MonoTime started;
	readiness = setInterval({
		try
		{
			final switch (checkpoint)
			{
				case Checkpoint.pidPublication:
					if (!exists(pidFile))
						return;
					auto pids = readText(pidFile).split;
					assert(pids.length == 2, "Expected fixture process group and child PID");
					auto childGroup = pids[0].to!int;
					auto childPid = pids[1].to!int;
					assert(childGroup > 0 && childPid > 0, "Invalid fixture process IDs");
					group = childGroup;
					pid = childPid;
					awaitCheckpoint(Checkpoint.partialOutput, "partial output");
					if (!cancel)
						executionTimer.restart(MonoTime.currTime + hangTimeout);
					break;
				case Checkpoint.partialOutput:
					if (!t.queue.backend.activeTerminals_.length
						|| !t.queue.backend.activeTerminals_[0].output().canFind("partial"))
						return;
					awaitCheckpoint(Checkpoint.trigger, cancel ? "cancellation delivered" : "expiry fired");
					started = MonoTime.currTime;
					if (cancel)
						cancel(token);
					else
						executionTimer.restart(started + 1.seconds);
					break;
				case Checkpoint.trigger:
					if (executionTimer.isWaiting() || (cancel && !token.cancelled))
						return;
					awaitCheckpoint(Checkpoint.resultSettlement, "result settlement");
					break;
				case Checkpoint.resultSettlement:
					if ("running" !in t.results || t.queue.backend.activeTerminals_.length)
						return;
					readiness.cancel();
					guard.cancel();
					break;
			}
		}
		catch (Throwable error)
		{
			observationError = error;
			readiness.cancel();
			guard.cancel();
			releaseFixture();
		}
	}, 10.msecs);
	scope (exit) if (readiness.isWaiting()) readiness.cancel();

	socketManager.loop();
	auto elapsed = MonoTime.currTime - started;
	guard.assertNotFired();
	if (observationError !is null)
		throw observationError;

	bool stopped()
	{
		try
		{
			auto stat = readText(format("/proc/%s/stat", pid));
			return stat[stat.lastIndexOf(") ") + 2] == 'Z';
		}
		catch (FileException e)
		{
			if (e.errno == ENOENT || e.errno == ESRCH)
				return true;
			throw e;
		}
	}

	TimerTask stopPoll;
	auto stopGuard = HangGuard("UnsandboxedCommand descendant stop", {
		stopPoll.cancel();
		releaseFixture();
	});
	scope (exit) stopGuard.cancel();
	stopPoll = setInterval({
		try
			descendantStopped = stopped();
		catch (Throwable error)
			observationError = error;
		if (descendantStopped || observationError !is null)
		{
			stopPoll.cancel();
			stopGuard.cancel();
		}
	}, 10.msecs);
	scope (exit) if (stopPoll.isWaiting()) stopPoll.cancel();
	socketManager.loop();
	stopGuard.assertNotFired();
	if (observationError !is null)
		throw observationError;

	auto result = t.results["running"];
	assert(result.isError);
	assert(result.text.canFind("partial"), result.text);
	assert(result.text.canFind(cancel ? "cancelled by the agent" : "timed out after 1 s"), result.text);
	assert(result.text.canFind("process group killed"), result.text);
	if (!cancel)
		assert(elapsed >= 1.seconds);
}

version (linux) unittest // Execution timeout returns partial output and kills the process group.
{
	checkUnsandboxedProcessGroup();
}

version (linux) unittest // Cancellation during execution returns partial output and kills the process group.
{
	checkUnsandboxedProcessGroup((ToolCallCancellation token) { token.cancel(); });
}

@("Default pre-tool policy asks for dangerous calls only in interactive tasks")
unittest
{
	auto task = TaskData(1, "local", "/tmp");
	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int tid) => &task,
		permissionSettings: (const TaskData*) => PermissionSettings.init,
		taskTypesForProject: (string path) => [TaskTypeDef(name: "interactive"), TaskTypeDef(name: "background")],
		entryPointsForProject: (string path) => [UserEntryPointDef(name: "interactive")],
	));
	auto input = JSONFragment(`{"command":"rm -f absent"}`);
	task.taskType = "interactive";
	assert(backend.decidePreToolUse(task.tid, "commandExecution", input, true).decision == ToolCallDecision.ask);
	assert(backend.decidePreToolUse(task.tid, "commandExecution", input).decision == ToolCallDecision.allow);
	task.taskType = "background";
	assert(backend.decidePreToolUse(task.tid, "commandExecution", input, true).decision == ToolCallDecision.deny);
}

unittest // A Claude policy denial happens before any permission prompt.
{
	auto t = new PermissionQueueTest(Duration.zero, false);
	t.policy = "deny";
	auto ruling = t.backend.decidePreToolUse(t.tid, "mcp__cydo__UnsandboxedCommand",
		JSONFragment(`{"command":"pwd","cwd":"/tmp","timeout":1}`));
	assert(ruling.decision == ToolCallDecision.deny);
	assert(t.shown.length == 0);
}

unittest // Only CyDo's exact MCP tool skips Claude's policy-ask control prompt.
{
	import ae.net.asockets : socketManager;

	auto t = new PermissionQueueTest(Duration.zero, false);
	t.task.unsandboxedCommandExecution = UnsandboxedCommandExecution.ask;
	enum tool = "mcp__cydo__UnsandboxedCommand";
	auto input = OwnedJSONFragment(`{"command":"pwd","cwd":"/tmp","timeout":1}`);
	assert(t.backend.decidePreToolUse(t.tid, tool, JSONFragment(input.json)).decision == ToolCallDecision.ask);

	string decision;
	t.backend.decideToolPermission(t.tid, PermissionPrompt("exact", tool, input, "",
		allowForSession: false, denyReason: true),
		PermissionEscalation.policyAsk).then((string answer) { decision = answer; });
	socketManager.loop();
	assert(decision == makePermissionAllowJson(input.json));
	assert(t.shown.length == 0);

	foreach (name; ["UnsandboxedCommand", "mcp__other__UnsandboxedCommand",
		"mcp__cydo__UnsandboxedCommandExtra"])
	{
		decision = null;
		t.backend.decideToolPermission(t.tid, PermissionPrompt(name, name, input, "",
			allowForSession: false, denyReason: true),
			PermissionEscalation.policyAsk).then((string answer) { decision = answer; });
		socketManager.loop();
		assert(decision is null);
		assert(t.shown[$ - 1] == name);
		t.respond(name, `{"behavior":"deny","message":"Denied"}`);
		socketManager.loop();
		assert(decision == makePermissionDenyJson("Denied"));
	}
}

unittest // Under `yes`, CyDo does not prompt, so Claude's policy-ask prompt stays.
{
	import ae.net.asockets : socketManager;

	auto t = new PermissionQueueTest(Duration.zero, false);
	t.task.unsandboxedCommandExecution = UnsandboxedCommandExecution.yes;
	enum tool = "mcp__cydo__UnsandboxedCommand";
	auto input = OwnedJSONFragment(`{"command":"pwd","cwd":"/tmp","timeout":1}`);
	string decision;
	t.backend.decideToolPermission(t.tid, PermissionPrompt("trusted", tool, input, "",
		allowForSession: false, denyReason: true),
		PermissionEscalation.policyAsk).then((string answer) { decision = answer; });
	socketManager.loop();
	assert(decision is null);
	assert(t.shown[$ - 1] == "trusted");
	t.respond("trusted", `{"behavior":"allow"}`);
	socketManager.loop();
	assert(decision == makePermissionAllowJson(input.json));
}

unittest // A Claude classifier referral for the CyDo tool still prompts.
{
	import ae.net.asockets : socketManager;

	auto t = new PermissionQueueTest(Duration.zero, false);
	string decision;
	auto prompt = PermissionPrompt("classifier", "mcp__cydo__UnsandboxedCommand",
		OwnedJSONFragment(`{"command":"pwd","cwd":"/tmp","timeout":1}`), "",
		allowForSession: false, denyReason: true);
	t.backend.decideToolPermission(t.tid, prompt, PermissionEscalation.classifier)
		.then((string answer) { decision = answer; });
	socketManager.loop();
	assert(t.shown == ["classifier"]);
	assert(decision is null);
	t.respond("classifier", `{"behavior":"deny","message":"Denied"}`);
	socketManager.loop();
	assert(decision == makePermissionDenyJson("Denied"));
}


version (unittest) private Promise!McpResult dispatchBatchFixtureTool(
	WorkflowToolsBackend backend, string tool, string args, ToolCallCancellation cancellation)
{
	import cydo.mcp.binding : mcpToolDispatcher;
	import cydo.mcp.tools : CydoTools, CydoToolsImpl;

	auto dispatched = async({
		auto dispatcher = mcpToolDispatcher!CydoTools(
			new CydoToolsImpl(backend, "1", new RecordingEnricher, cancellation));
		return dispatcher.dispatch(tool, JSONFragment(args));
	});
	// Use the transport's fail-fast rejection behavior when driving the dispatcher.
	dispatched.except((Exception e) {
		onNextTick(socketManager, () { throw e; });
		return McpResult.init;
	}).ignoreResult();
	return dispatched;
}

version (unittest) private auto installBackgroundReleaseFixture(
	WorkflowToolsBackend backend)
{
	import cydo.workflow.sessions.task_runner : YieldGateTestSession;

	auto session = new YieldGateTestSession;
	session.runningBackgroundWork = [
		BackgroundWork("job-1", "build package"),
		BackgroundWork("job-2", "watch generated files"),
	];
	backend.host_.sessionForTask = (int tid) => tid == 1 ? session : null;
	auto readPrompt = backend.host_.readPromptFile;
	backend.host_.readPromptFile = (string path, string project, string[string] vars) {
		if (path == "prompts/background_blocks_wait.md")
			return vars["tool"] ~ " refused: " ~ vars["background_work"];
		return readPrompt(path, project, vars);
	};
	return session;
}

version (unittest) private void assertBackgroundRefusal(McpResult result, string tool)
{
	assert(result.isError && result.text.canFind(tool ~ " refused"), result.text);
	assert(result.text.canFind("build package (task ID: job-1)"), result.text);
	assert(result.text.canFind("watch generated files (task ID: job-2)"), result.text);
}

@("A sharing writer cannot Ask or Request with running jobs and can retry when they clear")
unittest
{
	import cydo.domain.task_types.definition : SingletonAudience;

	foreach (tool; ["Ask", "Request"])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].worktreeTid = 1;
		f.tasks[2].worktreeTid = 1;
		f.taskTypes[1].read_only = false;
		f.tasks[1].observeTurn();
		f.tasks[2].observeTurn();
		f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
		assert(f.persistence.createTask("local", f.projectPath) == 1);
		assert(f.persistence.createTask("local", f.projectPath) == 2);
		auto backend = f.makeBackend();
		auto singletonStarted = new Promise!int;
		backend.host_.singletonForTask = (int tid, string name, Exception delegate() beforeWrite) {
			if (auto refusal = beforeWrite())
				return reject!int(refusal);
			auto singleton = f.persistence.createTask("local", f.projectPath);
			f.persistence.setTaskType(singleton, "child");
			f.tasks[singleton] = TaskData(singleton, "local", f.projectPath);
			f.tasks[singleton].status = TaskStatus.active;
			f.tasks[singleton].firstSubmissionAccepted = true;
			f.tasks[singleton].observeTurn();
			return singletonStarted;
		};
		auto session = installBackgroundReleaseFixture(backend);
		auto args = tool == "Ask" ? `{"tid":2,"message":"review this"}`
			: `{"to":"integrator","message":"review this"}`;
		auto refusal = awaitCreateTaskResult(dispatchBatchFixtureTool(backend, tool, args,
			new ToolCallCancellation));
		assertBackgroundRefusal(refusal, tool);
		assert(f.persistence.loadTasks().length == 2, "Request persisted a singleton");
		assert(f.persistence.loadQuestions().length == 0);
		assert(f.tasks[1].status == TaskStatus.active);

		session.runningBackgroundWork = [];
		dispatchBatchFixtureTool(backend, tool, args, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		const target = tool == "Ask" ? 2 : 3;
		assert(f.persistence.loadTasks().length == target);
		if (tool == "Request")
		{
			assert(f.persistence.loadQuestions().length == 0);
			session.runningBackgroundWork = [BackgroundWork("late-job", "started during singleton startup")];
			singletonStarted.fulfill(target);
			drainNextTicks();
		}
		auto questions = f.persistence.loadQuestions();
		assert(questions.length == 1 && questions[0].answererTid == target);
		assert(f.tasks[1].status == TaskStatus.waiting);
	}
}

@("Request joining a singleton startup checks background work at question insertion")
unittest
{
	import cydo.domain.task_types.definition : SingletonAudience;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].worktreeTid = 1;
	f.tasks[2].worktreeTid = 1;
	f.taskTypes[1].read_only = false;
	f.tasks[1].observeTurn();
	f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
	assert(f.persistence.createTask("local", f.projectPath) == 1);
	assert(f.persistence.createTask("local", f.projectPath) == 2);
	auto backend = f.makeBackend();
	auto singletonStarted = new Promise!int;
	backend.host_.singletonForTask = (int tid, string name, Exception delegate() beforeWrite) =>
		singletonStarted;
	auto session = installBackgroundReleaseFixture(backend);
	auto running = session.runningBackgroundWork;
	session.runningBackgroundWork = [];
	auto pending = dispatchBatchFixtureTool(backend, "Request",
		q{{"to":"integrator","message":"review this"}}, new ToolCallCancellation);
	drainNextTicks();
	assert(f.persistence.loadQuestions().length == 0);
	session.runningBackgroundWork = running;
	singletonStarted.fulfill(2);
	assertBackgroundRefusal(awaitCreateTaskResult(pending), "Request");
	assert(f.persistence.loadTasks().length == 2 && f.persistence.loadQuestions().length == 0);
}

@("A sharing writer cannot Answer with running jobs and can deliver the answer after they clear")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].worktreeTid = 1;
	f.tasks[2].worktreeTid = 1;
	f.taskTypes[1].read_only = false;
	f.tasks[1].observeTurn();
	f.tasks[2].observeTurn();
	auto backend = f.makeBackend();
	McpResult[] replies;
	backend.handleAsk("2", new RecordingEnricher, "review this", 1, new ToolCallCancellation)
		.then((McpResult result) { replies ~= result; }).ignoreResult();
	auto presented = awaitCreateTaskResult(backend.awaitEvent(1, new RecordingEnricher));
	backend.onToolCallDelivered("1", presented);
	auto qid = parseMailboxIncomingEvent!QuestionResult(presented).qid;
	auto before = f.persistence.loadQuestions();
	assert(before.length == 1 && before[0].state == QuestionState.open);

	auto session = installBackgroundReleaseFixture(backend);
	assertBackgroundRefusal(awaitCreateTaskResult(
		backend.handleAnswer("1", new RecordingEnricher, qid, "reviewed")), "Answer");
	assert(f.persistence.loadQuestions() == before && replies.length == 0);
	assert(f.tasks[2].status == TaskStatus.waiting);

	session.runningBackgroundWork = [];
	auto accepted = awaitCreateTaskResult(backend.handleAnswer("1", new RecordingEnricher, qid, "reviewed"));
	assert(!accepted.isError, accepted.text);
	assert(replies.length == 1 && parseMailboxIncomingEvent!AnswerResult(replies[0]).message == "reviewed");
}

@("A blank background refusal override still blocks all four calls before persistence")
unittest
{
	import cydo.domain.task_types.definition : SingletonAudience;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].worktreeTid = 1;
	f.tasks[2].worktreeTid = 1;
	f.taskTypes[1].read_only = false;
	f.tasks[1].observeTurn();
	f.tasks[2].observeTurn();
	f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
	assert(f.persistence.createTask("local", f.projectPath) == 1);
	assert(f.persistence.createTask("local", f.projectPath) == 2);
	auto backend = f.makeBackend();
	backend.host_.canWrite = (int tid, AgentSession recipient) => true;
	backend.host_.reserveTask = (workspace, project, agent) =>
		f.persistence.createTask(workspace, project);
	backend.host_.singletonForTask = (int tid, string name, Exception delegate() beforeWrite) {
		if (auto refusal = beforeWrite())
			return reject!int(refusal);
		return resolve(f.persistence.createTask("local", f.projectPath));
	};
	installBackgroundReleaseFixture(backend);
	auto readPrompt = backend.host_.readPromptFile;
	backend.host_.readPromptFile = (path, project, vars) => path == "prompts/background_blocks_wait.md"
		? "" : readPrompt(path, project, vars);

	foreach (tool, args; [
		"Task": q{{"tasks":[{"description":"child","task_type":"child","prompt":"do work"}]}},
		"Ask": q{{"tid":2,"message":"review this"}},
		"Request": q{{"to":"integrator","message":"review this"}},
	])
	{
		auto refusal = awaitCreateTaskResult(dispatchBatchFixtureTool(backend, tool, args,
			new ToolCallCancellation));
		assert(refusal.isError);
		if (tool == "Task")
			assert(refusal.text.jsonParse!TaskResult.error.length == 0);
		else
			assert(refusal.text.length == 0);
		assert(f.persistence.loadTasks().length == 2 && f.persistence.loadTaskDeps().length == 0
			&& f.persistence.loadQuestions().length == 0);
	}

	backend.handleAsk("2", new RecordingEnricher, "review this", 1, new ToolCallCancellation)
		.ignoreResult();
	auto presented = awaitCreateTaskResult(backend.awaitEvent(1, new RecordingEnricher));
	backend.onToolCallDelivered("1", presented);
	auto qid = parseMailboxIncomingEvent!QuestionResult(presented).qid;
	auto before = f.persistence.loadQuestions();
	assert(before.length == 1 && before[0].state == QuestionState.open);
	auto refusal = awaitCreateTaskResult(backend.handleAnswer("1", new RecordingEnricher, qid, "reviewed"));
	assert(refusal.isError && refusal.text.length == 0);
	assert(f.persistence.loadQuestions() == before && f.tasks[2].status == TaskStatus.waiting);
}

@("Task with running jobs refuses an existing or prospective sharing writer only")
unittest
{
	import cydo.agent.contract : TaskResource;
	import cydo.protocol : TaskResourceKind;
	import cydo.workflow.worktree_lock : lockKey;
	import std.traits : EnumMembers;

	enum Case { existing, prospective, nonsharing, readOnlyChild, forkedChild, exempt, unobservable,
		mainCheckout, readOnlyOwner, writableForkCaller, readOnlyForkCaller, writableForkPeer, readOnlyForkPeer }
	foreach (scenario; [EnumMembers!Case])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].worktreeTid = scenario == Case.nonsharing ? 0 : 1;
		if (scenario == Case.existing || scenario == Case.exempt || scenario == Case.unobservable)
			f.tasks[2].worktreeTid = 1;
		if (scenario == Case.exempt)
		{
			f.tasks[1].parentTid = 2;
			f.tasks[2].parentTid = 0;
			f.tasks[1].worktreeTid = 2;
			f.tasks[2].worktreeTid = 2;
			f.tasks[1].resource = TaskResource(TaskResourceKind.claude_subagent, "native-child");
		}
		if (scenario == Case.mainCheckout)
		{
			f.tasks[1].parentTid = 2;
			f.tasks[2].parentTid = 0;
			f.tasks[1].worktreeTid = 0;
			assert(lockKey(&f.tasks[1]) == 0);
		}
		if (scenario == Case.readOnlyOwner)
		{
			f.taskTypes[0].read_only = true;
			f.tasks[1].worktreeTid = 0;
			f.tasks[2].worktreeTid = 1;
			assert(lockKey(&f.tasks[1]) == f.tasks[1].tid);
		}
		if (scenario == Case.writableForkCaller || scenario == Case.readOnlyForkCaller)
		{
			f.tasks[1].parentTid = 2;
			f.tasks[1].relationType = "fork";
			f.tasks[1].worktreeTid = 2;
			f.tasks[2].worktreeTid = 2;
			f.tasks[2].parentTid = 0;
			f.tasks[2].taskType = f.tasks[1].taskType;
			f.tasks[1].overrides = TaskOverrides(read_only: nullable(scenario == Case.readOnlyForkCaller));
		}
		if (scenario == Case.writableForkPeer || scenario == Case.readOnlyForkPeer)
		{
			f.tasks[2].relationType = "fork";
			f.tasks[2].worktreeTid = 1;
			f.tasks[2].taskType = f.tasks[1].taskType;
			f.tasks[2].overrides = TaskOverrides(read_only: nullable(scenario == Case.readOnlyForkPeer));
			f.tasks[2].observeTurn();
		}
		f.taskTypes[1].read_only = scenario == Case.readOnlyChild;
		if (scenario == Case.existing || scenario == Case.forkedChild
			|| scenario == Case.writableForkPeer || scenario == Case.readOnlyForkPeer
			|| scenario == Case.nonsharing || scenario == Case.mainCheckout)
			f.taskTypes[0].creatable_tasks[0].worktree = WorktreeMode.fork;
		if (scenario == Case.readOnlyOwner)
			f.taskTypes[0].creatable_tasks[0].worktree = WorktreeMode.require;
		f.tasks[1].observeTurn();
		auto backend = f.makeBackend();
		assert(f.persistence.createTask("local", f.projectPath) == 1);
		assert(f.persistence.createTask("local", f.projectPath) == 2);
		backend.host_.reserveTask = (string workspace, string project, string agent) =>
			f.persistence.createTask(workspace, project);
		auto session = installBackgroundReleaseFixture(backend);
		session.observesBackgroundWork = scenario != Case.unobservable;
		enum args = `{"tasks":[{"description":"child","task_type":"child","prompt":"do work"}]}`;
		if (scenario == Case.existing || scenario == Case.prospective || scenario == Case.readOnlyOwner
			|| scenario == Case.writableForkCaller || scenario == Case.writableForkPeer)
		{
			assertBackgroundRefusal(awaitCreateTaskResult(dispatchBatchFixtureTool(backend, "Task", args,
				new ToolCallCancellation)), "Task");
			assert((3 in f.tasks) is null && f.persistence.loadTasks().length == 2);
			assert(f.persistence.loadTaskDeps().length == 0 && f.persistence.loadQuestions().length == 0);
			assert(f.tasks[1].status == TaskStatus.active);
			session.runningBackgroundWork = [];
		}
		dispatchBatchFixtureTool(backend, "Task", args, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		assert((3 in f.tasks) !is null && f.persistence.loadTasks().length == 3
			&& f.persistence.loadTaskDeps().length == 1,
			format!"Task did not create its child in case %s"(scenario));
	}
}

unittest
{
	import std.exception : collectException;

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	auto backend = f.makeBackend();
	f.taskTypes[0].creatable_tasks[0].worktree = WorktreeMode.fork;
	auto failure = new Exception("second dependency insert failed");
	backend.host_.persistAddTaskDep = (int parent, int child, ulong batch, size_t ordinal) {
		if (ordinal == 1)
			throw failure;
		f.persistence.addTaskDep(parent, child, batch, ordinal);
	};

	McpResult[] results;
	dispatchBatchFixtureTool(backend, "Task", `{"tasks":[
		{"description":"first","task_type":"child","prompt":"first prompt"},
		{"description":"second","task_type":"child","prompt":"second prompt"}
	]}`, new ToolCallCancellation).then((McpResult result) { results ~= result; }).ignoreResult();
	assert(collectException(drainNextTicks()) is failure);
	assert(results.length == 0);
}

version (linux) unittest
{
	import std.algorithm.searching : startsWith;
	import std.file : exists;
	import std.path : buildPath;
	import cydo.runtime.launch.sandbox_renderer : prepareCommandLaunch;
	import cydo.runtime.launch.types : ResolvedSandbox;

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	auto workDir = buildPath(batchScratch.path, "missing");
	assert(!exists(workDir));
	ResolvedSandbox sandbox;
	f.tasks[1].installLaunch(prepareCommandLaunch(sandbox, workDir));
	// Make the rendered env launcher fail at spawn, before it handles the working directory.
	auto env = ScopedEnv(["PATH": batchScratch.sub("empty-path")]);

	McpResult[] results;
	dispatchBatchFixtureTool(f.makeBackend(), "Bash", `{"command":"exit 0"}`, new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(results.length == 1 && results[0].isError);
	assert(results[0].text.startsWith("Failed to start command: "));
}

unittest
{
	import cydo.domain.task_types.definition : SingletonAudience;

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
	auto backend = f.makeBackend();
	auto failure = new Exception("singleton request template failed");
	backend.host_.readPromptFile = (string relativePath, string, string[string]) {
		assert(relativePath == "prompts/singleton_request.md");
		throw failure;
	};

	McpResult[] results;
	dispatchBatchFixtureTool(backend, "Request", `{"to":"integrator","message":"land this"}`, new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(results.length == 1 && results[0].isError);
	assert(results[0].text == failure.msg);
	assert(f.singletonForTaskCalls == 0);
}

unittest
{
	import std.exception : collectException;

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[1].status = TaskStatus.pending;
	f.tasks[2].observeTurn();
	auto backend = f.makeBackend();
	auto failure = new Exception("Task transition origin mismatch");
	backend.host_.transitionTaskFrom = (int tid, TaskStatus[] expectedFrom,
		TaskStatus to, TaskNotificationChange notification) {
		assert(tid == 1 && to == TaskStatus.waiting);
		assert(!expectedFrom.canFind(f.tasks[tid].status));
		throw failure;
	};

	dispatchBatchFixtureTool(backend, "Ask", `{"tid":2,"message":"question"}`, new ToolCallCancellation).ignoreResult();
	assert(collectException(drainNextTicks()) is failure);
}

@("Ask from a completed task surfaces the lifecycle assertion")
unittest
{
	import core.exception : AssertError;
	import std.exception : collectException;

	import cydo.domain.tasks.lifecycle : TaskLifecycle;

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[1].status = TaskStatus.completed;
	f.tasks[2].observeTurn();
	auto b = f.makeBackend();
	auto lifecycle = TaskLifecycle(getTask: b.host_.getTask);
	b.host_.transitionTaskFrom = &lifecycle.transitionTask;

	dispatchBatchFixtureTool(b, "Ask", `{"tid":2,"message":"question"}`, new ToolCallCancellation).ignoreResult();
	auto failure = collectException!AssertError(drainNextTicks());
	assert(failure !is null && failure.msg == "Task transition origin mismatch");
}

@("Task validates every description before creating children")
unittest
{
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.taskTypes[0].creatable_tasks[0].worktree = WorktreeMode.fork;
	auto b = f.makeBackend();
	McpResult[] results;
	dispatchBatchFixtureTool(b, "Task", `{"tasks":[
		{"description":"named","task_type":"child","prompt":"first"},
		{"description":"","task_type":"child","prompt":"second"}
	]}`, new ToolCallCancellation).then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(results.length == 1 && results[0].isError);
	assert(results[0].text.canFind("Task description must not be empty"));
	assert(f.nextTid == 3 && f.sendCalls == 0);
}

@("Mailbox pump recovers render failures and native refusals and surfaces unexpected exceptions")
unittest
{
	import std.exception : collectException;

	enum Failure { nativeRefusal, publication, render, sendException }
	foreach (failure; [Failure.nativeRefusal, Failure.publication, Failure.render, Failure.sendException])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.preparedSendGate = new Promise!SubmissionOutcome;
		auto b = f.makeBackend();
		b.handleAsk("2", new RecordingEnricher, "first question", 1, new ToolCallCancellation).ignoreResult();
		b.handleAsk("3", new RecordingEnricher, "second question", 1, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		auto queued = b.mailbox(1).events.array;
		assert(queued.length == 2);
		f.focusHints = null;

		auto error = new Exception("injected mailbox delivery failure");
		if (failure == Failure.render)
			b.host_.readPromptFile = (string path, string project, string[string] vars) {
				assert(path == "prompts/question_from_task.md");
				if (vars["message"] == "second question")
					throw error;
				return vars["message"];
			};
		if (failure == Failure.sendException)
			b.host_.sendPreparedKnownSystemMessage =
				delegate Promise!SubmissionOutcome(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
					throw error;
				};
		f.tasks[1].closeTurnForTest();
		assert(b.pump(1));
		if (failure == Failure.sendException)
		{
			assert(collectException(drainNextTicks()) is error);
			assert(b.mailbox(1).empty && f.recoveryDiagnosticBodies.length == 0);
			continue;
		}
		drainNextTicks();

		if (failure == Failure.publication)
		{
			assert(f.sentTids == [1] && b.mailbox(1).empty);
			f.preparedSendGate.reject(error);
			assert(collectException(drainNextTicks()) is error);
			assert(b.mailbox(1).empty && f.recoveryDiagnosticBodies.length == 0);
			continue;
		}
		if (failure == Failure.nativeRefusal)
		{
			assert(f.sentTids == [1] && b.mailbox(1).empty);
			f.preparedSendGate.fulfill(SubmissionOutcome(error));
			drainNextTicks();
		}
		else
			assert(f.sentTids.length == 0 && f.focusHints.length == 0);
		assert(b.mailbox(1).events.array == queued);
		assert(f.recoveryDiagnosticTids == [1] && f.recoveryDiagnosticBodies == [error.msg]);
		assert(f.wakeCalls == 1 && !f.tasks[1].turns.busy);
	}
}

@("Answer reminder separates render and submission failures")
unittest
{
	import std.exception : collectException;

	enum Failure { publication, persist, render }
	foreach (failure; [Failure.publication, Failure.persist, Failure.render])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		McpResult[] results;
		b.handleAsk("2", new RecordingEnricher, "question", 1, new ToolCallCancellation).then((McpResult result) {
			results ~= result;
		}).ignoreResult();
		McpResult question;
		b.awaitEvent(1, new RecordingEnricher).then((McpResult result) { question = result; }).ignoreResult();
		drainNextTicks();
		b.onToolCallDelivered("1", question);
		auto qid = parseMailboxIncomingEvent!QuestionResult(question).qid;

		auto error = new Exception("injected reminder failure");
		final switch (failure)
		{
		case Failure.publication:
			b.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
				const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) =>
				reject!SubmissionOutcome(error);
			break;
		case Failure.persist:
			f.sendFailure = "reminder rejected";
			b.host_.persistDeleteQuestion = (int deletedQid) {
				assert(deletedQid == qid);
				throw error;
			};
			break;
		case Failure.render:
			b.host_.readPromptFile = (string path, string project, string[string] vars) {
				assert(path == "prompts/sub_task_waiting_for_answer.md");
				throw error;
			};
			break;
		}
		b.sendPendingChildAnswerReminder(1, null);
		if (failure == Failure.render)
		{
			drainNextTicks();
			assert(f.sendCalls == 0);
			assert(results.length == 1 && results[0].isError && results[0].text.canFind(error.msg));
		}
		else
		{
			assert(collectException(drainNextTicks()) is error);
			assert(results.length == 0 && b.questions_[qid].state == QuestionState.open);
			assert(f.persistence.loadQuestions().length == 1);
		}
	}
}

@("Restart nudge handles native refusal and surfaces unexpected exceptions")
unittest
{
	enum Failure { nativeRefusal, send, publication, recovery }
	foreach (failure; [Failure.nativeRefusal, Failure.send, Failure.publication, Failure.recovery])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto error = new Exception("injected nudge failure");
		auto recoveryError = new Exception("could not publish recovery diagnostic");
		auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
			projectRepo: path => path.length ? probeProjectRepo(path) : ProjectRepoResolution("", false),
			getTask: (int tid) => tid in f.tasks,
			taskAlive: (int tid) => true,
			canWrite: (int tid, AgentSession target) => true,
			onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
			sendKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind, string body) {
				assert(tid == 1 && kind == KnownSystemMessageKind.restartNudge);
				if (failure == Failure.send)
					throw error;
				return failure == Failure.publication
					? reject!SubmissionOutcome(error) : resolve(SubmissionOutcome(error));
			},
			transitionTask: (int tid, TaskStatus from, TaskStatus to,
				TaskNotificationChange change) {
				assert(f.tasks[tid].status == from);
				f.tasks[tid].status = to;
			},
			appendAndBroadcastRecoveryDeliveryDiagnostic: (int tid, string subject, string body) {
				if (failure == Failure.recovery)
					throw recoveryError;
				f.recoveryDiagnosticTids ~= tid;
				f.recoveryDiagnosticBodies ~= body;
			},
		));
		bool finished;
		Exception rejected;
		delivery.sendSystemRestartNudge(1, null, f.tasks[1].claimTurn(TurnPurpose.mainWork), false)
			.then((SubmissionOutcome outcome) { assert(outcome.rejection is error); finished = true; },
				(Exception e) { rejected = e; }).ignoreResult();
		drainNextTicks();
		if (failure == Failure.nativeRefusal)
		{
			assert(rejected is null && finished && f.tasks[1].status == TaskStatus.waiting);
			assert(f.recoveryDiagnosticTids == [1] && f.recoveryDiagnosticBodies == [error.msg]);
		}
		else
		{
			auto expected = failure == Failure.recovery ? recoveryError : error;
			assert(rejected is expected);
			assert(!finished && f.recoveryDiagnosticTids.length == 0);
		}
	}
}

@("An in-flight question blocks reciprocal Ask only once delivered")
unittest
{
	foreach (taskCarrier; [false, true])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		if (taskCarrier)
			f.tasks[1].observeTurn();
		f.tasks[2].observeTurn();
		f.preparedSendGate = new Promise!SubmissionOutcome;
		auto b = f.makeBackend();
		b.handleAsk("2", new RecordingEnricher, "question for parent", 1, new ToolCallCancellation).ignoreResult();
		McpResult carrier;
		if (taskCarrier)
			b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation)
				.then((McpResult result) { carrier = result; }).ignoreResult();
		drainNextTicks();
		assert(b.mailbox(1).empty && !b.hasPendingChildQuestion(1));
		assert(taskCarrier ? carrier.settleDelivery !is null : f.sentTids == [1]);
		assert(b.handleHandoff("1", "continue", "successor prompt").isError == taskCarrier);

		b.handleAsk("1", new RecordingEnricher, "reciprocal question before delivery", 2, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		auto persisted = f.persistence.loadQuestions();
		assert(persisted.length == 2 && persisted[1].qid != persisted[0].qid);
		auto qid = persisted[0].askerTid == 2 ? persisted[0].qid : persisted[1].qid;
		if (taskCarrier)
			b.onToolCallDelivered("1", carrier);
		else
			f.preparedSendGate.fulfill(SubmissionOutcome());
		drainNextTicks();

		import std.conv : to;
		McpResult refused;
		b.handleAsk("1", new RecordingEnricher, "reciprocal question after delivery", 2, new ToolCallCancellation)
			.then((McpResult result) { refused = result; }).ignoreResult();
		drainNextTicks();
		assert(refused.isError && refused.text.canFind("qid=" ~ qid.to!string));
		assert(f.persistence.loadQuestions() == persisted);
	}
}

@("Answer waits for a child despite an unrelated presented question")
unittest
{
	foreach (followUp; [false, true])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		f.tasks[2].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[1].parentTid = 3;
		auto b = f.makeBackend();
		auto parentQid = presentReminderTestQuestion(b, "3", "parent follow-up");

		McpResult taskResult, childReply, answer;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation)
			.then((McpResult result) { taskResult = result; }).ignoreResult();
		b.handleAsk("2", new RecordingEnricher, "child question", 1, new ToolCallCancellation)
			.then((McpResult result) { childReply = result; }).ignoreResult();
		drainNextTicks();
		auto qid = parseMailboxIncomingEvent!QuestionResult(taskResult).qid;
		b.onToolCallDelivered("1", taskResult);
		b.handleAnswer("1", new RecordingEnricher, qid, "reply")
			.then((McpResult result) { answer = result; }).ignoreResult();
		drainNextTicks();
		assert(answer.text is null);
		assert(parseMailboxIncomingEvent!AnswerResult(childReply).qid == qid);
		b.onToolCallDelivered("2", childReply);

		if (followUp)
			b.handleAsk("2", new RecordingEnricher, "child follow-up", 1, new ToolCallCancellation)
				.ignoreResult();
		else
		{
			f.tasks[2].resultText = "child finished";
			assert(b.finalizeCompletedSubTask(2));
		}
		drainNextTicks();
		assert(!answer.isError);
		auto carrier = answer.text.jsonParse!CarrierResult;
		assert(carrier.interruption is null && carrier.note is null);
		auto outcome = carrier.result.get;
		assert(outcome.status == "complete" && outcome.qid == qid && outcome.tid == 2);
		assert(outcome.note.canFind("Your answer was delivered to task 2."));
		if (followUp)
			assert(parseMailboxIncomingEvent!QuestionResult(answer).message == "child follow-up");
		else
			assert(parseMailboxIncomingEvent!BatchResultEnvelope(answer).tasks[0].json.jsonParse!TaskResult.tid == 2);
		b.onToolCallDelivered("1", answer);
		assert(b.questions_[parentQid].state == QuestionState.open);
	}
}

@("Answer returns delivered when a presented question blocks a batch child or descendant")
unittest
{
	foreach (descendant; [false, true])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		foreach (tid; [3, 4])
		{
			f.tasks[tid] = TaskData(tid, "local", f.projectPath);
			f.tasks[tid].status = TaskStatus.active;
			f.tasks[tid].firstSubmissionAccepted = true;
		}
		f.tasks[3].parentTid = 1;
		f.tasks[4].parentTid = 2;
		auto b = f.makeBackend();
		f.createHeldBatch(b, 1, descendant ? [2] : [2, 3]);
		if (descendant)
			f.createHeldBatch(b, 2, [4]);

		auto firstQid = presentReminderTestQuestion(b, "2", "first question");
		auto blockingQid = presentReminderTestQuestion(b, descendant ? "4" : "3", "blocking question");
		assert(b.questions_[blockingQid].presented);
		McpResult answer;
		b.handleAnswer("1", new RecordingEnricher, firstQid, "reply")
			.then((McpResult result) { answer = result; }).ignoreResult();
		drainNextTicks();
		assert(!answer.isError && answer.text.jsonParse!AnswerResult.status == "delivered");
	}
}

@("Answer follows transitive open Ask dependencies when deciding whether to wait")
unittest
{
	foreach (related; [false, true])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		foreach (tid; [3, 4, 5])
		{
			f.tasks[tid] = TaskData(tid, "local", f.projectPath);
			f.tasks[tid].status = TaskStatus.active;
			f.tasks[tid].firstSubmissionAccepted = true;
			f.tasks[tid].observeTurn();
		}
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		b.host_.sessionForTask = (int tid) => null;
		b.host_.canWrite = (int tid, AgentSession target) => true;
		auto firstQid = presentReminderTestQuestion(b, "2", "unrelated question");
		auto blockingQid = presentReminderTestQuestion(b, "4", "potentially blocking question");
		auto ask = new RecordingEnricher;
		b.handleAsk("1", ask, "first link", 3, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		// Keep the dependency open without a sibling carrier deciding the Answer.
		assert(b.backgroundCarrier(1, ask) is null);
		drainNextTicks();
		b.handleAsk("3", new RecordingEnricher, "second link", related ? 4 : 5, new ToolCallCancellation)
			.ignoreResult();
		drainNextTicks();
		assert(b.describeWait(1).questions[0].target_tid == 3);
		assert(b.describeWait(3).questions[0].target_tid == (related ? 4 : 5));
		assert(b.questions_[blockingQid].presented);

		McpResult answer;
		b.handleAnswer("1", new RecordingEnricher, firstQid, "reply")
			.then((McpResult result) { answer = result; }).ignoreResult();
		drainNextTicks();
		if (related)
			assert(!answer.isError && answer.text.jsonParse!AnswerResult.status == "delivered");
		else
			assert(answer.text is null && b.carriers_[1].length == 1);
	}
}

@("Answer returns delivered while another question is in flight")
unittest
{
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[1].observeTurn();
	f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	auto b = f.makeBackend();
	b.handleAsk("2", new RecordingEnricher, "first question", 1, new ToolCallCancellation).ignoreResult();
	McpResult first;
	b.awaitEvent(1, new RecordingEnricher).then((McpResult result) { first = result; }).ignoreResult();
	drainNextTicks();
	b.onToolCallDelivered("1", first);

	b.handleAsk("3", new RecordingEnricher, "in-flight question", 1, new ToolCallCancellation).ignoreResult();
	// Let the question queue before starting Task, which already owes child 2 a reply.
	drainNextTicks();
	McpResult pending;
	b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2), LaunchedTask(3)], new ToolCallCancellation)
		.then((McpResult result) { pending = result; }).ignoreResult();
	drainNextTicks();
	assert(pending.settleDelivery !is null);
	assert(b.mailbox(1).empty && b.pendingBatchParent(2) == 1);

	McpResult answer;
	b.handleAnswer("1", new RecordingEnricher, parseMailboxIncomingEvent!QuestionResult(first).qid, "answer")
		.then((McpResult result) { answer = result; }).ignoreResult();
	drainNextTicks();
	assert(!answer.isError && answer.text.jsonParse!AnswerResult.status == "delivered");
}

@("Rebuilt questions become presented only when replay is confirmed")
unittest
{
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[2].status = TaskStatus.waiting;
	f.preparedSendGate = new Promise!SubmissionOutcome;
	auto qid = f.persistence.insertQuestion(2, 1, "restored question");
	auto b = f.makeBackend();
	b.rebuildWaits();
	assert(!b.hasPendingChildQuestion(1));
	b.pumpRestoredMailboxes();
	drainNextTicks();
	assert(f.sentTids == [1] && !b.hasPendingChildQuestion(1));
	f.preparedSendGate.fulfill(SubmissionOutcome());
	drainNextTicks();
	assert(b.presentedQuestionFor(1) == qid);
}

version (unittest) private int presentReminderTestQuestion(WorkflowToolsBackend b,
	string asker, string text)
{
	McpResult question;
	b.awaitEvent(1, new RecordingEnricher).then((McpResult result) { question = result; }).ignoreResult();
	b.handleAsk(asker, new RecordingEnricher, text, 1, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(!question.isError);
	auto qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
	assert(qid > 0);
	b.onToolCallDelivered("1", question);
	return qid;
}

@("Resolving an off-queue question schedules the answerer for idle settlement")
unittest
{
	foreach (settled; [QuestionState.answered, QuestionState.failed, QuestionState.cancelled])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		auto b = f.makeBackend();
		f.tasks[1].observeTurn();
		auto qid = presentReminderTestQuestion(b, "2", "question to settle");
		drainNextTicks();
		assert(b.presentedQuestionFor(1, 2) == qid);
		assert(b.describeWait(1).queued_events == 0);

		int answererSettlements;
		b.host_.resettleIdle = (int tid) {
			if (tid == 1)
			{
				assert(b.presentedQuestionFor(1, 2) == 0);
				++answererSettlements;
			}
		};
		switch (settled)
		{
		case QuestionState.answered:
			b.handleAnswer("1", new RecordingEnricher, qid, "answer").ignoreResult();
			break;
		case QuestionState.failed:
			b.failSessionQuestionsOnExit(1, false);
			break;
		case QuestionState.cancelled:
			b.onTaskTerminal(2);
			break;
		default:
			assert(0);
		}
		assert(b.presentedQuestionFor(1, 2) == 0);
		assert(answererSettlements == 0);
		drainNextTicks();
		assert(answererSettlements == 1,
			format!"Expected exactly one answerer settlement after question became %s"(settled));
	}
}

@("A later question gets its own reminder while the first remains open")
unittest
{
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[3] = TaskData(3, "local", f.tasks[1].projectPath);
	f.tasks[3].taskType = "child";
	f.tasks[3].parentTid = 1;
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	auto b = f.makeBackend();
	string[] reminders;
	b.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
		const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
		assert(tid == 1 && content.length == 1);
		reminders ~= content[0].text;
		if (commit !is null) commit(&f.tasks[tid]);
		f.tasks[tid].acceptTurn(claim);
		return resolve(SubmissionOutcome());
	};

	auto first = presentReminderTestQuestion(b, "2", "first question");
	auto claimedFirst = b.sendPendingChildAnswerReminder(1, null);
	drainNextTicks();
	assert(claimedFirst && reminders.length == 1 && reminders[0].canFind("first question"));

	auto later = presentReminderTestQuestion(b, "3", "later question");
	assert(later != first);
	auto claimedLater = b.sendPendingChildAnswerReminder(1, null);
	drainNextTicks();
	assert(claimedLater && reminders.length == 2 && reminders[1].canFind("later question"));
	assert(b.presentedQuestionFor(1, 2) == first);
}

@("Restart replay presents an open question without rearming its reminder")
unittest
{
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	auto beforeRestart = f.makeBackend();
	auto qid = presentReminderTestQuestion(beforeRestart, "2", "question before restart");
	auto claimed = beforeRestart.sendPendingChildAnswerReminder(1, null);
	drainNextTicks();
	assert(claimed && f.sendCalls == 1);

	f.tasks[1].detachTurn();
	auto b = f.makeBackend();
	b.rebuildWaits();
	b.pumpRestoredMailboxes();
	drainNextTicks();
	assert(f.acceptedPreparedTids == [1] && b.presentedQuestionFor(1) == qid);
	auto sendsAfterReplay = f.sendCalls;
	auto claimedAgain = b.sendPendingChildAnswerReminder(1, null);
	drainNextTicks();
	assert(!claimedAgain && f.sendCalls == sendsAfterReplay);
}

@("An accepted SwitchMode commits its reminder before the result barrier releases")
unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;
	import cydo.agent.session_output : releaseTestTurnResult;
	import cydo.protocol : TranslatedEvent;
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	f.tasks[3].parentTid = 1;
	auto b = f.makeBackend();
	f.createHeldBatch(b, 1, [3]);
	void delegate(int) replyThenExit;
	auto session = makeCodexSubmissionSessionForTest(1, replyThenExit);
	b.host_.sessionForTask = (int tid) => tid == 1 ? session : null;
	b.host_.canWrite = (int tid, AgentSession target) => tid == 1 && target is session;
	b.host_.wakeSession = (int tid, TaskWakeWrite write) =>
		resolve().then(() => write(b.host_.sessionForTask(tid)));
	auto qid = presentReminderTestQuestion(b, "2", "question before mode switch");
	auto readPrompt = b.host_.readPromptFile;
	b.host_.readPromptFile = (string path, string project, string[string] vars) {
		if (path == "prompts/aborted_tool_call_accepted.md")
			return "accepted mode switch correction";
		return readPrompt(path, project, vars);
	};
	b.host_.correctAbortedToolCall = (int tid, AgentSession target, string correction) => resolve();
	string[] prompts;
	auto receipt = new Promise!SubmissionOutcome;
	b.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
		const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
		assert(tid == 1 && target is session && content.length == 1);
		prompts ~= content[0].text;
		if (commit !is null)
			return receipt.then((SubmissionOutcome outcome) =>
				receiveForTest(&f.tasks[tid], claim, outcome, b.host_.sessionForTask(tid) is target, commit));
		f.tasks[tid].acceptTurn(claim);
		return resolve(SubmissionOutcome());
	};

	auto accepted = b.handleSwitchMode("1", "keep");
	assert(!accepted.isError);
	b.spawnContinuation(1);
	drainNextTicks();
	assert(prompts.length == 1);
	releaseTestTurnResult((TranslatedEvent) {
		assert(prompts.length == 2 && prompts[1].canFind("question before mode switch"));
		assert(!b.sendPendingChildAnswerReminder(1, session));
	}, TranslatedEvent.init, () { receipt.fulfill(SubmissionOutcome()); });
	drainNextTicks();
	assert(prompts.length == 2 && prompts[0].canFind("Continue from where you left off."));
	assert(prompts[1].canFind("question before mode switch"));
	assert(b.presentedQuestionFor(1) == qid);

	auto claimedAtIdle = b.sendPendingChildAnswerReminder(1, session);
	drainNextTicks();
	assert(!claimedAtIdle && prompts.length == 2);
	assert(f.tasks[1].taskType == "child");
	f.tasks[1].closeTurnForTest();
	f.tasks[3].resultText = "result for switched mode";
	assert(b.finalizeCompletedSubTask(3));
	drainNextTicks();
	assert(f.sentTids == [1] && f.sentBodies[0].canFind("result for switched mode"));
	assert(f.tasks[1].turns.turnPurpose == TurnPurpose.mainWork);
}

version (unittest) private WorkflowToolsBackend restoreContinuationBatch(
	BatchInvariantFixture f, PendingContinuation continuation)
{
	f.tasks[1].status = TaskStatus.waiting;
	f.tasks[2].taskType = "parent";
	auto pending = new PendingContinuation;
	*pending = continuation;
	f.tasks[2].pendingContinuation = pending;
	f.persistence.addTaskDep(1, 2, 2, 0);
	auto b = f.makeBackend();
	b.rebuildWaits();
	return b;
}

version (unittest) private void assertContinuationFailureDelivered(
	BatchInvariantFixture f, string error)
{
	import cydo.workflow.tasks.subtask_delivery : parseRecoveredBatchResults;

	assert(f.tasks[2].status == TaskStatus.failed);
	drainNextTicks();
	assert(f.sentTids == [1] && f.sentBodies.length == 1);
	auto results = parseRecoveredBatchResults(f.sentBodies[0]);
	assert(results.length == 1);
	assert(results[0].tid == 2 && results[0].status == "error");
	assert(results[0].error.canFind(error), results[0].error);
	assert(f.persistence.loadTaskDeps().length == 0);
}

@("SwitchMode prepares prompts, memory and history correction before changing type")
unittest
{
	import cydo.domain.task_types.definition : promptTemplateSource;
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("wb");
	auto root = scratch.path;
	mkdirRecurse(buildPath(root, ".cydo"));
	mkdirRecurse(buildPath(root, "prompts"));
	write(buildPath(root, ".cydo", "memory"), "blocks the memory directory");
	write(buildPath(root, "prompts", "continuation.md"), "Continue: {{result_text}}");
	write(buildPath(root, "prompts", "aborted_tool_call_accepted.md"),
		`{{ read_file("relative.md") }}`);

	enum Failure { prompt, memory, correction, agent }
	foreach (failure; [Failure.prompt, Failure.memory, Failure.correction, Failure.agent])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		f.tasks[2].projectPath = root;
		auto b = restoreContinuationBatch(f, PendingContinuation(
			PendingContinuation.Kind.switchMode, "keep", null, "SwitchMode accepted"));
		f.taskTypes[0].continuations["keep"].prompt_template = failure == Failure.prompt
			? "prompts/missing.md" : "prompts/continuation.md";
		f.taskTypes[1].memory = failure == Failure.memory;
		b.host_.promptSearchPath = (string project) => [root];
		auto readPrompt = b.host_.readPromptFile;
		b.host_.readPromptFile = (string path, string project, string[string] vars) {
			if (path == "prompts/aborted_tool_call_accepted.md")
				return substituteVars(promptTemplateSource([root], path), vars);
			return readPrompt(path, project, vars);
		};
		if (failure == Failure.agent)
			b.host_.resolveTaskAgentChoice = (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) {
				assert(type.name == "child" && workspace == "local" && agent == "fake");
				throw new Exception("successor refused current agent");
			};
		int typeWrites;
		b.host_.persistTaskType = (int tid, string type) { typeWrites++; };
		b.spawnContinuation(2);

		assert(typeWrites == 0 && f.reloadTid == -1);
		assert(f.tasks[2].taskType == "parent");
		final switch (failure)
		{
		case Failure.prompt: assertContinuationFailureDelivered(f, "prompts/missing.md"); break;
		case Failure.memory: assertContinuationFailureDelivered(f, ".cydo/memory"); break;
		case Failure.correction: assertContinuationFailureDelivered(f, "relative.md"); break;
		case Failure.agent: assertContinuationFailureDelivered(f, "successor refused current agent"); break;
		}
		assert(f.sendCalls == 1);
	}
}

@("SwitchMode native rejection fails the task after changing type")
unittest
{
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	auto b = restoreContinuationBatch(f, PendingContinuation(
		PendingContinuation.Kind.switchMode, "keep"));
	f.sendFailure = "native SwitchMode refusal";
	b.spawnContinuation(2);
	drainNextTicks();
	assert(f.tasks[2].taskType == "child" && f.reloadTid == 2);
	assertContinuationFailureDelivered(f, f.sendFailure);
}

@("Handoff prepares the successor before replacing the source slot")
unittest
{
	import ae.net.asockets : onNextTick, socketManager;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.domain.tasks.model : ArchiveState, ProcessState, TaskProcessQueue;
	import cydo.foundation.client : Client;
	import cydo.workflow.workspace.archive_manager :
		ArchiveExecutionPlan, ArchiveManager, ArchiveManagerHost, ArchiveTaskSnapshot, archiveTaskSnapshot;
	import cydo.workflow.workspace.worktree_allocator : WorktreeAllocator, WorktreeAllocatorHost;
	import std.conv : to;
	import std.traits : EnumMembers;
	import std.exception : collectException;
	import std.file : exists, mkdirRecurse, write;
	import std.path : buildPath;

	auto scratch = TestDir("wb");
	auto root = scratch.path;
	auto gitEnv = testGitEnvironment();

	enum Case { success, queuedBefore, systemPrompt, worktree, bindingFailure, ownership, resumed, wakePending, stopped, paused, shutdown,
		archived, restoredEdge, discardFailure }
	foreach (scenario; [EnumMembers!Case])
	{
		const succeeds = scenario == Case.success || scenario == Case.queuedBefore;
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto repo = buildPath(batchScratch.path, "repo");
		mkdirRecurse(repo);
		initTestRepo(gitEnv, repo);
		checkedTestGit(["-C", repo, "commit", "--allow-empty", "-qm", "init"]);
		f.tasks[2].projectPath = repo;
		auto b = restoreContinuationBatch(f, PendingContinuation(
			PendingContinuation.Kind.handoff, "continue", "successor prompt"));
		int replacements;
		b.host_.persistReplaceTaskDepChild = (ulong batchId, int source, int successor) {
			replacements++;
			f.persistence.replaceTaskDepChild(batchId, source, successor);
		};
		size_t published;
		auto parentRow = f.persistence.createTask();
		auto sourceRow = f.persistence.createTask();
		assert(parentRow == 1 && sourceRow == 2);
		b.host_.reserveTask = (string workspace, string project, string agent) =>
			f.persistence.createTask(workspace, project, agent);
		b.host_.discardReservedTask = (int tid) {
			assert(tid == 3);
			auto deleted = f.persistence.deleteTask(tid);
			assert(!deleted.isNull);
		};
		enum discardError = "injected reserved task delete failure";
		if (scenario == Case.discardFailure)
			f.persistence.db.db.exec("CREATE TEMP TRIGGER fail_reservation_delete BEFORE DELETE ON tasks "
				~ "WHEN OLD.tid = 3 BEGIN SELECT RAISE(ABORT, '" ~ discardError ~ "'); END;");
		const rollbackExpected = scenario == Case.resumed || scenario == Case.wakePending || scenario == Case.stopped
			|| scenario == Case.paused || scenario == Case.shutdown || scenario == Case.restoredEdge;
		const originalEdge = f.taskTypes[0].continuations["continue"];
		auto turns = new TreeTurns;
		PreparedWorktree delegate() prepareJob;
		Promise!PreparedWorktree preparation;
		Exception delegate() rollbackJob;
		Promise!Exception rollback;
		string[] archiveErrors;
		ArchiveManager archive;
		auto probe = new Promise!ProcessState;
		auto recoveryProbe = new Promise!ProcessState;
		bool probingSuccessor, probingRecovery, resumedOrigin;
		McpResult[] askResults;
		int deferredQid;
		auto ownerError = new Exception("Handoff worktree ownership write failed");
		enum bindingError = "Handoff pool binding failed";
		if (scenario == Case.bindingFailure)
			b.host_.bindTaskAgent = (int tid) {
				assert(tid == 3 && f.tasks[3].worktreeTid == 3 && published == 0);
				throw new Exception(bindingError);
			};
		if (scenario == Case.systemPrompt)
			b.host_.taskSystemPromptForMessage = (const TaskData* task, const(TaskTypeDef)* type, Nullable!string) {
				assert(task.tid == 3);
				throw new Exception("successor system prompt unavailable");
			};
		else
		{
			auto taskRoot = buildPath(root, scenario.to!string);
			if (scenario == Case.worktree)
			{
				auto destination = buildPath(taskRoot, "3", "worktree");
				mkdirRecurse(destination);
				write(buildPath(destination, "collision"), "keep");
			}
			f.taskTypes[0].continuations["continue"].worktree = WorktreeMode.fork;
			auto allocator = new WorktreeAllocator(WorktreeAllocatorHost(
				getTask: b.host_.getTask,
				findRootTid: (int tid) => 1,
				shuttingDown: b.host_.shuttingDown,
				taskDirFor: (int tid, string workspace, string projectPath) => buildPath(taskRoot, tid.to!string),
				persistWorktreeTid: (int tid, int ownerTid) {
					assert(tid == 3 && (ownerTid == 3 || (scenario == Case.bindingFailure && ownerTid == 0)));
					if (scenario == Case.ownership)
						throw ownerError;
					f.persistence.setWorktreeTid(tid, ownerTid);
				},
			), turns, (PreparedWorktree delegate() job) {
				prepareJob = job;
				preparation = new Promise!PreparedWorktree;
				return preparation;
			}, null, (Exception delegate() job) {
				rollbackJob = job;
				rollback = new Promise!Exception;
				return rollback;
			});
			b.host_.prepareAttempt = &allocator.prepareAttempt;
			b.host_.reservePreparation = &allocator.reserve;
			b.host_.preparationReserved = &allocator.reserved;
			b.host_.assignWorktree = &allocator.assign;
			b.host_.broadcastTaskCreated = (TaskCreatedMessage message) {
				const expected = scenario == Case.worktree || scenario == Case.bindingFailure
					? TaskStatus.failed : TaskStatus.pending;
				assert(message.tid == 3 && f.tasks[3].status == expected);
				if (scenario == Case.bindingFailure)
				{
					assert(f.tasks[3].worktreeTid == 0);
					assert(f.persistence.loadTasks().any!(row => row.tid == 3 && row.worktreeTid == 0));
				}
				if (succeeds)
					assert(f.tasks[3].worktreeTid == 3 && exists(buildPath(taskRoot, "3", "worktree")));
				++published;
			};
		}

		Exception surfaced;
		if (scenario == Case.ownership || scenario == Case.discardFailure)
			b.host_.onNextTick = (void delegate() callback) {
				onNextTick(socketManager, {
					if (auto failure = collectException(callback()))
					{
						assert(surfaced is null);
						surfaced = failure;
					}
				});
			};

		if (succeeds)
		{
			turns.acquire(1);
			archive = new ArchiveManager(ArchiveManagerHost(
				tryGetTask: (int tid, out ArchiveTaskSnapshot snapshot) {
					auto task = tid in f.tasks;
					if (task is null)
						return false;
					snapshot = archiveTaskSnapshot(*task, b.host_.preparationReserved(tid));
					return true;
				},
				snapshotTasks: () {
					ArchiveTaskSnapshot[int] snapshots;
					foreach (tid, ref task; f.tasks)
						snapshots[tid] = archiveTaskSnapshot(task, b.host_.preparationReserved(tid));
					return snapshots;
				},
				tryTaskDir: (int tid, string workspace, string projectPath) => "",
				updateTaskState: (int tid, bool archived, bool archiving) {
					f.tasks[tid].archived = archived;
					f.tasks[tid].archiving = archiving;
					return true;
				},

				sendAsyncError: (Client ws, int tid, string message) { archiveErrors ~= message; },
				markArchiveQueued: (int tid, bool goal) { f.tasks[tid].archiving = true; },
				pendingBatchParent: &b.pendingBatchParent,
			), turns, delegate Promise!ArchiveState(ArchiveExecutionPlan plan) {
				assert(false, "Queued archive should be refused while a handoff is reserved");
			});
			archive.handleSetArchived(null, 2, true);
			assert(f.tasks[2].archiving && archiveErrors.length == 0);

			auto lifecycle = new TaskLifecycle(
				getTask: b.host_.getTask,
				persistStatus: &f.persistence.setLifecycleStatus,
				persistNeedsAttention: &f.persistence.setNeedsAttention,

				onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
			);
			b.host_.transitionTaskFrom = &lifecycle.transitionTask;
			auto register = b.host_.registerReservedTask;
			b.host_.registerReservedTask = (int tid, string workspace, string project, string agent) {
				register(tid, workspace, project, agent);
				f.tasks[tid].installProcessQueue(new TaskProcessQueue((ProcessState state) {
					assert(state == ProcessState.Alive);
					probingSuccessor = true;
					return probe;
				}));
			};
			auto wake = b.host_.wakeSession;
			b.host_.wakeSession = (int tid, TaskWakeWrite write) {
				if (tid != 3)
					return wake(tid, write);
				return f.tasks[tid].processQueue.requestAlive(() => wake(tid, write));
			};
		}
		if (scenario == Case.queuedBefore)
		{
			auto closingTurn = f.tasks[2].claimTurn(TurnPurpose.mainWork);
			b.handleAsk("1", new RecordingEnricher, "a question behind the closing session", 2, new ToolCallCancellation)
				.then((McpResult result) { askResults ~= result; }).ignoreResult();
			drainNextTicks();
			assert(b.mailbox(2).events.length == 1 && f.wakeCalls == 0 && askResults.length == 0);
			f.tasks[2].releaseTurn(closingTurn);
		}
		if (scenario == Case.wakePending)
			f.tasks[2].installProcessQueue(new TaskProcessQueue((ProcessState state) {
				assert(state == ProcessState.Alive);
				probingRecovery = true;
				return recoveryProbe;
			}));
		if (scenario == Case.archived)
			f.tasks[1].archived = true;
		b.spawnContinuation(2);
		if (succeeds)
			turns.release(1);
		if (scenario == Case.archived)
		{
			drainNextTicks();
			assert(prepareJob is null && published == 0);
			assert(!f.persistence.loadTasks().any!(row => row.tid == 3));
			assertContinuationFailureDelivered(f, "Task is archived");
			continue;
		}
		if (scenario != Case.systemPrompt)
		{
			drainNextTicks();
			assert(prepareJob !is null && turns.held(1));
			assert(3 !in f.tasks && f.sendCalls == 0 && published == 0);

			if (succeeds)
			{

				assert(archiveErrors.length == 1 && archiveErrors[0].canFind("task 2 is still running"));
				auto wakes = f.wakeCalls;
				auto incarnation = f.tasks[2].sessionIncarnation;
				if (scenario != Case.queuedBefore)
					b.handleAsk("1", new RecordingEnricher, "a question during handoff", 2, new ToolCallCancellation)
						.then((McpResult result) { askResults ~= result; }).ignoreResult();
				drainNextTicks();
				assert(b.mailbox(2).events.length == 1 && f.wakeCalls == wakes
					&& f.tasks[2].sessionIncarnation == incarnation && askResults.length == 0);
				deferredQid = b.mailbox(2).events[0].qid;
				f.taskTypes[0].continuations["continue"].prompt_template = "refreshed.md";
				write(buildPath(root, "refreshed.md"), "refreshed handoff template");
				b.host_.promptSearchPath = (string project) => [root];
				auto send = b.host_.sendTaskMessage;
				b.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim,
					const(ContentBlock)[] content, const(ContentBlock)[] broadcastContent,
					const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
					if (tid == 3)
						assert(content.length == 1 && content[0].text.canFind("refreshed handoff template"));
					return send(tid, target, claim, content, broadcastContent, meta, nonce, commit);
				};
			}
			else if (scenario == Case.restoredEdge || scenario == Case.discardFailure)
				f.taskTypes[0].continuations.remove("continue");
			else if (scenario == Case.resumed)
				++f.tasks[2].sessionIncarnation;
			else if (scenario == Case.wakePending)
			{
				auto origin = 2 in f.tasks;
				const incarnation = origin.sessionIncarnation;
				// Recovery uses a regular wake, with no user-reopen generation.
				origin.processQueue.requestAlive({
					resumedOrigin = true;
					return resolve();
				}).ignoreResult();
				drainNextTicks();
				assert(probingRecovery && origin.processQueue.alivePending && !resumedOrigin);
				assert(!origin.currentUserWakePending && origin.sessionIncarnation == incarnation);
			}
			else if (scenario == Case.stopped)
			{
				f.tasks[2].fenceTree();
				f.tasks[2].status = TaskStatus.failed;
			}
			else if (scenario == Case.paused)
				f.tasks[2].paused = true;
			else if (scenario == Case.shutdown)
				f.shuttingDown = true;

			preparation.fulfill(prepareJob());
			socketManager.loop();
		}
		if (scenario == Case.bindingFailure)
		{
			assert(published == 1 && rollbackJob !is null && turns.held(1));
			assert(f.tasks[3].status == TaskStatus.failed && f.tasks[3].worktreeTid == 0);
			assertContinuationFailureDelivered(f, bindingError);
			rollback.fulfill(rollbackJob());
			drainNextTicks();
			assert(!turns.held(1) && !exists(buildPath(root, scenario.to!string, "3", "worktree")));
			assert(checkedTestGit(["-C", repo, "branch", "--list", "cydo/3"]).length == 0);
			continue;
		}
		if (rollbackExpected)
		{
			assert(rollbackJob !is null && turns.held(1));
			assert(!f.persistence.loadTasks().any!(row => row.tid == 3));
			if (scenario == Case.restoredEdge)
			{
				assertContinuationFailureDelivered(f, "The originating continuation changed while preparing its worktree");
				f.taskTypes[0].continuations["continue"] = originalEdge;
				f.taskTypes[0].continuations["continue"].worktree = WorktreeMode.fork;
			}
			else
			{
				assert(f.tasks[2].status == (scenario == Case.stopped ? TaskStatus.failed : TaskStatus.active));
				assert(f.tasks[2].paused == (scenario == Case.paused));
				assert(f.tasks[2].pendingContinuation is null && !b.hasOutstandingWork(2));
				assert(b.hasBatchChild(2) && f.sendCalls == 0 && f.diagnosticBodies.length == 0);
			}
			if (scenario == Case.wakePending)
			{
				assert(!resumedOrigin && published == 0 && f.tasks[2].status == TaskStatus.active);
				recoveryProbe.fulfill(ProcessState.Alive);
				drainNextTicks();
				assert(resumedOrigin && published == 0 && 3 !in f.tasks);
			}
			rollback.fulfill(rollbackJob());
			drainNextTicks();
			assert(!turns.held(1) && !exists(buildPath(root, scenario.to!string, "3", "worktree")));
			assert(3 !in f.tasks && published == 0);
			continue;
		}
		if (scenario == Case.discardFailure)
		{
			assert(surfaced !is null && surfaced.msg.canFind(discardError));
			assert(rollbackJob is null && !turns.held(1));
			assert(f.persistence.loadTasks().any!(row => row.tid == 3));
			assert(f.tasks[2].status == TaskStatus.active && b.hasBatchChild(2));
			continue;
		}

		if (scenario == Case.ownership)
		{
			assert(surfaced is ownerError);
			assert(f.tasks[2].status == TaskStatus.active && b.hasBatchChild(2));
			assert(f.tasks[3].status == TaskStatus.pending && f.sendCalls == 0);
		}
		else
		{
			if (succeeds)
			{
				assert(published == 1 && f.tasks[2].status == TaskStatus.completed);
				assert(!f.tasks[2].archived && !f.tasks[2].archiving && archiveErrors.length == 1);
				assert(probingSuccessor && !b.host_.preparationReserved(2) && !turns.held(1));
				assert(f.tasks[3].processQueue.alivePending && f.tasks[3].status == TaskStatus.pending);
				archive.handleSetArchived(null, 3, true);
				drainNextTicks();
				assert(!f.tasks[3].archived && !f.tasks[3].archiving && archiveErrors.length == 2);
				assert(archiveErrors[1].canFind("task 3 is still running"));
				assert(exists(buildPath(root, scenario.to!string, "3", "worktree")));
				probe.fulfill(ProcessState.Alive);
				drainNextTicks();
				assert(f.tasks[3].worktreeTid == 3 && replacements == 1 && b.hasBatchChild(3));
				assert(b.mailbox(2).empty);
				if (scenario == Case.queuedBefore)
				{
					assert(askResults.length == 1 && askResults[0].isError);
					assert(askResults[0].text.canFind("Session ended while waiting for Ask response")
						|| askResults[0].structuredContent.json.canFind("Session ended while waiting for Ask response"));
					assert(b.presentedQuestionFor(2, 1) == 0 && f.sentTids.length == 0);
					continue;
				}
				assert(b.presentedQuestionFor(2, 1) == deferredQid);
				assert(f.sentTids == [2] && f.sentBodies[0].canFind("a question during handoff"));
				assert(askResults.length == 0 && f.tasks[2].status == TaskStatus.completed);
				b.handleAnswer("2", new RecordingEnricher, deferredQid, "answer after handoff").ignoreResult();
				drainNextTicks();
				assert(askResults.length == 1 && !askResults[0].isError);
				assert(askResults[0].structuredContent.json.canFind("answer after handoff"));
				continue;
			}
			assert(f.tasks[3].status == TaskStatus.failed);
			advanceSubtaskResultToDelivery();
		}
		assert(replacements == 0 && !b.hasBatchChild(3));
		if (scenario == Case.ownership)
		{
			auto deps = f.persistence.loadTaskDeps();
			assert(deps.length == 1 && deps[0].parentTid == 1 && deps[0].batchId == 2
				&& deps[0].childTids == [2] && deps[0].results[0].length == 0);
		}
		else
		{
			auto message = scenario == Case.systemPrompt
				? "successor system prompt unavailable" : "already exists";
			assert(f.tasks[3].failureText.canFind(message));
			assertContinuationFailureDelivered(f, message);
		}
	}
}

@("Unresolvable continuations settle the source slot with the error")
unittest
{
	import cydo.agent.resolver : resolveTaskAgentPolicy;
	import cydo.runtime.config : AgentConfig, CydoConfig;
	import cydo.workflow.tasks.subtask_delivery : parseRecoveredBatchResults;

	CydoConfig config;
	config.agents["fake"] = AgentConfig.init;
	config.agents["excluded"] = AgentConfig.init;
	auto missing = ["missing-source-type", "missing-continuation",
		"missing-successor-type", "", "unknown", "undefined_agent_variable", "excluded"];
	foreach (i, error; missing)
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto b = restoreContinuationBatch(f, PendingContinuation(
			PendingContinuation.Kind.handoff, "continue", "successor prompt"));
		b.host_.resolveTaskAgent = (DjinjaTemplate requested, string parent, string workspace) =>
			resolveAgent(requested, parent, workspace);
		b.host_.resolveTaskAgentChoice = (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) {
			return resolveTaskAgentPolicy(config, type, workspace).typeAgent(agent, check);
		};
		f.taskTypes[1].allowed_agents = typeof(f.taskTypes[1].allowed_agents)(["fake"], true);
		switch (i)
		{
		case 0: f.tasks[2].taskType = error; break;
		case 1:
			f.tasks[2].pendingContinuation = new PendingContinuation(
				PendingContinuation.Kind.handoff, error, "successor prompt");
			break;
		case 2: f.taskTypes[0].continuations["continue"].task_type = error; break;
		case 5:
			f.taskTypes[1].agent = "{{ undefined_agent_variable }}";
			error = "task type 'child' in workspace 'local': agent expression '{{ undefined_agent_variable }}' failed:";
			break;
		default:
			f.taskTypes[1].agent = format("{{ '%s' }}", error);
			error = format("cannot use agent '%s' in workspace 'local'; allowed agents: [fake]", error);
			break;
		}
		b.spawnContinuation(2);
		assertContinuationFailureDelivered(f, error);
		if (i == 5)
			assert(parseRecoveredBatchResults(f.sentBodies[0])[0].error.canFind("allowed agents: [fake]"));
		assert(f.nextTid == 3 && f.sendCalls == 1);
	}
}

version (unittest) private enum RecordedFollowUp { success, failure, running }

version (unittest) private void assertRecordedFollowUp(RecordedFollowUp followUp, bool restart, bool replaceSibling = false)
{
	import cydo.domain.tasks.model : parseTaskStatus;
	import cydo.domain.tasks.yield_gate : diskCleanupGate, outputsGate, worktreeBranchGate;
	import cydo.workflow.sessions.task_runner : TaskSessionRunnerHost, finishFollowUpSession;
	import cydo.workflow.sessions.yield_gates : YieldProbeInput, YieldGitProbes;

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	foreach (tid; 1 .. (replaceSibling ? 6 : 5))
		assert(f.persistence.createTask("local", f.tasks[1].projectPath) == tid);
	foreach (tid; 3 .. (replaceSibling ? 6 : 5))
	{
		f.tasks[tid] = TaskData(tid, "local", f.tasks[1].projectPath);
		f.tasks[tid].status = TaskStatus.active;
		f.tasks[tid].firstSubmissionAccepted = true;
	}
	f.tasks[3].parentTid = 1;
	f.tasks[2].relationType = "subtask";
	f.tasks[2].resultText = "original success";

	auto b = f.makeBackend();
	b.host_.persistResultText = &f.persistence.setResultText;
	McpResult[] batches, answers;
	void collectBatch(McpResult result) { batches ~= result; }
	b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2), LaunchedTask(3)], new ToolCallCancellation)
		.then(&collectBatch).ignoreResult();
	assert(b.finalizeCompletedSubTask(2));
	drainNextTicks();
	assert(batches.length == 0);
	auto original = f.persistence.loadTaskDeps()[0].results[0];
	assert(original.length != 0);
	if (replaceSibling)
	{
		f.tasks[5].parentTid = 1;
		BatchHandle owner;
		size_t slot;
		assert(b.batchRegistry_.findOwnerOfChild(3, owner, slot));
		f.persistence.replaceTaskDepChild(owner.batchId, 3, 5);
		auto row = f.persistence.loadTaskDeps()[0];
		assert(row.childTids == [2, 5] && row.results == [original, ""]);
	}

	b.handleAsk("4", new RecordingEnricher, "follow up", 2, new ToolCallCancellation)
		.then((McpResult result) { answers ~= result; }).ignoreResult();
	drainNextTicks();
	auto qid = b.presentedQuestionFor(2, 4);
	assert(qid > 0 && f.tasks[2].turns.turnOpen);
	f.tasks[2].status = TaskStatus.active;
	f.persistence.setStatus(2, "active");
	if (followUp != RecordedFollowUp.running)
	{
		bool failed = followUp == RecordedFollowUp.failure;
		if (!failed)
		{
			b.handleAnswer("2", new RecordingEnricher, qid, "follow-up answer").ignoreResult();
			drainNextTicks();
		}
		int gateChecks;
		auto gitEnv = testGitEnvironment();
		finishFollowUpSession(gitEnv, 2 in f.tasks, TaskSessionRunnerHost(
			getTask: (int tid) => tid in f.tasks,
			hasLiveBatchOwner: &b.hasLiveBatchOwner,
			hasPendingChildQuestion: &b.hasPendingChildQuestion,
			failPresentedChildQuestions: &b.failPresentedChildQuestions,
			sendPendingChildAnswerReminder: &b.sendPendingChildAnswerReminder,
			runYieldProbe: (YieldProbeInput input, YieldGitProbes delegate() job) {
				gateChecks++;
				return resolve(YieldGitProbes(missingOutputs: "missing report"));
			},
			recordChildTerminal: &b.recordChildTerminal,
			persistFailureText: &f.persistence.setFailureText,
			persistResultText: &f.persistence.setResultText,
			transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange n) {
				b.host_.transitionTaskFrom(tid, from, to, n);
				f.persistence.setStatus(tid, to == TaskStatus.completed ? "completed" : "failed");
				b.onTaskTerminal(tid);
			},
		), failed, false, "follow-up text");
		drainNextTicks();
		assert(answers.length == 1 && answers[0].isError == failed);
		if (failed)
			assert(mailboxIncomingEvent(answers[0])["error"].str == format!"Question %d: first detail\nπ second detail"(qid));
		else
			assert(parseMailboxIncomingEvent!AnswerResult(answers[0]).message == "follow-up answer");
		b.onToolCallDelivered("4", answers[0]);
		assert(gateChecks == 0 && f.tasks[2].naggedYieldGates.ids.length == 0);
		assert(f.tasks[2].status == TaskStatus.completed);
		enum expectedReport = "original success";
		assert(f.tasks[2].resultText == expectedReport);
		assert(f.persistence.loadTasks()[1].resultText == expectedReport);
	}

	assert(batches.length == 0);
	if (restart)
	{
		auto row = f.persistence.loadTasks()[1];
		assert(row.tid == 2);
		f.tasks[2].resultText = row.resultText;
		if (row.yielded)
			f.tasks[2].yieldTurn();
		f.tasks[2].status = row.status.parseTaskStatus;
		b = f.makeBackend();
		b.rebuildWaits();
		b.awaitEvent(1, new RecordingEnricher).then(&collectBatch).ignoreResult();
	}
	auto siblingTid = replaceSibling ? 5 : 3;
	f.tasks[siblingTid].resultText = "sibling success";
	assert(b.finalizeCompletedSubTask(siblingTid));
	drainNextTicks();
	assert(batches.length == 1 && !batches[0].isError);
	auto tasks = parseMailboxIncomingEvent!BatchResultEnvelope(batches[0]).tasks;
	assert(tasks.length == 2);
	assert(tasks[0].json == original);
	auto child = tasks[0].json.jsonParse!TaskResult;
	auto sibling = tasks[1].json.jsonParse!TaskResult;
	assert(child.tid == 2 && child.summary == "original success" && child.status == "success");
	assert(sibling.tid == siblingTid && sibling.summary == "sibling success");
	b.onToolCallDelivered("1", batches[0]);
	assert(batches.length == 1);
}

@("successful follow-up leaves the original result in an undelivered batch")
unittest { assertRecordedFollowUp(RecordedFollowUp.success, false); }

@("failed follow-up leaves the original result in an undelivered batch")
unittest { assertRecordedFollowUp(RecordedFollowUp.failure, false); }

@("restart preserves the batch result after a successful follow-up")
unittest { assertRecordedFollowUp(RecordedFollowUp.success, true); }

@("restart preserves the batch result after a failed follow-up")
unittest { assertRecordedFollowUp(RecordedFollowUp.failure, true); }

@("restart can deliver a recorded batch slot while its child is active")
unittest { assertRecordedFollowUp(RecordedFollowUp.running, true); }

@("restart preserves a held result when its unrecorded sibling is replaced")
unittest { assertRecordedFollowUp(RecordedFollowUp.failure, true, true); }

unittest // A keep-context switch persists carried overrides and explains any resets.
{
	import cydo.agent.resolver : resolveTaskAgentPolicy;
	import cydo.foundation.system.known_messages : KnownSystemMessageMatch, tryKnownSystemMessageMatch;
	import cydo.protocol : ItemStartedEvent;
	import cydo.workflow.system_message_normalizer : SystemMessageNormalizer, SystemMessageNormalizerHost;
	import std.algorithm : canFind, startsWith;
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("wb");
	auto root = scratch.path;
	write(buildPath(root, "prompt.md"), "Destination default");
	write(buildPath(root, "continuation.md"), "Continue working on task {{ tid }}.");
	import cydo.workflow.sessions.task_runner : GitMetadataLaunchFixture, withGitMetadataLaunchFixture,
		gitMetadataTaskCatalog, gitMetadataTestRunner, LinkedWorktreeSandboxTestAgent;
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentConfig, AgentDriver, AgentPoolConfig, CydoConfig, PoolSpec, SandboxConfig;

	enum tid = 1;
	enum mode = "keep";
	enum nativeReset = "allow_native_subagents (the new type has creatable tasks)";
	enum promptReset = "system_prompt_template (no default system_prompt_template in child to extend)";

	foreach (scenario; ["drops", "no drops", "self edge", "started with gate off", "mixed pool member"])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		const dropOverrides = scenario == "drops";
		const selfEdge = scenario == "self edge";
		f.taskTypes[0].continuations[mode].prompt_template = "continuation.md";
		if (selfEdge)
			f.taskTypes[0].continuations[mode].task_type = "parent";
		f.tasks[tid].entryPoint = "start";
		f.taskTypes[1].creatable_tasks = f.taskTypes[0].creatable_tasks;
		assert(f.persistence.createTask() == tid);
		f.persistence.setTaskType(tid, f.tasks[tid].taskType);
		CydoConfig poolConfig;
		if (scenario == "mixed pool member")
		{
			f.taskTypes[1].agent = "pool";
			f.taskTypes[1].allowed_agents = typeof(f.taskTypes[1].allowed_agents)(["pool"], true);
			poolConfig.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
			poolConfig.agents["codex"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.codex));
			poolConfig.agents.pools["pool"] = AgentPoolConfig(pool: PoolSpec(members: ["codex", "claude"]));
			f.tasks[tid].firstSubmissionAccepted = true;
			f.tasks[tid].agentName = "claude";
			f.persistence.setAgentName(tid, "claude");
		}
		if (selfEdge)
		{
			f.tasks[tid].yieldTurn();
			f.tasks[tid].resultText = "Previous assignment report";
			f.persistence.setYieldedOutcome(tid, f.tasks[tid].resultText);
		}
		TaskOverrides kept;
		kept.model_class = "small";
		kept.prompt_template = selfEdge ? "Replacement that must stay" : "Before {{ default }}";
		const started = scenario == "started with gate off";
		if (started)
		{
			f.tasks[tid].firstSubmissionAccepted = true;
			kept.prompt_template = "{{ tid"; // Fails to parse if the stored override is read.
		}
		auto original = kept;
		if (dropOverrides)
		{
			original.allow_native_subagents = true;
			original.system_prompt_template = "Role amendment {{ default }}";
		}
		f.tasks[tid].overrides = original;
		f.persistence.setOverrides(tid, toJson(original));

		auto b = f.makeBackend();
		if (scenario == "mixed pool member")
			b.host_.resolveTaskAgentChoice = (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) {
				return resolveTaskAgentPolicy(poolConfig, type, workspace).typeAgent(agent, check);
			};
		b.host_.persistTaskType = &f.persistence.setAssignmentTaskType;
		if (started)
		{
			import cydo.agent.resolver : privilegedTaskOverrideError;
			b.host_.validateStoredTemplateOverrides = (const TaskData* task, const TaskOverrides overrides, bool usesPromptTemplate) {
				auto error = privilegedTaskOverrideError(overrides, task.agentName, task.workspace,
					false, usesPromptTemplate: usesPromptTemplate);
				enforce(error is null, error);
			};
		}
		b.host_.promptSearchPath = (string projectPath) => [root];
		b.host_.entryPointsForProject = (string projectPath) => [UserEntryPointDef("start", "parent", "Start", "prompt.md")];
		int[] persisted;
		b.host_.persistTaskOverrides = (int updatedTid, TaskOverrides overrides) {
			persisted ~= updatedTid;
			f.persistence.setOverrides(updatedTid, toJson(overrides));
		};
		auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
			systemKeyword: () => "SYSTEM"));
		string subject;
		CydoMeta liveMeta;
		b.host_.buildKnownSystemMessageMeta = (KnownSystemMessageKind kind, string label,
			string[string] vars, string bodyVar, int sourceTid) {
			assert(kind == KnownSystemMessageKind.modeSwitch);
			subject = label;
			liveMeta = normalizer.buildKnownSystemMessageMeta(kind, label, vars, bodyVar, sourceTid);
			return liveMeta;
		};
		b.host_.readPromptFile = (string path, string projectPath, string[string] vars) => vars["result"];
		b.host_.correctAbortedToolCall = (int correctedTid, AgentSession target, string correction) => resolve();
		string[] messages;
		b.host_.sendTaskMessage = (int sentTid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
			const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
			assert(sentTid == tid && content.length == 1);
			messages ~= content[0].text;
			if (commit !is null) commit(&f.tasks[sentTid]);
			f.tasks[sentTid].acceptTurn(claim);
			return resolve(SubmissionOutcome());
		};

		assert(!b.handleSwitchMode("1", mode).isError);
		b.spawnContinuation(tid);
		drainNextTicks();

		assert(f.tasks[tid].taskType == (selfEdge ? "parent" : "child"));
		assert(f.tasks[tid].overrides == kept);
		auto row = f.persistence.loadTasks()[0];
		assert(row.overrides.jsonParse!TaskOverrides == kept);
		if (scenario == "mixed pool member")
			assert(f.tasks[tid].agentName == "claude" && row.agentName == "claude");
		if (selfEdge)
		{
			assert(!f.tasks[tid].turns.yielded && f.tasks[tid].resultText.length == 0);
			assert(!row.yielded && row.resultText.length == 0);
		}
		assert(f.tasks[tid].turns.turnOpen);
		assert(messages.length == 1);
		assert(messages[0].startsWith("[SYSTEM: " ~ subject ~ "]"));
		assert(messages[0].canFind("Continue working on task 1."));
		auto replay = normalizer.normalizeKnownSystemMessageMeta(
			toJson(ItemStartedEvent(item_type: "user_message", text: messages[0])), tid);
		assert(replay.canFind(`"meta":` ~ toJson([liveMeta])));
		KnownSystemMessageMatch match;
		assert(tryKnownSystemMessageMatch(subject, match));
		assert(match.kind == KnownSystemMessageKind.modeSwitch);
		auto gitEnv = testGitEnvironment();
		if (dropOverrides)
			withGitMetadataLaunchFixture(gitEnv, "cydo-model-after-override-carry", (GitMetadataLaunchFixture fixture) {
				auto catalog = gitMetadataTaskCatalog(fixture,
					"task_types:\n  child: {model_class: large}\n");
				auto child = catalog.getTaskTypesForProject(fixture.linkedCheckout).byName("child");
				auto agent = new LinkedWorktreeSandboxTestAgent;
				f.tasks[tid].agentName = "claude";
				f.tasks[tid].projectPath = fixture.linkedCheckout;
				auto runner = gitMetadataTestRunner(f.taskTable, catalog, fixture, SandboxConfig(
					allow_privileged_task_overrides: SetInfo!bool(true)),
					"", fixture.linkedCheckout, lookupAgent: (int) => agent);
				auto carried = runner.prepareTaskSessionLaunch(tid, agent, child);
				scope (exit) f.tasks[tid].releaseLaunch();
				assert(carried.sessionConfig.model == agent.resolveModelSpec("small").model);
				assert(carried.sessionConfig.model != agent.resolveModelSpec("large").model);
			});
		if (dropOverrides)
		{
			assert(persisted == [tid]);
			assert(match.label.canFind("reset:"));
			assert(match.label.canFind(nativeReset) && match.label.canFind(promptReset));
		}
		else
		{
			assert(persisted.length == 0);
			assert(match.label == "Mode switch: " ~ mode);
		}
	}
}

@("Mailbox pump waits for Dead before claiming an event and wakes once")
unittest
{
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	auto task = &f.tasks[1];
	auto exit = new Promise!ProcessState;
	task.installProcessQueue(new TaskProcessQueue(state => exit, ProcessState.Alive));
	task.processQueue.requestDead().ignoreResult();

	auto backend = f.makeBackend();
	backend.questions_[1] = QuestionRecord(1, 1, 2, "asked", "answered", QuestionState.answered);
	auto event = MailboxEvent(MailboxEvent.Kind.answer, 0, 1);
	backend.mailbox(1).push(event);
	assert(!backend.pump(1));
	assert(!backend.pump(1));
	drainNextTicks();
	assert(f.wakeCalls == 0 && f.sendCalls == 0);
	assert(task.turns.quiescent && backend.mailbox(1).events.array == [event]);

	exit.fulfill(ProcessState.Dead);
	drainNextTicks();
	assert(f.wakeCalls == 1 && f.sendCalls == 1);
	assert(task.turns.turnOpen && backend.mailbox(1).empty);
}

unittest
{
	foreach (viaMcp; [false, true])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		if (viaMcp)
			f.tasks[2].observeTurn();
		f.preparedSendGate = new Promise!SubmissionOutcome;
		auto backend = f.makeBackend();
		McpResult question, answer;
		if (viaMcp)
			backend.awaitEvent(2, new RecordingEnricher).then((McpResult result) { question = result; }).ignoreResult();
		backend.handleAsk("1", new RecordingEnricher, "question accepted just before exit", 2, new ToolCallCancellation)
			.then((McpResult result) { answer = result; }).ignoreResult();
		drainNextTicks();
		auto qid = f.persistence.loadQuestions()[0].qid;
		assert(!backend.questions_[qid].presented);
		if (viaMcp)
			assert(parseMailboxIncomingEvent!QuestionResult(question).qid == qid);
		else
		{
			assert(f.sendCalls == 1 && f.tasks[2].turns.busy && !f.tasks[2].turns.turnOpen);
			f.preparedSendGate.fulfill(SubmissionOutcome());
		}
		f.tasks[2].status = TaskStatus.completed;
		backend.onTaskTerminal(2);
		assert(f.persistence.loadQuestions().length == 0);
		if (viaMcp)
			backend.onToolCallDelivered("2", question);
		drainNextTicks();
		assert(answer.isError && answer.text.canFind("Session ended while waiting for Ask response"));
		assert(f.persistence.loadQuestions().length == 0 && backend.mailbox(2).empty);
		assert(f.tasks[2].turns.turnOpen);
		backend.onToolCallDelivered("1", answer);
	}
}

unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	auto task = &f.tasks[2];
	task.status = TaskStatus.active;
	f.tasks[3] = TaskData(3, "local", task.projectPath);
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	auto backend = f.makeBackend();
	void delegate(int) replyThenExit;
	auto original = makeCodexSubmissionSessionForTest(2, replyThenExit);
	auto replacement = makeCodexSubmissionSessionForTest(2, replyThenExit);
	auto bound = cast(AgentSession) original;
	auto acceptance = new Promise!SubmissionOutcome;
	AgentSession[] recipients;
	string[] bodies;
	backend.host_.sessionForTask = (int tid) => tid == 2 ? bound : null;
	backend.host_.wakeSession = (int tid, TaskWakeWrite write) {
		assert(tid == 2);
		return resolve().then(() => write(bound));
	};
	backend.host_.sendPreparedKnownSystemMessage =
		(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
			assert(tid == 2 && blocks.length == 1);
			recipients ~= target;
			bodies ~= blocks[0].text;
			auto receipt = target is original ? acceptance : resolve(SubmissionOutcome());
			return receipt.then((SubmissionOutcome outcome) =>
				receiveForTest(task, claim, outcome, backend.host_.sessionForTask(tid) is target, commit));
		};

	backend.handleAsk("1", new RecordingEnricher, "accepted by original", 2, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(recipients == [original]);
	acceptance.fulfill(SubmissionOutcome());
	drainNextTicks();
	assert(task.turns.turnOpen);
	backend.handleAsk("3", new RecordingEnricher, "queued for replacement", 2, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	task.status = TaskStatus.completed;
	bound = replacement;
	backend.onTaskTerminal(2);
	assert(task.turns.turnOpen && recipients == [original]);

	drainNextTicks();
	assert(recipients == [original] && bodies.length == 1);
	assert(bodies[0].canFind("accepted by original"));
	assert(task.turns.turnOpen && backend.mailbox(2).empty);
}

@("a mapped replacement cancels a late fake acceptance and returns the batch")
unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;

	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	f.preparedSendGate = new Promise!SubmissionOutcome;
	auto b = f.makeBackend();
	void delegate(int) replyThenExit;
	auto bound = cast(AgentSession) makeCodexSubmissionSessionForTest(1, replyThenExit);
	b.host_.sessionForTask = (int tid) => bound;
	b.host_.wakeSession = (int tid, TaskWakeWrite write) => resolve().then(() => write(bound));
	auto batch = f.createHeldBatch(b, 1, [2]);
	f.tasks[2].resultText = "batch result";
	assert(b.finalizeCompletedSubTask(2));
	drainNextTicks();
	assert(f.sendCalls == 1 && b.mailbox(1).empty);
	bound = makeCodexSubmissionSessionForTest(1, replyThenExit);
	f.tasks[1].hasPendingQuestion = true;
	f.preparedSendGate.fulfill(SubmissionOutcome());
	drainNextTicks();
	assert(f.acceptedPreparedTids.length == 0 && f.recoveryDiagnosticBodies.length == 0);
	assert(f.tasks[1].turns.quiescent && b.batchRegistry_.exists(batch));
	assert(b.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, batch.batchId)]);
}

version (unittest) private void testMailboxInputClosed(bool queued, bool batch, bool closeAfterOffer = false)
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	foreach (tid; [1, 2, 3])
	{
		if (tid == 3)
		{
			f.tasks[tid] = TaskData(tid, "local", f.tasks[1].projectPath);
			f.tasks[tid].status = TaskStatus.active;
			f.tasks[tid].firstSubmissionAccepted = true;
		}
		f.tasks[tid].observeTurn();
	}
	auto b = f.makeBackend();
	void delegate(int) replyThenExit;
	auto session = makeCodexSubmissionSessionForTest(2, replyThenExit);
	bool writable = true;
	b.host_.sessionForTask = (int tid) => tid == 2 ? session : null;
	b.host_.canWrite = (int tid, AgentSession target) => tid == 2 && target is session && writable;
	McpResult[] ownResults, incomingResults;

	if (batch)
		b.registerBatchAndAwait("2", new RecordingEnricher, [LaunchedTask(3)], new ToolCallCancellation)
			.then((McpResult item) { ownResults ~= item; }).ignoreResult();
	else if (!queued)
		b.handleAsk("2", new RecordingEnricher, "outgoing question", 3, new ToolCallCancellation)
			.then((McpResult item) { ownResults ~= item; }).ignoreResult();
	drainNextTicks();
	assert(b.mailbox(2).hasWaiter == !queued);

	writable = closeAfterOffer;
	b.handleAsk("1", new RecordingEnricher, "incoming question", 2, new ToolCallCancellation)
		.then((McpResult item) { incomingResults ~= item; }).ignoreResult();
	b.host_.onNextTick({ writable = false; });
	drainNextTicks();
	assert(ownResults.length == 0 && incomingResults.length == 0,
		"A question reached the old waiter after its session stopped accepting input");
	assert(b.mailbox(2).events.length == 1);
	auto incoming = b.mailbox(2).events[0];
	assert(incoming.kind == MailboxEvent.Kind.question && !b.questions_[incoming.qid].presented);

	if (batch)
	{
		f.tasks[3].resultText = "batch payload";
		f.tasks[3].status = TaskStatus.completed;
		assert(b.recordChildTerminal(3));
	}
	else if (queued)
	{
		auto qid = f.persistence.insertQuestion(2, 3, "outgoing question");
		f.persistence.answerQuestion(qid, "own answer");
		b.questions_[qid] = QuestionRecord(qid, 2, 3, "outgoing question", "own answer",
			QuestionState.answered);
		b.mailbox(2).push(MailboxEvent(MailboxEvent.Kind.answer, qid: qid));
		b.awaitEvent(2, new RecordingEnricher).then((McpResult item) { ownResults ~= item; }).ignoreResult();
	}
	else
	{
		McpResult outgoing;
		b.awaitEvent(3, new RecordingEnricher).then((McpResult item) { outgoing = item; }).ignoreResult();
		drainNextTicks();
		auto qid = parseMailboxIncomingEvent!QuestionResult(outgoing).qid;
		b.onToolCallDelivered("3", outgoing);
		b.handleAnswer("3", new RecordingEnricher, qid, "own answer").ignoreResult();
	}
	drainNextTicks();
	assert(ownResults.length == 1 && !ownResults[0].isError);
	if (batch)
		assert(ownResults[0].text.canFind("batch payload"));
	else
	{
		auto answer = parseMailboxIncomingEvent!AnswerResult(ownResults[0]);
		assert(answer.status == "answered" && answer.message == "own answer");
	}
	assert(b.mailbox(2).events.array == [incoming] && !b.questions_[incoming.qid].presented);

	f.tasks[2].status = TaskStatus.completed;
	b.onTaskTerminal(2);
	drainNextTicks();
	assert(incomingResults.length == 1 && incomingResults[0].isError);
	assert(incomingResults[0].text.canFind("Session ended while waiting for Ask response"));
}

@("After EOF an Ask waiter receives its answer and leaves incoming questions queued")
unittest { testMailboxInputClosed(false, false); }

@("After EOF a Task waiter receives its batch and leaves incoming questions queued")
unittest { testMailboxInputClosed(false, true); }

@("After EOF a waiter skips a queued question to receive its queued answer")
unittest { testMailboxInputClosed(true, false); }

@("A question queued after EOF is delivered to the next session")
unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	auto b = f.makeBackend();
	void delegate(int) oldExit, newExit;
	auto old = makeCodexSubmissionSessionForTest(2, oldExit);
	auto replacement = makeCodexSubmissionSessionForTest(2, newExit);
	AgentSession mapped = old;
	b.host_.sessionForTask = (int tid) => tid == 2 ? mapped : null;
	b.host_.canWrite = (int tid, AgentSession target) => tid == 2 && target is replacement;
	f.tasks[2].observeTurn();
	McpResult[] oldResults;
	b.awaitEvent(2, new RecordingEnricher).then((McpResult item) { oldResults ~= item; }).ignoreResult();
	b.handleAsk("1", new RecordingEnricher, "question for the replacement", 2, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(oldResults.length == 0 && f.sendCalls == 0 && b.mailbox(2).events.length == 1);
	auto incoming = b.mailbox(2).events[0];
	assert(!b.questions_[incoming.qid].presented);

	mapped = replacement;
	b.host_.wakeSession = (int tid, TaskWakeWrite send) => resolve().then(() => send(mapped));
	b.releaseTaskCarriers(2, new Exception("old session exited"));
	f.tasks[2].detachTurn();
	assert(b.pump(2));
	drainNextTicks();
	assert(f.sentTids == [2] && f.sentBodies[0].canFind("question for the replacement"));
	assert(b.questions_[incoming.qid].presented && b.mailbox(2).empty);
}

@("Verifier EOF between mailbox offer and waiter resumption")
unittest { testMailboxInputClosed(false, false, true); }

@("EOF between offer and Task waiter resumption preserves the batch result")
unittest { testMailboxInputClosed(false, true, true); }

@("A question offered before EOF is repumped to the replacement session")
unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;
	auto batchScratch = TestDir("bi");
	auto f = new BatchInvariantFixture(batchScratch.path);
	auto b = f.makeBackend();
	void delegate(int) oldExit, newExit;
	auto old = makeCodexSubmissionSessionForTest(2, oldExit);
	auto replacement = makeCodexSubmissionSessionForTest(2, newExit);
	AgentSession mapped = old;
	b.host_.sessionForTask = (int tid) => tid == 2 ? mapped : null;
	b.host_.canWrite = (int tid, AgentSession target) => tid == 2 && target is mapped;
	f.tasks[2].observeTurn();
	McpResult[] oldResults;
	b.awaitEvent(2, new RecordingEnricher).then((McpResult item) { oldResults ~= item; }).ignoreResult();
	b.handleAsk("1", new RecordingEnricher, "question for the replacement", 2, new ToolCallCancellation).ignoreResult();
	int qid;
	b.host_.onNextTick({
		assert(b.mailbox(2).hasWaiter && b.mailbox(2).events.length == 1);
		qid = b.questions_.keys[0];

		mapped = replacement;
		b.host_.wakeSession = (int tid, TaskWakeWrite send) => resolve().then(() => send(mapped));
		f.tasks[2].detachTurn();
	});
	drainNextTicks();
	assert(oldResults.length == 0);
	assert(f.sentTids == [2] && f.sentBodies[0].canFind("question for the replacement"));
	assert(b.questions_[qid].presented && b.mailbox(2).empty);
}

@("Two failed mailbox deliveries keep questions in push order")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[2].observeTurn();
	auto b = f.makeBackend();

	McpResult[] first, second;
	awaitTestMailboxEvent(b, 2).then((McpResult result) { first ~= result; }).ignoreResult();
	awaitTestMailboxEvent(b, 2).then((McpResult result) { second ~= result; }).ignoreResult();
	b.handleAsk("1", new RecordingEnricher, "first question", 2, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(first.length == 1 && !first[0].isError && second.length == 0);
	b.handleAsk("1", new RecordingEnricher, "second question", 2, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(second.length == 1 && !second[0].isError && b.mailbox(2).empty);

	auto firstQid = parseMailboxIncomingEvent!QuestionResult(first[0]).qid;
	auto secondQid = parseMailboxIncomingEvent!QuestionResult(second[0]).qid;
	first[0].settleDelivery(false);
	second[0].settleDelivery(false);

	assert(b.mailbox(2).events.array == [
		MailboxEvent(MailboxEvent.Kind.question, qid: firstQid),
		MailboxEvent(MailboxEvent.Kind.question, qid: secondQid),
	], "Failed settlements reversed question push order");
}

@("An undelivered question keeps its place ahead of a question returned after EOF")
unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;
	import std.algorithm : map, sort;
	import std.array : array;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[2].observeTurn();
	auto b = f.makeBackend();
	void delegate(int) replyThenExit;
	auto session = makeCodexSubmissionSessionForTest(2, replyThenExit);
	bool writable = true;
	b.host_.sessionForTask = (int tid) => tid == 2 ? session : null;
	b.host_.canWrite = (int tid, AgentSession target) => tid == 2 && target is session && writable;

	McpResult[] first, second;
	awaitTestMailboxEvent(b, 2).then((McpResult result) { first ~= result; }).ignoreResult();
	awaitTestMailboxEvent(b, 2).then((McpResult result) { second ~= result; }).ignoreResult();
	b.handleAsk("1", new RecordingEnricher, "first question", 2, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(first.length == 1 && !first[0].isError && second.length == 0 && b.mailbox(2).hasWaiter);
	auto firstQid = parseMailboxIncomingEvent!QuestionResult(first[0]).qid;

	int[] qids;
	b.handleAsk("1", new RecordingEnricher, "second question", 2, new ToolCallCancellation).ignoreResult();
	b.host_.onNextTick({
		assert(b.mailbox(2).hasWaiter && b.mailbox(2).events.length == 1 && second.length == 0);
		qids = b.questions_.keys.sort.array;
		assert(qids.length == 2 && qids[0] == firstQid);

		first[0].settleDelivery(false);
		assert(b.mailbox(2).events.map!(e => e.qid).array == qids);
		writable = false;
	});
	drainNextTicks();
	assert(second.length == 0 && b.mailbox(2).hasWaiter);
	assert(b.mailbox(2).events.map!(e => e.qid).array == qids,
		"Returning the second question after EOF reversed question push order");
}

@("Termination frees a reserved batch in push order")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	f.tasks[1].observeTurn(); // Keep the terminal pump from draining the queue.
	auto b = f.makeBackend();
	auto firstBatch = f.createHeldBatch(b, 1, [2]);
	auto secondBatch = f.createHeldBatch(b, 1, [3]);
	auto firstEvent = MailboxEvent(MailboxEvent.Kind.batch, firstBatch.batchId);
	auto secondEvent = MailboxEvent(MailboxEvent.Kind.batch, secondBatch.batchId);

	McpResult[] first, second;
	awaitTestMailboxEvent(b, 1).then((McpResult result) { first ~= result; }).ignoreResult();
	awaitTestMailboxEvent(b, 1).then((McpResult result) { second ~= result; }).ignoreResult();
	f.tasks[2].resultText = "first batch payload";
	assert(b.finalizeCompletedSubTask(2));
	drainNextTicks();
	assert(first.length == 1 && !first[0].isError && first[0].text.canFind("first batch payload"));
	assert(second.length == 0 && b.mailbox(1).hasWaiter);

	f.tasks[3].resultText = "second batch payload";
	assert(b.finalizeCompletedSubTask(3));
	advanceSubtaskResultToDelivery();
	assert(b.mailbox(1).hasWaiter && b.mailbox(1).events.array == [secondEvent] && second.length == 0);
	first[0].settleDelivery(false);
	assert(b.mailbox(1).events.array == [firstEvent, secondEvent]);
	f.tasks[1].status = TaskStatus.failed;
	b.onTaskTerminal(1);
	assert(1 !in b.carriers_ && !b.mailbox(1).hasWaiter);
	drainNextTicks();

	assert(second.length == 1 && second[0].isError
		&& mailboxIncomingEvent(second[0])["error"].str == "Session ended while waiting for Ask response");
	assert(b.mailbox(1).events.array == [firstEvent, secondEvent],
		"Retiring the carrier reversed batch push order");
}

version (unittest)
private final class GatedTaskWorktreeFixture
{
	import cydo.mcp.tools : CydoToolsImpl, TaskSpec;
	import cydo.domain.tasks.model : worktreePathForTaskDir;
	import std.conv : to;
	import std.file : mkdirRecurse, write;
	import std.path : buildPath;

	BatchInvariantFixture batch;
	WorkflowToolsBackend backend;
	TreeTurns turns;
	Promise!void gate;
	size_t jobs;
	int[] created;
	int[] submitted;
	string[] prompts;
	McpResult[int] results;
	string scratch;

	this(scope ref const(ScopedEnv) gitEnv, string scratch, WorktreeMode mode,
		WorktreeAllocator.HeadReader readHead = null)
	{
		this.scratch = scratch;
		batch = new BatchInvariantFixture(scratch);
		auto repo = batch.projectPath;
		mkdirRecurse(repo);
		initTestRepo(gitEnv, repo);
		write(buildPath(repo, "tracked"), "committed contents");
		checkedTestGit(["-C", repo, "add", "tracked"]);
		checkedTestGit(["-C", repo, "commit", "-m", "init"]);
		batch.taskTypes[0].creatable_tasks[0].worktree = mode;
		batch.taskTypes[1].read_only = false;
		backend = batch.makeBackend();
		foreach (tid; 1 .. batch.nextTid)
		{
			auto task = &batch.tasks[tid];
			auto storedTid = batch.persistence.createTask(task.workspace, task.projectPath, task.agentName);
			assert(storedTid == tid);
		}
		backend.host_.reserveTask = (string workspace, string projectPath, string agentName) {
			auto tid = batch.persistence.createTask(workspace, projectPath, agentName);
			assert(tid == batch.nextTid);
			batch.nextTid++;
			return tid;
		};
		turns = new TreeTurns;
		gate = new Promise!void;
		auto allocator = new WorktreeAllocator(WorktreeAllocatorHost(
			getTask: backend.host_.getTask,
			findRootTid: &rootOf,
			taskDirFor: (int tid, string workspace, string projectPath) => taskDir(tid),
			worktreePath: (const TaskData* task) => checkout(task.worktreeTid),
			persistWorktreeTid: &batch.persistence.setWorktreeTid,
		), turns, (PreparedWorktree delegate() job) {
			jobs++;
			return gate.then(() => job());
		}, readHead);
		backend.host_.acquireTreeTurn = (int tid) => turns.acquire(rootOf(tid));
		backend.host_.releaseTreeTurn = (int tid) { turns.release(rootOf(tid)); };
		backend.host_.prepareWorktreeForEdge = (int childTid, int parentTid, string workspace,
			string projectPath, WorktreeMode edgeMode, bool captureHead) =>
			allocator.prepare(allocator.plan(parentTid, childTid, workspace, projectPath, edgeMode), captureHead);
		backend.host_.assignWorktree = &allocator.assign;
		backend.host_.reservePreparation = &allocator.reserve;
		backend.host_.prepareAttempt = &allocator.prepareAttempt;
		backend.host_.broadcastTaskCreated = (TaskCreatedMessage message) { created ~= message.tid; };
		backend.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim,
			const(ContentBlock)[] content, const(ContentBlock)[] broadcastContent,
			const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
			submitted ~= tid;
			prompts ~= content[0].text;
			if (commit !is null) commit(&batch.tasks[tid]);
			batch.tasks[tid].acceptTurn(claim);
			return resolve(SubmissionOutcome());
		};
	}

	int rootOf(int tid)
	{
		while (batch.tasks[tid].parentTid > 0)
			tid = batch.tasks[tid].parentTid;
		return tid;
	}

	string taskDir(int tid) { return buildPath(scratch, tid.to!string); }

	string checkout(int tid) { return worktreePathForTaskDir(taskDir(tid)); }

	RecordingEnricher start(int parentTid, ToolCallCancellation cancellation = new ToolCallCancellation, int children = 1)
	{
		batch.tasks[parentTid].observeTurn();
		auto call = new RecordingEnricher;
		auto tools = new CydoToolsImpl(backend, parentTid.to!string, call, cancellation);
		auto specs = new TaskSpec[children];
		specs[] = TaskSpec("child task", "child", "initial prompt");
		async(() => tools.createTasks(specs))
			.then((McpResult result) { results[parentTid] = result; }).ignoreResult();
		drainNextTicks();
		return call;
	}

	void complete(int childTid)
	{
		batch.tasks[childTid].resultText = "child finished";
		assert(backend.finalizeCompletedSubTask(childTid));
		drainNextTicks();
	}

	void assertSuccessfulResult(int parentTid)
	{
		assert(parentTid in results);
		assert(!results[parentTid].isError, results[parentTid].text);
		backend.onToolCallDelivered(parentTid.to!string, results[parentTid]);
	}
}

// Two Task calls in the same tree share one required root checkout.
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.require);
	f.batch.tasks[2].taskType = "parent";
	f.start(1);
	assert(f.jobs == 1);
	f.start(2);
	assert(f.jobs == 1);
	assert(f.created.length == 0);

	f.gate.fulfill();
	socketManager.loop();
	assert(f.jobs == 1);
	assert(f.created == [3, 4] && f.submitted == [3, 4]);
	foreach (tid; [3, 4])
	{
		assert(f.batch.tasks[tid].worktreeTid == 1);
		assert(f.batch.tasks[tid].status == TaskStatus.active);
		f.complete(tid);
	}
	f.assertSuccessfulResult(1);
	f.assertSuccessfulResult(2);
}

@("An inherited writer queued behind CreateWorktree checks the assigned worktree")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bi");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.inherit);
	f.batch.taskTypes[0].creatable_tasks ~= CreatableTaskDef("required", "child", WorktreeMode.require);
	f.backend.host_.worktreePath = (const TaskData* task) => f.checkout(task.worktreeTid);
	installBackgroundReleaseFixture(f.backend);
	McpResult[] worktreeResults;
	f.backend.handleCreateWorktree("1")
		.then((McpResult result) { worktreeResults ~= result; }).ignoreResult();
	drainNextTicks();
	assert(f.jobs == 1 && worktreeResults.length == 0 && f.batch.tasks[1].worktreeTid == 0);

	f.start(1);
	assert(f.created.length == 0 && f.batch.persistence.loadTasks().length == 2);
	f.gate.fulfill();
	socketManager.loop();
	assert(worktreeResults.length == 1 && !worktreeResults[0].isError);
	assert(f.batch.tasks[1].worktreeTid == 1);
	assertBackgroundRefusal(f.results[1], "Task");
	assert(f.submitted.length == 0 && f.batch.persistence.loadTasks().length == 2);
	assert(f.batch.persistence.loadTaskDeps().length == 0);
}

@("Handoff and on_yield queued behind CreateWorktree use the assigned worktree")
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (onYield; [false, true])
	{
		auto scratch = TestDir("bwt-successor");
		auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.inherit);
		f.batch.taskTypes[0].creatable_tasks ~= CreatableTaskDef("required", "child", WorktreeMode.require);
		f.batch.taskTypes[0].on_yield = ContinuationDef(task_type: "child");
		f.backend.host_.worktreePath = (const TaskData* task) => f.checkout(task.worktreeTid);
		auto worktree = f.backend.handleCreateWorktree("1");
		drainNextTicks();
		assert(f.jobs == 1 && f.batch.tasks[1].worktreeTid == 0);

		McpResult[] handoffResults;
		if (onYield)
			f.backend.spawnOnYieldContinuation(1);
		else
		{
			auto tools = new CydoToolsImpl(f.backend, "1", new RecordingEnricher, new ToolCallCancellation);
			async(() => tools.handoff("continue", "Do the work")).then((McpResult result) {
				handoffResults ~= result;
				if (!result.isError)
					f.backend.spawnContinuation(1);
			}).ignoreResult();
		}
		drainNextTicks();
		assert(f.batch.nextTid == 3 && handoffResults.length == 0);

		f.gate.fulfill();
		auto createdWorktree = awaitCreateTaskResult(worktree);
		assert(!createdWorktree.isError, createdWorktree.text);
		drainNextTicks();
		if (!onYield)
			assert(handoffResults.length == 1 && !handoffResults[0].isError);
		assert(f.created == [3] && f.submitted == [3]);
		assert(f.batch.tasks[3].worktreeTid == 1);
	}
}

@("Task and CreateWorktree recheck terminal eligibility behind an accepted Handoff")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt-terminal");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.inherit);
	f.batch.taskTypes[0].creatable_tasks ~= CreatableTaskDef("required", "child", WorktreeMode.require);
	f.backend.host_.worktreePath = (const TaskData* task) => f.checkout(task.worktreeTid);

	f.backend.host_.liveToolCalls.openTask(1);
	auto worktree = f.backend.dispatchTool("CreateWorktree", "1", "worktree", JSONFragment("{}"),
		new ToolCallCancellation);
	drainNextTicks();
	assert(f.jobs == 1 && f.batch.tasks[1].worktreeTid == 0);

	auto handoff = f.backend.dispatchTool("Handoff", "1", "handoff",
		JSONFragment(`{"continuation":"continue","prompt":"Do the work"}`), new ToolCallCancellation);
	auto task = f.backend.dispatchTool("Task", "1", "task",
		JSONFragment(`{"tasks":[{"description":"Child","task_type":"child","prompt":"Do the work"}]}`),
		new ToolCallCancellation);
	auto nextWorktree = f.backend.dispatchTool("CreateWorktree", "1", "next-worktree", JSONFragment("{}"),
		new ToolCallCancellation);
	drainNextTicks();
	assert(f.batch.tasks[1].pendingContinuation is null && f.batch.nextTid == 3);

	f.gate.fulfill();
	assert(!awaitCreateTaskResult(worktree).isError);
	assert(!awaitCreateTaskResult(handoff).isError);
	foreach (pending; [task, nextWorktree])
	{
		auto result = awaitCreateTaskResult(pending);
		assert(result.isError && result.text == f.backend.terminalToolRefusal, result.text);
	}
	assert(f.batch.tasks[1].pendingContinuation.kind == PendingContinuation.Kind.handoff);
	assert(f.batch.nextTid == 3 && f.batch.persistence.loadTasks().length == 2);
	assert(!f.batch.persistence.loadTaskDeps().length);

	f.backend.spawnContinuation(1);
	drainNextTicks();
	assert(f.created == [3] && f.submitted == [3]);
	assert(f.batch.tasks[3].relationType == "continuation");
}

@("Task refuses a queued batch before reserving a child when its workspace root is removed")
unittest
{
	import std.json : parseJSON;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.require);
	enum refusal = "Tasks cannot be started for projects outside their configured workspace. Add or update a workspace in config.yaml.";
	bool rootRemoved;
	f.backend.host_.taskCreationRefusal = (string workspace, string path) {
		assert(workspace == f.batch.tasks[1].workspace && path == f.batch.projectPath);
		return rootRemoved ? refusal : null;
	};
	auto rowCount = f.batch.persistence.loadTasks().length;

	f.turns.acquire(1);
	auto call = f.start(1);
	assert(1 !in f.results && f.jobs == 0);

	rootRemoved = true;
	f.turns.release(1);
	f.gate.fulfill();
	socketManager.loop();

	assert(1 in f.results);
	auto result = f.results[1];
	assert(result.isError && result.structuredContent, result.text);
	auto body = parseJSON(result.structuredContent.json);
	assert(body["status"].str == "error");
	assert(body["error"].str == refusal && body["summary"].str == refusal);
	assert(f.batch.persistence.loadTasks().length == rowCount);
	assert(f.jobs == 0 && f.created.length == 0 && f.submitted.length == 0);
	assert(call.events.length == 0);
}

@("Task records failed children when its workspace root is removed during preparation")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.require);
	enum refusal = "Outside configured workspace";
	bool rootRemoved;
	f.backend.host_.taskCreationRefusal = (string workspace, string path) =>
		rootRemoved ? refusal : null;
	auto childTid = f.batch.nextTid;
	auto taskDir = f.backend.host_.taskDir;
	f.backend.host_.taskDir = (int tid, string workspace, string path) {
		if (rootRemoved)
			throw new Exception("Unknown workspace: " ~ workspace);
		return taskDir(tid, workspace, path);
	};
	f.backend.host_.treeReadOnlyForProject = (string path) => ["child": true];
	f.start(1, children: 2);
	assert(f.jobs == 1 && childTid !in f.batch.tasks);

	rootRemoved = true;
	f.gate.fulfill();
	socketManager.loop();

	assert(f.created == [childTid, childTid + 1] && f.submitted.length == 0);
	foreach (tid; f.created)
	{
		auto child = &f.batch.tasks[tid];
		assert(child.status == TaskStatus.failed && child.failureText == refusal);
	}
	assert(f.batch.tasks[childTid].worktreeTid == 1);
}

// A require edge waits for archive restoration and reuses the restored checkout.
unittest
{
	import cydo.foundation.client : Client;
	import cydo.workflow.workspace.archive_manager :
		ArchiveExecutionPlan, ArchiveManager, ArchiveManagerHost, ArchiveTaskSnapshot;
	import cydo.workflow.workspace.worktree : addWorktree, archiveWorktree, hasArchiveRef;
	import std.file : exists, mkdirRecurse, readText, write;
	import std.path : buildPath;
	import std.string : strip;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.require);
	auto repo = f.batch.projectPath;
	auto checkout = f.checkout(1);
	mkdirRecurse(f.taskDir(1));
	addWorktree(repo, 1, checkout);
	write(buildPath(checkout, "tracked"), "worktree edits");
	archiveWorktree(checkout, repo, 1);
	assert(!exists(checkout) && hasArchiveRef(repo, 1));
	f.batch.tasks[1].worktreeTid = 1;
	f.batch.tasks[1].archived = true;

	ArchiveTaskSnapshot[int] snapshots;
	snapshots[1] = ArchiveTaskSnapshot(1, 0, true, false, false, "local", repo);
	ArchiveManager manager;
	auto restoreGate = new Promise!void;
	int[] restoredOps;
	manager = new ArchiveManager(ArchiveManagerHost(
		sharedTmpBase: scratch.path,
		tryGetTask: (int tid, out ArchiveTaskSnapshot snapshot) {
			snapshot = snapshots[tid];
			return true;
		},
		snapshotTasks: () => snapshots.dup,
		tryTaskDir: (int tid, string workspace, string projectPath) => f.taskDir(tid),
		updateTaskState: (int tid, bool archived, bool archiving) {
			snapshots[tid].archived = archived;
			f.batch.tasks[tid].archived = archived;
			snapshots[tid].archiving = archiving;
			return true;
		},
		persistArchived: (int tid, bool archived) { assert(tid == 1 && !archived); },
		sendAsyncError: (Client ws, int tid, string message) { assert(false, message); },
		markArchiveQueued: (int tid, bool goal) { snapshots[tid].archiving = true; },
		pendingBatchParent: (int tid) => 0,
	), f.turns, (ArchiveExecutionPlan plan) {
		foreach (op; plan.ops)
			restoredOps ~= op.tid;
		return restoreGate.then(() => manager.executeTransitionPlan(plan));
	});
	manager.handleSetArchived(null, 1, false);
	drainNextTicks();
	assert(restoredOps == [1] && !exists(checkout));

	f.start(1);
	assert(f.jobs == 0);
	assert(f.created.length == 0 && f.submitted.length == 0);
	restoreGate.fulfill();
	socketManager.loop();
	assert(!snapshots[1].archived && !snapshots[1].archiving);
	assert(f.jobs == 0 && f.submitted == [3]);
	assert(f.batch.tasks[3].status == TaskStatus.active && f.batch.tasks[3].worktreeTid == 1);
	assert(checkedTestGit(["-C", checkout, "branch", "--show-current"]).strip == "cydo/1");
	assert(readText(buildPath(checkout, "tracked")) == "worktree edits");
	f.complete(3);
	f.assertSuccessfulResult(1);
}

// A fork child is published and started only after its checkout and HEAD are ready.
unittest
{
	import std.string : strip;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.fork);
	f.batch.taskTypes[1].output_type = [OutputType.commit];
	auto childTid = f.batch.nextTid;
	auto call = f.start(1);
	assert(f.jobs == 1 && f.batch.nextTid == childTid + 1);
	assert(childTid !in f.batch.tasks);
	assert(f.created.length == 0 && call.events.length == 0);
	assert(f.batch.persistence.loadTaskDeps().length == 0);

	f.gate.fulfill();
	socketManager.loop();
	assert(f.created == [childTid] && f.submitted == [childTid]);
	assert(f.batch.tasks[1].status == TaskStatus.waiting);
	assert(call.events.array == [
		CydoItemEnrichedEvent(spawned_child: ItemEnrichmentSpawnedChild(0, childTid)),
		waitingEnrichment(CarrierWait([WaitingBatch(childTid, [childTid], 0)], null, 0)),
	]);
	auto child = &f.batch.tasks[childTid];
	assert(child.status == TaskStatus.active && child.worktreeTid == childTid);
	assert(child.taskStartHead == checkedTestGit(["-C", f.checkout(childTid), "rev-parse", "HEAD"]).strip);
	auto deps = f.batch.persistence.loadTaskDeps();
	assert(deps.length == 1 && deps[0].parentTid == 1 && deps[0].childTids == [childTid]);
	f.complete(childTid);
	f.assertSuccessfulResult(1);
}

// A failed HEAD read leaves the new fork assigned to the failed child.
unittest
{
	import std.algorithm.searching : find;
	import std.string : strip;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	enum headError = "Injected task start HEAD read failure";
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.fork,
		delegate string(string path) {
			throw new Exception(headError);
		});
	f.batch.taskTypes[1].output_type = [OutputType.commit];
	auto childTid = f.batch.nextTid;
	f.start(1);

	f.gate.fulfill();
	socketManager.loop();

	auto checkout = f.checkout(childTid);
	assert(checkedTestGit(["-C", checkout, "symbolic-ref", "--short", "HEAD"]).strip
		== worktreeBranchName(childTid));
	auto child = &f.batch.tasks[childTid];
	assert(child.status == TaskStatus.failed && child.failureText == headError);
	assert(f.submitted.length == 0);
	assert(child.worktreeTid == childTid);
	auto rows = f.batch.persistence.loadTasks().find!(row => row.tid == childTid);
	assert(rows.length > 0 && rows[0].worktreeTid == childTid);
}

// A stopped parent keeps its status and can receive the batch result on a later turn.
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (stoppedStatus; [TaskStatus.alive, TaskStatus.completed])
	{
		auto scratch = TestDir("bwt");
		auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.fork);
		f.start(1);
		assert(f.jobs == 1 && f.batch.tasks[1].status == TaskStatus.active);

		f.batch.tasks[1].status = stoppedStatus;
		f.batch.tasks[1].closeTurnForTest();
		f.backend.onTaskTerminal(1);
		f.gate.fulfill();
		socketManager.loop();
		assert(f.submitted == [3] && f.batch.tasks[3].status == TaskStatus.active);
		assert(f.batch.tasks[1].status == stoppedStatus);

		// Suppress recovery wakes so the undelivered result stays in the mailbox.
		f.batch.shuttingDown = true;
		f.complete(3);
		assert(1 in f.results);
		if (stoppedStatus == TaskStatus.alive)
		{
			assert(!f.results[1].isError);
			f.backend.onMcpDeliveryFailed("1", f.results[1]);
			drainNextTicks();
		}
		assert(f.batch.tasks[1].status == stoppedStatus);
		assert(f.backend.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, 3)]);
	}
}

// Cancelling during fork preparation leaves the replacement turn active.
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.fork);
	auto cancellation = new ToolCallCancellation;
	f.start(1, cancellation);
	assert(f.jobs == 1 && f.created.length == 0);

	cancellation.cancel();
	f.batch.tasks[1].status = TaskStatus.alive;
	f.batch.tasks[1].closeTurnForTest();
	f.batch.tasks[1].observeTurn();
	f.batch.tasks[1].status = TaskStatus.active;
	f.gate.fulfill();
	socketManager.loop();

	assert(f.batch.tasks[1].status == TaskStatus.active, "Registration changed the replacement turn's status");
	assert(f.created == [3] && f.submitted == [3]);
	assert(f.batch.tasks[3].status == TaskStatus.active);
	assert(f.backend.pendingBatchParent(3) == 1);
	auto deps = f.batch.persistence.loadTaskDeps();
	assert(deps.length == 1 && deps[0].parentTid == 1 && deps[0].childTids == [3]);
	assert(1 in f.results);
	assert(f.results[1].isError && f.results[1].text == "Cancelled by the agent");
	assert(f.results[1].settleDelivery is null && !f.backend.mailbox(1).hasWaiter);

	f.complete(3);
	assert(f.backend.mailbox(1).events.array == [MailboxEvent(MailboxEvent.Kind.batch, deps[0].batchId)]);
	assert(f.batch.sentTids.length == 0 && f.batch.tasks[1].status == TaskStatus.active);

	f.batch.tasks[1].status = TaskStatus.alive;
	f.batch.tasks[1].closeTurnForTest();
	assert(f.backend.pump(1));
	drainNextTicks();
	assert(f.batch.sentTids == [1] && f.batch.sentBodies.length == 1);
	assert(f.batch.sentBodies[0].canFind(systemMessageSubject(KnownSystemMessageKind.subTaskResults))
		&& f.batch.sentBodies[0].canFind("child finished"));
	assert(f.backend.mailbox(1).empty && f.backend.pendingBatchParent(3) == 0);
	assert(f.batch.persistence.loadTaskDeps().length == 0);
}

// An idle parent receives a cancelled call's batch through its mailbox.
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.fork);
	auto cancellation = new ToolCallCancellation;
	f.start(1, cancellation);
	assert(f.jobs == 1 && f.created.length == 0);

	cancellation.cancel();
	f.batch.tasks[1].status = TaskStatus.alive;
	f.batch.tasks[1].closeTurnForTest();
	f.gate.fulfill();
	socketManager.loop();

	assert(f.batch.tasks[1].status == TaskStatus.alive);
	assert(!f.backend.mailbox(1).hasWaiter);
	assert(f.submitted == [3]);
	// Completing the batch pumps the idle parent immediately.
	f.complete(3);
	assert(f.batch.sentTids == [1] && f.batch.sentBodies.length == 1);
	assert(f.batch.sentBodies[0].canFind(systemMessageSubject(KnownSystemMessageKind.subTaskResults))
		&& f.batch.sentBodies[0].canFind("child finished"));
	assert(f.backend.mailbox(1).empty && f.backend.pendingBatchParent(3) == 0);
}

// Task keeps its validated definition, parent coordinates, and prompt subject.
unittest
{
	import std.file : write;
	import std.path : buildPath;
	import std.string : strip;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.fork);
	f.batch.taskTypes[1].output_type = [OutputType.commit];
	f.batch.taskTypes[0].creatable_tasks[0].prompt_template = "child.md";
	write(buildPath(scratch.path, "child.md"), "Validated child template\n\n{{ task_description }}");
	f.backend.host_.promptSearchPath = (string projectPath) => [scratch.path];
	f.turns.acquire(1);
	f.start(1);
	assert(f.jobs == 0 && f.created.length == 0);

	f.batch.tasks[1].workspace = "other-workspace";
	f.batch.tasks[1].projectPath = buildPath(scratch.path, "other-project");
	f.turns.release(1);
	drainNextTicks();
	assert(f.jobs == 1 && f.created.length == 0);

	f.batch.tasks[1].taskType = "child";
	f.batch.taskTypes = [f.batch.taskTypes[0]];
	f.gate.fulfill();
	socketManager.loop();
	assert(f.submitted == [3] && f.batch.tasks[3].status == TaskStatus.active);
	assert(f.batch.tasks[3].workspace == "local");
	assert(f.batch.tasks[3].projectPath == f.batch.projectPath);
	assert(f.prompts[0].canFind("[SYSTEM: Task prompt: parent -> child]"), f.prompts[0]);
	assert(f.prompts[0].canFind("Validated child template") && f.prompts[0].canFind("initial prompt"));
	assert(f.batch.tasks[3].taskStartHead == checkedTestGit(["-C", f.checkout(3), "rev-parse", "HEAD"]).strip);
	f.complete(3);
	f.assertSuccessfulResult(1);
}

version (unittest)
private final class ArchiveFirstWorktreeFixture
{
	import cydo.foundation.client : Client;
	import cydo.workflow.workspace.archive_manager :
		ArchiveManager, ArchiveManagerHost, ArchiveTaskSnapshot;
	import cydo.workflow.workspace.worktree : addWorktree, hasArchiveRef;
	import std.file : exists, mkdirRecurse, readText, write;
	import std.path : buildPath;

	enum dirtyContents = "worktree edits";
	GatedTaskWorktreeFixture worktrees;
	ArchiveManager archive;
	size_t preparations;
	size_t assignments;
	size_t links;

	this(scope ref const(ScopedEnv) gitEnv, string scratch, WorktreeMode mode)
	{
		auto f = new GatedTaskWorktreeFixture(gitEnv, scratch, mode);
		worktrees = f;
		mkdirRecurse(f.taskDir(1));
		addWorktree(f.batch.projectPath, 1, f.checkout(1));
		write(buildPath(f.checkout(1), "tracked"), dirtyContents);
		// An earlier require child uses the root checkout while the root has owner 0.
		f.batch.tasks[2].worktreeTid = 1;
		f.batch.persistence.setWorktreeTid(2, 1);
		f.batch.tasks[2].taskType = "parent";

		auto prepare = f.backend.host_.prepareWorktreeForEdge;
		f.backend.host_.prepareWorktreeForEdge = (int childTid, int parentTid, string workspace,
			string projectPath, WorktreeMode edgeMode, bool captureHead) {
			preparations++;
			return prepare(childTid, parentTid, workspace, projectPath, edgeMode, captureHead);
		};
		auto assign = f.backend.host_.assignWorktree;
		f.backend.host_.assignWorktree = (int tid, int ownerTid) {
			assignments++;
			assign(tid, ownerTid);
		};
		f.backend.host_.linkWorktreeFiles = (const TaskData*) { links++; };
		f.backend.host_.worktreePath = (const TaskData* task) => f.checkout(task.worktreeTid);

		archive = new ArchiveManager(ArchiveManagerHost(
			sharedTmpBase: scratch,
			tryGetTask: (int tid, out ArchiveTaskSnapshot snapshot) {
				auto task = tid in f.batch.tasks;
				if (task is null)
					return false;
				snapshot = snapshotOf(*task);
				return true;
			},
			snapshotTasks: () {
				ArchiveTaskSnapshot[int] snapshots;
				foreach (tid, ref task; f.batch.tasks)
					snapshots[tid] = snapshotOf(task);
				return snapshots;
			},
			tryTaskDir: (int tid, string workspace, string projectPath) => f.taskDir(tid),
			updateTaskState: (int tid, bool archived, bool archiving) {
				f.batch.tasks[tid].archived = archived;
				f.batch.tasks[tid].archiving = archiving;
				return true;
			},
			persistArchived: &f.batch.persistence.setArchived,
			sendAsyncError: (Client ws, int tid, string message) { assert(false, message); },
			markArchiveQueued: (int tid, bool goal) {
				f.batch.tasks[tid].archiving = true;
				f.batch.tasks[tid].archivingTo = goal;
			},
			pendingBatchParent: &f.backend.pendingBatchParent,
		), f.turns);
	}

	private static ArchiveTaskSnapshot snapshotOf(ref const TaskData task)
	{
		return ArchiveTaskSnapshot(task.tid, task.parentTid, task.archived, task.archiving,
			task.status == TaskStatus.active, task.workspace, task.projectPath);
	}

	void runArchiveAheadOf(void delegate() queueCall)
	{
		auto f = worktrees;
		f.turns.acquire(1);
		archive.handleSetArchived(null, 1, true);
		assert(f.batch.tasks[1].archiving && !f.batch.tasks[1].archived);
		queueCall();
		drainNextTicks();
		assert(preparations == 0 && f.jobs == 0);

		// The calls were admitted while the sessions were still running.
		foreach (tid; [2, 1])
		{
			f.batch.tasks[tid].status = TaskStatus.completed;
			f.batch.tasks[tid].closeTurnForTest();
			f.backend.onTaskTerminal(tid);
		}
		// Let unexpected Git preparation finish so a missing guard fails the assertions.
		f.gate.fulfill();
		f.turns.release(1);
		socketManager.loop();
	}

	void assertArchivePreserved()
	{
		auto f = worktrees;
		assert(preparations == 0 && f.jobs == 0,
			"The queued call started worktree preparation after archive");
		assert(assignments == 0 && links == 0);
		assert(f.created.length == 0 && f.submitted.length == 0);
		assert(f.batch.tasks.length == 2);
		assert(f.batch.tasks[1].worktreeTid == 0 && f.batch.tasks[2].worktreeTid == 1);
		assert(f.batch.persistence.loadTaskDeps().length == 0);
		auto rows = f.batch.persistence.loadTasks();
		assert(rows.length == 2);
		foreach (row; rows)
		{
			assert(row.worktreeTid == (row.tid == 1 ? 0 : 1));
			assert(row.archived == (row.tid == 1));
		}
		assert(f.batch.tasks[1].archived && !f.batch.tasks[1].archiving);
		assert(!f.batch.tasks[2].archived);
		assert(!exists(f.checkout(1)) && hasArchiveRef(f.batch.projectPath, 1));
	}

	void assertRestoresDirtyCheckout()
	{
		auto f = worktrees;
		archive.handleSetArchived(null, 1, false);
		socketManager.loop();
		assert(!f.batch.tasks[1].archived && !f.batch.tasks[1].archiving);
		assert(!hasArchiveRef(f.batch.projectPath, 1));
		assert(readText(buildPath(f.checkout(1), "tracked")) == dirtyContents);
	}
}

// A queued Task is rejected when archive wins, including for a caller under the archived root.
unittest
{
	struct Scenario
	{
		int callerTid;
		WorktreeMode mode;
	}

	auto gitEnv = testGitEnvironment();
	foreach (scenario; [
		Scenario(1, WorktreeMode.require),
		Scenario(2, WorktreeMode.require),
		Scenario(2, WorktreeMode.inherit),
	])
	{
		auto scratch = TestDir("bwt");
		auto fixture = new ArchiveFirstWorktreeFixture(gitEnv, scratch.path, scenario.mode);
		auto f = fixture.worktrees;
		auto callerTid = scenario.callerTid;
		RecordingEnricher call;
		fixture.runArchiveAheadOf({
			call = f.start(callerTid);
			assert(callerTid !in f.results);
		});

		fixture.assertArchivePreserved();
		assert(callerTid in f.results);
		auto result = f.results[callerTid];
		assert(result.isError
			&& result.text == format!"Task %d was archived while this call was waiting"(callerTid),
			result.text);
		assert(call.events.length == 0);
		fixture.assertRestoresDirtyCheckout();
	}
}

unittest // Two CreateWorktree calls serialize and the second sees the assigned checkout.
{
	import ae.net.asockets : socketManager;

	auto gitEnv = testGitEnvironment();
	auto gate = new Promise!void;
	int jobs;
	auto fixture = new CreateWorktreeTestFixture(gitEnv, "parallel",
		(PreparedWorktree delegate() job) {
			jobs++;
			return gate.then(() => job());
		});
	scope (exit) fixture.cleanup();
	McpResult[] results;
	fixture.backend.handleCreateWorktree("1").then((McpResult result) { results ~= result; });
	fixture.backend.handleCreateWorktree("1").then((McpResult result) { results ~= result; });
	drainNextTicks();
	assert(jobs == 1 && results.length == 0);

	gate.fulfill();
	socketManager.loop();
	assert(jobs == 1 && fixture.linkCalls == 1);
	assert(results.length == 2);
	assert(!results[0].isError && results[0].text.canFind("Worktree ready"));
	assert(results[1].isError && results[1].text.canFind("already has a worktree")
		&& results[1].text.canFind("(branch cydo/1)"));
}

unittest // A queued CreateWorktree uses the eligibility captured before waiting.
{
	auto gitEnv = testGitEnvironment();
	auto fixture = new CreateWorktreeTestFixture(gitEnv, "captured-eligibility");
	scope (exit) fixture.cleanup();

	fixture.backend.host_.acquireTreeTurn(1);
	auto pending = fixture.backend.handleCreateWorktree("1");
	drainNextTicks();
	assert(fixture.task.worktreeTid == 0);

	fixture.task.taskType = "child";
	auto rejected = awaitCreateWorktreeResult(fixture.backend.handleCreateWorktree("1"));
	assert(rejected.isError && rejected.text.canFind("has no workflow that uses a worktree"),
		rejected.text);

	fixture.backend.host_.releaseTreeTurn(1);
	auto result = awaitCreateWorktreeResult(pending);
	assert(!result.isError && result.text.canFind("Worktree ready"), result.text);
	assert(fixture.task.worktreeTid == 1 && fixture.persisted[1] == 1);
}

unittest // A require child reuses the checkout from a concurrent CreateWorktree call.
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.require);
	f.batch.tasks[2].taskType = "parent";
	f.backend.host_.worktreePath = (const TaskData* task) => f.checkout(task.worktreeTid);
	McpResult[] creationResults;
	f.backend.handleCreateWorktree("1").then((McpResult result) { creationResults ~= result; });
	drainNextTicks();
	assert(f.jobs == 1 && creationResults.length == 0);
	f.start(2);
	assert(f.jobs == 1 && f.created.length == 0);

	f.gate.fulfill();
	socketManager.loop();
	assert(creationResults.length == 1);
	assert(!creationResults[0].isError, creationResults[0].text);
	assert(f.jobs == 1 && f.created == [3] && f.submitted == [3]);
	assert(f.batch.tasks[1].worktreeTid == 1 && f.batch.tasks[3].worktreeTid == 1);
	assert(f.batch.tasks[3].status == TaskStatus.active);
	f.complete(3);
	f.assertSuccessfulResult(2);
}

unittest // Queued CreateWorktree cannot recreate the implicit root checkout after archive.
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("bwt");
	auto fixture = new ArchiveFirstWorktreeFixture(gitEnv, scratch.path, WorktreeMode.require);
	McpResult[] results;
	fixture.runArchiveAheadOf({
		fixture.worktrees.backend.handleCreateWorktree("1")
			.then((McpResult result) { results ~= result; });
		drainNextTicks();
		assert(results.length == 0);
	});

	fixture.assertArchivePreserved();
	assert(results.length == 1);
	assert(results[0].isError
		&& results[0].text == "CreateWorktree: Task 1 was archived while this call was waiting",
		results[0].text);
	fixture.assertRestoresDirtyCheckout();
}

string taskTypeChangeResetReasons(ref const TaskTypeChange change)
{
	string[] reasons;
	foreach (ref drop; change.carry.dropped)
		reasons ~= drop.field ~ " (" ~ drop.reason ~ ")";
	return reasons.join(", ");
}

@("Wait description derives pending batch slots and open questions")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	foreach (tid; [3, 4])
	{
		f.tasks[tid] = TaskData(tid, "local", f.projectPath);
		f.tasks[tid].status = TaskStatus.active;
		f.tasks[tid].firstSubmissionAccepted = true;
	}
	f.tasks[1].observeTurn();
	f.tasks[4].observeTurn();
	auto b = f.makeBackend();
	f.createHeldBatch(b, 1, [2, 3]);
	f.tasks[2].status = TaskStatus.completed;
	assert(b.recordChildTerminal(2));
	assert(b.describeWait(1) == CarrierWait([WaitingBatch(2, [3], 1)], null, 0));

	b.handleAsk("1", new RecordingEnricher, "outgoing question", 4, new ToolCallCancellation).ignoreResult();
	McpResult question;
	b.awaitEvent(4, new RecordingEnricher).then((McpResult r) { question = r; }).ignoreResult();
	drainNextTicks();
	auto qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
	b.onToolCallDelivered("4", question);
	assert(b.describeWait(1).questions == [WaitingQuestion(qid, 4)]);
	b.handleAnswer("4", new RecordingEnricher, qid, "reply").ignoreResult();
	drainNextTicks();
	assert(b.describeWait(1).questions.length == 0);

	f.tasks[3].status = TaskStatus.completed;
	assert(b.recordChildTerminal(3));
	drainNextTicks();
	assert(b.describeWait(1).batches.length == 0);
}

@("Removing a refused question refreshes the recipient's waiting carrier")
unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;

	foreach (askerTerminates; [false, true])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		auto b = f.makeBackend();
		void delegate(int) onExit;
		auto session = makeCodexSubmissionSessionForTest(1, onExit);
		b.host_.sessionForTask = (int tid) => tid == 1 ? session : null;
		b.host_.canWrite = (int tid, AgentSession target) => false;
		auto call = new RecordingEnricher;
		b.awaitEvent(1, call).ignoreResult();
		b.handleAsk("2", new RecordingEnricher, "incoming question", 1, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		assert(b.describeWait(1).queued_events == 1);
		assert(call.events.array == [
			waitingEnrichment(CarrierWait.init),
			waitingEnrichment(CarrierWait(null, null, 1)),
		]);

		if (askerTerminates)
		{
			f.tasks[2].status = TaskStatus.completed;
			b.onTaskTerminal(2);
		}
		else
			b.failQuestion(b.mailbox(1).events[0].qid, "Session ended");
		drainNextTicks();
		assert(b.describeWait(1).queued_events == 0);
		assert(call.events.length == 3 && call.events[2] == waitingEnrichment(CarrierWait.init));
	}
}

@("A call that returns immediately refreshes a sibling with its new work")
unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;

	import std.json : parseJSON;

	enum Scenario { ask, running, committing }
	foreach (scenario; [Scenario.ask, Scenario.running, Scenario.committing])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = scenario == Scenario.committing ? TaskStatus.completed : TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		f.tasks[3].resultText = "Committed child result";
		auto b = f.makeBackend();
		void delegate(int) onExit;
		void delegate(int) replacementExit;
		auto session = makeCodexSubmissionSessionForTest(1, onExit);
		auto replacement = makeCodexSubmissionSessionForTest(1, replacementExit);
		AgentSession mapped = session;
		b.host_.sessionForTask = (int tid) => tid == 1 ? mapped : null;
		b.host_.canWrite = (int tid, AgentSession target) => target is replacement;

		auto sibling = new RecordingEnricher;
		McpResult[] siblingResults;
		b.awaitEvent(1, sibling).then((McpResult r) { siblingResults ~= r; }).ignoreResult();
		b.handleAsk("2", new RecordingEnricher, "incoming question", 1, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		assert(sibling.events.length == 2);
		assert(sibling.events[1].waiting.get.queued_events == 1);
		auto qid = b.mailbox(1).events[0].qid;

		mapped = replacement;
		auto call = new RecordingEnricher;
		McpResult[] results;
		auto result = scenario != Scenario.ask
			? b.registerBatchAndAwait("1", call, [LaunchedTask(3)], new ToolCallCancellation)
			: b.handleAsk("1", call, "outgoing question", 3, new ToolCallCancellation);
		result.then((McpResult r) { results ~= r; }).ignoreResult();
		drainNextTicks();

		assert(results.length == 1 && parseMailboxIncomingEvent!QuestionResult(results[0]).qid == qid);
		assert(call.events.array == (scenario == Scenario.ask ? [CydoItemEnrichedEvent(qid: qid + 1)] : null));
		auto payload = parseJSON(results[0].text);
		assert(payload.object.length == 2 && payload["result"]["note"].str.length > 0);
		auto outcome = payload["result"];
		outcome.object.remove("note");
		if (scenario == Scenario.committing)
		{
			// The question was available immediately. The terminal child's
			// result still had to commit before the sibling could take it.
			assert(outcome == parseJSON(`{"tasks":[3],"status":"in_progress"}`));
			assert(siblingResults.length == 1 && !siblingResults[0].isError
				&& siblingResults[0].text.canFind("Committed child result"));
			b.onToolCallDelivered("1", siblingResults[0]);
			continue;
		}
		auto expectedResult = scenario == Scenario.running
			? parseJSON(`{"tasks":[3],"status":"in_progress"}`)
			: parseJSON(format!(`{"qid":%d,"tid":3,"status":"in_progress"}`)(qid + 1));
		assert(outcome == expectedResult);
		auto expected = scenario == Scenario.running
			? CarrierWait([WaitingBatch(3, [3], 0)], null, 1)
			: CarrierWait(null, [WaitingQuestion(qid + 1, 3)], 1);
		assert(sibling.events.length == 4);
		assert(sibling.events[2] == waitingEnrichment(expected));
		expected.queued_events = 0;
		assert(sibling.events[3] == waitingEnrichment(expected));
	}
}

@("Wait description uses restored batch results and open questions")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	foreach (tid; [3, 4])
		f.tasks[tid] = TaskData(tid, "local", f.projectPath);
	f.persistence.addTaskDep(1, 2, 2, 0);
	f.persistence.addTaskDep(1, 3, 2, 1);
	f.persistence.setTaskDepResult(2, 2, toJson(TaskResult(summary: "stored", tid: 2)));
	auto qid = f.persistence.insertQuestion(1, 4, "restored question");

	auto b = f.makeBackend();
	b.rebuildWaits();
	assert(b.describeWait(1) == CarrierWait(
		[WaitingBatch(2, [3], 1)], [WaitingQuestion(qid, 4)], 0));
}

@("Idle waiting history emits only changed snapshots and re-emits after restart")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.persistence.addTaskDep(1, 2, 2, 0);
	f.persistence.addTaskDep(1, 3, 2, 1);
	auto initial = CydoTaskWaitingEvent(waiting: CarrierWait([WaitingBatch(2, [2, 3], 0)]));
	auto progress = CydoTaskWaitingEvent(waiting: CarrierWait([WaitingBatch(2, [3], 1)]));
	CydoTaskWaitingEvent[] events;
	auto record = (int tid, CydoTaskWaitingEvent event) {
		assert(tid == 1);
		events ~= event;
	};

	f.tasks[1].status = TaskStatus.pending;
	auto b = f.makeBackend();
	b.host_.appendTaskWaiting = record;
	b.rebuildWaits();
	drainNextTicks();
	assert(events.length == 0);

	f.tasks[1].setIdleWaitingOnCydo(true);
	b.publishTaskWaiting(1);
	b.publishTaskWaiting(1);
	assert(events == [initial]);

	f.tasks[2].status = TaskStatus.completed;
	assert(b.recordChildTerminal(2));
	drainNextTicks();
	assert(events == [initial, progress]);

	auto claim = f.tasks[1].claimTurn(TurnPurpose.userWork);
	b.publishTaskWaiting(1);
	assert(events == [initial, progress, CydoTaskWaitingEvent.init]);
	assert(f.tasks[1].releaseTurn(claim));

	f.tasks[1].setIdleWaitingOnCydo(true);
	auto restarted = f.makeBackend();
	restarted.host_.appendTaskWaiting = record;
	restarted.rebuildWaits();
	drainNextTicks();
	assert(events == [initial, progress, CydoTaskWaitingEvent.init, progress]);
}

@("A Task publishes slot progress and stops publishing after it returns")
unittest
{
	import std.json : parseJSON;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	auto b = f.makeBackend();
	auto call = new RecordingEnricher;
	McpResult[] results;
	b.registerBatchAndAwait("1", call, [LaunchedTask(2), LaunchedTask(3)], new ToolCallCancellation)
		.then((McpResult r) { results ~= r; }).ignoreResult();
	drainNextTicks();
	auto started = waitingEnrichment(CarrierWait([WaitingBatch(2, [2, 3], 0)], null, 0));
	assert(call.events.array == [started]);

	f.tasks[2].status = TaskStatus.completed;
	assert(b.recordChildTerminal(2));
	drainNextTicks();
	auto progress = waitingEnrichment(CarrierWait([WaitingBatch(2, [3], 1)], null, 0));
	assert(call.events.array == [started, progress] && results.length == 0);
	b.publishWait(1);
	assert(call.events.array == [started, progress], "Unchanged wait published a duplicate snapshot");

	f.tasks[3].status = TaskStatus.completed;
	assert(b.recordChildTerminal(3));
	drainNextTicks();
	assert(results.length == 1 && !results[0].isError);
	auto payload = parseJSON(results[0].text);
	assert(payload.object.length == 1 && payload["incoming_event"]["tasks"].array.length == 2);
	auto settledEvents = call.events.array;
	f.tasks[4] = TaskData(4, "local", f.projectPath);
	f.tasks[4].status = TaskStatus.active;
	f.tasks[4].firstSubmissionAccepted = true;
	b.handleAsk("4", new RecordingEnricher, "after the result", 1, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(call.events.array == settledEvents);
}

@("An Answer shows batch progress only when it has to block")
unittest
{
	import std.json : parseJSON;

	foreach (immediate; [false, true])
	{
		auto scratch = TestDir("bi");
		auto f = new BatchInvariantFixture(scratch.path);
		f.tasks[1].observeTurn();
		f.tasks[3] = TaskData(3, "local", f.projectPath);
		f.tasks[3].status = TaskStatus.active;
		f.tasks[3].firstSubmissionAccepted = true;
		auto b = f.makeBackend();
		McpResult question;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2), LaunchedTask(3)], new ToolCallCancellation)
			.then((McpResult r) { question = r; }).ignoreResult();
		b.handleAsk("3", new RecordingEnricher, "first question", 1, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		b.onToolCallDelivered("1", question);
		auto qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
		if (immediate)
		{
			b.handleAsk("2", new RecordingEnricher, "next question", 1, new ToolCallCancellation).ignoreResult();
			drainNextTicks();
		}

		auto call = new RecordingEnricher;
		McpResult[] results;
		b.handleAnswer("1", call, qid, "keep going")
			.then((McpResult r) { results ~= r; }).ignoreResult();
		drainNextTicks();
		auto target = CydoItemEnrichedEvent(target_tid: 3);
		if (immediate)
		{
			assert(call.events.array == [target]);
			assert(results.length == 1 && !results[0].isError);
			auto payload = parseJSON(results[0].text);
			assert(payload.object.length == 2 && payload["incoming_event"]["message"].str == "next question");
			auto outcome = payload["result"];
			assert(outcome["status"].str == "complete" && outcome["qid"].integer == qid
				&& outcome["tid"].integer == 3);
			assert(outcome["note"].str.canFind("Your answer was delivered to task 3."));
			continue;
		}

		auto started = waitingEnrichment(CarrierWait([WaitingBatch(2, [2, 3], 0)], null, 0));
		assert(call.events.array == [target, started] && results.length == 0);
		f.tasks[3].status = TaskStatus.completed;
		assert(b.recordChildTerminal(3));
		drainNextTicks();
		auto progress = waitingEnrichment(CarrierWait([WaitingBatch(2, [2], 1)], null, 0));
		assert(call.events.array == [target, started, progress] && results.length == 0);
		f.tasks[2].status = TaskStatus.completed;
		assert(b.recordChildTerminal(2));
		drainNextTicks();
		assert(results.length == 1 && !results[0].isError);
		auto payload = parseJSON(results[0].text);
		assert(payload.object.length == 2 && payload["incoming_event"]["tasks"].array.length == 2);
		auto outcome = payload["result"];
		assert(outcome["status"].str == "complete" && outcome["qid"].integer == qid
			&& outcome["tid"].integer == 3);
		assert(outcome["note"].str == "Your answer was delivered to task 3.");
	}
}

@("Answering one Ask refreshes the sibling carrier's open questions")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	foreach (tid; [1, 2, 3])
		f.tasks[tid].observeTurn();
	auto b = f.makeBackend();
	McpResult firstQuestion, secondQuestion;
	McpResult[] firstResults, secondResults;
	b.handleAsk("1", new RecordingEnricher, "first question", 2, new ToolCallCancellation)
		.then((McpResult r) { firstResults ~= r; }).ignoreResult();
	b.awaitEvent(2, new RecordingEnricher)
		.then((McpResult r) { firstQuestion = r; }).ignoreResult();
	auto sibling = new RecordingEnricher;
	b.handleAsk("1", sibling, "second question", 3, new ToolCallCancellation)
		.then((McpResult r) { secondResults ~= r; }).ignoreResult();
	b.awaitEvent(3, new RecordingEnricher)
		.then((McpResult r) { secondQuestion = r; }).ignoreResult();
	drainNextTicks();
	b.onToolCallDelivered("2", firstQuestion);
	b.onToolCallDelivered("3", secondQuestion);
	auto firstQid = parseMailboxIncomingEvent!QuestionResult(firstQuestion).qid;
	auto secondQid = parseMailboxIncomingEvent!QuestionResult(secondQuestion).qid;
	auto remaining = WaitingQuestion(secondQid, 3);
	auto both = waitingEnrichment(CarrierWait(null, [WaitingQuestion(firstQid, 2), remaining], 0));
	auto qidEnrichment = CydoItemEnrichedEvent(qid: secondQid);
	assert(sibling.events.array == [qidEnrichment, both]);

	b.handleAnswer("2", new RecordingEnricher, firstQid, "first reply").ignoreResult();
	drainNextTicks();
	assert(firstResults.length == 1 && secondResults.length == 0);
	assert(sibling.events.array == [qidEnrichment, both, waitingEnrichment(CarrierWait(null, [remaining], 0))]);
}

@("A handoff updates the running child shown by the Task carrier")
unittest
{
	import std.json : parseJSON;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[2].taskType = "parent";
	f.tasks[2].pendingContinuation = new PendingContinuation(
		PendingContinuation.Kind.handoff, "continue", "successor prompt");
	auto b = f.makeBackend();
	auto call = new RecordingEnricher;
	McpResult result;
	b.registerBatchAndAwait("1", call, [LaunchedTask(2)], new ToolCallCancellation)
		.then((McpResult r) { result = r; }).ignoreResult();
	drainNextTicks();
	b.spawnContinuation(2);
	drainNextTicks();
	assert(call.events.array == [
		waitingEnrichment(CarrierWait([WaitingBatch(2, [2], 0)], null, 0)),
		waitingEnrichment(CarrierWait([WaitingBatch(2, [3], 0)], null, 0)),
	]);

	b.handleAsk("3", new RecordingEnricher, "wake parent", 1, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(parseMailboxIncomingEvent!QuestionResult(result).tid == 3);
	auto outcome = parseJSON(result.text)["result"];
	assert(outcome["tasks"] == parseJSON(`[3]`) && outcome["status"].str == "in_progress");
}

@("Deleting a pending child updates the Task carrier result")
unittest
{
	import std.json : parseJSON;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	foreach (tid; [3, 4])
	{
		f.tasks[tid] = TaskData(tid, "local", f.projectPath);
		f.tasks[tid].status = TaskStatus.active;
		f.tasks[tid].firstSubmissionAccepted = true;
	}
	auto b = f.makeBackend();
	McpResult result;
	b.registerBatchAndAwait("1", new RecordingEnricher,
		[LaunchedTask(2), LaunchedTask(3)], new ToolCallCancellation)
		.then((McpResult r) { result = r; }).ignoreResult();
	drainNextTicks();
	b.removeDeletedBatchChild(2);
	b.handleAsk("4", new RecordingEnricher, "wake parent", 1, new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(parseMailboxIncomingEvent!QuestionResult(result).tid == 4);
	auto outcome = parseJSON(result.text)["result"];
	assert(outcome["tasks"] == parseJSON(`[3]`) && outcome["status"].str == "in_progress");
}

@("Request refuses new singleton creation before target lookup and request rendering")
unittest
{
	import cydo.domain.task_types.definition : SingletonAudience;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
	auto backend = f.makeBackend();
	enum refusal = "Outside configured workspace";
	backend.host_.taskCreationRefusal = (string workspace, string path) => refusal;
	backend.host_.readPromptFile = (string path, string project, string[string] vars) {
		throw new Exception("Broken request template");
	};

	foreach (target; ["unavailable", "integrator"])
	{
		auto result = awaitCreateTaskResult(backend.handleRequest("1", new RecordingEnricher,
			target, "land this", new ToolCallCancellation));
		assert(result.isError && result.text == refusal, result.text);
	}
	assert(f.singletonForTaskCalls == 0 && f.persistence.loadQuestions().length == 0);
}

@("Request reuses an existing singleton outside the configured workspace")
unittest
{
	import cydo.domain.task_types.definition : SingletonAudience;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
	f.integratorTid = 2;
	f.tasks[2].parentTid = 0;
	f.tasks[2].observeTurn();
	auto backend = f.makeBackend();
	backend.host_.taskCreationRefusal = (string workspace, string path) => "Outside configured workspace";
	backend.host_.findExistingSingleton = (int, string) => 2;

	McpResult answer;
	auto call = new RecordingEnricher;
	backend.handleRequest("1", call, "integrator", "land this", new ToolCallCancellation)
		.then((McpResult result) { answer = result; }).ignoreResult();
	drainNextTicks();
	auto presented = awaitCreateTaskResult(backend.awaitEvent(2, new RecordingEnricher));
	assert(!presented.isError, presented.text);
	auto question = parseMailboxIncomingEvent!QuestionResult(presented);
	assert(question.message == "land this");
	assert(call.events.array == [
		CydoItemEnrichedEvent(target_tid: 2, qid: question.qid),
		waitingEnrichment(CarrierWait(null, [WaitingQuestion(question.qid, 2)], 0)),
	]);
	assert(f.singletonForTaskCalls == 1);
	auto delivery = awaitCreateTaskResult(backend.handleAnswer("2", new RecordingEnricher,
		question.qid, "landed"));
	assert(!delivery.isError && !answer.isError && parseMailboxIncomingEvent!AnswerResult(answer).message == "landed");
	backend.onToolCallDelivered("1", answer);
}

version (unittest) private void assertMainCheckoutRefusal(string message, string edge, bool canCreateWorktree = false)
{
	foreach (part; [edge, "writable child in the main checkout", "'fork'", "'require'"])
		assert(message.canFind(part), message);
	assert(message.canFind("CreateWorktree") == canCreateWorktree, message);
}

@("Task rejects a writable child in main before reserving it")
unittest
{
	import cydo.mcp.tools : CydoToolsImpl, TaskSpec;

	foreach (scenario; 0 .. 3)
	{
		const hasEdge = scenario != 0;
		const canCreateWorktree = scenario == 2;
		auto scratch = TestDir("main-child");
		auto fixture = new BatchInvariantFixture(scratch.path);
		fixture.taskTypes[1].read_only = false;
		string edgeName = hasEdge ? "delegate" : "child";
		if (hasEdge)
			fixture.taskTypes[0].creatable_tasks = [CreatableTaskDef(edgeName, "child")];
		else
			fixture.taskTypes[0].creatable_tasks = [];
		if (canCreateWorktree)
			fixture.taskTypes[0].creatable_tasks ~= CreatableTaskDef("required", "child", WorktreeMode.require);
		auto backend = fixture.makeBackend();
		backend.host_.projectRepo = path => ProjectRepoResolution(path, true);
		auto tools = new CydoToolsImpl(backend, "1", new RecordingEnricher, new ToolCallCancellation);
		const nextTid = fixture.nextTid;
		auto result = awaitCreateTaskResult(async(() => tools.createTasks(
			[TaskSpec("Child task", edgeName, "Do the work")])));
		assert(result.isError && result.structuredContent, result.text);
		assertMainCheckoutRefusal(result.text, "parent → " ~ edgeName, canCreateWorktree);
		assert(fixture.nextTid == nextTid && fixture.tasks.length == 2);
		assert(fixture.persistence.loadTaskDeps().length == 0);
	}
}

@("Task rejects a mixed batch before reserving even the permitted child")
unittest
{
	auto scratch = TestDir("main-mixed");
	auto f = new BatchInvariantFixture(scratch.path);
	f.taskTypes ~= TaskTypeDef(name: "writer");
	f.taskTypes[0].creatable_tasks ~= CreatableTaskDef("writer");
	foreach (tid; 1 .. f.nextTid)
		assert(f.persistence.createTask("local", f.projectPath) == tid);
	auto backend = f.makeBackend();
	backend.host_.reserveTask = (string workspace, string project, string agent) {
		auto tid = f.persistence.createTask(workspace, project, agent);
		assert(f.nextTid++ == tid);
		return tid;
	};
	backend.host_.liveToolCalls.openTask(1);
	auto result = awaitCreateTaskResult(backend.dispatchTool("Task", "1", "task",
		JSONFragment(`{"tasks":[
			{"description":"Review","task_type":"child","prompt":"Review the changes"},
			{"description":"Edit","task_type":"writer","prompt":"Edit the checkout"}
		]}`), new ToolCallCancellation));
	assert(result.isError && result.structuredContent, result.text);
	assertMainCheckoutRefusal(result.text, "parent → writer");
	assert(f.nextTid == 3 && f.tasks.length == 2);
	assert(f.persistence.loadTasks().length == 2 && !f.persistence.loadTaskDeps().length);
}

@("Handoff dispatch rejects an invalid or unknown caller before acquiring a tree turn")
unittest
{
	auto scratch = TestDir("handoff-caller");
	auto f = new BatchInvariantFixture(scratch.path);
	auto backend = f.makeBackend();
	backend.host_.acquireTreeTurn = (int) {
		assert(false, "An invalid caller cannot acquire a tree turn");
	};
	foreach (caller, message; ["invalid": "Invalid calling task ID", "123": "Calling task not found"])
	{
		auto result = awaitCreateTaskResult(backend.dispatchTool("Handoff", caller, "handoff",
			JSONFragment(`{"continuation":"continue","prompt":"Do the work"}`), new ToolCallCancellation));
		assert(result.isError && result.text == message, result.text);
	}
}

@("Task can start a read-only child in main")
unittest
{
	auto scratch = TestDir("main-reader");
	auto fixture = new BatchInvariantFixture(scratch.path);
	auto backend = fixture.makeBackend();
	auto tid = fixture.nextTid;
	backend.host_.liveToolCalls.openTask(1);
	auto pending = backend.dispatchTool("Task", "1", "task",
		JSONFragment(`{"tasks":[{"description":"Review","task_type":"child","prompt":"Review the changes"}]}`),
		new ToolCallCancellation);
	drainNextTicks();
	assert(tid in fixture.tasks, "Task did not create the read-only child");
	assert(fixture.tasks[tid].status == TaskStatus.active, fixture.tasks[tid].failureText);
	assert(fixture.tasks[tid].worktreeTid == 0);
	fixture.tasks[tid].resultText = "Reviewed";
	assert(backend.finalizeCompletedSubTask(tid));
	assert(!awaitCreateTaskResult(pending).isError);
}

@("Shipped isolated and implement edges can start writers in their assigned worktree")
unittest
{
	import cydo.domain.task_types.definition : loadTaskTypes, packagedTaskTypesPath;
	import cydo.mcp.tools : TaskSpec;
	import std.path : dirName;

	auto definitions = packagedTaskTypesPath();
	foreach (parentType, childType; ["isolated": "work", "implement": "test"])
	{
		auto scratch = TestDir("isolated-child");
		auto fixture = new BatchInvariantFixture(scratch.path);
		fixture.taskTypes = loadTaskTypes(definitions).types;
		fixture.tasks[1].taskType = parentType;
		fixture.tasks[1].worktreeTid = 1;
		auto backend = fixture.makeBackend();
		backend.host_.promptSearchPath = (string project) => [dirName(definitions)];
		backend.host_.prepareWorktreeForEdge = (int child, int parent, string workspace,
			string project, WorktreeMode mode, bool captureHead) {
			assert(mode == WorktreeMode.inherit);
			return resolve(PreparedWorktree(ownerTid: fixture.tasks[parent].worktreeTid));
		};
		backend.host_.assignWorktree = (int tid, int ownerTid) {
			fixture.tasks[tid].worktreeTid = ownerTid;
		};
		backend.host_.liveToolCalls.openTask(1);
		auto tid = fixture.nextTid;
		auto cancellation = new ToolCallCancellation;
		auto pending = backend.dispatchTool("Task", "1", childType,
			JSONFragment(toJson(["tasks": [TaskSpec("Child task", childType, "Do the work")]])),
			cancellation);
		drainNextTicks();
		assert(tid in fixture.tasks, "Task did not create the shipped child");
		assert(fixture.tasks[tid].status == TaskStatus.active, fixture.tasks[tid].failureText);
		assert(fixture.tasks[tid].taskType == childType);
		assert(fixture.tasks[tid].worktreeTid == 1);
		cancellation.cancel();
		awaitCreateTaskResult(pending);
	}
}

@("Handoff and on_yield refuse a writable successor in main before reserving it")
unittest
{
	foreach (onYield; [false, true])
	{
		auto scratch = TestDir("main-successor");
		auto fixture = new BatchInvariantFixture(scratch.path);
		fixture.taskTypes[1].read_only = false;
		fixture.taskTypes[0].on_yield = ContinuationDef(task_type: "child");
		auto backend = fixture.makeBackend();
		const nextTid = fixture.nextTid;
		if (onYield)
		{
			backend.spawnOnYieldContinuation(1);
			drainNextTicks();
			assert(fixture.tasks[1].status == TaskStatus.failed);
			assert(fixture.diagnosticBodies.length == 1);
			assertMainCheckoutRefusal(fixture.diagnosticBodies[0], "parent → on_yield");
		}
		else
		{
			auto tools = new CydoToolsImpl(backend, "1", new RecordingEnricher, new ToolCallCancellation);
			auto result = awaitCreateTaskResult(async(() => tools.handoff("continue", "Do the work")));
			assert(result.isError, result.text);
			assertMainCheckoutRefusal(result.text, "parent → continue");
			assert(fixture.tasks[1].pendingContinuation is null);
			assert(fixture.tasks[1].status == TaskStatus.active && fixture.diagnosticBodies.length == 0);
		}
		assert(fixture.nextTid == nextTid && fixture.tasks.length == 2);
	}
}

@("Handoff refuses an ineligible workspace before looking up its continuation")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	auto backend = f.makeBackend();
	enum refusal = "Outside configured workspace";
	backend.host_.taskCreationRefusal = (string workspace, string path) => refusal;

	auto result = backend.handleHandoff("1", "missing", "successor prompt");
	assert(result.isError && result.text == refusal, result.text);
	assert(f.tasks[1].pendingContinuation is null);
}

@("An accepted Handoff rechecks workspace eligibility after exit")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	auto backend = f.makeBackend();
	assert(!backend.handleHandoff("1", "continue", "successor prompt").isError);

	enum refusal = "Outside configured workspace";
	backend.host_.taskCreationRefusal = (string workspace, string path) => refusal;
	f.taskTypes = [];
	backend.spawnContinuation(1);

	assert(f.diagnosticBodies == [refusal], toJson(f.diagnosticBodies));
	assert(f.tasks[1].pendingContinuation is null && f.tasks.length == 2);
}

@("A successor refuses an ineligible workspace before resolving its destination")
unittest
{
	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.taskTypes[1].on_yield = ContinuationDef(task_type: "missing");
	auto backend = f.makeBackend();
	enum refusal = "Outside configured workspace";
	backend.host_.taskCreationRefusal = (string workspace, string path) => refusal;

	backend.spawnOnYieldContinuation(2);
	assert(f.diagnosticBodies == [refusal], toJson(f.diagnosticBodies));
	assert(f.tasks.length == 2 && f.wakeCalls == 0);
}

@("A mixed pool child prompt includes the role only for the Codex leaf")
unittest
{
	import cydo.agent.resolver : createConfiguredAgent;
	import cydo.domain.agents.pool_selection : PoolAllocator;
	import cydo.domain.task_types.definition : loadTaskTypeSystemPrompt, TaskAudience;
	import cydo.mcp.tools : CydoToolsImpl, TaskSpec;
	import cydo.protocol : PoolStrategy;
	import cydo.runtime.config : AgentConfig, AgentDriver, AgentPoolConfig, CydoConfig, PoolSpec;
	import configy.attributes : SetInfo;
	import std.file : mkdirRecurse, write;
	import std.path : buildPath;

	enum role = "ROLE_MARKER_7";
	auto scratch = TestDir("bi");
	write(buildPath(scratch.path, "role.md"), role);
	mkdirRecurse(buildPath(scratch.path, "system_prompts"));
	write(buildPath(scratch.path, "system_prompts", "master.md"), "{{ role_prompt }}");
	auto fixture = new BatchInvariantFixture(scratch.path);
	fixture.taskTypes[1].agent = "mixed";
	fixture.taskTypes[1].read_only = true;
	fixture.taskTypes[1].system_prompt_template = "role.md";
	assert(fixture.persistence.createTask() == 1);
	assert(fixture.persistence.createTask() == 2);

	CydoConfig config;
	config.agents["codex-leaf"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.codex));
	config.agents["claude-leaf"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
	config.agents.pools["mixed"] = AgentPoolConfig(null,
		PoolSpec(["codex-leaf", "claude-leaf"], PoolStrategy.round_robin));
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(config.agents, 0));

	auto backend = fixture.makeBackend();
	backend.host_.treeReadOnlyForProject = (string) => ["child": true];
	backend.host_.resolveTaskAgent = (DjinjaTemplate requested, string parent, string workspace) =>
		resolveAgent(requested, parent, workspace);
	backend.host_.reserveTask = (string workspace, string project, string agentName) =>
		fixture.persistence.createTask(workspace, project, agentName);
	backend.host_.bindTaskAgent = (int tid) {
		auto task = &fixture.tasks[tid];
		task.agentName = allocator.allocate(task.agentName, null, 0);
		fixture.persistence.setAgentName(tid, task.agentName);
	};
	backend.host_.promptSearchPath = (string) => [scratch.path];
	backend.host_.taskSystemPromptForMessage = (const TaskData* task, const(TaskTypeDef)* type, Nullable!string) {
		auto agent = createConfiguredAgent(config, task.agentName);
		return agent.supportsDeveloperPrompt ? null
			: loadTaskTypeSystemPrompt(*type, fixture.taskTypes, type.name, [scratch.path], TaskAudience.agentic, false);
	};

	string[int] prompts;
	auto send = backend.host_.sendTaskMessage;
	backend.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
		const(ContentBlock)[] broadcastContent, const(CydoMeta)[] cydoMeta, string nonce, void delegate(TaskData*) commit) {
		assert(content.length == 1);
		prompts[tid] = content[0].text;
		return send(tid, target, claim, content, broadcastContent, cydoMeta, nonce, commit);
	};

	fixture.tasks[1].observeTurn();
	auto tools = new CydoToolsImpl(backend, "1", new RecordingEnricher, new ToolCallCancellation);
	auto specs = [TaskSpec("first", "child", "first request"), TaskSpec("second", "child", "second request")];
	Nullable!McpResult result;
	async(() => tools.createTasks(specs))
		.then((McpResult reply) { result = reply; }).ignoreResult();
	drainNextTicks();

	assert(result.isNull, result.isNull ? "" : result.get.text);
	assert(fixture.tasks[3].agentName == "codex-leaf");
	assert(fixture.tasks[4].agentName == "claude-leaf");
	assert(3 in prompts, fixture.tasks[3].resultText);
	assert(4 in prompts, fixture.tasks[4].resultText);
	assert(prompts[3].canFind("first request") && prompts[3].canFind(role), prompts[3]);
	assert(prompts[4].canFind("second request") && !prompts[4].canFind(role), prompts[4]);
	assert(backend.finalizeCompletedSubTask(3));
	assert(backend.finalizeCompletedSubTask(4));
	drainNextTicks();
	assert(!result.isNull && !result.get.isError);
	backend.onToolCallDelivered("1", result.get);
}

version (unittest) private void testPooledChildBatch(bool invalidSpec, bool failedBind)
{
	import cydo.domain.agents.pool_selection : PoolAllocator, PoolScoreError;
	import cydo.mcp.tools : CydoToolsImpl, TaskSpec;
	import cydo.protocol : PoolStrategy;
	import cydo.runtime.config : AgentConfig, AgentPoolConfig, CydoConfig, PoolSpec;

	auto scratch = TestDir("bi");
	auto fixture = new BatchInvariantFixture(scratch.path);
	fixture.taskTypes[1].agent = "pool";
	fixture.taskTypes[1].read_only = true;
	assert(fixture.persistence.createTask() == 1);
	assert(fixture.persistence.createTask() == 2);
	auto backend = fixture.makeBackend();
	backend.host_.treeReadOnlyForProject = (string) => ["child": true];
	backend.host_.resolveTaskAgent = (DjinjaTemplate requested, string parent, string workspace) =>
		resolveAgent(requested, parent, workspace);
	backend.host_.reserveTask = (string workspace, string project, string agentName) =>
		fixture.persistence.createTask(workspace, project, agentName);

	CydoConfig config;
	foreach (name; ["a", "b"])
		config.agents[name] = AgentConfig.init;
	config.agents.pools["pool"] = AgentPoolConfig(null, PoolSpec(["a", "b"], PoolStrategy.round_robin));
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(config.agents, 0));
	string[] events;
	enum refusal = "Pool score failed for the first child";
	backend.host_.bindTaskAgent = (int tid) {
		auto task = &fixture.tasks[tid];
		assert(task.agentName == "pool");
		events ~= "bind " ~ task.title;
		if (failedBind && task.title == "first")
			throw new PoolScoreError(refusal);
		task.agentName = allocator.allocate(task.agentName, null, 0);
		fixture.persistence.setAgentName(tid, task.agentName);
	};
	backend.host_.taskSystemPromptForMessage = (const TaskData* task, const(TaskTypeDef)*, Nullable!string) {
		events ~= "frame " ~ task.agentName;
		return null;
	};

	fixture.tasks[1].observeTurn();
	auto tools = new CydoToolsImpl(backend, "1", new RecordingEnricher, new ToolCallCancellation);
	auto specs = [TaskSpec("first", "child", "hello"),
		TaskSpec("second", invalidSpec ? "missing" : "child", "hello")];
	Nullable!McpResult result;
	async(() => tools.createTasks(specs))
		.then((McpResult reply) { result = reply; }).ignoreResult();
	drainNextTicks();

	if (invalidSpec)
	{
		assert(!result.isNull && result.get.isError && result.get.text.canFind("missing"));
		assert(events.length == 0 && fixture.wakeCalls == 0);
		assert(fixture.persistence.loadTasks().length == 2);
		return;
	}

	assert(result.isNull, result.isNull ? "" : result.get.text);
	if (failedBind)
	{
		assert(events == ["bind first", "bind second", "frame a"]);
		assert(fixture.tasks[3].status == TaskStatus.failed && fixture.tasks[3].failureText == refusal);
		assert(fixture.tasks[4].agentName == "a" && fixture.tasks[4].status == TaskStatus.active);
		assert(fixture.sendCalls == 1);
	}
	else
	{
		assert(events == ["bind first", "frame a", "bind second", "frame b"]);
		assert(fixture.tasks[3].agentName == "a" && fixture.tasks[4].agentName == "b");
		assert(fixture.sendCalls == 2);
		assert(backend.finalizeCompletedSubTask(3));
	}
	assert(backend.finalizeCompletedSubTask(4));
	drainNextTicks();
	assert(!result.isNull);
	if (failedBind)
		assert(result.get.structuredContent.json.canFind(refusal), result.get.text);
	backend.onToolCallDelivered("1", result.get);
}

@("A pooled child batch binds each member in spec order before framing")
unittest { testPooledChildBatch(false, false); }

@("An invalid second child prevents a pooled batch from binding any agent")
unittest { testPooledChildBatch(true, false); }

@("A child binding failure reports the error and the sibling still launches")
unittest { testPooledChildBatch(false, true); }

@("Handoff binds a pooled successor before framing")
unittest
{
	auto scratch = TestDir("bi");
	auto fixture = new BatchInvariantFixture(scratch.path);
	auto backend = restoreContinuationBatch(fixture, PendingContinuation(
		PendingContinuation.Kind.handoff, "continue", "successor prompt"));
	fixture.taskTypes[1].agent = "pool";
	backend.host_.resolveTaskAgent = (DjinjaTemplate requested, string parent, string workspace) =>
		resolveAgent(requested, parent, workspace);

	string[] events;
	backend.host_.bindTaskAgent = (int tid) {
		auto successor = &fixture.tasks[tid];
		assert(tid == 3 && successor.agentName == "pool");
		successor.agentName = "a";
		events ~= "bind";
	};
	backend.host_.taskSystemPromptForMessage = (const TaskData* task, const(TaskTypeDef)*, Nullable!string) {
		events ~= "frame " ~ task.agentName;
		return null;
	};

	backend.spawnContinuation(2);
	drainNextTicks();
	assert(events == ["bind", "frame a"]);
	assert(fixture.tasks[3].agentName == "a" && fixture.tasks[3].status == TaskStatus.active);
	assert(fixture.sendCalls == 1);
}

version (unittest) private enum unavailablePermissionReason = "Unknown configured agent: removed";

version (unittest) private WorkflowToolsBackend unavailablePermissionBackend(
	TaskData* task, ref string[] diagnostics)
{
	import cydo.agent.resolver : TaskAgentState;

	auto recorded = &diagnostics;
	return makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int tid) => task,
		permissionSettings: delegate PermissionSettings(const TaskData* td) {
			throw new TaskAgentUnavailable(TaskAgentState.unconfigured, unavailablePermissionReason);
		},
		appendTaskDiagnostic: (int tid, string subject, string reason) {
			assert(tid == task.tid && subject == "Permission denied");
			*recorded ~= reason;
		},
	));
}

@("Pre-tool-use denies and reports an unavailable agent")
unittest
{
	auto task = TaskData(1, "local", "/tmp");
	string[] diagnostics;
	auto backend = unavailablePermissionBackend(&task, diagnostics);
	auto ruling = backend.decidePreToolUse(task.tid, "Bash", JSONFragment(`{"command":"pwd"}`));
	assert(ruling.decision == ToolCallDecision.deny && ruling.denyReason == unavailablePermissionReason);
	assert(diagnostics == [unavailablePermissionReason]);
}

@("Permission escalation denies and reports an unavailable agent")
unittest
{
	auto task = TaskData(1, "local", "/tmp");
	string[] diagnostics;
	auto backend = unavailablePermissionBackend(&task, diagnostics);
	string decision;
	backend.decideToolPermission(task.tid, PermissionPrompt("call", "Bash",
		OwnedJSONFragment(`{"command":"pwd"}`), "",
		allowForSession: false, denyReason: true), PermissionEscalation.policyAsk)
		.then((string answer) { decision = answer; }).ignoreResult();
	drainNextTicks();
	assert(decision == makePermissionDenyJson(unavailablePermissionReason));
	assert(diagnostics == [unavailablePermissionReason]);
}

version (linux) @("UnsandboxedCommand denies and reports an unavailable agent")
unittest
{
	import std.file : tempDir;

	auto shellEnv = ScopedEnv(["SHELL": "/bin/sh"]);
	auto task = TaskData(1, "local", tempDir());
	task.unsandboxedCommandExecution = UnsandboxedCommandExecution.yes;
	string[] diagnostics;
	auto backend = unavailablePermissionBackend(&task, diagnostics);
	auto result = awaitCreateTaskResult(backend.handleUnsandboxedCommand("1", "pwd",
		"Print working directory", task.projectPath, 1, new ToolCallCancellation));
	assert(result.isError && result.text == unavailablePermissionReason);
	assert(diagnostics == [unavailablePermissionReason]);
}

@("Handoff asks the parent to answer a running child's presented question first")
unittest
{
	import std.algorithm : canFind;

	auto scratch = TestDir("ho");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	auto b = f.makeBackend();
	f.createHeldBatch(b, 1, [2]);
	auto qid = presentReminderTestQuestion(b, "2", "Which approach should I take?");
	assert(b.describeWait(1).batches[0].running == [2]);
	assert(b.presentedQuestionFor(1, 2) == qid);

	auto result = b.handleHandoff("1", "continue", "successor prompt");
	assert(result.isError);
	assert(result.text == format!(
		"Handoff cannot continue while sub-task question qid=%d is waiting for your answer. "
		~ "Use mcp__cydo__Answer(...) first, or mcp__cydo__SwitchMode if you need a different mode before answering."
	)(qid));
	auto waiter = TaskTypeDef(name: f.tasks[1].taskType);
	waiter.allow_wait_until = typeof(waiter.allow_wait_until)(true, true);
	b.host_.taskTypesForProject = path => [waiter];
	auto wait = awaitCreateTaskResult(b.handleWaitUntil("1", "marker", "exit 1",
		0, 0, false, new ToolCallCancellation));
	assert(wait.isError && wait.text.canFind("Use mcp__cydo__Answer(...) first"));
	assert(wait.text.canFind(format("qid=%s", qid)));
	assert(f.tasks[1].pendingContinuation is null);
}

@("Handoff lists outstanding subtask tids and the outgoing Ask qid without accepting")
unittest
{
	import std.algorithm : canFind;

	auto scratch = TestDir("ho");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.tasks[4] = TaskData(4, "local", f.projectPath);
	f.tasks[4].status = TaskStatus.active;
	f.tasks[4].firstSubmissionAccepted = true;
	auto b = f.makeBackend();
	f.createHeldBatch(b, 1, [2, 3]);
	b.handleAsk("1", new RecordingEnricher, "outstanding question", 4,
		new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	auto qid = b.presentedQuestionFor(4, 1);
	assert(qid > 0);

	auto result = b.handleHandoff("1", "continue", "successor prompt");
	assert(result.isError);
	assert(result.text == format!(
		"Handoff cannot continue while the following are outstanding:\n"
		~ "- subtask, tid=2\n"
		~ "- subtask, tid=3\n"
		~ "- unanswered question, qid=%d\n"
		~ "End your turn to wait for them first. Do not call Handoff before these are addressed."
	)(qid));
	auto waiter = TaskTypeDef(name: f.tasks[1].taskType);
	waiter.allow_wait_until = typeof(waiter.allow_wait_until)(true, true);
	b.host_.taskTypesForProject = path => [waiter];
	auto wait = awaitCreateTaskResult(b.handleWaitUntil("1", "marker", "exit 1",
		0, 0, false, new ToolCallCancellation));
	assert(wait.isError && wait.text.canFind("- subtask, tid=2") && wait.text.canFind("- subtask, tid=3"));
	assert(wait.text.canFind(format("- unanswered question, qid=%s", qid)));
	assert(f.tasks[1].pendingContinuation is null);
}

@("WaitUntil refuses a queued Ask answer that Handoff can carry")
unittest
{
	auto scratch = TestDir("ho");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[2].observeTurn();
	f.taskTypes[0].allow_wait_until = typeof(f.taskTypes[0].allow_wait_until)(true, true);
	auto b = f.makeBackend();
	b.host_.sessionForTask = (int tid) => null;
	b.host_.canWrite = (int tid, AgentSession target) => true;
	auto call = new RecordingEnricher;
	McpResult ask, question;
	b.handleAsk("1", call, "question to background", 2, new ToolCallCancellation)
		.then((McpResult result) { ask = result; }).ignoreResult();
	b.awaitEvent(2, new RecordingEnricher).then((McpResult result) { question = result; }).ignoreResult();
	drainNextTicks();
	auto qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
	b.onToolCallDelivered("2", question);

	assert(b.backgroundCarrier(1, call) is null);
	drainNextTicks();
	b.onToolCallDelivered("1", ask);
	b.handleAnswer("2", new RecordingEnricher, qid, "answer after backgrounding").ignoreResult();
	drainNextTicks();
	assert(b.describeWait(1) == CarrierWait(null, null, 1));

	auto wait = awaitCreateTaskResult(b.handleWaitUntil("1", "marker", "exit 1",
		0, 0, false, new ToolCallCancellation));
	assert(wait.isError && wait.text.canFind("workflow results or mailbox messages"), wait.text);
	assert(f.tasks[1].pendingContinuation is null);

	assert(!b.handleHandoff("1", "continue", "successor prompt").isError);
	assert(f.tasks[1].pendingContinuation !is null);
}

@("WaitUntil refuses a completed batch result that Handoff can carry")
unittest
{
	auto scratch = TestDir("ho");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	auto b = f.makeBackend();
	f.createHeldBatch(b, 1, [2]);
	assert(b.finalizeCompletedSubTask(2));
	drainNextTicks();
	assert(b.describeWait(1) == CarrierWait(null, null, 1));

	auto waiter = TaskTypeDef(name: f.tasks[1].taskType);
	waiter.allow_wait_until = typeof(waiter.allow_wait_until)(true, true);
	b.host_.taskTypesForProject = path => [waiter];
	auto wait = awaitCreateTaskResult(b.handleWaitUntil("1", "marker", "exit 1",
		0, 0, false, new ToolCallCancellation));
	assert(wait.isError && wait.text.canFind("workflow results"));
	assert(f.tasks[1].pendingContinuation is null);

	b.host_.taskTypesForProject = path => f.taskTypes;
	assert(!b.handleHandoff("1", "continue", "successor prompt").isError);
	assert(f.tasks[1].pendingContinuation !is null);
}

version (unittest) private enum OutstandingTurnCase { backgroundCycle, unobservableBackground, interactive, batchChild, askOnly, twoObligations, heldEnd, forceEnd, failed, background, unrelated, cycles, interactiveCycles, userOwnedCycles, continuationCycle, switchMode, stopAsk, claudeStopAsk, stopInteractive, reciprocalAsk, staleEndBatch, staleEndNative, staleEndMcp, unacceptedEndClaim, parkedEnd, lateEndBatch, pendingMcpEnd, withdrawnYield, withdrawnAlive, stoppedEnd, claudeStoppedEnd, stoppedForceEnd, stoppedCycle, lateBatch, lateAnswer, lateFailure, latePresentation, lateNonCarrier }

version (unittest) private enum StaleEndScan { pass, retry, fail }

version (unittest) private enum LateSettlement { alive, yield, end, keepWaiting }
version (unittest) private enum AnswererChange { none, fail, cancel, answer }

version (unittest) private void testCarrierlessTurn(OutstandingTurnCase scenario,
	void delegate(ref TaskData) checkHeldEnd = null, StaleEndScan staleScan = StaleEndScan.pass,
	bool interruptedSwitch = true, bool scanBeforeRelease = false,
	bool settleStaleAfterDelivery = false, bool withdrawDuringClaim = false,
	bool scanDuringTurn = false, bool rejectBeforeWithdrawal = false,
	bool withdrawBeforeScan = false, LateSettlement late = LateSettlement.alive,
	AnswererChange answererChange = AnswererChange.none, bool deferEndProbe = false)
{
	import ae.net.asockets : socketManager;
	import cydo.agent.session : BackgroundWork;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.protocol : TaskDiagnosticSeverity, TranslatedEvent;
	import cydo.runtime.config : CydoConfig;
	import cydo.workflow.sessions.disk_usage : DiskEvaluation;
	import cydo.workflow.sessions.task_runner : FollowUpExitRunner, GitMetadataLaunchFixture,
		YieldGateTestAgent, configureControllableSessionHost, gitMetadataTaskCatalog,
		withGitMetadataLaunchFixture;
	import cydo.workflow.sessions.yield_gates : YieldProbeInput, YieldGitProbes;
	import cydo.domain.tasks.yield_gate : diskCleanupGate, outputsGate, worktreeBranchGate;

	enum t = 2, parent = 1, child = 3, answerer = 4, interrupter = 5, secondInterrupter = 6, predecessor = 7;
	alias Case = OutstandingTurnCase;
	bool reciprocalAsk = scenario == Case.reciprocalAsk;
	bool stopAsk = scenario == Case.stopAsk || scenario == Case.claudeStopAsk;
	bool stoppedEnd = scenario == Case.stoppedEnd || scenario == Case.claudeStoppedEnd;
	bool stoppedCycle = scenario == Case.stoppedCycle;
	bool claudeInterruption = scenario == Case.claudeStopAsk || scenario == Case.claudeStoppedEnd;
	bool batchAfterScan = scenario == Case.staleEndBatch || scenario == Case.staleEndMcp;
	bool staleEnd = batchAfterScan || scenario == Case.staleEndNative || scenario == Case.unacceptedEndClaim
		|| scenario == Case.parkedEnd || scenario == Case.lateEndBatch || scenario == Case.pendingMcpEnd;
	bool askOnly = scenario == Case.askOnly || stopAsk || reciprocalAsk;
	bool batchChild = scenario == Case.batchChild || askOnly
		|| scenario == Case.twoObligations || scenario == Case.failed || scenario == Case.cycles
		|| scenario == Case.backgroundCycle
		|| scenario == Case.continuationCycle || scenario == Case.interactiveCycles
		|| scenario == Case.unrelated || scenario == Case.withdrawnYield || scenario == Case.latePresentation
		|| late == LateSettlement.yield;
	bool userOwned = scenario == Case.heldEnd || scenario == Case.forceEnd || scenario == Case.userOwnedCycles || staleEnd || late == LateSettlement.end;
	bool leaveAskOpen = askOnly || scenario == Case.twoObligations;
	bool cycles = scenario == Case.cycles || scenario == Case.backgroundCycle || scenario == Case.interactiveCycles || scenario == Case.userOwnedCycles
		|| scenario == Case.continuationCycle || stoppedCycle;
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-carrierless-idle", (GitMetadataLaunchFixture git) {
		auto f = new BatchInvariantFixture(git.root);
		foreach (tid; 1 .. 8)
		{
			assert(f.persistence.createTask("local", git.linkedCheckout) == tid);
			f.tasks[tid] = TaskData(tid, "local", git.linkedCheckout);
			f.tasks[tid].firstSubmissionAccepted = true;
			f.tasks[tid].status = TaskStatus.active;
			f.persistence.setStatus(tid, "active");
		}
		auto task = t in f.tasks;
		task.taskType = scenario == Case.switchMode ? "parent" : "runner";
		task.agentName = "fake";
		if (batchChild || userOwned)
		{
			task.relationType = "subtask";
			task.parentTid = parent;
		}
		if (scenario == Case.interactiveCycles || scenario == Case.stopInteractive)
		{
			TaskTypeDef interactiveType;
			interactiveType.name = "runner";
			interactiveType.agent = "fake";
			f.taskTypes ~= interactiveType;
			f.entryPointsByProject[task.projectPath] = [UserEntryPointDef("runner", "runner", "Runner")];
		}
		if (scenario == Case.continuationCycle)
		{
			task.relationType = "continuation";
			task.parentTid = predecessor;
			f.tasks[predecessor].relationType = "subtask";
			f.tasks[predecessor].parentTid = parent;
			f.tasks[predecessor].status = TaskStatus.completed;
			f.persistence.setStatus(predecessor, "completed");
		}
		if (userOwned)
			task.reopenTurnForUser();
		f.tasks[child].parentTid = t;
		f.tasks[child].relationType = "subtask";

		auto b = f.makeBackend();
		auto lifecycle = TaskLifecycle(
			getTask: (int tid) => tid in f.tasks,
			persistStatus: &f.persistence.setLifecycleStatus,
			onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
		);
		int transitions;
		void transition(int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange notice)
		{
			if (tid == t)
				++transitions;
			lifecycle.applyTransition(tid, from, to, notice);
		}
		b.host_.transitionTaskFrom = &transition;
		b.host_.transitionTask = (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange notice) {
			transition(tid, [from], to, notice);
		};
		b.host_.persistResultText = &f.persistence.setResultText;

		int aliveTurns, outputChecks, backgroundReminders, diskScans, gateRetries, diagnostics;
		auto pendingProbe = deferEndProbe ? new Promise!YieldGitProbes : null;
		auto pendingScan = new Promise!DiskEvaluation;
		auto nextScan = new Promise!DiskEvaluation;
		string[] deliveries, reminders;
		auto config = new CydoConfig;
		auto host = TaskSessionRunnerHost(
			getTask: lifecycle.getTask,
			currentConfig: () => config,
			taskTypeCatalog: gitMetadataTaskCatalog(git, "task_types:\n  runner: {disk_cleanup: {threshold_bytes: 1}}\n  parent: {disk_cleanup: {threshold_bytes: 1}}\n  child: {}\n"),
			hasLiveBatchOwner: &b.hasLiveBatchOwner,
			hasPendingChildQuestion: &b.hasPendingChildQuestion,
			hasOutstandingWork: &b.hasOutstandingWork,
			awaitsUserAnswer: &b.awaitsUserAnswer,
			breakWaitCycles: &b.breakWaitCycles,
			sendPendingChildAnswerReminder: &b.sendPendingChildAnswerReminder,
			sendBackgroundWorkReminder: (int tid, AgentSession target, const(BackgroundWork)[] work) {
				assert(tid == t && work.length == 1);
				backgroundReminders++;
				task.acceptTurn(task.claimTurn(TurnPurpose.aside));
			},
			onTaskTurnCompletedAlive: (int tid) {
				aliveTurns++;
				transition(tid, [TaskStatus.active, TaskStatus.waiting], TaskStatus.alive, TaskNotificationChange.preserve);
			},
			pump: &b.pump,
			spawnContinuation: &b.spawnContinuation,
			persistYieldedOutcome: &f.persistence.setYieldedOutcome,
			persistFailureText: &f.persistence.setFailureText,
			persistResultText: &f.persistence.setResultText,
			transitionTaskFrom: &transition,
			runYieldProbe: (YieldProbeInput input, YieldGitProbes delegate() job) {
				if (!input.nagged.contains(outputsGate))
					outputChecks++;
				return deferEndProbe ? pendingProbe : resolve(YieldGitProbes.init);
			},
			evaluateDiskUsage: (tid, baseline) {
				++diskScans;
				if (diskScans == 1 && (staleEnd || stoppedEnd))
					return pendingScan;
				if (diskScans == 2 && settleStaleAfterDelivery)
					return nextScan;
				return resolve(DiskEvaluation.init);
			},
			markYieldGateNagged: (int tid, string gate) {},
			requestYieldGateRetry: (int tid, GateFinding finding) { gateRetries++; },
			appendTaskDiagnostic: (int tid, string subject, string body, TaskDiagnosticSeverity severity) { diagnostics++; },
			taskDir: (const TaskData*) => git.root,
			resolveSharedTmpPath: (int tid) => git.root ~ "/shared-tmp",
			finalizeCompletedSubTask: &b.finalizeCompletedSubTask,
			recordChildTerminal: &b.recordChildTerminal,
		);
		auto agent = new YieldGateTestAgent;
		configureControllableSessionHost(host, agent);
		host.failSessionQuestionsOnExit = &b.failSessionQuestionsOnExit;
		auto runner = new FollowUpExitRunner(git.root, host);
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(t)));
		b.host_.correctAbortedToolCall = (int tid, AgentSession target, string correction) {
			assert(tid == t && target is runner.sessionForTask(t) && correction.length > 0);
			return resolve();
		};
		b.host_.sessionForTask = &runner.sessionForTask;
		b.host_.canWrite = &runner.canWrite;
		auto fixtureWake = b.host_.wakeSession;
		b.host_.wakeSession = (int tid, TaskWakeWrite write) =>
			tid == t ? runner.wakeSession(tid, write) : fixtureWake(tid, write);
		b.host_.sendPreparedKnownSystemMessage = (int tid, AgentSession target, TurnClaim claim,
			const(ContentBlock)[] content, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
			assert(runner.sessionForTask(tid) is target);
			f.sentTids ~= tid;
			foreach (block; content)
				deliveries ~= block.text;
			auto recipient = tid in f.tasks;
			if (recipient.status != TaskStatus.active)
				transition(tid, [TaskStatus.waiting, TaskStatus.alive, TaskStatus.completed],
					TaskStatus.active, TaskNotificationChange.preserve);
			return resolve(receiveForTest(recipient, claim, SubmissionOutcome(), true, commit));
		};

		McpResult[] parentResults, asks, taskResults;
		if (batchChild)
		{
			f.tasks[parent].observeTurn();
			b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(t)], new ToolCallCancellation)
				.then((McpResult result) { parentResults ~= result; }).ignoreResult();
		}
		runner.resumeTask(t).ignoreResult();
		drainNextTicks();
		auto originalSession = agent.session;
		task.agentSessionId = "carrierless-idle-session";
		{
			ResolvedSandbox sandbox;
			sandbox.sharedTmpPath = host.resolveSharedTmpPath(t);
			task.installLaunch(testLaunch(sandbox: sandbox).launch);
		}
		int answererSettles;
		b.host_.resettleIdle = (int tid) {
			if (tid == t)
				++answererSettles;
			runner.resettleIdle(tid);
		};
		void completeScan()
		{
			if (staleScan == StaleEndScan.fail)
				pendingScan.reject(new Exception("obsolete disk scan failed"));
			else
			{
				DiskEvaluation evaluation;
				if (staleScan == StaleEndScan.retry)
					evaluation.usage.totalBytes = 1;
				pendingScan.fulfill(evaluation);
			}
		}
		void assertRepeatSettlement()
		{
			auto status = task.status;
			auto before = [transitions, aliveTurns, outputChecks, backgroundReminders, diskScans, gateRetries, diagnostics];
			auto sent = f.sentTids.length;
			auto busy = task.turns.busy;
			auto closed = originalSession.inputClosed;
			foreach (_; 0 .. 3)
				runner.resettleIdle(t);
			drainNextTicks();
			assert(task.status == status && task.turns.busy == busy && originalSession.inputClosed == closed);
			assert(before == [transitions, aliveTurns, outputChecks, backgroundReminders, diskScans, gateRetries, diagnostics]);
			assert(f.sentTids.length == sent);
		}
		if (scenario == Case.lateNonCarrier)
		{
			task.acceptTurn(task.claimTurn(TurnPurpose.mainWork));
			auto abandoned = new ToolCallCancellation;
			abandoned.cancel();
			b.registerBatchAndAwait("2", new RecordingEnricher, [LaunchedTask(child)], abandoned).ignoreResult();
			drainNextTicks();
			McpResult[] responses;
			b.handleAsk("2", new RecordingEnricher, "self Ask validation error", t, new ToolCallCancellation)
				.then((McpResult result) { responses ~= result; }).ignoreResult();
			drainNextTicks();
			assert(responses.length == 1 && responses[0].isError && responses[0].settleDelivery is null);
			assert(b.hasOutstandingWork(t));

			originalSession.result(false, "ended with unfinished child work");
			drainNextTicks();
			assert(task.turns.quiescent && !task.turns.owed.isNull && task.status == TaskStatus.waiting);
			assertRepeatSettlement();

			auto before = transitions;
			b.onToolCallDelivered("2", responses[0]);
			drainNextTicks();
			import std.conv : text;
			assert(task.status == TaskStatus.waiting,
				text("noncarrier acknowledgement changed the idle task from waiting to ", task.status));
			assert(transitions == before && aliveTurns == 0 && !originalSession.inputClosed);
			assertRepeatSettlement();
			return;
		}
		if (scenario == Case.lateBatch || scenario == Case.lateAnswer
			|| scenario == Case.lateFailure || scenario == Case.latePresentation)
		{
			bool incomingQuestion = scenario == Case.latePresentation;
			task.acceptTurn(task.claimTurn(TurnPurpose.mainWork));

			if (late == LateSettlement.keepWaiting)
			{
				auto abandoned = new ToolCallCancellation;
				abandoned.cancel();
				b.registerBatchAndAwait("2", new RecordingEnricher, [LaunchedTask(secondInterrupter)], abandoned).ignoreResult();
				drainNextTicks();
			}
			if (late == LateSettlement.end)
			{
				runner.requestTaskEnd(t);
				assert(task.turns.endRequested && diskScans == 0);
			}
			McpResult[] childAnswers;
			void collect(McpResult result) { taskResults ~= result; }
			if (scenario == Case.lateBatch || incomingQuestion)
			{
				b.registerBatchAndAwait("2", new RecordingEnricher, [LaunchedTask(child)], new ToolCallCancellation)
					.then(&collect).ignoreResult();
				drainNextTicks();
				assert(taskResults.length == 0 && task.status == TaskStatus.waiting);
				if (incomingQuestion)
				{
					b.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim,
						const(ContentBlock)[] content, const(ContentBlock)[] broadcastContent,
						const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
						assert(tid == t && target is originalSession && content.length == 1 && commit is null);
						reminders ~= content[0].text;
						task.acceptTurn(claim);
						return resolve(SubmissionOutcome());
					};
					b.handleAsk("3", new RecordingEnricher, "late child question", t, new ToolCallCancellation)
						.then((McpResult result) { childAnswers ~= result; }).ignoreResult();
				}
				else
				{
					f.tasks[child].resultText = "late batch delivery";
					assert(b.finalizeCompletedSubTask(child));
				}
			}
			else
			{
				b.handleAsk("2", new RecordingEnricher, "outgoing question", answerer, new ToolCallCancellation)
					.then(&collect).ignoreResult();
				drainNextTicks();
				auto qid = b.presentedQuestionFor(answerer, t);
				assert(qid > 0 && taskResults.length == 0 && task.status == TaskStatus.waiting);
				if (scenario == Case.lateAnswer)
					b.handleAnswer("4", new RecordingEnricher, qid, "late answer delivery").ignoreResult();
				else
					b.failSessionQuestionsOnExit(answerer, false);
			}
			drainNextTicks();
			assert(taskResults.length == 1);
			auto delivery = taskResults[0];
			switch (scenario)
			{
			default: assert(0);
			case Case.lateBatch:
				assert(!delivery.isError && delivery.text.canFind("late batch delivery"));
				break;
			case Case.lateAnswer:
				assert(!delivery.isError && parseMailboxIncomingEvent!AnswerResult(delivery).message == "late answer delivery");
				break;
			case Case.lateFailure:
				assert(delivery.isError && delivery.text.canFind("Session ended while waiting for Ask response"));
				break;
			case Case.latePresentation:
				assert(!delivery.isError && parseMailboxIncomingEvent!QuestionResult(delivery).tid == child);
				assert(b.presentedQuestionFor(t, child) == 0);
				break;
			}

			auto sentBeforeTurnEnd = deliveries.length;
			// The agent ends its turn after receiving the tool reply, before
			// the transport acknowledges delivery to the backend.
			originalSession.result(false, "turn ended before delivery commit");
			drainNextTicks();
			assert(task.turns.quiescent && !task.turns.owed.isNull && task.status == TaskStatus.waiting);
			assert(aliveTurns == 0 && outputChecks == 0 && reminders.length == 0 && deliveries.length == sentBeforeTurnEnd);
			assertRepeatSettlement();

			auto focusHints = f.focusHints.length;
			auto transitionsBeforeCommit = transitions;
			b.onToolCallDelivered("2", delivery);
			if (answererChange != AnswererChange.none)
			{
				// Suppress the presentation's queued re-entry so the mutation
				// itself must notify both owners.
				b.host_.resettleIdle = (int) {};
				drainNextTicks();
				b.host_.resettleIdle = (int tid) {
					if (tid == t)
						++answererSettles;
					runner.resettleIdle(tid);
				};
				assert(task.turns.quiescent && reminders.length == 0);
				auto qid = parseMailboxIncomingEvent!QuestionResult(delivery).qid;
				assert(b.presentedQuestionFor(t, child) == qid);
				auto before = answererSettles;
				final switch (answererChange)
				{
				case AnswererChange.none: assert(0);
				case AnswererChange.fail:
					b.failSessionQuestionsOnExit(t, false);
					break;
				case AnswererChange.cancel:
					transition(child, [TaskStatus.waiting], TaskStatus.completed, TaskNotificationChange.preserve);
					break;
				case AnswererChange.answer:
					b.handleAnswer("2", new RecordingEnricher, qid, "answered elsewhere").ignoreResult();
					break;
				}
				drainNextTicks();
				assert(answererSettles > before && b.presentedQuestionFor(t, child) == 0);
				assert(task.status == TaskStatus.waiting && task.turns.quiescent && !task.turns.owed.isNull);
				assert(reminders.length == 0 && aliveTurns == 0 && outputChecks == 0);
				assertRepeatSettlement();

				return;
			}
			drainNextTicks();
			if (late == LateSettlement.end || late == LateSettlement.yield)
			{
				assert(originalSession.inputClosed && aliveTurns == 0 && !b.hasOutstandingWork(t));
				assert(diskScans == (late == LateSettlement.end ? 1 : 0));
				assert(task.turns.yielded == (late == LateSettlement.yield));
				assert(parentResults.length == 0 && reminders.length == 0);
				assertRepeatSettlement();
				originalSession.exit(0);
				socketManager.loop();
				assert(task.status == TaskStatus.completed && runner.sessionForTask(t) is null && task.turns.owed.isNull);
				assert(outputChecks == 1 && parentResults.length == (late == LateSettlement.yield ? 1 : 0));
				assert(diagnostics == 0 && gateRetries == 0 && aliveTurns == 0);
				assertRepeatSettlement();
				return;
			}
			if (late == LateSettlement.keepWaiting)
			{
				assert(task.status == TaskStatus.waiting && task.turns.quiescent && b.hasOutstandingWork(t));
				assert(!task.turns.owed.isNull && aliveTurns == 0 && !originalSession.inputClosed);
				import std.conv : text;
				assert(transitions == transitionsBeforeCommit,
					text("late delivery caused ", transitions - transitionsBeforeCommit,
						" status transitions without opening a turn or releasing the hold"));
				assertRepeatSettlement();
				return;
			}
			if (incomingQuestion)
			{
				auto qid = parseMailboxIncomingEvent!QuestionResult(delivery).qid;
				assert(b.presentedQuestionFor(t, child) == qid);
				assert(reminders.length == 1 && reminders[0].canFind("late child question"),
					"presentation commit must break the wait cycle without another agent event");
				assert(task.turns.turnPurpose == TurnPurpose.aside && childAnswers.length == 0);
				b.handleAnswer("2", new RecordingEnricher, qid, "reply after reminder").ignoreResult();
				drainNextTicks();
				assert(childAnswers.length == 1 && !childAnswers[0].isError);
				assert(parseMailboxIncomingEvent!AnswerResult(childAnswers[0]).message == "reply after reminder");
				b.onToolCallDelivered("3", childAnswers[0]);
				originalSession.result(false, "child answered");
				drainNextTicks();
				assert(task.turns.quiescent && task.status == TaskStatus.waiting);
				assertRepeatSettlement();
				assert(reminders.length == 1 && childAnswers.length == 1 && parentResults.length == 0);
				assert(aliveTurns == 0 && outputChecks == 0 && !originalSession.inputClosed);
			}
			else
			{
				assert(task.status == TaskStatus.alive && aliveTurns == 1 && task.turns.owed.isNull,
					"delivery commit must settle the held turn without another agent event");
				assert(task.resultText == "turn ended before delivery commit" && !b.hasOutstandingWork(t));
				assertRepeatSettlement();
				assert(f.focusHints.length == focusHints + (scenario == Case.lateAnswer ? 0 : 1));
			}
			assert(taskResults.length == 1 && deliveries.length == sentBeforeTurnEnd);
			return;
		}
		if (scenario == Case.parkedEnd || scenario == Case.withdrawnYield || scenario == Case.withdrawnAlive)
		{
			if (scenario == Case.parkedEnd)
			{
				runner.requestTaskEnd(t);
				drainNextTicks();
				assert(diskScans == 1);
				assertRepeatSettlement();
			}
			auto fixtureClaim = b.host_.claimTurn;
			b.host_.claimTurn = (int tid, TurnPurpose purpose) =>
				tid == t ? runner.claimTurn(tid, purpose) : fixtureClaim(tid, purpose);
			b.host_.settleClaim = &runner.settleClaim;
			auto refused = new Promise!SubmissionOutcome;
			b.host_.sendPreparedKnownSystemMessage = (int tid, AgentSession target, TurnClaim claim,
				const(ContentBlock)[] content, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) => refused;
			b.handleAsk("5", new RecordingEnricher, "park this question", t, new ToolCallCancellation).ignoreResult();
			drainNextTicks();
			assert(task.turns.busy && !task.turns.turnOpen);
			if (scenario == Case.parkedEnd && scanBeforeRelease)
			{
				completeScan();
				drainNextTicks();
			}
			refused.fulfill(SubmissionOutcome(new Exception("mailbox submission refused")));
			drainNextTicks();
			assert(task.status == TaskStatus.waiting && task.turns.quiescent && b.mailbox(t).parked);
			if (scenario == Case.parkedEnd && !scanBeforeRelease && !withdrawBeforeScan)
			{
				completeScan();
				drainNextTicks();
			}
			assert(runner.writableSession(t) is originalSession && gateRetries == 0 && diagnostics == 0);
			assertRepeatSettlement();
			if (scenario == Case.parkedEnd && staleScan != StaleEndScan.pass)
				return; // A current scan must hold while the refused question is parked.
			if (scenario == Case.withdrawnAlive)
			{
				originalSession.outputCallback(TranslatedEvent(`{"type":"turn/working"}`, null));
				originalSession.result(false, "finished after the refused delivery");
				drainNextTicks();
				assert(!task.turns.owed.isNull);
				assertRepeatSettlement();
				assert(!task.turns.owed.isNull);
			}

			auto browserClaim = withdrawDuringClaim ? runner.claimTurn(t, TurnPurpose.userWork) : null;
			void rejectBrowser()
			{
				assert(task.status == TaskStatus.waiting && task.turns.busy && !task.turns.turnOpen);
				runner.settleClaim(t, browserClaim, SubmissionOutcome(new Exception("browser submission rejected")));
				drainNextTicks();
			}
			if (rejectBeforeWithdrawal)
			{
				rejectBrowser();
				assert(b.hasOutstandingWork(t) && !originalSession.inputClosed);
				if (scenario == Case.withdrawnAlive)
					assert(!task.turns.owed.isNull);
			}
			transition(interrupter, [TaskStatus.waiting], TaskStatus.completed, TaskNotificationChange.preserve);
			drainNextTicks();
			assert(!b.hasOutstandingWork(t));
			if (browserClaim !is null && !rejectBeforeWithdrawal)
				rejectBrowser();
			if (scenario == Case.withdrawnAlive)
			{
				assert(task.status == TaskStatus.alive && aliveTurns == 1 && !originalSession.inputClosed);
				assert(task.turns.owed.isNull);
				assertRepeatSettlement();
				return;
			}
			if (withdrawBeforeScan)
			{
				assert(runner.writableSession(t) is originalSession && diskScans == 1);
				completeScan();
				drainNextTicks();
			}
			assert(originalSession.inputClosed);
			assertRepeatSettlement();
			originalSession.exit(0);
			socketManager.loop();
			assert(task.status == TaskStatus.completed && outputChecks == 1);
			assert(parentResults.length == (scenario == Case.withdrawnYield ? 1 : 0));
			return;
		}
		if (staleEnd)
		{
			runner.requestTaskEnd(t);
			drainNextTicks();
			assert(diskScans == (deferEndProbe ? 0 : 1)
				&& task.turns.endRequested && task.turns.quiescent);
			if (deferEndProbe)
			{
				auto claim = runner.claimTurn(t, TurnPurpose.aside);
				assert(task.turns.busy && !task.turns.turnOpen);
				pendingProbe.fulfill(YieldGitProbes(missingOutputs: "missing report"));
				drainNextTicks();
				assert(gateRetries == 0 && runner.writableSession(t) is originalSession);
				runner.settleClaim(t, claim, SubmissionOutcome(new Exception("submission rejected")));
				drainNextTicks();
				assert(gateRetries == 1 && diskScans == 0 && diagnostics == 0);
				assert(runner.writableSession(t) is originalSession);
				runner.requestTaskEnd(t);
				drainNextTicks();
				originalSession.exit(0);
				socketManager.loop();
				return;
			}
			if (scenario == Case.unacceptedEndClaim)
			{
				auto claim = runner.claimTurn(t, TurnPurpose.aside);
				assert(task.turns.busy && !task.turns.turnOpen);
				pendingScan.fulfill(DiskEvaluation.init);
				drainNextTicks();
				assert(runner.writableSession(t) is originalSession && diagnostics == 0);
				runner.settleClaim(t, claim, SubmissionOutcome(new Exception("submission rejected")));
				drainNextTicks();
				assert(diskScans == 1 && originalSession.inputClosed);
				originalSession.exit(0);
				socketManager.loop();
				assert(task.status == TaskStatus.completed);
				return;
			}

			if (scenario == Case.lateEndBatch || scenario == Case.pendingMcpEnd)
			{
				if (scenario == Case.lateEndBatch && scanBeforeRelease)
				{
					completeScan();
					drainNextTicks();
					assert(originalSession.inputClosed && diskScans == 1 && gateRetries == 0 && diagnostics == 0);
				}
				auto claim = scenario == Case.pendingMcpEnd ? runner.claimTurn(t, TurnPurpose.aside) : null;
				auto cancellation = new ToolCallCancellation;
				if (claim is null)
					cancellation.cancel();
				else
					assert(!task.turns.quiescent && !task.turns.turnOpen); // MCP admission skips observeTurn.
				auto statusBeforeRegistration = task.status;
				b.registerBatchAndAwait("2", new RecordingEnricher, [LaunchedTask(child)], cancellation).ignoreResult();
				drainNextTicks();
				assert(b.hasOutstandingWork(t) && !task.turns.turnOpen);
				if (scenario == Case.lateEndBatch && scanBeforeRelease)
				{
					assert(originalSession.inputClosed && diskScans == 1 && gateRetries == 0 && diagnostics == 0);
					originalSession.exit(0);
					socketManager.loop();
					assert(task.status == TaskStatus.completed);
					return;
				}
				if (claim !is null && !scanBeforeRelease)
					runner.settleClaim(t, claim, SubmissionOutcome(new Exception("submission rejected")));
				completeScan();
				drainNextTicks();
				if (claim !is null && scanBeforeRelease)
					runner.settleClaim(t, claim, SubmissionOutcome(new Exception("submission rejected")));
				drainNextTicks();
				assert(runner.writableSession(t) is originalSession && task.turns.endRequested);
				assert(diskScans == 1 && gateRetries == 0 && diagnostics == 0);
				if (scenario == Case.lateEndBatch)
					assert(task.turns.owed.isNull && task.status == TaskStatus.waiting
						&& task.turns.idleWaitingOnCydo);
				return;
			}

			enum working = TranslatedEvent(`{"type":"turn/working"}`, null);
			void completeWhileBusy()
			{
				assert(task.turns.turnOpen);
				completeScan();
				drainNextTicks();
				assert(runner.writableSession(t) is originalSession && diskScans == 1);
				assert(gateRetries == 0 && diagnostics == 0);
				assertRepeatSettlement();
			}
			if (batchAfterScan)
			{
				auto claimTurn = b.host_.claimTurn;
				b.host_.claimTurn = (int tid, TurnPurpose purpose) =>
					tid == t ? runner.claimTurn(tid, purpose) : claimTurn(tid, purpose);
				if (scenario == Case.staleEndMcp)
				{
					// MCP admission opens the ledger before native output arrives.
					assert(task.turns.quiescent && task.observeTurn());
					originalSession.outputCallback(working);
				}
				else
				{
					b.handleAsk("5", new RecordingEnricher, "wake the task during End", t,
						new ToolCallCancellation).ignoreResult();
					drainNextTicks();
					assert(task.turns.turnOpen && deliveries[$ - 1].canFind("wake the task during End"));
					transition(interrupter, [TaskStatus.waiting], TaskStatus.completed, TaskNotificationChange.preserve);
				}

				McpResult[] childQuestions;
				b.registerBatchAndAwait("2", new RecordingEnricher, [LaunchedTask(child)], new ToolCallCancellation)
					.then((McpResult result) { childQuestions ~= result; }).ignoreResult();
				drainNextTicks();
				b.handleAsk("3", new RecordingEnricher, "release the Task carrier", t,
					new ToolCallCancellation).ignoreResult();
				drainNextTicks();
				assert(childQuestions.length == 1 && parseMailboxIncomingEvent!QuestionResult(childQuestions[0]).tid == child);
				b.onToolCallDelivered("2", childQuestions[0]);
				if (scanDuringTurn)
					completeWhileBusy();
				originalSession.result(false, "waiting for the batch");
			}
			else
			{
				originalSession.outputCallback(working);
				originalSession.runningBackgroundWork = [BackgroundWork("native", "running command")];
				originalSession.result(false, "native work started");
				drainNextTicks();
				assert(backgroundReminders == 1);
				if (scanDuringTurn)
					completeWhileBusy();
				originalSession.result(false, "waiting for native work");
			}
			drainNextTicks();
			assert(task.status == TaskStatus.waiting && task.turns.quiescent);

			assert(!task.turns.owed.isNull);
			assertRepeatSettlement();
			assert(!task.turns.owed.isNull);
			if (!settleStaleAfterDelivery && !scanDuringTurn)
				completeScan();
			drainNextTicks();
			assert(runner.writableSession(t) is originalSession && task.turns.endRequested);
			assert(task.status == TaskStatus.waiting && diskScans == 1 && gateRetries == 0 && diagnostics == 0);

			if (batchAfterScan)
			{
				f.tasks[child].resultText = "batch delivered after stale End scan";
				assert(b.finalizeCompletedSubTask(child));
				drainNextTicks();
				assert(deliveries[$ - 1].canFind("batch delivered after stale End scan"));
			}
			else
			{
				originalSession.runningBackgroundWork = [];
				originalSession.outputCallback(working);
			}
			originalSession.result(false, "work done");
			drainNextTicks();
			if (settleStaleAfterDelivery)
			{
				assert(diskScans == 2 && !originalSession.inputClosed);
				completeScan();
				drainNextTicks();
				assert(runner.writableSession(t) is originalSession && task.turns.endRequested);
				assert(gateRetries == 0 && diagnostics == 0 && diskScans == 2);
				nextScan.fulfill(DiskEvaluation.init);
				drainNextTicks();
			}
			assert(originalSession.inputClosed && diskScans == 2 && gateRetries == 0 && diagnostics == 0);
			originalSession.exit(0);
			socketManager.loop();
			assert(task.status == TaskStatus.completed && runner.sessionForTask(t) is null);
			return;
		}
		task.acceptTurn(task.claimTurn(userOwned ? TurnPurpose.userWork : TurnPurpose.mainWork));

		b.handleAsk("2", new RecordingEnricher, "outgoing question", answerer, new ToolCallCancellation)
			.then((McpResult result) { asks ~= result; }).ignoreResult();
		drainNextTicks();
		auto qid = b.presentedQuestionFor(answerer, t);
		assert(qid > 0 && asks.length == 0 && task.status == TaskStatus.waiting);

		// The incoming question releases the first carrier in the same agent turn.
		McpResult[] incomingAskResults;
		b.handleAsk(reciprocalAsk ? "4" : "5", new RecordingEnricher, "release the Ask carrier", t,
			new ToolCallCancellation)
			.then((McpResult result) { incomingAskResults ~= result; }).ignoreResult();
		drainNextTicks();
		assert(asks.length == 1 && parseMailboxIncomingEvent!QuestionResult(asks[0]).tid == (reciprocalAsk ? answerer : interrupter));
		b.onToolCallDelivered("2", asks[0]);
		// Keep the first question open in the C1 cases. It is older than
		// the cycle questions and its asker is outside the wait set.
		if (!cycles && !reciprocalAsk && scenario != Case.unrelated)
			transition(interrupter, [TaskStatus.waiting], TaskStatus.completed, TaskNotificationChange.preserve);

		McpResult[] childAnswers, secondChildAnswers;
		auto unrelatedQid = parseMailboxIncomingEvent!QuestionResult(asks[0]).qid;
		int childQid, secondChildQid;
		if (!askOnly)
		{
			if (cycles)
				f.tasks[secondInterrupter].parentTid = t;
			auto children = cycles ? [LaunchedTask(child), LaunchedTask(secondInterrupter)] : [LaunchedTask(child)];
			b.registerBatchAndAwait("2", new RecordingEnricher, children, new ToolCallCancellation)
				.then((McpResult result) { taskResults ~= result; }).ignoreResult();
			drainNextTicks();
			assert(taskResults.length == 0 && task.status == TaskStatus.waiting);

			if (cycles)
				b.handleAsk("3", new RecordingEnricher, "first cycle", t, new ToolCallCancellation)
					.then((McpResult result) { childAnswers ~= result; }).ignoreResult();
			else if (leaveAskOpen)
				b.handleAsk("6", new RecordingEnricher, "release the Task carrier", t, new ToolCallCancellation).ignoreResult();
			else
				b.handleAnswer("4", new RecordingEnricher, qid, "the answer").ignoreResult();
			drainNextTicks();
			assert(taskResults.length == 1 && !taskResults[0].isError);
			if (cycles)
				childQid = parseMailboxIncomingEvent!QuestionResult(taskResults[0]).qid;
			else if (leaveAskOpen)
				assert(parseMailboxIncomingEvent!QuestionResult(taskResults[0]).tid == secondInterrupter);
			else
			{
				import std.json : parseJSON;

				auto payload = parseJSON(taskResults[0].text);
				assert(payload.object.length == 2 && payload["result"]["note"].str.length > 0);
				auto outcome = payload["result"];
				outcome.object.remove("note");
				assert(outcome == parseJSON(format!(`{"tasks":[%d],"status":"in_progress"}`)(child)));
				auto expectedAnswer = toJson(AnswerResult("answered", answerer, qid,
					f.tasks[answerer].title, "the answer", null));
				assert(payload["incoming_event"] == parseJSON(expectedAnswer));
			}
			b.onToolCallDelivered("2", taskResults[0]);
			if (leaveAskOpen)
				transition(secondInterrupter, [TaskStatus.waiting], TaskStatus.completed, TaskNotificationChange.preserve);

			if (cycles)
			{
				McpResult[] incoming;
				b.awaitEvent(t, new RecordingEnricher)
					.then((McpResult result) { incoming ~= result; }).ignoreResult();
				b.handleAsk("6", new RecordingEnricher, "second cycle", t, new ToolCallCancellation)
					.then((McpResult result) { secondChildAnswers ~= result; }).ignoreResult();
				drainNextTicks();
				assert(incoming.length == 1 && !incoming[0].isError);
				secondChildQid = parseMailboxIncomingEvent!QuestionResult(incoming[0]).qid;
				b.onToolCallDelivered("2", incoming[0]);
				// Resolved on a carrier so the wait set now consists only of
				// the two child slots.
				b.awaitEvent(t, new RecordingEnricher)
					.then((McpResult result) { incoming ~= result; }).ignoreResult();
				b.handleAnswer("4", new RecordingEnricher, qid, "the answer").ignoreResult();
				drainNextTicks();
				assert(incoming.length == 2 && parseMailboxIncomingEvent!AnswerResult(incoming[1]).qid == qid);
				b.onToolCallDelivered("2", incoming[1]);
			}
		}
		if (cycles || reciprocalAsk)
		{
			b.host_.sendTaskMessage = (int tid, AgentSession target, TurnClaim claim,
				const(ContentBlock)[] content, const(ContentBlock)[] broadcastContent,
				const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
				assert(tid == t && target is originalSession && content.length == 1 && commit is null);
				reminders ~= content[0].text;
				task.acceptTurn(claim);
				return resolve(SubmissionOutcome());
			};
		}

		assert(t !in b.carriers_ && task.status == TaskStatus.active);
		assert(b.describeWait(t).batches.length == (askOnly ? 0 : 1));
		assert(b.describeWait(t).questions.length == (leaveAskOpen ? 1 : 0));
		if (scenario == Case.backgroundCycle)
		{
			task.worktreeTid = t;
			f.tasks[child].worktreeTid = t;
			originalSession.runningBackgroundWork = [BackgroundWork("native", "running command")];
		}
		if (scenario == Case.unobservableBackground)
			originalSession.observesBackgroundWork = false;
		if (scenario == Case.background || scenario == Case.unobservableBackground)
			originalSession.runningBackgroundWork = [BackgroundWork("native", "running command")];
		if (scenario == Case.switchMode)
			assert(!b.handleSwitchMode("2", "keep").isError);
		bool stop = stopAsk || scenario == Case.stopInteractive || stoppedEnd || scenario == Case.stoppedForceEnd || stoppedCycle;
		if (stop)
			runner.interruptTask(t);
		if (claudeInterruption)
			originalSession.outputCallback(TranslatedEvent(
				`{"type":"turn/result","subtype":"error_during_execution","is_error":true,"end_reason":"interrupted"}`, null));
		else if (stop || (scenario == Case.switchMode && interruptedSwitch))
			originalSession.outputCallback(TranslatedEvent(
				`{"type":"turn/result","subtype":"interrupted","end_reason":"interrupted"}`, null));
		else
			originalSession.result(scenario == Case.failed, "first report");
		drainNextTicks();
		if (scenario == Case.unobservableBackground)
			assert(backgroundReminders == 0);

		if (stoppedCycle)
		{
			assert(task.status == TaskStatus.alive && reminders.length == 0);
			assert(b.hasOutstandingWork(t) && !originalSession.inputClosed);

			runner.requestTaskEnd(t);
			drainNextTicks();
		}

		if (stoppedEnd || scenario == Case.stoppedForceEnd)
		{
			assert(task.status == TaskStatus.alive && b.hasOutstandingWork(t));
			runner.requestTaskEnd(t);
			drainNextTicks();
			assert(task.turns.endRequested && task.status != TaskStatus.completed);
			assert(b.hasOutstandingWork(t) && diskScans == 0 && !originalSession.inputClosed);

			if (scenario == Case.stoppedForceEnd)
			{
				runner.requestTaskEnd(t);
				drainNextTicks();
				assert(originalSession.inputClosed && b.hasOutstandingWork(t) && diskScans == 0);
			}
			else
			{
				auto sendsBefore = f.sentTids.length;
				f.tasks[child].resultText = "child finishes after Stop and End";
				assert(b.finalizeCompletedSubTask(child));
				drainNextTicks();
				assert(f.sentTids[sendsBefore .. $] == [t] && deliveries[$ - 1].canFind("child finishes after Stop and End"));
				assert(agent.session is originalSession && task.turns.turnOpen);
				assert(diskScans == 0 && !originalSession.inputClosed);

				originalSession.result(false, "after delivery");
				drainNextTicks();
				assert(diskScans == 1 && !originalSession.inputClosed);
				pendingScan.fulfill(DiskEvaluation.init);
				drainNextTicks();
				assert(originalSession.inputClosed && diskScans == 1);
			}
			originalSession.exit(0);
			socketManager.loop();
			assert(task.status == TaskStatus.completed && runner.sessionForTask(t) is null);
			return;
		}

		if (scenario == Case.switchMode)
		{
			assert(originalSession.inputClosed && task.pendingContinuation !is null);
			assert(task.turns.interrupted == interruptedSwitch);
			originalSession.exit(0);
			socketManager.loop();
			assert(task.taskType == "child" && task.pendingContinuation is null);
			assert(b.hasOutstandingWork(t) && runner.sessionForTask(t) !is originalSession);
			agent.session.result(false, "successor ready");
			drainNextTicks();
			assert(task.status == TaskStatus.waiting);
			f.tasks[child].resultText = "batch for switched mode";
			assert(b.finalizeCompletedSubTask(child));
			drainNextTicks();
			assert(deliveries[$ - 1].canFind("batch for switched mode"));
			assert(task.turns.turnPurpose == TurnPurpose.mainWork);
			return;
		}

		if (stopAsk)
		{
			assert(originalSession.inputClosed && parentResults.length == 0);
			originalSession.exit(0);
			socketManager.loop();
			assert(task.status == TaskStatus.completed && runner.sessionForTask(t) is null);
			assert(parentResults.length == 1 && !parentResults[0].isError);
			auto report = parseMailboxIncomingEvent!BatchResultEnvelope(parentResults[0]).tasks[0].json.jsonParse!TaskResult;
			assert(report.tid == t && report.status == "success" && report.summary.length == 0);
			McpResult late;
			b.handleAnswer("4", new RecordingEnricher, qid, "late answer")
				.then((McpResult result) { late = result; }).ignoreResult();
			drainNextTicks();
			assert(late.isError && late.text == format!"Question %d was cancelled: the asking task has ended"(qid));
			return;
		}
		if (scenario == Case.failed)
		{
			assert(originalSession.inputClosed && !task.turns.yielded);
			originalSession.exit(0);
			socketManager.loop();
			assert(task.status == TaskStatus.failed && outputChecks == 0);
			assert(parentResults.length == 1 && parentResults[0].isError);
			return;
		}
		if (scenario == Case.background)
		{
			assert(backgroundReminders == 1 && task.turns.turnPurpose == TurnPurpose.aside);
			originalSession.result(false, "waiting for both kinds of work");
			drainNextTicks();
			assert(backgroundReminders == 1 && task.turns.quiescent && task.status == TaskStatus.waiting);
			originalSession.runningBackgroundWork = [];
			// Native completion starts a turn of its own. Ending that turn
			// leaves the CyDo result as the only outstanding work.
			task.acceptTurn(task.claimTurn(TurnPurpose.mainWork));
			transition(t, [TaskStatus.waiting], TaskStatus.active, TaskNotificationChange.preserve);
			originalSession.result(false, "native work finished");
			drainNextTicks();
			assert(backgroundReminders == 1);
		}
		if (scenario == Case.backgroundCycle)
		{
			foreach (settlement; 0 .. 2)
			{
				assert(backgroundReminders == 1 && reminders.length == 0);
				assert(childAnswers.length == 0 && secondChildAnswers.length == 0);
				assert(f.tasks[child].status == TaskStatus.waiting);
				auto openQuestions = f.persistence.loadQuestions();
				foreach (childQuestionId; [childQid, secondChildQid])
					assert(openQuestions.any!(q => q.qid == childQuestionId && q.state == QuestionState.open && !q.reminded));
				if (settlement == 0)
				{
					originalSession.result(false, "job still running");
					drainNextTicks();
				}
			}
			originalSession.runningBackgroundWork = [];
			task.acceptTurn(task.claimTurn(TurnPurpose.mainWork));
			b.handleAnswer("2", new RecordingEnricher, childQid, "resume your work").ignoreResult();
			drainNextTicks();
			assert(childAnswers.length == 1 && !childAnswers[0].isError);
			assert(parseMailboxIncomingEvent!AnswerResult(childAnswers[0]).message == "resume your work");
			return;
		}
		if (scenario == Case.cycles || scenario == Case.continuationCycle || stoppedCycle)
		{
			assert(reminders.length == 1 && reminders[0].canFind("first cycle"));
			assert(task.turns.turnPurpose == TurnPurpose.aside);
			assert(childAnswers.length == 0 && secondChildAnswers.length == 0);
			originalSession.result(false, "still owe both answers");
			drainNextTicks();
			assert(reminders.length == 2 && reminders[1].canFind("second cycle"));
			assert(task.turns.turnPurpose == TurnPurpose.aside);
			assert(childAnswers.length == 1 && childAnswers[0].isError);
			assert(secondChildAnswers.length == 0 && b.questions_[unrelatedQid].state == QuestionState.open);
			originalSession.result(false, "still owe the second answer");
			drainNextTicks();
			assert(reminders.length == 2 && secondChildAnswers.length == 1 && secondChildAnswers[0].isError);
			foreach (index, result; [childAnswers[0], secondChildAnswers[0]])
			{
				auto failedQid = index == 0 ? childQid : secondChildQid;
				assert(mailboxIncomingEvent(result)["error"].str == format!(
					"Question %d was not answered: task 2 is waiting on you and ended its turn without answering.\n"
					~ "Stop here: park your work, then end your turn with a report of your progress so far. Task 2 can resume you with a follow-up question."
				)(failedQid));
			}
		}
		if (stoppedCycle)
		{
			assert(b.questions_[unrelatedQid].state == QuestionState.open && !b.questions_[unrelatedQid].reminded);
			assert(task.turns.endRequested && task.turns.quiescent && b.hasOutstandingWork(t));
			assert(outputChecks == 0 && diskScans == 0 && !originalSession.inputClosed);
			return;
		}
		if (scenario == Case.stopInteractive || scenario == Case.interactiveCycles || scenario == Case.userOwnedCycles)
			assert(task.status == TaskStatus.alive && aliveTurns == 1 && task.turns.quiescent);
		else
			assert(task.status == TaskStatus.waiting && aliveTurns == 0 && task.turns.quiescent);
		assert(b.hasOutstandingWork(t) && runner.writableSession(t) is originalSession);
		assert(runner.sessionForTask(t) is originalSession && !originalSession.inputClosed);
		assert(!task.turns.yielded && !f.persistence.loadTasks()[t - 1].yielded);
		assert(!task.needsAttention && outputChecks == 0 && parentResults.length == 0);
		if (reciprocalAsk)
		{
			assert(reminders.length == 0 && incomingAskResults.length == 1);
			auto pending = incomingAskResults[0].text.jsonParse!CarrierResult;
			assert(!pending.result.isNull && pending.result.get.status == "in_progress");
			assert(pending.result.get.qid == unrelatedQid);
			assert(pending.incoming_event.json is null && pending.interruption.canFind("This call returned early"));
			assert(b.questions_[qid].state == QuestionState.open);
			assert(b.presentedQuestionFor(t, answerer) == unrelatedQid && !b.questions_[unrelatedQid].reminded);
			return;
		}
		if (cycles || scenario == Case.unrelated)
		{
			if (scenario == Case.interactiveCycles || scenario == Case.userOwnedCycles)
			{
				assert(reminders.length == 0 && childAnswers.length == 0 && secondChildAnswers.length == 0);
				assert(!task.turns.idleWaitingOnCydo && task.turns.owed.isNull);
				assert(b.questions_[childQid].state == QuestionState.open && !b.questions_[childQid].reminded);
				assert(b.questions_[secondChildQid].state == QuestionState.open && !b.questions_[secondChildQid].reminded);
				assertRepeatSettlement();
			}
			assert(b.questions_[unrelatedQid].state == QuestionState.open && !b.questions_[unrelatedQid].reminded);
			return;
		}

		if (userOwned)
		{
			runner.requestTaskEnd(t);
			drainNextTicks();
			assert(task.turns.endRequested && task.status == TaskStatus.waiting);
			assert(!originalSession.inputClosed && outputChecks == 0);
			if (scenario == Case.heldEnd)
			{
				checkHeldEnd(*task);
				auto owed = task.turns.owed;
				assert(!owed.isNull && diskScans == 0);
				task.acceptTurn(runner.claimTurn(t, TurnPurpose.aside));
				runner.interruptTask(t);
				originalSession.result(true, "interrupted incidental aside",
					`"subtype":"error","is_error":true,"end_reason":"interrupted"`);
				drainNextTicks();
				assert(!task.turns.interrupted && task.turns.owed == owed);
				assert(task.status == TaskStatus.waiting && task.turns.endRequested
					&& b.hasOutstandingWork(t) && !originalSession.inputClosed && diskScans == 0);
			}
			if (scenario == Case.forceEnd)
			{
				runner.requestTaskEnd(t);
				drainNextTicks();
				assert(originalSession.inputClosed && outputChecks == 0);
				originalSession.exit(0);
				socketManager.loop();
				assert(task.status == TaskStatus.completed && runner.sessionForTask(t) is null);
			}
		}

		if (leaveAskOpen)
		{
			assert(b.questions_[qid].state == QuestionState.open);
			b.handleAnswer("4", new RecordingEnricher, qid, "the delayed answer").ignoreResult();
			drainNextTicks();
			assert(f.sentTids == [answerer, t] && deliveries[$ - 1].canFind("the delayed answer"));
			assert(task.status == TaskStatus.active && task.turns.turnPurpose == TurnPurpose.mainWork);
			if (scenario == Case.twoObligations)
			{
				originalSession.result(false, "answer received");
				drainNextTicks();
				assert(task.status == TaskStatus.waiting && task.turns.quiescent);
				assert(!task.turns.yielded && !originalSession.inputClosed);
				assert(outputChecks == 0 && parentResults.length == 0);
			}
		}

		if (!askOnly)
		{
			auto sendsBefore = f.sentTids.length;
			f.tasks[child].resultText = "grandchild report";
			assert(b.finalizeCompletedSubTask(child));
			drainNextTicks();
			assert(f.sentTids[sendsBefore .. $] == [t] && deliveries[$ - 1].canFind("grandchild report"));
			assert(task.status == TaskStatus.active && task.turns.turnPurpose == TurnPurpose.mainWork);
			assert((agent.session !is originalSession) == (scenario == Case.forceEnd));
			auto deps = f.persistence.loadTaskDeps();
			assert(deps.length == (batchChild ? 1 : 0));
			if (batchChild)
				assert(deps[0].parentTid == parent && deps[0].childTids == [t]);
		}
		if (scenario == Case.forceEnd)
			return;
		if (scenario == Case.heldEnd)
		{
			assert(task.turns.endRequested && outputChecks == 0 && diskScans == 0 && !originalSession.inputClosed);
			checkHeldEnd(*task);
		}
		agent.session.result(false, "after delivery");
		drainNextTicks();
		if (batchChild || scenario == Case.heldEnd)
		{
			assert(agent.session.inputClosed);
			if (batchChild)
			{
				assert(task.turns.yielded && f.persistence.loadTasks()[t - 1].yielded);
				assert(outputChecks == 0 && parentResults.length == 0);
			}
			agent.session.exit(0);
			socketManager.loop();
			assert(task.status == TaskStatus.completed && runner.sessionForTask(t) is null);
			assert(outputChecks == 1);
			if (batchChild)
			{
				assert(parentResults.length == 1 && !parentResults[0].isError);
				auto report = parseMailboxIncomingEvent!BatchResultEnvelope(parentResults[0]).tasks[0].json.jsonParse!TaskResult;
				assert(report.summary == "after delivery" && report.tid == t);
			}
		}
		else
		{
			assert(task.status == TaskStatus.alive && aliveTurns == (scenario == Case.stopInteractive ? 2 : 1));
			assert(task.resultText == "after delivery" && !agent.session.inputClosed);
		}
	});
}

@("Late batch delivery commit settles a held interactive turn once")
unittest { testCarrierlessTurn(OutstandingTurnCase.lateBatch); }

@("Late answer delivery commit settles a held interactive turn once")
unittest { testCarrierlessTurn(OutstandingTurnCase.lateAnswer); }

@("Late failed-question delivery commit settles a held interactive turn once")
unittest { testCarrierlessTurn(OutstandingTurnCase.lateFailure); }

@("Late child-question presentation reminds a waiting autonomous parent once")
unittest { testCarrierlessTurn(OutstandingTurnCase.latePresentation); }

@("Interactive turn waits for its carrierless Task result")
unittest { testCarrierlessTurn(OutstandingTurnCase.interactive); }

@("Batch child yields its report only after the outstanding Task result")
unittest { testCarrierlessTurn(OutstandingTurnCase.batchChild); }

@("Batch child waits with only an unanswered outgoing Ask")
unittest { testCarrierlessTurn(OutstandingTurnCase.askOnly); }

@("Batch child waits again after the first of two obligations resolves")
unittest { testCarrierlessTurn(OutstandingTurnCase.twoObligations); }

version (unittest) package(cydo) void testHeldEndWhileWaiting(void delegate(ref TaskData) checkSnapshot)
{
	testCarrierlessTurn(OutstandingTurnCase.heldEnd, checkSnapshot);
}

@("End now completes a waiting task and its outstanding result still wakes it")
unittest { testCarrierlessTurn(OutstandingTurnCase.forceEnd); }

@("A failed batch child exits despite outstanding work")
unittest { testCarrierlessTurn(OutstandingTurnCase.failed); }

@("Native background work gets one reminder alongside outstanding CyDo work")
unittest { testCarrierlessTurn(OutstandingTurnCase.background); }

@("Idle settlement does not read background work from a session without the capability")
unittest { testCarrierlessTurn(OutstandingTurnCase.unobservableBackground); }

@("An unrelated presented question stays open while a task waits")
unittest { testCarrierlessTurn(OutstandingTurnCase.unrelated); }

@("Two direct cycles each get one reminder while an older unrelated question stays open")
unittest { testCarrierlessTurn(OutstandingTurnCase.cycles); }

@("Two idle settlements with a running job leave the child's question open for a later answer")
unittest { testCarrierlessTurn(OutstandingTurnCase.backgroundCycle); }

@("End after Stop reminds both children and releases their blocked Asks")
unittest { testCarrierlessTurn(OutstandingTurnCase.stoppedCycle); }

@("An interactive task waits for the user to answer a child in a cycle")
unittest { testCarrierlessTurn(OutstandingTurnCase.interactiveCycles); }

@("A reopened user-owned subtask waits for the user to answer a child in a cycle")
unittest { testCarrierlessTurn(OutstandingTurnCase.userOwnedCycles); }


@("C1 breaks a direct cycle for an autonomous Handoff successor")
unittest { testCarrierlessTurn(OutstandingTurnCase.continuationCycle); }

@("SwitchMode settles with outstanding work and delivers the result to the successor")
unittest { testCarrierlessTurn(OutstandingTurnCase.switchMode); }

@("A stopped autonomous child closes and cancels its open Ask")
unittest { testCarrierlessTurn(OutstandingTurnCase.stopAsk); }

@("A typed interruption with an error flag settles a child successfully on clean exit")
unittest { testCarrierlessTurn(OutstandingTurnCase.claudeStopAsk); }

@("A stopped interactive task becomes alive and still receives its child result")
unittest { testCarrierlessTurn(OutstandingTurnCase.stopInteractive); }


@("An autonomous task keeps both reciprocal questions open after the peer Ask returns")
unittest { testCarrierlessTurn(OutstandingTurnCase.reciprocalAsk); }

@("A completed End scan cannot settle a newer mailbox turn waiting on a batch")
unittest
{
	foreach (scan; [StaleEndScan.pass, StaleEndScan.retry, StaleEndScan.fail])
		testCarrierlessTurn(OutstandingTurnCase.staleEndBatch, null, scan);
}

@("A completed End scan cannot settle a newer native turn waiting on background work")
unittest
{
	foreach (scan; [StaleEndScan.pass, StaleEndScan.retry, StaleEndScan.fail])
		testCarrierlessTurn(OutstandingTurnCase.staleEndNative, null, scan);
}

@("A normal SwitchMode result settles despite outstanding work")
unittest { testCarrierlessTurn(OutstandingTurnCase.switchMode, null, StaleEndScan.pass, false); }

@("A completed End scan cannot settle a turn opened by MCP admission before native output")
unittest
{
	foreach (scan; [StaleEndScan.pass, StaleEndScan.retry, StaleEndScan.fail])
		testCarrierlessTurn(OutstandingTurnCase.staleEndMcp, null, scan);
}

@("A pending End scan cannot settle while an unaccepted claim owns processing")
unittest { testCarrierlessTurn(OutstandingTurnCase.unacceptedEndClaim); }

@("End holds a Git finding until an unaccepted claim is rejected")
unittest { testCarrierlessTurn(OutstandingTurnCase.unacceptedEndClaim, deferEndProbe: true); }

@("End scan cannot close while an undelivered question is parked, and withdrawal re-settles End")
unittest
{
	foreach (beforeRelease; [true, false])
		testCarrierlessTurn(OutstandingTurnCase.parkedEnd, null, StaleEndScan.pass, true, beforeRelease);
}

@("End scan cannot close over a cancelled Task batch registered after the scan started")
unittest
{
	foreach (outcome; [StaleEndScan.pass, StaleEndScan.retry, StaleEndScan.fail])
		testCarrierlessTurn(OutstandingTurnCase.lateEndBatch, null, outcome);
	testCarrierlessTurn(OutstandingTurnCase.lateEndBatch, null, StaleEndScan.pass, true, true);
}

@("End scan cannot close over work admitted by MCP while another submission is pending")
unittest
{
	foreach (outcome; [StaleEndScan.pass, StaleEndScan.retry, StaleEndScan.fail])
		foreach (beforeRelease; [true, false])
			testCarrierlessTurn(OutstandingTurnCase.pendingMcpEnd, null, outcome, true, beforeRelease);
}

@("Withdrawal of the last undelivered question lets an awaited child yield")
unittest { testCarrierlessTurn(OutstandingTurnCase.withdrawnYield); }

@("Withdrawal of the last undelivered question lets an interactive task become alive")
unittest { testCarrierlessTurn(OutstandingTurnCase.withdrawnAlive); }

@("End after Stop waits for the running child and its delivery turn")
unittest { testCarrierlessTurn(OutstandingTurnCase.stoppedEnd); }

@("End after a Claude interruption waits for the running child and its delivery turn")
unittest { testCarrierlessTurn(OutstandingTurnCase.claudeStoppedEnd); }

@("A second End after Stop closes while the child is still running")
unittest { testCarrierlessTurn(OutstandingTurnCase.stoppedForceEnd); }

@("Superseded accepted, native, and MCP turns keep a replacement End scan pending")
unittest
{
	foreach (scenario; [OutstandingTurnCase.staleEndBatch, OutstandingTurnCase.staleEndNative, OutstandingTurnCase.staleEndMcp])
		foreach (outcome; [StaleEndScan.pass, StaleEndScan.retry, StaleEndScan.fail])
			testCarrierlessTurn(scenario, null, outcome, true, false, true);
}

@("Rejected browser submission does not lose a mailbox withdrawal")
unittest
{
	testCarrierlessTurn(OutstandingTurnCase.withdrawnYield, null, StaleEndScan.pass, true, false, false, true);
	foreach (outcome; [StaleEndScan.pass, StaleEndScan.retry, StaleEndScan.fail])
		foreach (beforeRelease; [true, false])
			testCarrierlessTurn(OutstandingTurnCase.parkedEnd, null, outcome, true, beforeRelease, false, true);
	testCarrierlessTurn(OutstandingTurnCase.withdrawnAlive, null, StaleEndScan.pass, true, false, false, true);
}


@("An obsolete End scan completing during a newer turn cannot supply its End gates")
unittest
{
	foreach (scenario; [OutstandingTurnCase.staleEndBatch, OutstandingTurnCase.staleEndNative, OutstandingTurnCase.staleEndMcp])
		foreach (outcome; [StaleEndScan.pass, StaleEndScan.retry, StaleEndScan.fail])
			testCarrierlessTurn(scenario, null, outcome, true, false, false, false, true);
}

@("Withdrawal and rejected browser claims settle in either order")
unittest
{
	foreach (scenario; [OutstandingTurnCase.withdrawnYield, OutstandingTurnCase.withdrawnAlive, OutstandingTurnCase.parkedEnd])
		testCarrierlessTurn(scenario, null, StaleEndScan.pass, true, false, false, true, false, true);
}

@("Withdrawing a parked Ask before the current scan resolves still lets End close")
unittest
{
	testCarrierlessTurn(OutstandingTurnCase.parkedEnd, null, StaleEndScan.pass, true, false,
		false, false, false, false, true);
}

@("Late carrier deliveries release held End and batch yield exactly once")
unittest
{
	import std.stdio : writeln;
	foreach (scenario; [OutstandingTurnCase.lateBatch, OutstandingTurnCase.lateAnswer, OutstandingTurnCase.lateFailure])
		foreach (settlement; [LateSettlement.end, LateSettlement.yield])
		{
			testCarrierlessTurn(scenario, null, StaleEndScan.pass,
				true, false, false, false, false, false, false, settlement);
			writeln("delivery probe passed: ", scenario, " then ", settlement);
		}
}

@("Changing a presented question notifies its autonomous answerer without repeating settlement effects")
unittest
{
	import std.stdio : writeln;
	foreach (change; [AnswererChange.fail, AnswererChange.cancel, AnswererChange.answer])
	{
		testCarrierlessTurn(OutstandingTurnCase.latePresentation, null, StaleEndScan.pass,
			true, false, false, false, false, false, false, LateSettlement.alive, change);
		writeln("answerer notification probe passed: ", change);
	}
}

@("A late acknowledgment cannot reactivate a quiescent task with outstanding work")
unittest
{
	import core.exception : AssertError;
	import std.array : join;
	import std.conv : text;
	import std.stdio : writeln;
	string[] failures;
	foreach (scenario; [OutstandingTurnCase.lateNonCarrier, OutstandingTurnCase.lateBatch])
	{
		try
		{
			auto settlement = scenario == OutstandingTurnCase.lateBatch
				? LateSettlement.keepWaiting : LateSettlement.alive;
			testCarrierlessTurn(scenario, null, StaleEndScan.pass,
				true, false, false, false, false, false, false, settlement);
		}
		catch (AssertError e)
		{
			auto message = text(scenario, " (", e.file, ":", e.line, "): ", e.msg);
			writeln("late acknowledgement probe failed: ", message);
			failures ~= message;
		}
	}
	assert(failures.length == 0, failures.join("\n"));
}

@("Subtree Kill rejects a Task call before it can launch prepared children")
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (waitForTreeTurn; [false, true])
	{
		auto scratch = TestDir("killed-task-preparation");
		auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.fork);
		const child = f.batch.nextTid;
		if (waitForTreeTurn)
			f.turns.acquire(1);
		f.start(1, new ToolCallCancellation, 2);
		assert(f.jobs == (waitForTreeTurn ? 0 : 1));
		assert(f.batch.nextTid == child + (waitForTreeTurn ? 0 : 1));
		assert(f.created.length == 0 && f.submitted.length == 0 && !(1 in f.results));

		// Model the runner's fence and terminal notification at this tool boundary.
		f.batch.tasks[1].fenceTree();
		f.backend.abandonTreeWork(1);
		f.batch.tasks[1].status = TaskStatus.failed;
		f.batch.tasks[1].closeTurnForTest();
		f.backend.onTaskTerminal(1);
		if (waitForTreeTurn)
			f.turns.release(1);
		f.gate.fulfill();
		socketManager.loop();

		assert(1 in f.results && f.results[1].isError && f.results[1].text == "Task was killed");
		assert(f.jobs == (waitForTreeTurn ? 0 : 1));
		assert(f.batch.nextTid == child + (waitForTreeTurn ? 0 : 1));
		assert(child + 1 !in f.batch.tasks);
		assert(f.submitted.length == 0 && f.batch.persistence.loadTaskDeps().length == 0);
		if (waitForTreeTurn)
		{
			assert(f.batch.nextTid == child && f.created.length == 0);
			assert(child !in f.batch.tasks);
		}
		else
		{
			assert(f.created == [child]);
			assert(f.batch.tasks[child].status == TaskStatus.failed);
			assert(f.batch.tasks[child].failureText == "Killed with its parent before it started");
			assert(f.backend.pendingBatchParent(child) == 0);
		}
	}
}

@("An Ask cannot wake a reserved child failed by subtree Kill")
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.workflow.sessions.task_runner : MemoryExitFixture;
	import std.conv : to;

	auto gitEnv = testGitEnvironment();
	foreach (reopen; [false, true])
	{
		auto scratch = TestDir("subtree-kill-reserved-child-ask");
		auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.fork);
		enum parent = 1, outside = 2;
		const child = f.batch.nextTid;
		auto sessions = new MemoryExitFixture(scratch.path, TaskStatus.active, "parent-session");
		sessions.addTask(outside, TaskStatus.active, "outside-session");
		foreach (tid; [parent, outside])
		{
			sessions.tasks[tid].projectPath = f.batch.projectPath;
			sessions.tasks[tid].taskType = f.batch.tasks[tid].taskType;
		}
		f.batch.taskTable = &sessions.tasks();
		auto b = f.backend;
		auto runner = sessions.runner;
		auto lifecycle = TaskLifecycle(
			getTask: b.host_.getTask,
			persistStatus: &f.batch.persistence.setLifecycleStatus,
			onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
		);
		runner.host_.transitionTaskFrom = &lifecycle.transitionTask;
		runner.host_.snapshotTaskIds = () => f.batch.tasks.keys;
		runner.host_.abandonTreeWork = &b.abandonTreeWork;
		runner.host_.hasLiveBatchOwner = &b.hasLiveBatchOwner;
		runner.host_.recordChildTerminal = &b.recordChildTerminal;
		b.host_.transitionTaskFrom = &lifecycle.transitionTask;
		b.host_.sessionForTask = &runner.sessionForTask;
		b.host_.canWrite = &runner.canWrite;
		auto cancellation = new ToolCallCancellation;
		runner.host_.closeToolCalls = (int tid) {
			if (tid == parent)
				cancellation.cancel();
		};
		sessions.agent.sessions[0].killable = true;

		f.start(parent, cancellation);
		assert(f.jobs == 1 && child !in f.batch.tasks);
		assert(runner.killTaskTree(parent, (int) => true).length == 0);
		sessions.exit(false, parent);
		if (reopen)
		{
			runner.wakeSession(parent, (AgentSession target) => resolve(), userReopen: true).ignoreResult();
			drainNextTicks();
			assert(runner.sessionForTask(parent) !is null && !f.batch.tasks[parent].treeKilled);
		}
		f.gate.fulfill();
		drainNextTicks();
		assert(f.results[parent].isError && f.created == [child]);
		if (reopen)
		{
			assert(!f.batch.tasks[child].treeKilled && f.submitted == [child]);
			continue;
		}
		assert(f.submitted.length == 0 && f.batch.tasks[child].treeKilled);
		assert(f.batch.tasks[child].status == TaskStatus.failed);
		assert(f.batch.tasks[child].failureText == "Killed with its parent before it started");

		f.batch.tasks[outside].observeTurn();
		McpResult[] replies;
		b.handleAsk(outside.to!string, new RecordingEnricher, "Can you answer after Kill?", child,
			new ToolCallCancellation).then((McpResult result) { replies ~= result; }).ignoreResult();
		drainNextTicks();
		assert(replies.length == 1 && replies[0].isError && replies[0].text == "Target task was killed");
		assert(f.batch.wakeCalls == 0 && f.batch.sentTids.length == 0 && f.batch.persistence.loadQuestions().length == 0);
	}
}

@("Subtree Kill discards member batches and delivers the root failure outside the subtree")
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.workflow.sessions.task_runner : MemoryExitFixture;
	import cydo.workflow.tasks.subtask_delivery : parseRecoveredBatchResults;
	import std.conv : to;

	foreach (rootFirst; [false, true])
	{
		auto scratch = TestDir("subtree-batch-exit");
		auto f = new BatchInvariantFixture(scratch.path);
		auto sessions = new MemoryExitFixture(scratch.path, TaskStatus.active);
		enum root = 1, child = 2, sibling = 3, grandchild = 4, outside = 5;
		foreach (tid; [child, sibling, grandchild, outside])
			sessions.addTask(tid, tid == outside ? TaskStatus.alive : TaskStatus.active,
				"session-" ~ tid.to!string, tid != outside);
		f.taskTable = &sessions.tasks();
		f.tasks[root].parentTid = outside;
		f.tasks[child].parentTid = root;
		f.tasks[sibling].parentTid = root;
		f.tasks[grandchild].parentTid = child;
		foreach (tid; [root, child, sibling, grandchild])
			f.tasks[tid].relationType = "subtask";
		auto b = f.makeBackend();
		f.createHeldBatch(b, outside, [root]);

		auto runner = sessions.runner;
		auto lifecycle = TaskLifecycle(
			getTask: b.host_.getTask,
			persistStatus: (int tid, string status, string resultText, string failureText) {},

			onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
		);
		runner.host_.transitionTaskFrom = &lifecycle.transitionTask;
		runner.host_.transitionTask = (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange change) {
			lifecycle.transitionTask(tid, [from], to, change);
		};
		runner.host_.snapshotTaskIds = () => [root, child, sibling, grandchild, outside];
		runner.host_.abandonTreeWork = &b.abandonTreeWork;
		runner.host_.recordChildTerminal = &b.recordChildTerminal;
		runner.host_.hasLiveBatchOwner = &b.hasLiveBatchOwner;
		runner.host_.hasOutstandingWork = &b.hasOutstandingWork;
		runner.host_.pump = &b.pump;
		b.host_.sessionForTask = &runner.sessionForTask;
		b.host_.canWrite = &runner.canWrite;
		f.tasks[root].observeTurn();
		f.tasks[child].observeTurn();
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(child), LaunchedTask(sibling)],
			new ToolCallCancellation).ignoreResult();
		b.registerBatchAndAwait("2", new RecordingEnricher, [LaunchedTask(grandchild)],
			new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		assert(f.tasks[root].status == TaskStatus.waiting && f.tasks[child].status == TaskStatus.waiting);
		assert(f.persistence.loadTaskDeps().length == 3);
		auto wake = b.host_.wakeSession;
		b.host_.wakeSession = (int tid, TaskWakeWrite write) {
			assert(tid == outside, "Subtree member was woken after Kill");
			return wake(tid, write);
		};
		foreach (session; sessions.agent.sessions)
			session.killable = true;

		assert(runner.killTaskTree(root, (int) => true).length == 0);
		assert(f.persistence.loadTaskDeps().length == 1);
		assert(b.pendingBatchParent(root) == outside);
		foreach (tid; rootFirst ? [root, child, sibling, grandchild] : [grandchild, sibling, child, root])
		{
			sessions.exit(false, tid);
			assert(f.tasks[tid].status == TaskStatus.failed && runner.sessionForTask(tid) is null);
		}
		assert(sessions.agent.sessions.length == 4);
		assert(f.wakeCalls == 1 && f.sentTids == [outside]);
		auto results = parseRecoveredBatchResults(f.sentBodies[0]);
		assert(results.length == 1 && results[0].tid == root && results[0].status == "error");
		assert(f.persistence.loadTaskDeps().length == 0);

		auto rebuilt = f.makeBackend();
		rebuilt.rebuildWaits();
		foreach (tid; [root, child, sibling, grandchild])
		{
			assert(!b.hasOutstandingWork(tid) && b.pendingBatchParent(tid) == 0);
			assert(!rebuilt.hasOutstandingWork(tid) && rebuilt.pendingBatchParent(tid) == 0);
		}
	}
}

@("Subtree Kill cancels the queued mailbox wake left by single Kill")
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.workflow.sessions.task_runner : MemoryExitFixture;

	enum Action { single, subtree, reopenQueued }
	foreach (action; [Action.single, Action.subtree, Action.reopenQueued])
	{
		auto scratch = TestDir("subtree-kill-terminal-wake");
		auto f = new BatchInvariantFixture(scratch.path);
		auto sessions = new MemoryExitFixture(scratch.path, TaskStatus.active);
		sessions.addTask(2, TaskStatus.active);
		f.taskTable = &sessions.tasks();
		f.tasks[2].parentTid = 1;
		f.tasks[2].relationType = "subtask";
		auto b = f.makeBackend();
		auto runner = sessions.runner;
		auto lifecycle = TaskLifecycle(
			getTask: b.host_.getTask,
			persistStatus: (int tid, string status, string resultText, string failureText) {},

			onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
		);
		runner.host_.transitionTaskFrom = &lifecycle.transitionTask;
		runner.host_.transitionTask = (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange change) {
			lifecycle.transitionTask(tid, [from], to, change);
		};
		runner.host_.snapshotTaskIds = () => [1, 2];
		runner.host_.abandonTreeWork = &b.abandonTreeWork;
		runner.host_.recordChildTerminal = &b.recordChildTerminal;
		runner.host_.hasLiveBatchOwner = &b.hasLiveBatchOwner;
		runner.host_.hasOutstandingWork = &b.hasOutstandingWork;
		runner.host_.pump = &b.pump;
		b.host_.sessionForTask = &runner.sessionForTask;
		b.host_.canWrite = &runner.canWrite;
		b.host_.wakeSession = (int tid, TaskWakeWrite write) => runner.wakeSession(tid, write);
		foreach (session; sessions.agent.sessions)
			session.killable = true;

		auto parent = &f.tasks[1];
		parent.observeTurn();
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		assert(parent.status == TaskStatus.waiting);
		assert(runner.killTask(1, true) is null);
		sessions.exit(false, 1);
		assert(parent.status == TaskStatus.failed && runner.sessionForTask(1) is null);

		sessions.agent.sessions[1].exit(-9);
		advanceSubtaskResultToDelivery();
		assert(parent.processQueue.alivePending && !runner.killPlan(1, true).any);
		bool reopened;
		void reopen()
		{
			runner.wakeSession(1, (AgentSession target) {
				assert(!parent.treeKilled && target is runner.sessionForTask(1));
				reopened = true;
				return resolve();
			}, userReopen: true).ignoreResult();
		}
		if (action != Action.single)
			assert(runner.killTaskTree(1, (int) => true).length == 0);
		if (action == Action.reopenQueued)
			reopen();
		drainNextTicks();
		if (action == Action.single)
		{
			assert(!parent.treeKilled && sessions.agent.sessions.length == 3);
			assert(f.sentTids == [1]);
		}
		else
		{
			assert(parent.status == TaskStatus.failed && f.sentTids.length == 0);
			if (action == Action.subtree)
			{
				assert(parent.treeKilled && sessions.agent.sessions.length == 2);
				reopen();
				drainNextTicks();
			}
			assert(reopened && sessions.agent.sessions.length == 3 && f.sentTids.length == 0);
		}
	}
}

@("Subtree Kill fails a queued Ask to a terminal task and leaves no wake after restart")
unittest
{
	import cydo.workflow.sessions.task_runner : MemoryExitFixture;
	import std.algorithm : canFind;

	foreach (status; [TaskStatus.completed, TaskStatus.failed])
	{
		auto scratch = TestDir("subtree-kill-terminal-question");
		auto f = new BatchInvariantFixture(scratch.path);
		auto sessions = new MemoryExitFixture(scratch.path, status, "answerer-session", false);
		sessions.addTask(2, TaskStatus.active, "asker-session");
		f.taskTable = &sessions.tasks();
		auto b = f.makeBackend();
		auto runner = sessions.runner;
		runner.host_.snapshotTaskIds = () => [1, 2];
		runner.host_.abandonTreeWork = &b.abandonTreeWork;
		b.host_.sessionForTask = &runner.sessionForTask;
		b.host_.canWrite = &runner.canWrite;
		f.tasks[2].observeTurn();

		bool fenced;
		b.host_.wakeSession = (int tid, TaskWakeWrite write) {
			assert(tid == 1 && !fenced);
			onNextTick(socketManager, {
				assert(f.tasks[1].processQueue.alivePending && runner.sessionForTask(1) is null);
				assert(f.persistence.loadQuestions().length == 1);
				assert(runner.killTaskTree(1, (int) => true).length == 0);
				fenced = true;
			});
			return runner.wakeSession(tid, write);
		};
		McpResult[] replies;
		b.handleAsk("2", new RecordingEnricher, "question before Kill", 1, new ToolCallCancellation)
			.then((McpResult result) { replies ~= result; }).ignoreResult();
		drainNextTicks();
		assert(fenced && f.tasks[1].status == status && f.tasks[1].treeKilled);
		assert(sessions.agent.sessions.length == 1 && runner.sessionForTask(1) is null);
		assert(replies.length == 1 && replies[0].isError
			&& replies[0].text.canFind("Session ended while waiting for Ask response"));
		b.onToolCallDelivered("2", replies[0]);
		assert(b.describeWait(1).queued_events == 0 && f.persistence.loadQuestions().length == 0);

		b.handleAsk("2", new RecordingEnricher, "question after Kill", 1, new ToolCallCancellation)
			.then((McpResult result) { replies ~= result; }).ignoreResult();
		drainNextTicks();
		assert(replies.length == 2 && replies[1].isError && replies[1].text == "Target task was killed");
		assert(f.persistence.loadQuestions().length == 0);

		auto restarted = f.makeBackend();
		// Startup restores the task rows without the in-memory subtree fence.
		f.tasks[1] = TaskData(1, "local", f.tasks[1].projectPath);
		f.tasks[1].status = status;
		f.tasks[1].agentSessionId = "answerer-session";
		restarted.rebuildWaits();
		restarted.pumpRestoredMailboxes();
		drainNextTicks();
		assert(f.wakeCalls == 0 && restarted.describeWait(1).queued_events == 0);
		assert(f.tasks[1].status == status);
	}
}

@("Subtree Kill clears open and queued Questions in either exit order")
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.workflow.sessions.task_runner : MemoryExitFixture;
	import std.conv : to;

	enum Scenario { childAnswers, ancestorAnswers, dormant }
	foreach (scenario; [Scenario.childAnswers, Scenario.ancestorAnswers, Scenario.dormant])
	foreach (rootFirst; scenario == Scenario.dormant ? [true] : [false, true])
	{
		auto scratch = TestDir("subtree-question-exit");
		auto f = new BatchInvariantFixture(scratch.path);
		const mapped = scenario != Scenario.dormant;
		const status = mapped ? TaskStatus.active : TaskStatus.waiting;
		auto sessions = new MemoryExitFixture(scratch.path, status, "existing-session", mapped);
		sessions.addTask(2, status, "child-session", mapped);
		const asker = scenario == Scenario.ancestorAnswers ? 2 : 1;
		const answerer = 3 - asker;
		// The answering agent receives the question through its outstanding Task call.
		const carrierChild = scenario == Scenario.ancestorAnswers ? 2 : 3;
		if (mapped && carrierChild == 3)
			sessions.addTask(3, TaskStatus.active, "carrier-child-session");
		f.taskTable = &sessions.tasks();
		f.tasks[2].parentTid = 1;
		f.tasks[2].relationType = "subtask";
		if (mapped && carrierChild == 3)
		{
			f.tasks[3].parentTid = answerer;
			f.tasks[3].relationType = "subtask";
		}
		auto members = mapped && carrierChild == 3 ? [1, 2, 3] : [1, 2];
		auto b = f.makeBackend();
		auto runner = sessions.runner;
		auto lifecycle = TaskLifecycle(
			getTask: b.host_.getTask,
			persistStatus: (int tid, string status, string resultText, string failureText) {},

			onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
		);
		runner.host_.transitionTaskFrom = &lifecycle.transitionTask;
		runner.host_.transitionTask = (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange change) {
			lifecycle.transitionTask(tid, [from], to, change);
		};
		runner.host_.snapshotTaskIds = () => members;
		runner.host_.persistTaskPaused = (int tid, bool paused) {};
		runner.host_.abandonTreeWork = &b.abandonTreeWork;
		runner.host_.recordChildTerminal = &b.recordChildTerminal;
		runner.host_.failSessionQuestionsOnExit = &b.failSessionQuestionsOnExit;
		runner.host_.hasLiveBatchOwner = &b.hasLiveBatchOwner;
		runner.host_.hasOutstandingWork = &b.hasOutstandingWork;
		runner.host_.hasPendingChildQuestion = &b.hasPendingChildQuestion;
		runner.host_.pump = &b.pump;
		b.host_.sessionForTask = &runner.sessionForTask;
		b.host_.canWrite = &runner.canWrite;
		b.host_.taskAlive = (int tid) => runner.sessionForTask(tid) !is null;
		foreach (session; sessions.agent.sessions)
			session.killable = true;
		int qid;
		if (scenario == Scenario.dormant)
		{
			qid = f.persistence.insertQuestion(asker, answerer, "queued Question");
			b.rebuildWaits();
			runner.resumeInFlightTasks(true);
			assert(f.tasks[asker].paused && f.tasks[answerer].paused);
			assert(b.describeWait(answerer).queued_events == 1);
		}
		else
		{
			f.tasks[answerer].observeTurn();
			McpResult question;
			b.registerBatchAndAwait(answerer.to!string, new RecordingEnricher, [LaunchedTask(carrierChild)],
				new ToolCallCancellation).then((McpResult result) { question = result; }).ignoreResult();
			drainNextTicks();
			assert(f.tasks[answerer].status == TaskStatus.waiting);
			assert(b.pendingBatchParent(carrierChild) == answerer);
			f.tasks[asker].observeTurn();
			b.handleAsk(asker.to!string, new RecordingEnricher, "open Question", answerer,
				new ToolCallCancellation).ignoreResult();
			drainNextTicks();
			qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
			b.onToolCallDelivered(answerer.to!string, question);
			assert(b.presentedQuestionFor(answerer, asker) == qid);
		}
		assert(qid > 0);
		const wakes = f.wakeCalls;
		assert(runner.killTaskTree(1, (int) => true).length == 0);
		if (mapped)
		{
			foreach (tid; rootFirst ? [1, 2] : [2, 1])
				sessions.exit(false, tid);
			if (carrierChild == 3)
				sessions.exit(false, 3);
		}
		drainNextTicks();
		foreach (tid; members)
			assert(f.tasks[tid].status == TaskStatus.failed && !f.tasks[tid].paused
				&& runner.sessionForTask(tid) is null);
		assert(sessions.agent.sessions.length == (mapped ? members.length : 0));
		assert(f.wakeCalls == wakes);
		assert(b.presentedQuestionFor(answerer, asker) == 0);
		foreach (tid; members)
			assert(b.describeWait(tid).queued_events == 0);
		foreach (q; f.persistence.loadQuestions())
			assert(q.state != QuestionState.open);
	}
}

@("SQLite restart finds no resumable work after subtree Kill and shutdown")
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.workflow.sessions.task_runner : MemoryExitFixture;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("subtree-kill-sqlite-restart");
	auto f = new GatedTaskWorktreeFixture(gitEnv, scratch.path, WorktreeMode.fork);
	enum parent = 1, child = 2;
	const reserved = f.batch.nextTid;
	auto database = f.batch.persistence;
	auto sessions = new MemoryExitFixture(scratch.path, TaskStatus.active, "parent-session");
	sessions.addTask(child, TaskStatus.active, "child-session");
	foreach (tid; [parent, child])
	{
		auto task = &sessions.tasks()[tid];
		task.projectPath = f.batch.projectPath;
		task.taskType = f.batch.tasks[tid].taskType;
		database.setLifecycleStatus(tid, task.status, "", null);
		database.setAgentSessionId(tid, task.agentSessionId);
	}
	f.batch.taskTable = &sessions.tasks();
	f.batch.tasks[child].parentTid = parent;
	f.batch.tasks[child].relationType = "subtask";
	database.setParentTid(child, parent);
	database.setRelationType(child, "subtask");
	auto b = f.backend;
	auto runner = sessions.runner;
	auto lifecycle = TaskLifecycle(
		getTask: b.host_.getTask,
		persistStatus: &database.setLifecycleStatus,
		onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
	);
	b.host_.transitionTaskFrom = &lifecycle.transitionTask;
	b.host_.transitionTask = (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange change) {
		lifecycle.transitionTask(tid, from, to, change);
	};
	runner.host_.transitionTaskFrom = &lifecycle.transitionTask;
	b.host_.persistParentTid = &database.setParentTid;
	b.host_.persistRelationType = &database.setRelationType;
	runner.host_.snapshotTaskIds = () => f.batch.tasks.keys;
	runner.host_.abandonTreeWork = &b.abandonTreeWork;
	runner.host_.recordChildTerminal = &b.recordChildTerminal;
	runner.host_.failSessionQuestionsOnExit = &b.failSessionQuestionsOnExit;
	runner.host_.hasLiveBatchOwner = &b.hasLiveBatchOwner;
	runner.host_.hasOutstandingWork = &b.hasOutstandingWork;
	runner.host_.hasPendingChildQuestion = &b.hasPendingChildQuestion;
	runner.host_.pump = &b.pump;
	b.host_.sessionForTask = &runner.sessionForTask;
	b.host_.canWrite = &runner.canWrite;
	b.host_.wakeSession = delegate Promise!void(int tid, TaskWakeWrite write) {
		assert(false, "Subtree unexpectedly queued a mailbox wake");
	};
	foreach (session; sessions.agent.sessions)
		session.killable = true;

	f.batch.tasks[parent].observeTurn();
	McpResult question;
	b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(child)], new ToolCallCancellation)
		.then((McpResult result) { question = result; }).ignoreResult();
	drainNextTicks();
	f.batch.tasks[child].observeTurn();
	b.handleAsk("2", new RecordingEnricher, "Question during the batch", parent,
		new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	const qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
	b.onToolCallDelivered("1", question);
	assert(b.presentedQuestionFor(parent, child) == qid && qid > 0);
	assert(database.loadTaskDeps().length == 1 && database.loadQuestions().length == 1);

	f.start(parent);
	assert(f.jobs == 1 && reserved !in f.batch.tasks);
	assert(database.loadTasks().length == 3);
	auto draining = sessions.agent.sessions[1];
	draining.killable = draining.running = false;
	draining.reaped();
	assert(draining.inputClosed && runner.sessionForTask(child) is draining);

	assert(runner.killTaskTree(parent, (int tid) => true).length == 0);
	assert(f.batch.tasks[child].status == TaskStatus.waiting && !f.batch.tasks[child].sessionKilled);
	f.gate.fulfill();
	socketManager.loop();
	assert(f.created == [reserved] && f.submitted.length == 0);
	assert(f.results[parent].isError && f.batch.tasks[reserved].treeKilled);

	sessions.shuttingDown = f.batch.shuttingDown = true;
	foreach (ref task; f.batch.tasks)
		task.processQueue.refuseWakesOnShutdown();
	runner.shutdownSessions();
	sessions.exit(false, child);
	sessions.exit(false, parent);
	assert(database.loadTaskDeps().length == 0 && database.loadQuestions().length == 0);

	// Reconstruct from SQLite without the old process queues, sessions or fence.
	auto rows = database.loadTasks();
	assert(rows.length == 3);
	auto restored = new BatchInvariantFixture(scratch.path);
	restored.persistence = database;
	auto fresh = new MemoryExitFixture(scratch.path, TaskStatus.pending, "", false);
	foreach (row; rows)
	{
		assert(row.status == TaskStatus.failed && !row.paused);
		auto status = cast(TaskStatus) row.status;
		fresh.addTask(row.tid, status, row.agentSessionId, false);
		auto task = &fresh.tasks()[row.tid];
		task.workspace = row.workspace;
		task.projectPath = row.projectPath;
		task.parentTid = row.parentTid;
		task.relationType = row.relationType;
		task.resultText = row.resultText;
	}
	restored.taskTable = &fresh.tasks();
	auto restarted = restored.makeBackend();
	fresh.runner.host_.snapshotTaskIds = () => fresh.tasks.keys;
	fresh.runner.host_.hasOutstandingWork = &restarted.hasOutstandingWork;
	fresh.runner.host_.sendSystemRestartNudge = delegate Promise!SubmissionOutcome(int tid, AgentSession target, TurnClaim claim, bool retry) {
		assert(false, "Restart nudged a subtree member");
	};
	restarted.rebuildWaits();
	fresh.runner.resumeInFlightTasks();
	restarted.pumpRestoredMailboxes();
	drainNextTicks();
	assert(fresh.agent.sessions.length == 0 && restored.wakeCalls == 0 && restored.sentTids.length == 0);
	foreach (row; rows)
		assert(!restarted.hasOutstandingWork(row.tid) && fresh.tasks[row.tid].status == TaskStatus.failed);
}

@("An outside answerer cannot deliver an answer to a subtree-killed asker")
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.workflow.sessions.task_runner : MemoryExitFixture;

	enum asker = 1, answerer = 2, outsideChild = 3;
	auto scratch = TestDir("subtree-cancelled-outgoing-question");
	auto f = new BatchInvariantFixture(scratch.path);
	auto sessions = new MemoryExitFixture(scratch.path, TaskStatus.active, "asker-session");
	sessions.addTask(answerer, TaskStatus.active, "answerer-session");
	sessions.addTask(outsideChild, TaskStatus.active, "outside-child-session");
	f.taskTable = &sessions.tasks();
	f.tasks[outsideChild].parentTid = answerer;
	f.tasks[outsideChild].relationType = "subtask";
	foreach (tid; [asker, answerer, outsideChild])
	{
		auto task = &f.tasks[tid];
		assert(f.persistence.createTask(task.workspace, task.projectPath, task.agentName) == tid);
		f.persistence.setLifecycleStatus(tid, task.status, "", null);
		f.persistence.setParentTid(tid, task.parentTid);
		f.persistence.setRelationType(tid, task.relationType);
	}

	auto b = f.makeBackend();
	auto runner = sessions.runner;
	auto lifecycle = TaskLifecycle(
		getTask: b.host_.getTask,
		persistStatus: &f.persistence.setLifecycleStatus,
		onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
	);
	b.host_.transitionTaskFrom = &lifecycle.transitionTask;
	b.host_.transitionTask = (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange change) {
		lifecycle.transitionTask(tid, from, to, change);
	};
	runner.host_.transitionTaskFrom = &lifecycle.transitionTask;
	runner.host_.snapshotTaskIds = () => [asker, answerer, outsideChild];
	runner.host_.abandonTreeWork = &b.abandonTreeWork;
	runner.host_.recordChildTerminal = &b.recordChildTerminal;
	runner.host_.failSessionQuestionsOnExit = &b.failSessionQuestionsOnExit;
	runner.host_.pump = &b.pump;
	b.host_.sessionForTask = &runner.sessionForTask;
	b.host_.canWrite = &runner.canWrite;
	sessions.agent.sessions[0].killable = true;

	// Deliver the Ask through the outside agent's live Task carrier.
	f.tasks[answerer].observeTurn();
	McpResult question;
	b.registerBatchAndAwait("2", new RecordingEnricher, [LaunchedTask(outsideChild)],
		new ToolCallCancellation).then((McpResult result) { question = result; }).ignoreResult();
	drainNextTicks();
	f.tasks[asker].observeTurn();
	b.handleAsk("1", new RecordingEnricher, "Question before Kill", answerer,
		new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	const qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
	b.onToolCallDelivered("2", question);
	assert(qid > 0 && b.presentedQuestionFor(answerer, asker) == qid);
	const wakes = f.wakeCalls;
	const sends = f.sentTids.length;

	void assertCancelled(WorkflowToolsBackend backend)
	{
		auto rows = f.persistence.loadQuestions();
		assert(rows.length == 1 && rows[0].qid == qid && rows[0].state == QuestionState.cancelled);
		assert(rows[0].askerTid == asker && rows[0].answererTid == answerer);
		assert(!backend.hasOutstandingWork(asker) && backend.describeWait(asker).queued_events == 0);
	}

	void answer(WorkflowToolsBackend backend)
	{
		McpResult[] replies;
		backend.handleAnswer("2", new RecordingEnricher, qid, "Late answer")
			.then((McpResult result) { replies ~= result; }).ignoreResult();
		drainNextTicks();
		assert(replies.length == 1 && replies[0].isError
			&& replies[0].text == format!"Question %s was cancelled: the asking task has ended"(qid));
		assertCancelled(backend);
	}

	assert(runner.killTaskTree(asker, (int tid) => true).length == 0);
	assertCancelled(b);
	assert(runner.canWrite(answerer, sessions.agent.sessions[1]));
	answer(b);
	sessions.exit(false, asker);
	assert(f.tasks[asker].status == TaskStatus.failed && runner.sessionForTask(asker) is null);
	assert(sessions.agent.sessions.length == 3 && f.wakeCalls == wakes && f.sentTids.length == sends);

	auto restored = new BatchInvariantFixture(scratch.path);
	restored.persistence = f.persistence;
	foreach (tid; restored.tasks.keys)
		restored.tasks.remove(tid);
	foreach (row; restored.persistence.loadTasks())
	{
		restored.tasks[row.tid] = TaskData(row.tid, row.workspace, row.projectPath);
		auto task = &restored.tasks[row.tid];
		task.status = cast(TaskStatus) row.status;
		task.parentTid = row.parentTid;
		task.relationType = row.relationType;
	}
	auto rebuilt = restored.makeBackend();
	rebuilt.rebuildWaits();
	rebuilt.pumpRestoredMailboxes();
	drainNextTicks();
	assertCancelled(rebuilt);
	assert(restored.wakeCalls == 0 && restored.sentTids.length == 0);
}

@("Permission prompt queue clears dequeued and cancelled entries from its backing array")
unittest
{
	import core.time : Duration;

	auto scratch = TestDir("cydo-perm-queue-clear-");
	auto f = new BatchInvariantFixture(scratch.path);
	enum tid = 1;
	f.tasks[tid] = TaskData(tid, "default", scratch.path);
	f.tasks[tid].status = TaskStatus.active;
	auto b = f.makeBackend();

	b.promptUserForPermission(tid, PermissionPrompt("tool-1", "Bash", OwnedJSONFragment(`{"cmd":"large"}`),
		allowForSession: false, denyReason: true), Duration.zero).ignoreResult();
	b.promptUserForPermission(tid, PermissionPrompt("tool-2", "Bash", OwnedJSONFragment(`{"cmd":"second"}`),
		allowForSession: false, denyReason: true), Duration.zero).ignoreResult();
	b.promptUserForPermission(tid, PermissionPrompt("tool-3", "Bash", OwnedJSONFragment(`{"cmd":"third"}`),
		allowForSession: false, denyReason: true), Duration.zero).ignoreResult();

	auto backing = b.permissionPromptQueues_[tid][];
	assert(backing.length == 3 && backing[0].promise !is null && backing[2].promise !is null);

	b.withdrawToolPermissionPrompt(tid, "tool-3");
	assert(b.permissionPromptQueues_[tid].length == 2);
	assert(backing[2] == typeof(backing[2]).init);

	b.settleHead(tid, PermissionDecision(true));
	assert(b.permissionPromptQueues_[tid].length == 1
		&& b.permissionPromptQueues_[tid][0].prompt.toolUseId == "tool-2");
	assert(backing[0] == typeof(backing[0]).init);
}

@("Interactive root owing a presented child question settles alive with needsAttention")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.runtime.config : CydoConfig;
	import cydo.workflow.sessions.disk_usage : DiskEvaluation;
	import cydo.workflow.sessions.task_runner : FollowUpExitRunner, GitMetadataLaunchFixture,
		YieldGateTestAgent, configureControllableSessionHost, gitMetadataTaskCatalog,
		withGitMetadataLaunchFixture;

	enum root = 1, child = 2;
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-interactive-owed-ask", (GitMetadataLaunchFixture git) {
		auto f = new BatchInvariantFixture(git.root);
		foreach (tid; 1 .. 3)
		{
			assert(f.persistence.createTask("local", git.linkedCheckout) == tid);
			f.tasks[tid] = TaskData(tid, "local", git.linkedCheckout);
			f.tasks[tid].status = TaskStatus.active;
			f.tasks[tid].firstSubmissionAccepted = true;
			f.persistence.setStatus(tid, "active");
		}
		auto task = root in f.tasks;
		task.taskType = "runner";
		task.agentName = "fake";
		TaskTypeDef interactiveType;
		interactiveType.name = "runner";
		interactiveType.agent = "fake";
		f.taskTypes ~= interactiveType;
		f.entryPointsByProject[task.projectPath] = [UserEntryPointDef("runner", "runner", "Runner")];
		f.tasks[child].parentTid = root;
		f.tasks[child].relationType = "subtask";

		auto b = f.makeBackend();
		auto lifecycle = TaskLifecycle(
			getTask: (int tid) => tid in f.tasks,
			persistStatus: &f.persistence.setLifecycleStatus,
			onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
		);
		b.host_.transitionTaskFrom = &lifecycle.applyTransition;
		b.host_.transitionTask = (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange notice) {
			lifecycle.applyTransition(tid, [from], to, notice);
		};
		b.host_.persistResultText = &f.persistence.setResultText;
		b.host_.isSingletonTask = (const TaskData*) => false;
		bool[] persistedAttention;
		b.host_.persistNeedsAttention = (int tid, bool value) {
			if (tid == root)
				persistedAttention ~= value;
		};
		CydoTaskWaitingEvent[] waitingEvents;
		b.host_.appendTaskWaiting = (int tid, CydoTaskWaitingEvent ev) {
			if (tid == root)
				waitingEvents ~= ev;
		};

		auto config = new CydoConfig;
		int aliveTurns;
		string[] deliveries;
		auto host = TaskSessionRunnerHost(
			getTask: lifecycle.getTask,
			currentConfig: () => config,
			taskTypeCatalog: gitMetadataTaskCatalog(git, "task_types:\n  runner:\n    model_class: large\n"),
			hasLiveBatchOwner: &b.hasLiveBatchOwner,
			hasPendingChildQuestion: &b.hasPendingChildQuestion,
			hasOutstandingWork: &b.hasOutstandingWork,
			awaitsUserAnswer: &b.awaitsUserAnswer,
			breakWaitCycles: &b.breakWaitCycles,
			sendPendingChildAnswerReminder: &b.sendPendingChildAnswerReminder,
			onTaskTurnCompletedAlive: (int tid) {
				aliveTurns++;
				b.onTaskTurnCompletedAlive(tid);
			},
			pump: &b.pump,
			persistFailureText: &f.persistence.setFailureText,
			persistResultText: &f.persistence.setResultText,
			transitionTaskFrom: &lifecycle.applyTransition,
			evaluateDiskUsage: (tid, baseline) => resolve(DiskEvaluation.init),
			taskDir: (const TaskData*) => git.root,
			resolveSharedTmpPath: (int tid) => git.root ~ "/shared-tmp",
			finalizeCompletedSubTask: &b.finalizeCompletedSubTask,
			recordChildTerminal: &b.recordChildTerminal,
		);
		auto agent = new YieldGateTestAgent;
		configureControllableSessionHost(host, agent);
		auto runner = new FollowUpExitRunner(git.root, host);
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(root)));
		task.observeIdleWaitChanges(() => b.publishTaskWaiting(root));
		b.host_.sessionForTask = &runner.sessionForTask;
		b.host_.canWrite = &runner.canWrite;
		b.host_.resettleIdle = &runner.resettleIdle;
		auto fixtureWake = b.host_.wakeSession;
		b.host_.wakeSession = (int tid, TaskWakeWrite write) =>
			tid == root ? runner.wakeSession(tid, write) : fixtureWake(tid, write);
		b.host_.sendPreparedKnownSystemMessage = (int tid, AgentSession target, TurnClaim claim,
			const(ContentBlock)[] content, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
			assert(runner.sessionForTask(tid) is target);
			foreach (block; content)
				deliveries ~= block.text;
			auto recipient = tid in f.tasks;
			if (recipient.status != TaskStatus.active)
				lifecycle.applyTransition(tid, [TaskStatus.waiting, TaskStatus.alive, TaskStatus.completed],
					TaskStatus.active, TaskNotificationChange.preserve);
			return resolve(receiveForTest(recipient, claim, SubmissionOutcome(), true, commit));
		};

		runner.resumeTask(root).ignoreResult();
		drainNextTicks();
		auto session = agent.session;

		// Root spawns child, child Asks root, root ends its turn to ask the user.
		task.acceptTurn(task.claimTurn(TurnPurpose.mainWork));
		McpResult[] taskResults, childAnswers;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(child)], new ToolCallCancellation)
			.then((McpResult result) { taskResults ~= result; }).ignoreResult();
		drainNextTicks();
		b.handleAsk("2", new RecordingEnricher, "Need user decision", root, new ToolCallCancellation)
			.then((McpResult result) { childAnswers ~= result; }).ignoreResult();
		drainNextTicks();
		assert(taskResults.length == 1 && !taskResults[0].isError);
		auto qid = parseMailboxIncomingEvent!QuestionResult(taskResults[0]).qid;
		b.onToolCallDelivered("1", taskResults[0]);

		session.result(false, "Asking the user before answering child");
		drainNextTicks();
		assert(task.status == TaskStatus.alive && task.needsAttention && aliveTurns == 1);
		assert(persistedAttention == [true] && task.turns.owed.isNull);
		assert(!task.turns.idleWaitingOnCydo && waitingEvents.length == 0);
		assert(b.questions_[qid].state == QuestionState.open && !b.questions_[qid].reminded);
		assert(!session.inputClosed && childAnswers.length == 0);

		// Child's later result is still delivered as a turn even though root was alive.
		f.tasks[child].resultText = "child finished";
		assert(b.finalizeCompletedSubTask(child));
		drainNextTicks();
		assert(deliveries.length == 1 && deliveries[0].canFind("child finished"));
		assert(task.status == TaskStatus.active && task.turns.turnPurpose == TurnPurpose.mainWork);
		session.result(false, "summarized child result");
		drainNextTicks();
		assert(task.status == TaskStatus.alive && task.needsAttention && aliveTurns == 2);
		assert(!session.inputClosed);
	});
}

@("Held End still waits for outstanding work even when interactive root owes a presented question")
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.runtime.config : CydoConfig;
	import cydo.workflow.sessions.disk_usage : DiskEvaluation;
	import cydo.workflow.sessions.task_runner : FollowUpExitRunner, GitMetadataLaunchFixture,
		YieldGateTestAgent, configureControllableSessionHost, gitMetadataTaskCatalog,
		withGitMetadataLaunchFixture;

	enum root = 1, child = 2;
	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-interactive-owed-held-end", (GitMetadataLaunchFixture git) {
		auto f = new BatchInvariantFixture(git.root);
		foreach (tid; 1 .. 3)
		{
			assert(f.persistence.createTask("local", git.linkedCheckout) == tid);
			f.tasks[tid] = TaskData(tid, "local", git.linkedCheckout);
			f.tasks[tid].status = TaskStatus.active;
			f.tasks[tid].firstSubmissionAccepted = true;
			f.persistence.setStatus(tid, "active");
		}
		auto task = root in f.tasks;
		task.taskType = "runner";
		task.agentName = "fake";
		TaskTypeDef interactiveType;
		interactiveType.name = "runner";
		interactiveType.agent = "fake";
		f.taskTypes ~= interactiveType;
		f.entryPointsByProject[task.projectPath] = [UserEntryPointDef("runner", "runner", "Runner")];
		f.tasks[child].parentTid = root;
		f.tasks[child].relationType = "subtask";

		auto b = f.makeBackend();
		auto lifecycle = TaskLifecycle(
			getTask: (int tid) => tid in f.tasks,
			persistStatus: &f.persistence.setLifecycleStatus,
			onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
		);
		b.host_.transitionTaskFrom = &lifecycle.applyTransition;
		b.host_.transitionTask = (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange notice) {
			lifecycle.applyTransition(tid, [from], to, notice);
		};
		b.host_.isSingletonTask = (const TaskData*) => false;
		CydoTaskWaitingEvent[] waitingEvents;
		b.host_.appendTaskWaiting = (int tid, CydoTaskWaitingEvent ev) {
			if (tid == root)
				waitingEvents ~= ev;
		};

		auto config = new CydoConfig;
		int aliveTurns, diskScans;
		auto host = TaskSessionRunnerHost(
			getTask: lifecycle.getTask,
			currentConfig: () => config,
			taskTypeCatalog: gitMetadataTaskCatalog(git, "task_types:\n  runner:\n    model_class: large\n"),
			hasLiveBatchOwner: &b.hasLiveBatchOwner,
			hasPendingChildQuestion: &b.hasPendingChildQuestion,
			hasOutstandingWork: &b.hasOutstandingWork,
			awaitsUserAnswer: &b.awaitsUserAnswer,
			breakWaitCycles: &b.breakWaitCycles,
			sendPendingChildAnswerReminder: &b.sendPendingChildAnswerReminder,
			onTaskTurnCompletedAlive: (int tid) {
				aliveTurns++;
				b.onTaskTurnCompletedAlive(tid);
			},
			pump: &b.pump,
			persistFailureText: &f.persistence.setFailureText,
			persistResultText: &f.persistence.setResultText,
			transitionTaskFrom: &lifecycle.applyTransition,
			evaluateDiskUsage: (tid, baseline) { diskScans++; return resolve(DiskEvaluation.init); },
			taskDir: (const TaskData*) => git.root,
			resolveSharedTmpPath: (int tid) => git.root ~ "/shared-tmp",
			finalizeCompletedSubTask: &b.finalizeCompletedSubTask,
			recordChildTerminal: &b.recordChildTerminal,
		);
		auto agent = new YieldGateTestAgent;
		configureControllableSessionHost(host, agent);
		auto runner = new FollowUpExitRunner(git.root, host);
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(root)));
		task.observeIdleWaitChanges(() => b.publishTaskWaiting(root));
		b.host_.sessionForTask = &runner.sessionForTask;
		b.host_.canWrite = &runner.canWrite;
		b.host_.resettleIdle = &runner.resettleIdle;

		runner.resumeTask(root).ignoreResult();
		drainNextTicks();
		auto session = agent.session;

		task.acceptTurn(task.claimTurn(TurnPurpose.mainWork));
		McpResult[] taskResults;
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(child)], new ToolCallCancellation)
			.then((McpResult result) { taskResults ~= result; }).ignoreResult();
		drainNextTicks();
		b.handleAsk("2", new RecordingEnricher, "Need user decision", root, new ToolCallCancellation).ignoreResult();
		drainNextTicks();
		b.onToolCallDelivered("1", taskResults[0]);

		// Request End before the turn finishes: End must hold and wait on the child.
		runner.requestTaskEnd(root);
		session.result(false, "ended while End requested");
		drainNextTicks();
		assert(task.status == TaskStatus.waiting && task.turns.endRequested);
		assert(aliveTurns == 0 && !task.needsAttention && diskScans == 0 && !session.inputClosed);
		assert(task.turns.idleWaitingOnCydo && waitingEvents.length == 1 && waitingEvents[0].waiting.batches.length == 1);
	});
}

@("Re-entering CyDo wait after alive awaits-user settlement transitions to waiting and preserves attention")
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.runtime.config : CydoConfig;
	import cydo.workflow.sessions.disk_usage : DiskEvaluation;
	import cydo.workflow.sessions.task_runner : FollowUpExitRunner, GitMetadataLaunchFixture,
		YieldGateTestAgent, configureControllableSessionHost, gitMetadataTaskCatalog,
		withGitMetadataLaunchFixture;

	enum root = 1, asker = 2, sibling = 3;
	foreach (pressEnd; [true, false])
	{
		auto gitEnv = testGitEnvironment();
		withGitMetadataLaunchFixture(gitEnv, "cydo-interactive-owed-reentry", (GitMetadataLaunchFixture git) {
			auto f = new BatchInvariantFixture(git.root);
			foreach (tid; 1 .. 4)
			{
				assert(f.persistence.createTask("local", git.linkedCheckout) == tid);
				f.tasks[tid] = TaskData(tid, "local", git.linkedCheckout);
				f.tasks[tid].status = TaskStatus.active;
				f.tasks[tid].firstSubmissionAccepted = true;
				f.persistence.setStatus(tid, "active");
			}
			auto task = root in f.tasks;
			task.taskType = "runner";
			task.agentName = "fake";
			TaskTypeDef interactiveType;
			interactiveType.name = "runner";
			interactiveType.agent = "fake";
			f.taskTypes ~= interactiveType;
			f.entryPointsByProject[task.projectPath] = [UserEntryPointDef("runner", "runner", "Runner")];
			foreach (cid; [asker, sibling])
			{
				f.tasks[cid].parentTid = root;
				f.tasks[cid].relationType = "subtask";
			}

			auto b = f.makeBackend();
			bool[] persistedAttention;
			auto lifecycle = TaskLifecycle(
				getTask: (int tid) => tid in f.tasks,
				persistStatus: &f.persistence.setLifecycleStatus,
				persistNeedsAttention: (int tid, bool value) {
					if (tid == root)
						persistedAttention ~= value;
				},
				onTaskTerminal: (int tid) { b.onTaskTerminal(tid); },
			);
			b.host_.transitionTaskFrom = &lifecycle.applyTransition;
			b.host_.transitionTask = (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange notice) {
				lifecycle.applyTransition(tid, [from], to, notice);
			};
			b.host_.persistNeedsAttention = lifecycle.persistNeedsAttention;
			b.host_.isSingletonTask = (const TaskData*) => false;
			CydoTaskWaitingEvent[] waitingEvents;
			b.host_.appendTaskWaiting = (int tid, CydoTaskWaitingEvent ev) {
				if (tid == root)
					waitingEvents ~= ev;
			};

			auto config = new CydoConfig;
			int aliveTurns, diskScans;
			auto host = TaskSessionRunnerHost(
				getTask: lifecycle.getTask,
				currentConfig: () => config,
				taskTypeCatalog: gitMetadataTaskCatalog(git, "task_types:\n  runner:\n    model_class: large\n"),
				hasLiveBatchOwner: &b.hasLiveBatchOwner,
				hasPendingChildQuestion: &b.hasPendingChildQuestion,
				hasOutstandingWork: &b.hasOutstandingWork,
				awaitsUserAnswer: &b.awaitsUserAnswer,
				breakWaitCycles: &b.breakWaitCycles,
				sendPendingChildAnswerReminder: &b.sendPendingChildAnswerReminder,
				onTaskTurnCompletedAlive: (int tid) {
					aliveTurns++;
					b.onTaskTurnCompletedAlive(tid);
				},
				pump: &b.pump,
				persistFailureText: &f.persistence.setFailureText,
				persistResultText: &f.persistence.setResultText,
				transitionTaskFrom: &lifecycle.applyTransition,
				evaluateDiskUsage: (tid, baseline) { diskScans++; return resolve(DiskEvaluation.init); },
				taskDir: (const TaskData*) => git.root,
				resolveSharedTmpPath: (int tid) => git.root ~ "/shared-tmp",
				finalizeCompletedSubTask: &b.finalizeCompletedSubTask,
				recordChildTerminal: &b.recordChildTerminal,
			);
			auto agent = new YieldGateTestAgent;
			configureControllableSessionHost(host, agent);
			auto runner = new FollowUpExitRunner(git.root, host);
			task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(root)));
			task.observeIdleWaitChanges(() => b.publishTaskWaiting(root));
			b.host_.sessionForTask = &runner.sessionForTask;
			b.host_.canWrite = &runner.canWrite;
			b.host_.resettleIdle = &runner.resettleIdle;

			runner.resumeTask(root).ignoreResult();
			drainNextTicks();
			auto session = agent.session;

			// Root settles alive with needsAttention while owing asker's question and sibling is busy.
			task.acceptTurn(task.claimTurn(TurnPurpose.mainWork));
			McpResult[] taskResults;
			b.registerBatchAndAwait("1", new RecordingEnricher,
				[LaunchedTask(asker), LaunchedTask(sibling)], new ToolCallCancellation)
				.then((McpResult result) { taskResults ~= result; }).ignoreResult();
			drainNextTicks();
			b.handleAsk("2", new RecordingEnricher, "Need user decision", root, new ToolCallCancellation).ignoreResult();
			drainNextTicks();
			b.onToolCallDelivered("1", taskResults[0]);

			session.result(false, "Asking the user before answering child");
			drainNextTicks();
			assert(task.status == TaskStatus.alive && task.needsAttention && aliveTurns == 1);
			assert(task.turns.owed.isNull && !task.turns.idleWaitingOnCydo && waitingEvents.length == 0);
			assert(persistedAttention == [true]);

			if (pressEnd)
			{
				// Repro (a): user presses End while sibling is busy and question is still open.
				runner.requestTaskEnd(root);
				drainNextTicks();
				assert(task.turns.endRequested && diskScans == 0 && !session.inputClosed);
				assert(task.status == TaskStatus.waiting && task.needsAttention);
				assert(task.turns.idleWaitingOnCydo && waitingEvents.length == 1);
				assert(waitingEvents[0].waiting.batches.length == 1 && waitingEvents[0].waiting.batches[0].finished == 0);
				assert(persistedAttention == [true]);
			}
			else
			{
				// Repro (b): asker's question is withdrawn while sibling is still running.
				f.tasks[asker].recordFailure("Asking child exited", "Task failed");
				lifecycle.applyTransition(asker, [TaskStatus.waiting], TaskStatus.failed, TaskNotificationChange.preserve);
				b.recordChildTerminal(asker);
				drainNextTicks();
				assert(!session.inputClosed && aliveTurns == 1);
				assert(task.status == TaskStatus.waiting && task.needsAttention);
				assert(task.turns.idleWaitingOnCydo && waitingEvents.length == 1);
				assert(waitingEvents[0].waiting.batches.length == 1 && waitingEvents[0].waiting.batches[0].finished == 1);
				assert(persistedAttention == [true]);
			}
		});
	}
}
@("Shutdown snapshots include Task calls only while admitted and parked on a registered batch")
unittest
{
	auto scratch = TestDir("shutdown-task-carrier");
	auto fixture = new BatchInvariantFixture(scratch.path);
	fixture.tasks[1].observeTurn();
	auto backend = fixture.makeBackend();
	auto liveCalls = backend.host_.liveToolCalls;
	liveCalls.openTask(1);
	auto cancellation = new ToolCallCancellation;
	auto call = liveCalls.register(1, "toolu_task", cancellation);
	liveCalls.register(1, "toolu_non_carrier", new ToolCallCancellation);
	auto child = prepareTestTask(backend.handleCreateTask(
		"1", call, 0, "child", "child", "do the work"))();
	assert(backend.snapshotParkedToolCalls().length == 0);

	McpResult[] replies;
	backend.registerBatchAndAwait("1", call, [child], cancellation)
		.then((McpResult result) { replies ~= result; }).ignoreResult();
	drainNextTicks();
	auto snapshot = backend.snapshotParkedToolCalls();
	assert(snapshot == [1: ["toolu_task"]]);

	cancellation.cancel();
	drainNextTicks();
	assert(backend.snapshotParkedToolCalls().length == 0,
		"Shutdown snapshot included a cancelled Task call");
	assert(!backend.mailbox(1).hasWaiter && replies.length == 1);
	assert(replies[0].isError && replies[0].text == WorkflowToolsBackend.cancelled);
	assert(backend.pendingBatchParent(child.childTid) == 1);

	fixture.tasks[child.childTid].resultText = "done";
	assert(backend.finalizeCompletedSubTask(child.childTid));
	drainNextTicks();
	assert(backend.snapshotParkedToolCalls().length == 0);
	assert(snapshot == [1: ["toolu_task"]]);
}

@("Shutdown snapshots group parked Ask and Request calls by caller")
unittest
{
	import cydo.domain.task_types.definition : SingletonAudience;

	auto scratch = TestDir("shutdown-question-carriers");
	auto fixture = new BatchInvariantFixture(scratch.path);
	fixture.tasks[1].observeTurn();
	fixture.tasks[2].observeTurn();
	fixture.tasks[3] = TaskData(3, "local", fixture.projectPath);
	fixture.tasks[3].status = TaskStatus.active;
	fixture.tasks[3].firstSubmissionAccepted = true;
	fixture.singletons = [SingletonDef("integrator", "child", "", "", SingletonAudience.all)];
	fixture.integratorTid = 3;
	auto backend = fixture.makeBackend();
	auto liveCalls = backend.host_.liveToolCalls;
	liveCalls.openTask(1);
	auto askCancellation = new ToolCallCancellation;
	auto ask = liveCalls.register(1, "toolu_ask", askCancellation);
	backend.handleAsk("1", ask, "first", 2, askCancellation).ignoreResult();
	drainNextTicks();
	assert(backend.snapshotParkedToolCalls() == [1: ["toolu_ask"]]);

	auto requestCancellation = new ToolCallCancellation;
	auto request = liveCalls.register(1, "toolu_request", requestCancellation);
	backend.handleRequest("1", request, "integrator", "second", requestCancellation).ignoreResult();
	drainNextTicks();
	assert(backend.snapshotParkedToolCalls() == [1: ["toolu_ask", "toolu_request"]]);
}

@("Shutdown snapshots include Answer only while it is parked")
unittest
{
	foreach (parked; [false, true])
	{
		auto scratch = TestDir("shutdown-answer-carrier");
		auto fixture = new BatchInvariantFixture(scratch.path);
		fixture.tasks[1].observeTurn();
		fixture.tasks[2].observeTurn();
		fixture.tasks[3] = TaskData(3, "local", fixture.projectPath);
		fixture.tasks[3].status = TaskStatus.active;
		auto backend = fixture.makeBackend();
		if (parked)
			fixture.createHeldBatch(backend, 2, [3]);
		auto liveCalls = backend.host_.liveToolCalls;
		liveCalls.openTask(1);
		liveCalls.openTask(2);
		auto askCancellation = new ToolCallCancellation;
		auto ask = liveCalls.register(1, "toolu_ask", askCancellation);
		backend.handleAsk("1", ask, "question", 2, askCancellation).ignoreResult();

		McpResult presented;
		backend.awaitEvent(2, new RecordingEnricher)
			.then((McpResult result) { presented = result; }).ignoreResult();
		drainNextTicks();
		auto qid = parseMailboxIncomingEvent!QuestionResult(presented).qid;

		auto answer = liveCalls.register(2, "toolu_answer", new ToolCallCancellation);
		backend.handleAnswer("2", answer, qid, "reply").ignoreResult();
		drainNextTicks();
		auto snapshot = backend.snapshotParkedToolCalls();
		if (parked)
			assert(snapshot == [2: ["toolu_answer"]]);
		else
			assert(snapshot.length == 0);
	}
}

@("WaitUntil validates capability and input and classifies real preflight results")
unittest
{
	import std.algorithm : canFind;
	import std.json : parseJSON;
	import ae.net.asockets : socketManager;
	import cydo.runtime.config : CydoConfig;
	import cydo.workflow.sessions.condition_waits : ConditionWaitsHost;
	import cydo.runtime.launch.types : ProcessLaunch;

	auto task = TaskData(1, "local", "/project");
	task.taskType = "waiter";
	auto type = TaskTypeDef(name: task.taskType);
	auto config = CydoConfig.init;
	auto waits = new ConditionWaits(ConditionWaitsHost(
		currentConfig: () => &config,
		mcpSocketPath: () => "/test/mcp.sock",
		acquireOperationLaunch: (int id) { return resolve(testLaunch()); },
	));
	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: id => withTestProcessQueue(&task),
		taskTypesForProject: path => [type],
		entryPointsForProject: path => cast(UserEntryPointDef[]) null,
		singletonsForProject: path => cast(SingletonDef[]) null,
		conditionWaits: () => waits,
	));

	McpResult probe(string description, string command, int interval = 0)
	{
		Nullable!McpResult result;
		backend.handleWaitUntil("1", description, command, interval, 0, false, new ToolCallCancellation)
			.then((McpResult response) { result = response; }).ignoreResult();
		socketManager.loop();
		return result.get;
	}

	assert(probe("marker", "exit 1").isError);
	type.allow_wait_until = typeof(type.allow_wait_until)(true, true);
	assert(probe(" ", "exit 1").isError);
	assert(probe("marker", " ").isError);
	assert(probe("marker", "exit 1\0").isError);

	auto already = probe("marker", "printf ready");
	assert(!already.isError && already.text.canFind("Condition already met") && already.text.canFind("ready"));
	assert(!already.structuredContent);
	assert(task.pendingContinuation is null);
	auto failed = probe("marker", "printf broken; exit 3");
	assert(failed.isError && failed.text.canFind("exit 3") && failed.text.canFind("broken"));
	assert(task.pendingContinuation is null);

	Nullable!McpResult overtaken;
	backend.handleWaitUntil("1", "marker", "exit 1", 0, 0, false, new ToolCallCancellation)
		.then((McpResult result) { overtaken = result; }).ignoreResult();
	assert(overtaken.isNull);
	task.acceptSubmission(task.claimTurn(TurnPurpose.mainWork));
	socketManager.loop();
	assert(overtaken.get.text.canFind("not armed because a new message arrived"));
	assert(!overtaken.get.structuredContent);
	assert(task.pendingContinuation is null);

	Nullable!McpResult submitting;
	auto claim = task.claimTurn(TurnPurpose.mainWork);
	backend.handleWaitUntil("1", "marker", "exit 1", 0, 0, false, new ToolCallCancellation)
		.then((McpResult result) { submitting = result; }).ignoreResult();
	socketManager.loop();
	assert(submitting.get.text.canFind("not armed because a new message arrived"));
	assert(!submitting.get.structuredContent);
	assert(task.pendingContinuation is null);
	task.releaseTurn(claim);

	auto cancellation = new ToolCallCancellation;
	Nullable!McpResult cancelledAfterProbe;
	waits.preflightFulfilledForTest = {
		assert(cancelledAfterProbe.isNull && task.pendingContinuation is null);
		cancellation.cancel();
	};
	backend.handleWaitUntil("1", "marker", "exit 1", 0, 0, false, cancellation)
		.then((McpResult result) { cancelledAfterProbe = result; }).ignoreResult();
	socketManager.loop();
	assert(cancellation.cancelled && cancelledAfterProbe.get.isError);
	assert(cancelledAfterProbe.get.text.canFind("tool call ended"));
	assert(task.pendingContinuation is null);
	waits.preflightFulfilledForTest = null;

	auto accepted = probe("marker", "exit 1", 1);
	assert(!accepted.isError && accepted.text.canFind("raised from 1 seconds"));
	assert(!accepted.structuredContent && !task.pendingContinuation.resultStructuredContent);
	assert(task.pendingContinuation.kind == PendingContinuation.Kind.waitUntil);
	assert(task.pendingContinuation.wait.intervalSeconds == 60);
	auto rejected = awaitCreateTaskResult(backend.dispatchTool("Bash", "1", null,
		JSONFragment("{}"), new ToolCallCancellation));
	assert(rejected.isError && rejected.text.canFind("Handoff or WaitUntil"));

	task.pendingContinuation = null;
	auto armed = probe("marker", "exit 1", 60);
	assert(!armed.isError && armed.structuredContent);
	assert(armed.text == armed.structuredContent.json);
	auto structured = parseJSON(armed.structuredContent.json);
	assert(structured["status"].str == "armed");
	assert(structured["message"].str == task.pendingContinuation.resultText);
	assert(task.pendingContinuation.resultStructuredContent.json == armed.structuredContent.json);
}

@("WaitUntil refuses a second call while the first preflight shell is running")
unittest
{
	import ae.net.asockets : socketManager;
	import ae.sys.timing : setInterval;
	import core.time : msecs;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.config : CydoConfig;
	import cydo.workflow.sessions.condition_waits : ConditionWaitsHost;
	import cydo.runtime.launch.types : ProcessLaunch;
	import std.algorithm : canFind;
	import std.file : exists, write;
	import std.path : buildPath;
	import std.string : replace;

	auto scratch = TestDir("concurrent-wait-until");
	auto ready = buildPath(scratch.path, "ready");
	auto release = buildPath(scratch.path, "release");
	string quote(string path) { return "'" ~ path.replace("'", "'\\''") ~ "'"; }

	auto task = TaskData(1, "local", "/project");
	task.taskType = "waiter";
	auto type = TaskTypeDef(name: task.taskType);
	type.allow_wait_until = typeof(type.allow_wait_until)(true, true);
	auto config = CydoConfig.init;
	int launches;
	auto waits = new ConditionWaits(ConditionWaitsHost(
		currentConfig: () => &config,
		mcpSocketPath: () => "/test/mcp.sock",
		acquireOperationLaunch: (int id) {
			++launches;
			return resolve(testLaunch());
		},
	));
	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: id => withTestProcessQueue(&task),
		taskTypesForProject: path => [type],
		entryPointsForProject: path => cast(UserEntryPointDef[]) null,
		singletonsForProject: path => cast(SingletonDef[]) null,
		conditionWaits: () => waits,
	));

	auto cancellation = new ToolCallCancellation;
	auto guard = HangGuard("overlapping WaitUntil preflights", () => cancellation.cancel());
	scope (exit) guard.cancel();
	Nullable!McpResult first, second;
	bool firstPendingAtRefusal;
	TimerTask readiness;
	readiness = setInterval({
		if (!exists(ready))
			return;
		readiness.cancel();
		backend.handleWaitUntil("1", "second check", "exit 3", 0, 0, false, new ToolCallCancellation)
			.then((McpResult response) {
				second = response;
				firstPendingAtRefusal = first.isNull;
				write(release, "");
			}).ignoreResult();
	}, 10.msecs);
	scope (exit) if (readiness.isWaiting()) readiness.cancel();

	auto command = "touch " ~ quote(ready) ~ " && while [ ! -e " ~ quote(release)
		~ " ]; do sleep 0.01; done && printf 'first check completed'";
	backend.handleWaitUntil("1", "first check", command, 0, 0, false, cancellation)
		.then((McpResult response) {
			first = response;
			if (readiness.isWaiting())
				readiness.cancel();
			guard.cancel();
		}).ignoreResult();
	socketManager.loop();

	guard.assertNotFired();
	assert(launches == 1);
	assert(firstPendingAtRefusal);
	assert(!second.isNull && second.get.isError
		&& second.get.text == "A condition check is already running for this task.");
	assert(!first.isNull && !first.get.isError
		&& first.get.text.canFind("Condition already met (exit 0)")
		&& first.get.text.canFind("first check completed"));
	assert(task.pendingContinuation is null);

	auto stop = new ToolCallCancellation;
	Nullable!McpResult stopped, retry;
	backend.handleWaitUntil("1", "cancelled probe", "sleep 1000", 0, 0, false, stop)
		.then((McpResult response) { stopped = response; }).ignoreResult();
	stop.cancel();
	backend.handleWaitUntil("1", "replacement probe", "printf retry", 0, 0, false, new ToolCallCancellation)
		.then((McpResult response) { retry = response; }).ignoreResult();
	socketManager.loop();
	assert(launches == 3 && stopped.get.isError && !retry.get.isError);
	assert(retry.get.text.canFind("Condition already met (exit 0)") && retry.get.text.canFind("retry"));
}

@("Sleeping mailbox launch and first-write failures keep the wait and park queued questions")
unittest
{
	import cydo.agent.session : SessionSubmissionCancelled;
	import cydo.workflow.sessions.task_runner : SleepingExitFixture;

	foreach (failure; ["create", "startup", "first write", "native enqueue"])
	{
		auto scratch = TestDir("mailbox-provisional-wake");
		auto f = new SleepingExitFixture(scratch.path);
		assert(f.database.createTask() == 2);
		f.addTask(2, TaskStatus.active, "", false);
		f.waits.schedule(1);
		string[] deliveryErrors;
		auto receipt = new Promise!SubmissionOutcome;
		bool accepted;
		auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: id => id in f.tasks,
			taskSessionRunner: () => f.runner,
			shuttingDown: () => false,
			canReceiveAsk: id => true,
			afterWorkspacesSettled: lookup => lookup(),
			placementsShareWorkspace: (aw, ap, bw, bp) => true,
			persistInsertQuestion: &f.database.insertQuestion,
			persistDeleteQuestion: &f.database.deleteQuestion,
			transitionTaskFrom: (int id, TaskStatus[] from, TaskStatus to, TaskNotificationChange change) {
				assert(id == 2 && from.canFind(f.tasks[id].status));
				f.tasks[id].status = to;
			},
			broadcastFocusHint: (int, int) {},
			systemKeyword: () => "SYSTEM",
			buildKnownSystemMessageMeta: (kind, subject, vars, bodyVar, sourceTid) => CydoMeta.init,
			readPromptFile: (path, project, vars) => vars["message"],
			wakeSession: (id, write) => f.runner.wakeSession(id, write),
			sessionForTask: &f.runner.sessionForTask,
			claimTurn: (id, purpose) => f.runner.claimTurn(id, purpose),
			settleClaim: &f.runner.settleClaim,
			appendAndBroadcastRecoveryDeliveryDiagnostic: (int id, string subject, string body) {
				assert(id == 1);
				deliveryErrors ~= body;
			},
			sendPreparedKnownSystemMessage: (int id, AgentSession target, TurnClaim claim,
				const(ContentBlock)[] blocks, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
				if (failure == "native enqueue")
				{
					f.task.acceptSubmission(claim);
					commit(f.task);
					accepted = true;
					return resolve(SubmissionOutcome());
				}
				return receipt;
			},
		));
		f.parkMailbox = &backend.parkMailbox;
		f.runner.host_.pump = &backend.pump;
		f.runner.host_.failSessionQuestionsOnExit = &backend.failSessionQuestionsOnExit;
		if (failure == "create")
			f.agent.createFailure = "Agent launcher is unavailable";
		Nullable!McpResult answer;
		backend.handleAsk("2", new RecordingEnricher, "Question for the sleeper", 1, new ToolCallCancellation)
			.then((McpResult result) { answer = result; }).ignoreResult();
		drainNextTicks();
		assert(f.agent.createCalls == 1);
		if (failure == "create")
		{
			assert(f.diagnostics.length == 1 && deliveryErrors.length == 1);
			assert(backend.mailbox(1).parked && backend.mailbox(1).events.length == 1);
			backend.mailbox(1).push(MailboxEvent(MailboxEvent.Kind.question, 0,
				backend.mailbox(1).events[0].qid));
			assert(backend.pump(1));
			drainNextTicks();
			assert(f.agent.createCalls == 2 && backend.mailbox(1).parked);
		}
		else
		{
			f.assertIntact(false);
			if (failure == "first write")
			{
				receipt.fulfill(SubmissionOutcome(new Exception("first write rejected")));
				drainNextTicks();
				assert(f.task.processQueue.deadPending);
			}
			else
				f.agent.sessions[0].failureAtExit = "Agent startup failed";
			f.agent.sessions[0].exit(failure == "first write" ? 0 : 127);
			if (failure == "startup")
				receipt.fulfill(SubmissionOutcome(new SessionSubmissionCancelled("session closed")));
			drainNextTicks();
			assert(f.agent.createCalls == 1 && backend.mailbox(1).parked);
			assert(backend.mailbox(1).events.length == (accepted ? 0 : 1));
			assert(answer.isNull != accepted);
			if (accepted)
				assert(answer.get.text.canFind("Session ended while waiting for Ask response"));
		}
		f.assertIntact();
		f.waits.suspend(1);
	}
}

@("An admitted Ask confirms the provisional wake before putting the caller in waiting")
unittest
{
	import cydo.workflow.sessions.task_runner : SleepingExitFixture;

	auto scratch = TestDir("mailbox-mcp-confirms-wake");
	auto f = new SleepingExitFixture(scratch.path);
	assert(f.database.createTask() == 2);
	f.addTask(2, TaskStatus.active, "", false);
	f.tasks[2].observeTurn();
	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: id => id in f.tasks,
		taskSessionRunner: () => f.runner,
		shuttingDown: () => false,
		touchTask: (int) {},
		persistLastActive: (int, long) {},
		canReceiveAsk: id => true,
		afterWorkspacesSettled: lookup => lookup(),
		placementsShareWorkspace: (aw, ap, bw, bp) => true,
		persistInsertQuestion: &f.database.insertQuestion,
		transitionTaskFrom: &f.lifecycle.transitionTask,
		broadcastFocusHint: (int, int) {},
	));
	f.message((target, claim) {
		f.task.acceptSubmission(claim);
		return SubmissionOutcome();
	});
	drainNextTicks();
	f.assertIntact(false);
	backend.host_.liveToolCalls.openTask(1);
	backend.host_.liveToolCalls.toolStarted(1, "ask-item", 1);
	backend.dispatchTool("Ask", "1", "ask-item", JSONFragment(`{"message":"Question","tid":2}`),
		new ToolCallCancellation).ignoreResult();
	drainNextTicks();
	assert(f.task.status == TaskStatus.waiting && f.database.loadConditionWaits().length == 0);
	assert(f.waits.cancelledWait(1) == "marker");
	assert(backend.mailbox(2).events.length == 1);
}

@("A late tool request cannot reopen a sleeper ended during provisional startup")
unittest
{
	import cydo.workflow.sessions.task_runner : SleepingExitFixture;

	auto scratch = TestDir("ended-provisional-mcp");
	auto f = new SleepingExitFixture(scratch.path);
	f.waits.schedule(1);
	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: id => id in f.tasks,
		taskSessionRunner: () => f.runner,
		activateRunningTurn: (int) { assert(false, "Late MCP call reopened task"); return false; },
		touchTask: (int) {},
		persistLastActive: (int, long) {},
	));
	f.runner.host_.openToolCalls = &backend.host_.liveToolCalls.openTask;
	f.runner.host_.closeToolCalls = &backend.host_.liveToolCalls.closeTask;
	f.message((target, claim) {
		f.task.acceptSubmission(claim);
		return SubmissionOutcome();
	});
	drainNextTicks();
	f.assertIntact(false);
	auto target = f.agent.sessions[0];
	backend.host_.liveToolCalls.toolStarted(1, "late-ask", 1);
	f.runner.requestTaskEnd(1);
	assert(f.task.status == TaskStatus.completed && f.runner.sessionForTask(1) is target);
	auto result = awaitCreateTaskResult(backend.dispatchTool("Ask", "1", "late-ask",
		JSONFragment(`{"message":"Late question","tid":2}`), new ToolCallCancellation));
	assert(result.isError && result.text == "Session ended");
	target.exit(0);
	drainNextTicks();
	assert(f.task.status == TaskStatus.completed && f.database.loadConditionWaits().length == 0);
}

version (unittest) private final class MailboxCarrierFixture
{
	BatchInvariantFixture f;
	WorkflowToolsBackend b;

	this(string path)
	{
		f = new BatchInvariantFixture(path);
		foreach (tid; [3, 4])
		{
			f.tasks[tid] = TaskData(tid, "local", f.projectPath);
			f.tasks[tid].status = TaskStatus.active;
			f.tasks[tid].firstSubmissionAccepted = true;
		}
		foreach (tid; [1, 2, 3, 4])
			f.tasks[tid].observeTurn();
		b = f.makeBackend();
		b.host_.sessionForTask = (int tid) => null;
		b.host_.canWrite = (int tid, AgentSession target) => true;
	}

	void track(int tid, Promise!McpResult pending, ref McpResult receipt)
	{
		import std.conv : to;
		auto dest = &receipt;
		pending.then((McpResult result) {
			assert(!result.isError, result.text);
			*dest = result;
			b.onToolCallDelivered(tid.to!string, result);
		}).ignoreResult();
	}

	void task(int child, ToolCallEnricher call, ref McpResult receipt)
	{
		f.tasks[child].parentTid = 1;
		track(1, b.registerBatchAndAwait("1", call, [LaunchedTask(child)],
			new ToolCallCancellation), receipt);
		drainNextTicks();
	}

	int startChildQuestion(ref McpResult childAsk)
	{
		McpResult taskReceipt;
		task(2, new RecordingEnricher, taskReceipt);
		ask(2, 1, childAsk);
		auto question = parseMailboxIncomingEvent!QuestionResult(taskReceipt);
		assert(question.tid == 2 && childAsk.text is null);
		return question.qid;
	}

	void assertSettled()
	{
		assert(b.questions_.length == 0 && b.carriers_.length == 0);
		assert(b.mailbox(1).empty && !b.batchRegistry_.hasBatches(1));
	}

	void startBackgroundChild()
	{
		auto call = new RecordingEnricher;
		McpResult receipt;
		task(2, call, receipt);
		assert(receipt.text is null);
		assert(b.backgroundCarrier(1, call) is null);
		drainNextTicks();
		assert(receipt.text.canFind("manually backgrounded"));
	}

	void ask(int from, int toTid, ref McpResult receipt)
	{
		import std.conv : to;
		track(from, b.handleAsk(from.to!string, new RecordingEnricher, "question", toTid,
			new ToolCallCancellation), receipt);
		drainNextTicks();
	}

	void answer(int from, int id, ref McpResult receipt)
	{
		import std.conv : to;
		track(from, b.handleAnswer(from.to!string, new RecordingEnricher, id, "reply"), receipt);
		drainNextTicks();
	}

	void pumpQuestions(size_t count, int tid = 1)
	{
		auto sent = f.sentTids.length;
		auto bodies = f.sentBodies.length;
		assert(b.mailbox(tid).events.length == count);
		f.tasks[tid].closeTurnForTest();
		assert(b.pump(tid));
		drainNextTicks();
		assert(b.mailbox(tid).empty && f.sentTids[sent .. $] == [tid]
			&& f.sentBodies[bodies .. $].length == count);
		assert(f.tasks[tid].turns.busy);
	}

	void finishChild(int tid)
	{
		f.tasks[tid].resultText = "finished";
		assert(b.finalizeCompletedSubTask(tid));
		drainNextTicks();
	}
}

@("A Task call waits for its own children while the task owes an unrelated child")
unittest
{
	auto scratch = TestDir("mailbox-independent-task");
	auto v = new MailboxCarrierFixture(scratch.path);
	McpResult childAsk, task, reply;
	auto qid = v.startChildQuestion(childAsk);

	v.task(3, new RecordingEnricher, task);
	assert(task.text is null && v.b.carriers_.get(1, null).length == 1);
	v.finishChild(3);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(task).tasks[0]
		.json.jsonParse!TaskResult.tid == 3);

	v.answer(1, qid, reply);
	assert(parseMailboxIncomingEvent!AnswerResult(childAsk).qid == qid);
	v.finishChild(2);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(reply).tasks[0]
		.json.jsonParse!TaskResult.tid == 2);
	v.assertSettled();
}

@("An independent Ask keeps its reserved reply through release scans")
unittest
{
	foreach (scanOnConsumption; [false, true])
	{
		auto scratch = TestDir("mailbox-independent-ask");
		auto v = new MailboxCarrierFixture(scratch.path);
		McpResult childAsk, peerAsk, peerReply, childReply, otherAsk, otherReply;
		auto childQid = v.startChildQuestion(childAsk);

		v.ask(1, 4, peerAsk);
		assert(peerAsk.text is null && v.b.carriers_.get(1, null).length == 1);
		v.pumpQuestions(1, 4);
		auto peerQid = v.b.presentedQuestionFor(4, 1);
		if (scanOnConsumption)
		{
			v.f.tasks[5] = TaskData(5, "local", v.f.projectPath);
			v.f.tasks[5].status = TaskStatus.active;
			v.f.createHeldBatch(v.b, 4, [5]);
			v.ask(3, 4, otherAsk);
		}

		// In the consumption case, this Answer reserves the reply and then
		// consumes the already-queued question synchronously.
		v.track(4, v.b.handleAnswer("4", new RecordingEnricher, peerQid, "reply"), peerReply);
		if (!scanOnConsumption)
		{
			// Push an unrelated Ask while the reply is reserved.
			v.b.host_.afterWorkspacesSettled = lookup => lookup();
			v.track(3, v.b.handleAsk("3", new RecordingEnricher, "other question", 4,
				new ToolCallCancellation), otherAsk);
		}
		assert(v.b.mailbox(1).hasReservations && v.b.carriers_.get(1, null).length == 1);
		drainNextTicks();
		auto event = parseMailboxIncomingEvent!AnswerResult(peerAsk);
		assert(event.status == "answered" && event.qid == peerQid);

		if (scanOnConsumption)
			assert(parseMailboxIncomingEvent!QuestionResult(peerReply).tid == 3);
		else
		{
			assert(peerReply.text.jsonParse!AnswerResult.status == "delivered");
			v.pumpQuestions(1, 4);
		}
		auto otherQid = v.b.presentedQuestionFor(4, 3);
		v.answer(4, otherQid, otherReply);
		assert(parseMailboxIncomingEvent!AnswerResult(otherAsk).qid == otherQid);
		if (scanOnConsumption)
		{
			v.finishChild(5);
			assert(parseMailboxIncomingEvent!BatchResultEnvelope(otherReply).tasks[0]
				.json.jsonParse!TaskResult.tid == 5);
		}

		v.answer(1, childQid, childReply);
		assert(parseMailboxIncomingEvent!AnswerResult(childAsk).qid == childQid);
		v.finishChild(2);
		assert(parseMailboxIncomingEvent!BatchResultEnvelope(childReply).tasks[0]
			.json.jsonParse!TaskResult.tid == 2);
		v.assertSettled();
	}
}

@("Only the carrier whose dependency owes the reply is released")
unittest
{
	foreach (askFirst; [false, true])
	{
		auto scratch = TestDir("mailbox-selective-release");
		auto v = new MailboxCarrierFixture(scratch.path);
		McpResult task, peerAsk, childAsk, childReply, peerReply;
		if (askFirst)
			v.ask(1, 4, peerAsk);
		v.task(3, new RecordingEnricher, task);
		if (!askFirst)
			v.ask(1, 4, peerAsk);
		v.pumpQuestions(1, 4);
		auto peerQid = v.b.presentedQuestionFor(4, 1);

		v.ask(3, 1, childAsk);
		auto question = parseMailboxIncomingEvent!QuestionResult(askFirst ? peerAsk : task);
		assert(question.tid == 3);
		if (askFirst)
		{
			auto released = task.text.jsonParse!CarrierResult;
			assert(released.interruption == "This call returned early so you can reply to a pending question that a task you are waiting on needs.");
			assert(released.note is null && released.incoming_event.json is null);
			assert(released.result.get.tasks == [3] && released.result.get.status == "in_progress");
			assert(released.result.get.note.canFind("Sub-task 3 has started. Its result"));
			assert(1 !in v.b.carriers_);
			v.answer(1, question.qid, childReply);
			v.answer(4, peerQid, peerReply);
			assert(parseMailboxIncomingEvent!AnswerResult(childReply).qid == peerQid);
		}
		else
		{
			assert(peerAsk.text is null && v.b.carriers_.get(1, null).length == 1);
			v.answer(4, peerQid, peerReply);
			auto event = parseMailboxIncomingEvent!AnswerResult(peerAsk);
			assert(event.status == "answered" && event.qid == peerQid);
			v.answer(1, question.qid, childReply);
		}
		assert(parseMailboxIncomingEvent!AnswerResult(childAsk).qid == question.qid);
		assert(peerReply.text.jsonParse!AnswerResult.status == "delivered");
		v.finishChild(3);
		if (askFirst)
		{
			v.f.tasks[1].closeTurnForTest();
			assert(v.b.pump(1));
			drainNextTicks();
		}
		else
			assert(parseMailboxIncomingEvent!BatchResultEnvelope(childReply).tasks[0]
				.json.jsonParse!TaskResult.tid == 3);
		v.assertSettled();
	}
}

@("An Ask whose reply a sibling took widens to the whole wait")
unittest
{
	auto scratch = TestDir("mailbox-dynamic-ask");
	auto v = new MailboxCarrierFixture(scratch.path);
	enum parent = 1, firstChild = 2, secondChild = 3, peer = 4, intermediary = 5;
	v.f.tasks[intermediary] = TaskData(intermediary, "local", v.f.projectPath);
	v.f.tasks[intermediary].status = TaskStatus.active;
	v.f.tasks[intermediary].firstSubmissionAccepted = true;
	v.f.tasks[intermediary].observeTurn();

	McpResult firstAsk, secondTask, parentAsk, peerReply;
	auto parentQid = v.startChildQuestion(firstAsk);
	v.task(secondChild, new RecordingEnricher, secondTask);
	v.ask(parent, peer, parentAsk);
	assert(secondTask.text is null && parentAsk.text is null
		&& v.b.carriers_.get(parent, null).length == 2);
	v.pumpQuestions(1, peer);
	auto peerQid = v.b.presentedQuestionFor(peer, parent);
	v.answer(peer, peerQid, peerReply);
	auto event = parseMailboxIncomingEvent!AnswerResult(secondTask);
	assert(event.status == "answered" && event.qid == peerQid && event.tid == peer);
	assert(peerReply.text.jsonParse!AnswerResult.status == "delivered");
	auto released = parentAsk.text.jsonParse!CarrierResult;
	assert(released.interruption == "This call returned early so you can reply to a pending question that a task you are waiting on needs.");
	assert(released.note.canFind("Results of your outstanding sub-tasks and questions will be returned"));
	assert(released.incoming_event.json is null && released.result.isNull);
	assert(parent !in v.b.carriers_);

	McpResult secondAsk, intermediaryAsk, firstReply, intermediaryReply, parentReply;
	v.ask(secondChild, intermediary, secondAsk);
	// The intermediary's Ask carries the second child's queued question.
	v.ask(intermediary, firstChild, intermediaryAsk);
	auto secondQuestion = parseMailboxIncomingEvent!QuestionResult(intermediaryAsk);
	assert(secondQuestion.tid == secondChild);
	auto intermediaryQuestion = parseMailboxIncomingEvent!QuestionResult(firstAsk);
	assert(intermediaryQuestion.tid == intermediary);

	v.answer(firstChild, intermediaryQuestion.qid, firstReply);
	v.answer(intermediary, secondQuestion.qid, intermediaryReply);
	assert(parseMailboxIncomingEvent!AnswerResult(intermediaryReply).qid == intermediaryQuestion.qid);
	assert(parseMailboxIncomingEvent!AnswerResult(secondAsk).qid == secondQuestion.qid);
	v.answer(parent, parentQid, parentReply);
	assert(parseMailboxIncomingEvent!AnswerResult(firstReply).qid == parentQid);
	v.finishChild(firstChild);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(parentReply).tasks[0]
		.json.jsonParse!TaskResult.tid == firstChild);
	v.finishChild(secondChild);
	v.f.tasks[parent].closeTurnForTest();
	assert(v.b.pump(parent));
	drainNextTicks();
	v.assertSettled();
}

@("Only one parallel Answer waits for the outstanding batch")
unittest
{
	foreach (reverseAsk; [false, true])
	foreach (reverseAnswer; [false, true])
	{
		auto scratch = TestDir("mailbox-answers");
		auto v = new MailboxCarrierFixture(scratch.path);
		v.startBackgroundChild();
		McpResult[2] ask, answer;
		foreach (i; [cast(size_t) reverseAsk, cast(size_t) !reverseAsk])
			v.ask(cast(int) i + 3, 1, ask[i]);
		v.pumpQuestions(2);
		foreach (i; [cast(size_t) reverseAnswer, cast(size_t) !reverseAnswer])
		{
			auto qid = v.b.presentedQuestionFor(1, cast(int) i + 3);
			assert(qid > 0);
			v.track(1, v.b.handleAnswer("1", new RecordingEnricher, qid, "reply"), answer[i]);
			drainNextTicks();
			assert(parseMailboxIncomingEvent!AnswerResult(ask[i]).qid == qid);
			v.f.tasks[cast(int) i + 3].status = TaskStatus.completed;
		}
		assert(answer[reverseAnswer].text is null);
		assert(v.b.mailbox(1).hasWaiter);
		assert(answer[!reverseAnswer].text.jsonParse!AnswerResult.status == "delivered");
		v.finishChild(2);
		size_t returned = cast(size_t) (answer[0].text !is null)
			+ cast(size_t) (answer[1].text !is null);
		assert(v.b.describeWait(1) == CarrierWait.init && v.b.questions_.length == 0);
		assert(v.f.tasks[1].turns.busy && !v.b.pump(1));
		assert(!v.b.mailbox(1).hasWaiter);
		assert(returned == 2);
		assert(parseMailboxIncomingEvent!BatchResultEnvelope(answer[reverseAnswer]).tasks[0]
			.json.jsonParse!TaskResult.tid == 2);
	}
}

@("Task receives its batch when a sibling Answer returns delivered")
unittest
{
	foreach (answerFirst; [false, true])
	foreach (newChildFinishesFirst; [false, true])
	{
		auto scratch = TestDir("mailbox-mixed");
		auto v = new MailboxCarrierFixture(scratch.path);
		v.startBackgroundChild();
		McpResult ask, answer, task;
		v.ask(4, 1, ask);
		v.pumpQuestions(1);
		auto qid = v.b.presentedQuestionFor(1, 4);
		assert(qid > 0);
		auto taskCall = new RecordingEnricher;
		if (!answerFirst)
			v.task(3, taskCall, task);
		v.answer(1, qid, answer);
		if (answerFirst)
			v.task(3, taskCall, task);
		assert(answer.text.jsonParse!AnswerResult.status == "delivered" && task.text is null);
		assert(parseMailboxIncomingEvent!AnswerResult(ask).qid == qid);
		v.f.tasks[4].status = TaskStatus.completed;
		v.finishChild(newChildFinishesFirst ? 3 : 2);
		v.finishChild(newChildFinishesFirst ? 2 : 3);
		assert(parseMailboxIncomingEvent!BatchResultEnvelope(task).tasks[0]
			.json.jsonParse!TaskResult.tid == 3);
		assert(v.b.mailbox(1).events.length == 1 && !v.b.mailbox(1).hasWaiter);
		assert(v.b.batchRegistry_.children(BatchHandle(1, v.b.mailbox(1).events[0].batchId)) == [2]);
		v.f.tasks[1].closeTurnForTest();
		assert(v.b.pump(1));
		drainNextTicks();
		assert(v.b.mailbox(1).empty && !v.b.batchRegistry_.hasBatches(1));
	}
}

@("A serial late Ask releases the parent Answer")
unittest
{
	auto scratch = TestDir("mailbox-late-edge");
	auto v = new MailboxCarrierFixture(scratch.path);
	v.f.tasks[1].parentTid = 3;
	McpResult task, grandparentAsk, childAsk, parentAnswer;
	v.task(2, new RecordingEnricher, task);
	v.ask(3, 1, grandparentAsk);
	auto parentQid = parseMailboxIncomingEvent!QuestionResult(task).qid;
	v.ask(2, 1, childAsk);
	v.pumpQuestions(1);
	auto childQid = v.b.presentedQuestionFor(1, 2);
	v.answer(1, childQid, parentAnswer);
	assert(parentAnswer.text is null);
	assert(parseMailboxIncomingEvent!AnswerResult(childAsk).qid == childQid);

	McpResult lateAsk, grandparentAnswer, finalAnswer;
	v.ask(2, 3, lateAsk);
	auto lateQid = parseMailboxIncomingEvent!QuestionResult(grandparentAsk).qid;
	assert(parentAnswer.text.jsonParse!AnswerResult.status == "delivered");
	v.answer(3, lateQid, grandparentAnswer);
	assert(grandparentAnswer.text is null);
	assert(parseMailboxIncomingEvent!AnswerResult(lateAsk).qid == lateQid);
	v.finishChild(2);
	v.f.tasks[1].closeTurnForTest();
	assert(v.b.pump(1));
	drainNextTicks();
	v.answer(1, parentQid, finalAnswer);
	assert(finalAnswer.text !is null);
	assert(parseMailboxIncomingEvent!AnswerResult(grandparentAnswer).qid == parentQid);
	assert(v.b.questions_.length == 0 && v.b.carriers_.length == 0);
}

@("A late Ask and a parallel Answer do not close a cycle")
unittest
{
	auto scratch = TestDir("mailbox-late-cycle");
	auto v = new MailboxCarrierFixture(scratch.path);
	v.f.tasks[1].parentTid = 3;
	McpResult task, externalAsk, grandparentAsk, grandparentAnswer, childAsk, parentAnswer;
	v.ask(4, 3, externalAsk);
	v.pumpQuestions(1, 3);
	auto externalQid = v.b.presentedQuestionFor(3, 4);
	assert(externalQid > 0);

	v.task(2, new RecordingEnricher, task);
	v.ask(3, 1, grandparentAsk);
	auto parentQid = parseMailboxIncomingEvent!QuestionResult(task).qid;
	v.track(3, v.b.handleAnswer("3", new RecordingEnricher, externalQid, "reply to peer"), grandparentAnswer);
	drainNextTicks();
	assert(grandparentAsk.text is null && grandparentAnswer.text.jsonParse!AnswerResult.status == "delivered");
	assert(parseMailboxIncomingEvent!AnswerResult(externalAsk).qid == externalQid);
	v.f.tasks[4].status = TaskStatus.completed;

	v.ask(2, 1, childAsk);
	v.pumpQuestions(1);
	v.answer(1, v.b.presentedQuestionFor(1, 2), parentAnswer);
	assert(childAsk.text !is null);
	assert(parentAnswer.text is null);

	McpResult lateAsk, replyToGrandparent, replyToChild;
	v.ask(2, 3, lateAsk);
	auto lateQid = parseMailboxIncomingEvent!QuestionResult(grandparentAsk).qid;
	assert(v.b.presentedQuestionFor(3, 2) == lateQid);
	assert(v.b.presentedQuestionFor(1, 3) == parentQid);
	assert(lateAsk.text is null && !v.b.mailbox(3).hasWaiter);
	assert(parentAnswer.text.jsonParse!AnswerResult.status == "delivered");

	v.answer(1, parentQid, replyToGrandparent);
	v.answer(3, lateQid, replyToChild);
	assert(lateAsk.text !is null && replyToChild.text !is null);
	v.finishChild(2);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(replyToGrandparent).tasks[0]
		.json.jsonParse!TaskResult.tid == 2);
	assert(v.b.questions_.length == 0 && v.b.carriers_.length == 0);
}

@("A late Ask reaches the grandparent's Task instead of its Ask")
unittest
{
	auto scratch = TestDir("mailbox-late-task");
	auto v = new MailboxCarrierFixture(scratch.path);
	v.f.tasks[1].parentTid = 3;
	v.f.tasks[4].parentTid = 3;
	McpResult task, gTask, gAsk, cAsk, pAnswer, lateAsk;
	v.task(2, new RecordingEnricher, task);
	v.track(3, v.b.registerBatchAndAwait("3", new RecordingEnricher, [LaunchedTask(4)],
		new ToolCallCancellation), gTask);
	drainNextTicks();
	v.ask(3, 1, gAsk);
	auto gQid = parseMailboxIncomingEvent!QuestionResult(task).qid;
	v.ask(2, 1, cAsk);
	v.pumpQuestions(1);
	v.answer(1, v.b.presentedQuestionFor(1, 2), pAnswer);
	assert(cAsk.text !is null && pAnswer.text is null);
	v.ask(2, 3, lateAsk);
	auto cQid = parseMailboxIncomingEvent!QuestionResult(gTask).qid;
	auto released = gAsk.text.jsonParse!CarrierResult;
	assert(released.interruption == "This call returned early so you can reply to a pending question that a task you are waiting on needs."
		&& lateAsk.text is null);
	assert(pAnswer.text.jsonParse!AnswerResult.status == "delivered");
	McpResult replyToGrandparent, replyToChild;
	v.answer(1, gQid, replyToGrandparent);
	v.answer(3, cQid, replyToChild);
	assert(parseMailboxIncomingEvent!AnswerResult(lateAsk).qid == cQid);
	v.finishChild(2);
	v.finishChild(4);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(replyToGrandparent).tasks[0]
		.json.jsonParse!TaskResult.tid == 2);
	assert(parseMailboxIncomingEvent!AnswerResult(replyToChild).qid == gQid);
	v.f.tasks[3].closeTurnForTest();
	assert(v.b.pump(3));
	drainNextTicks();
	assert(v.b.questions_.length == 0 && v.b.carriers_.length == 0);
}

@("Distinct batch behind a Task and an Ask")
unittest
{
	auto scratch = TestDir("mailbox-three-carriers");
	auto v = new MailboxCarrierFixture(scratch.path);
	McpResult older, ask, newer, reply;
	v.task(3, new RecordingEnricher, older);
	v.ask(1, 4, ask);
	v.pumpQuestions(1, 4);
	v.task(2, new RecordingEnricher, newer);
	v.answer(4, v.b.presentedQuestionFor(4, 1), reply);
	assert(parseMailboxIncomingEvent!AnswerResult(older).status == "answered");
	v.finishChild(2);
	v.finishChild(3);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(newer).tasks[0]
		.json.jsonParse!TaskResult.tid == 2);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(ask).tasks[0]
		.json.jsonParse!TaskResult.tid == 3);
	assert(v.b.mailbox(1).empty && !v.b.mailbox(1).hasWaiter);
}

@("A batch returned before settlement cannot keep an Answer waiting")
unittest
{
	auto scratch = TestDir("mailbox-phantom");
	auto v = new MailboxCarrierFixture(scratch.path);
	McpResult batch, ask, answer;
	v.f.tasks[2].parentTid = 1;
	v.b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation)
		.then((McpResult result) { batch = result; }).ignoreResult();
	drainNextTicks();
	v.finishChild(2);
	assert(batch.text !is null && v.b.batchRegistry_.hasBatches(1));
	v.ask(4, 1, ask);
	v.pumpQuestions(1);
	v.answer(1, v.b.presentedQuestionFor(1, 4), answer);
	assert(ask.text !is null);
	v.b.onToolCallDelivered("1", batch);
	drainNextTicks();
	assert(answer.text.jsonParse!AnswerResult.status == "delivered" && !v.b.mailbox(1).hasWaiter);
}

@("Reciprocal Asks with a Task carrier first")
unittest
{
	foreach (presentFirst; [false, true])
	{
		auto scratch = TestDir("mailbox-reciprocal");
		auto v = new MailboxCarrierFixture(scratch.path);
		McpResult task, ask, reciprocal;
		v.task(2, new RecordingEnricher, task);
		auto call = new RecordingEnricher;
		v.track(1, v.b.handleAsk("1", call, "question", 3, new ToolCallCancellation), ask);
		drainNextTicks();
		if (presentFirst)
			v.pumpQuestions(1, 3);
		v.ask(3, 1, reciprocal);
		auto reciprocalQid = parseMailboxIncomingEvent!QuestionResult(task).qid;
		assert(reciprocalQid == v.b.presentedQuestionFor(1, 3));
		assert(ask.text.canFind("This call returned early") && !v.b.mailbox(1).hasWaiter);
		if (presentFirst)
			assert(reciprocal.text.canFind("This call returned early"));
		else
			assert(parseMailboxIncomingEvent!QuestionResult(reciprocal).tid == 1);

		McpResult replyToFirst, replyToReciprocal;
		v.answer(1, reciprocalQid, replyToReciprocal);
		v.answer(3, v.b.presentedQuestionFor(3, 1), replyToFirst);
		assert(parseMailboxIncomingEvent!AnswerResult(replyToReciprocal).status == "answered");
		assert(parseMailboxIncomingEvent!AnswerResult(replyToFirst).qid == reciprocalQid);
		v.finishChild(2);
		v.f.tasks[1].closeTurnForTest();
		assert(v.b.pump(1));
		drainNextTicks();
		assert(v.b.questions_.length == 0 && v.b.mailbox(1).empty);
		assert(!v.b.mailbox(1).hasWaiter && !v.b.batchRegistry_.hasBatches(1));
	}
}

@("An exiting Task re-offers its queued batch to a waiting Ask")
unittest
{
	auto scratch = TestDir("mailbox-reoffer");
	auto v = new MailboxCarrierFixture(scratch.path);
	McpResult task, ask, peerAsk;
	v.task(2, new RecordingEnricher, task);
	v.ask(1, 4, ask);
	// Queue the batch while Task reserves a question and still holds its claim.
	v.b.host_.afterWorkspacesSettled = lookup => lookup();
	auto persist = v.b.host_.persistTaskDepResult;
	v.b.host_.persistTaskDepResult = (ulong batchId, int tid, string json) {
		persist(batchId, tid, json);
		v.track(3, v.b.handleAsk("3", new RecordingEnricher, "take Task", 1,
			new ToolCallCancellation), peerAsk);
	};
	v.f.tasks[2].resultText = "finished";
	assert(v.b.finalizeCompletedSubTask(2));
	advanceSubtaskResultToDelivery();
	assert(v.b.mailbox(1).events.length == 2
		&& v.b.mailbox(1).events[0].kind == MailboxEvent.Kind.question
		&& v.b.mailbox(1).events[1].kind == MailboxEvent.Kind.batch);
	assert(v.b.mailbox(1).freeCount == 1);
	drainNextTicks();
	assert(parseMailboxIncomingEvent!QuestionResult(task).tid == 3);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(ask).tasks[0]
		.json.jsonParse!TaskResult.tid == 2);
	McpResult answer, reply;
	v.answer(1, parseMailboxIncomingEvent!QuestionResult(task).qid, answer);
	assert(peerAsk.text !is null);
	v.pumpQuestions(1, 4);
	v.answer(4, v.b.presentedQuestionFor(4, 1), reply);
	assert(parseMailboxIncomingEvent!AnswerResult(answer).status == "answered");
	assert(v.b.mailbox(1).empty && !v.b.mailbox(1).hasWaiter);
}

@("An Answer takes a queued question synchronously before a parallel Answer waits")
unittest
{
	auto scratch = TestDir("mailbox-parallel-answer-retry");
	auto v = new MailboxCarrierFixture(scratch.path);
	v.f.createHeldBatch(v.b, 1, [2]);
	v.f.tasks[5] = TaskData(5, "local", v.f.projectPath);
	v.f.tasks[5].status = TaskStatus.active;
	v.f.tasks[5].firstSubmissionAccepted = true;
	v.f.tasks[5].observeTurn();

	McpResult firstAsk, secondAsk, cancelledAsk, firstAnswer, secondAnswer;
	v.ask(3, 1, firstAsk);
	v.ask(4, 1, secondAsk);
	v.pumpQuestions(2);
	auto firstQid = v.b.presentedQuestionFor(1, 3);
	auto secondQid = v.b.presentedQuestionFor(1, 4);

	v.b.handleAsk("5", new RecordingEnricher, "question", 1, new ToolCallCancellation)
		.then((McpResult result) { cancelledAsk = result; }).ignoreResult();
	drainNextTicks();
	assert(v.b.mailbox(1).events.length == 1);

	// End the asker after the first Answer has taken the queued question.
	v.track(1, v.b.handleAnswer("1", new RecordingEnricher, firstQid, "reply"), firstAnswer);
	assert(v.b.mailbox(1).empty && !v.b.mailbox(1).hasWaiter);
	v.track(1, v.b.handleAnswer("1", new RecordingEnricher, secondQid, "reply"), secondAnswer);
	assert(v.b.mailbox(1).hasWaiter);
	v.f.tasks[5].status = TaskStatus.failed;
	v.b.onTaskTerminal(5);
	drainNextTicks();

	assert(parseMailboxIncomingEvent!AnswerResult(firstAsk).qid == firstQid);
	assert(parseMailboxIncomingEvent!AnswerResult(secondAsk).qid == secondQid);
	assert(cancelledAsk.isError && parseMailboxIncomingEvent!FailedQuestionResult(cancelledAsk).status == "ended");
	assert(parseMailboxIncomingEvent!QuestionResult(firstAnswer).tid == 5);
	assert(secondAnswer.text is null);
	v.finishChild(2);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(secondAnswer).tasks[0]
		.json.jsonParse!TaskResult.tid == 2);
	assert(v.b.mailbox(1).empty && !v.b.mailbox(1).hasWaiter);
	assert(!v.b.hasOutstandingWork(1));
}

@("A sibling Ask releases an Answer that reserved a question")
unittest
{
	auto scratch = TestDir("mailbox-fulfilled-answer-retry");
	auto v = new MailboxCarrierFixture(scratch.path);
	v.f.createHeldBatch(v.b, 1, [2]);

	McpResult initialAsk, answer, cancelledAsk, siblingAsk, siblingAnswer;
	v.ask(3, 1, initialAsk);
	v.pumpQuestions(1);
	auto initialQid = v.b.presentedQuestionFor(1, 3);
	v.answer(1, initialQid, answer);
	assert(parseMailboxIncomingEvent!AnswerResult(initialAsk).qid == initialQid);
	assert(answer.text is null && v.b.mailbox(1).hasWaiter);

	// The incoming question is reserved when the sibling Ask starts.
	// Releasing the Answer makes it available to the incoming Ask immediately.
	v.b.host_.afterWorkspacesSettled = lookup => lookup();
	v.b.handleAsk("4", new RecordingEnricher, "question", 1, new ToolCallCancellation)
		.then((McpResult result) { cancelledAsk = result; }).ignoreResult();
	assert(v.b.mailbox(1).hasWaiter && v.b.mailbox(1).freeCount == 0
		&& v.b.mailbox(1).events.length == 1);
	v.track(1, v.b.handleAsk("1", new RecordingEnricher, "question", 3,
		new ToolCallCancellation), siblingAsk);
	assert(1 !in v.b.carriers_ && !v.b.mailbox(1).hasWaiter && v.b.mailbox(1).empty);
	v.f.tasks[4].status = TaskStatus.failed;
	v.b.onTaskTerminal(4);
	drainNextTicks();

	assert(cancelledAsk.isError && parseMailboxIncomingEvent!FailedQuestionResult(cancelledAsk).status == "ended");
	assert(answer.text !is null, "The Answer must settle after the sibling Ask takes over");
	auto delivered = answer.text.jsonParse!AnswerResult;
	assert(delivered.status == "delivered" && delivered.qid == initialQid);
	assert(parseMailboxIncomingEvent!QuestionResult(siblingAsk).tid == 4);
	v.finishChild(2);

	v.pumpQuestions(1, 3);
	auto siblingQid = v.b.presentedQuestionFor(3, 1);
	v.answer(3, siblingQid, siblingAnswer);
	assert(siblingAnswer.text.jsonParse!AnswerResult.status == "delivered");
	v.f.tasks[1].closeTurnForTest();
	assert(v.b.pump(1));
	drainNextTicks();
	assert(v.b.mailbox(1).empty && !v.b.mailbox(1).hasWaiter);
	assert(!v.b.hasOutstandingWork(1));
}

@("Cancelling a waiting Task lets a replacement Answer receive its batch")
unittest
{
	auto scratch = TestDir("mailbox-cancel-task");
	auto v = new MailboxCarrierFixture(scratch.path);
	McpResult incomingAsk, cancelledTask, replacement;
	v.ask(3, 1, incomingAsk);
	v.pumpQuestions(1);
	auto qid = v.b.presentedQuestionFor(1, 3);

	auto cancellation = new ToolCallCancellation;
	v.b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], cancellation)
		.then((McpResult result) { cancelledTask = result; }).ignoreResult();
	drainNextTicks();
	assert(cancelledTask.text is null && v.b.mailbox(1).hasWaiter);
	assert(v.b.claimedBatches_.length == 1);

	cancellation.cancel();
	assert(1 !in v.b.carriers_ && !v.b.mailbox(1).hasWaiter);
	assert(v.b.claimedBatches_.length == 0);
	v.answer(1, qid, replacement);
	assert(cancelledTask.isError && cancelledTask.text == WorkflowToolsBackend.cancelled);
	assert(v.b.hasOutstandingWork(1));

	assert(parseMailboxIncomingEvent!AnswerResult(incomingAsk).qid == qid);
	assert(replacement.text is null && v.b.mailbox(1).hasWaiter);
	v.finishChild(2);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(replacement).tasks[0]
		.json.jsonParse!TaskResult.tid == 2);
}

@("Cancelling a waiting Ask lets a replacement Answer receive its reply")
unittest
{
	auto scratch = TestDir("mailbox-cancel-ask");
	auto v = new MailboxCarrierFixture(scratch.path);
	McpResult incomingAsk, cancelledAsk, replacement, peerAnswer;
	v.ask(3, 1, incomingAsk);
	v.pumpQuestions(1);
	auto incomingQid = v.b.presentedQuestionFor(1, 3);

	auto cancellation = new ToolCallCancellation;
	v.b.handleAsk("1", new RecordingEnricher, "outgoing question", 4, cancellation)
		.then((McpResult result) { cancelledAsk = result; }).ignoreResult();
	drainNextTicks();
	assert(cancelledAsk.text is null && v.b.mailbox(1).hasWaiter);
	v.pumpQuestions(1, 4);
	auto outgoingQid = v.b.presentedQuestionFor(4, 1);

	cancellation.cancel();
	assert(1 !in v.b.carriers_ && !v.b.mailbox(1).hasWaiter);
	v.answer(1, incomingQid, replacement);
	assert(cancelledAsk.isError && cancelledAsk.text == WorkflowToolsBackend.cancelled);
	assert(v.b.hasOutstandingWork(1));

	assert(parseMailboxIncomingEvent!AnswerResult(incomingAsk).qid == incomingQid);
	assert(replacement.text is null && v.b.mailbox(1).hasWaiter);
	v.answer(4, outgoingQid, peerAnswer);
	auto received = parseMailboxIncomingEvent!AnswerResult(replacement);
	assert(received.status == "answered" && received.qid == outgoingQid);
}

@("Cancelling a waiting Answer preserves the reply it already delivered")
unittest
{
	auto scratch = TestDir("mailbox-cancel-answer");
	auto v = new MailboxCarrierFixture(scratch.path);
	v.f.createHeldBatch(v.b, 1, [2]);
	McpResult incomingAsk, cancelledAnswer;
	v.ask(3, 1, incomingAsk);
	v.pumpQuestions(1);
	auto qid = v.b.presentedQuestionFor(1, 3);

	auto cancellation = new ToolCallCancellation;
	v.b.handleAnswer("1", new RecordingEnricher, qid, "already delivered", cancellation)
		.then((McpResult result) { cancelledAnswer = result; }).ignoreResult();
	assert(cancelledAnswer.text is null && v.b.mailbox(1).hasWaiter);

	cancellation.cancel();
	assert(1 !in v.b.carriers_ && !v.b.mailbox(1).hasWaiter);
	auto persisted = v.f.persistence.loadQuestions();
	assert(persisted.length == 1 && persisted[0].qid == qid);
	assert(persisted[0].state == QuestionState.answered && persisted[0].answer == "already delivered");
	drainNextTicks();
	assert(cancelledAnswer.isError && cancelledAnswer.text == WorkflowToolsBackend.cancelled);
	auto received = parseMailboxIncomingEvent!AnswerResult(incomingAsk);
	assert(received.status == "answered" && received.qid == qid);
}

@("Replacement Answer takes the batch before the cancelled Task resumes")
unittest
{
	auto scratch = TestDir("mailbox-replacement");
	auto v = new MailboxCarrierFixture(scratch.path);
	McpResult askingPeer, task, replacement;
	v.ask(3, 1, askingPeer);
	v.pumpQuestions(1);
	auto qid = v.b.presentedQuestionFor(1, 3);

	auto token = new ToolCallCancellation;
	auto taskCall = v.b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], token);
	taskCall.then((McpResult result) { task = result; }).ignoreResult();
	v.f.tasks[2].resultText = "earlier batch";
	assert(v.b.finalizeCompletedSubTask(2));
	advanceSubtaskResultToDelivery();
	token.cancel();
	assert(1 !in v.b.carriers_);
	assert(v.b.claimedBatches_.length == 0);
	auto answerCall = v.b.handleAnswer("1", new RecordingEnricher, qid, "reply");
	assert(!v.b.mailbox(1).hasWaiter && v.b.mailbox(1).empty);
	v.track(1, answerCall, replacement);
	drainNextTicks();
	assert(task.isError && task.text == WorkflowToolsBackend.cancelled);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(replacement).tasks[0]
		.json.jsonParse!TaskResult.tid == 2);
	assert(1 !in v.b.carriers_ && !v.b.mailbox(1).hasWaiter && v.b.mailbox(1).empty);
}

@("Cancelling a Task re-offers its queued batch to a sibling Ask")
unittest
{
	auto scratch = TestDir("mailbox-cancel-reoffer");
	auto v = new MailboxCarrierFixture(scratch.path);
	McpResult cancelledTask, siblingAsk, incomingAsk, peerReply;
	auto cancellation = new ToolCallCancellation;
	v.b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], cancellation)
		.then((McpResult result) { cancelledTask = result; }).ignoreResult();
	v.ask(1, 4, siblingAsk);
	v.b.host_.afterWorkspacesSettled = lookup => lookup();
	auto persist = v.b.host_.persistTaskDepResult;
	v.b.host_.persistTaskDepResult = (ulong batchId, int tid, string json) {
		persist(batchId, tid, json);
		v.b.handleAsk("3", new RecordingEnricher, "take Task", 1, new ToolCallCancellation)
			.then((McpResult result) { incomingAsk = result; }).ignoreResult();
	};
	v.f.tasks[2].resultText = "finished";
	assert(v.b.finalizeCompletedSubTask(2));
	advanceSubtaskResultToDelivery();
	assert(v.b.mailbox(1).events.length == 2
		&& v.b.mailbox(1).events[0].kind == MailboxEvent.Kind.question
		&& v.b.mailbox(1).events[1].kind == MailboxEvent.Kind.batch);

	v.f.tasks[3].status = TaskStatus.failed;
	v.b.onTaskTerminal(3);
	cancellation.cancel();
	assert(v.b.claimedBatches_.length == 0 && v.b.mailbox(1).hasWaiter);
	drainNextTicks();
	assert(cancelledTask.isError && cancelledTask.text == WorkflowToolsBackend.cancelled);
	assert(incomingAsk.isError);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(siblingAsk).tasks[0]
		.json.jsonParse!TaskResult.tid == 2);

	v.pumpQuestions(1, 4);
	auto peerQid = v.b.presentedQuestionFor(4, 1);
	v.answer(4, peerQid, peerReply);
	v.pumpQuestions(1);
	assert(v.b.carriers_.length == 0 && v.b.mailbox(1).empty);
}

version (unittest)
private void testInvalidatedSiblingHandoff(bool taskSibling, bool answerFirst, bool queuedBatch)
{
	auto scratch = TestDir("mailbox-invalidated-sibling");
	auto v = new MailboxCarrierFixture(scratch.path);
	enum parent = 1, child = 2, presentedPeer = 3, endingPeer = 4, askTarget = 5, priorChild = 6;
	foreach (tid; [askTarget, priorChild])
	{
		v.f.tasks[tid] = TaskData(tid, "local", v.f.projectPath);
		v.f.tasks[tid].status = TaskStatus.active;
		v.f.tasks[tid].firstSubmissionAccepted = true;
		v.f.tasks[tid].observeTurn();
	}
	McpResult presentedAsk, invalidatedAsk, sibling, answer;
	v.ask(presentedPeer, parent, presentedAsk);
	v.pumpQuestions(1);
	auto qid = v.b.presentedQuestionFor(parent, presentedPeer);
	if (answerFirst)
		v.f.createHeldBatch(v.b, parent, [priorChild]);

	v.b.host_.afterWorkspacesSettled = lookup => lookup();
	v.b.handleAsk("4", new RecordingEnricher, "question abandoned around handoff", parent,
		new ToolCallCancellation).then((McpResult result) { invalidatedAsk = result; }).ignoreResult();
	assert(v.b.mailbox(parent).events.length == 1);

	void dispatchAnswer()
	{
		v.track(parent, v.b.handleAnswer("1", new RecordingEnricher, qid, "reply"), answer);
	}
	if (answerFirst)
		dispatchAnswer();
	if (taskSibling)
		v.track(parent, v.b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(child)],
			new ToolCallCancellation), sibling);
	else
		v.track(parent, v.b.handleAsk("1", new RecordingEnricher, "separate question", askTarget,
			new ToolCallCancellation), sibling);

	void finishChild()
	{
		v.f.tasks[child].resultText = "finished";
		assert(v.b.finalizeCompletedSubTask(child));
	}
	if (queuedBatch)
	{
		finishChild();
		advanceSubtaskResultToDelivery();
	}
	if (!answerFirst)
		dispatchAnswer();

	v.f.tasks[endingPeer].status = TaskStatus.failed;
	v.b.onTaskTerminal(endingPeer);
	drainNextTicks();
	if (taskSibling && !queuedBatch)
		finishChild();
	if (!taskSibling)
	{
		v.pumpQuestions(1, askTarget);
		McpResult reply;
		v.answer(askTarget, v.b.presentedQuestionFor(askTarget, parent), reply);
	}
	drainNextTicks();

	assert(parseMailboxIncomingEvent!AnswerResult(presentedAsk).qid == qid);
	assert(invalidatedAsk.isError);
	assert(sibling.text !is null && answer.text !is null, "Parallel round stranded a call");
	auto handoff = answerFirst ? answer : sibling;
	auto backing = answerFirst ? sibling : answer;
	assert(parseMailboxIncomingEvent!QuestionResult(handoff).tid == endingPeer);
	if (taskSibling)
		assert(parseMailboxIncomingEvent!BatchResultEnvelope(backing).tasks[0]
			.json.jsonParse!TaskResult.tid == child);
	else
		assert(parseMailboxIncomingEvent!AnswerResult(backing).tid == askTarget);

	if (answerFirst)
	{
		v.finishChild(priorChild);
		v.pumpQuestions(1);
	}
	assert(parent !in v.b.carriers_ && !v.b.mailbox(parent).hasWaiter && v.b.mailbox(parent).empty);
}

@("Task first with a completed batch")
unittest { testInvalidatedSiblingHandoff(true, false, true); }

@("Task first with an incomplete batch")
unittest { testInvalidatedSiblingHandoff(true, false, false); }

@("Answer before Task")
unittest { testInvalidatedSiblingHandoff(true, true, false); }

@("Ask before Answer")
unittest { testInvalidatedSiblingHandoff(false, false, false); }

@("Answer before Ask")
unittest { testInvalidatedSiblingHandoff(false, true, false); }

@("Withdrawal reserves the earlier batch for a sibling Ask")
unittest
{
	auto scratch = TestDir("mailbox-custody-batch-order");
	auto v = new MailboxCarrierFixture(scratch.path);
	McpResult task, ask, reply;
	auto token = new ToolCallCancellation;
	v.b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], token)
		.then((McpResult result) { task = result; }).ignoreResult();
	v.ask(1, 4, ask);
	v.f.createHeldBatch(v.b, 1, [3]);
	v.f.tasks[2].resultText = "earlier batch";
	assert(v.b.finalizeCompletedSubTask(2));
	advanceSubtaskResultToDelivery();
	token.cancel();
	v.f.tasks[3].resultText = "later batch";
	assert(v.b.finalizeCompletedSubTask(3));
	drainNextTicks();
	assert(task.isError && task.text == WorkflowToolsBackend.cancelled);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(ask).tasks[0]
		.json.jsonParse!TaskResult.tid == 2, "Sibling Ask received the later batch");
	v.pumpQuestions(1, 4);
	v.answer(4, v.b.presentedQuestionFor(4, 1), reply);
	v.pumpQuestions(2);
	assert(1 !in v.b.carriers_ && !v.b.mailbox(1).hasWaiter && v.b.mailbox(1).empty);
}
@("Task and reciprocal Ask complete in both registration orders")
unittest
{

	foreach (taskFirst; [false, true])
	{
		auto scratch = TestDir("verifier-reciprocal-order");
		auto v = new MailboxCarrierFixture(scratch.path);
		McpResult task, ask, reciprocal, replyFromParent, replyFromPeer;
		if (taskFirst)
			v.task(2, new RecordingEnricher, task);
		v.ask(1, 3, ask);
		if (!taskFirst)
			v.task(2, new RecordingEnricher, task);
		v.pumpQuestions(1, 3);
		auto firstQid = v.b.presentedQuestionFor(3, 1);
		v.ask(3, 1, reciprocal);
		auto q = parseMailboxIncomingEvent!QuestionResult(taskFirst ? task : ask);
		assert(q.tid == 3 && q.qid > 0);
		assert(reciprocal.text.canFind("This call returned early"));
		if (!taskFirst)
		{
			assert(task.text is null && v.b.carriers_.get(1, null).length == 1);
			v.finishChild(2);
			assert(parseMailboxIncomingEvent!BatchResultEnvelope(task).tasks[0]
				.json.jsonParse!TaskResult.tid == 2);
		}
		else
			assert(ask.text.canFind("This call returned early"));
		v.answer(1, q.qid, replyFromParent);
		v.answer(3, firstQid, replyFromPeer);
		assert(parseMailboxIncomingEvent!AnswerResult(replyFromPeer).qid == q.qid);
		assert(parseMailboxIncomingEvent!AnswerResult(replyFromParent).qid == firstQid);
		if (taskFirst)
		{
			v.finishChild(2);
			v.f.tasks[1].closeTurnForTest();
			assert(v.b.pump(1));
			drainNextTicks();
			assert(v.f.sentBodies[$ - 1].canFind("finished"));
		}
		v.assertSettled();
	}
}

@("Parallel Ask and Task drain a deleted target's failure and the child's batch")
unittest
{

	foreach (taskFirst; [false, true])
	{
		auto scratch = TestDir("verifier-delete-ask-target");
		auto v = new MailboxCarrierFixture(scratch.path);
		McpResult task, ask;
		auto track = (Promise!McpResult pending, McpResult* receipt) {
			pending.then((McpResult result) {
				*receipt = result;
				v.b.onToolCallDelivered("1", result);
			}).ignoreResult();
			drainNextTicks();
		};
		void startTask()
		{
			track(v.b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)],
				new ToolCallCancellation), &task);
		}
		if (taskFirst)
			startTask();
		track(v.b.handleAsk("1", new RecordingEnricher, "question to deleted peer", 3,
			new ToolCallCancellation), &ask);
		if (!taskFirst)
			startTask();
		v.b.onTaskTerminal(3, true);
		v.f.tasks.remove(3);
		drainNextTicks();
		auto failure = taskFirst ? task : ask;
		assert(failure.isError && parseMailboxIncomingEvent!FailedQuestionResult(failure).status == "failed");
		v.finishChild(2);
		assert(parseMailboxIncomingEvent!BatchResultEnvelope(taskFirst ? ask : task).tasks[0]
			.json.jsonParse!TaskResult.tid == 2);
		v.assertSettled();
	}
}

@("Parallel mailbox registration and completion permutations")
unittest
{
	import std.algorithm : find;

	enum Kind { answer, ask, task2, task3 }
	enum Answer = Kind.answer, Ask = Kind.ask, T2 = Kind.task2, T3 = Kind.task3;
	Kind[][] mixes = [[Answer, Ask], [T2, Ask], [T2, T3],
		[Answer, T2, Ask], [Answer, T2, T3], [T2, Ask, T3]];
	size_t schedules;
	auto scratch = TestDir("verifier-mailbox-permutations");
	foreach (mix; mixes)
	{
		Kind[][] orders;
		foreach (first; mix)
			foreach (second; mix)
				if (first != second)
					orders ~= mix.length == 2 ? [first, second]
						: [first, second, mix.find!(k => k != first && k != second)[0]];
		foreach (registration; orders)
		foreach (completion; orders)
		{
			auto v = new MailboxCarrierFixture(scratch.path);
			McpResult[4] receipts;
			McpResult peerAsk, peerReply;
			auto askTarget = mix.canFind(Answer) && mix.canFind(Ask) ? 5 : 4;
			if (askTarget == 5)
			{
				v.f.tasks[5] = TaskData(5, "local", v.f.projectPath);
				v.f.tasks[5].status = TaskStatus.active;
				v.f.tasks[5].firstSubmissionAccepted = true;
				v.f.tasks[5].observeTurn();
			}
			int inQid;
			if (mix.canFind(Answer))
			{
				v.ask(4, 1, peerAsk);
				v.pumpQuestions(1);
				inQid = v.b.presentedQuestionFor(1, 4);
			}
			if (mix.canFind(Answer) && mix.canFind(Ask) && !mix.canFind(T3))
				v.f.createHeldBatch(v.b, 1, [3]);
			foreach (kind; registration)
				final switch (kind)
				{
				case Answer: v.answer(1, inQid, receipts[kind]); break;
				case Ask: v.ask(1, askTarget, receipts[kind]); break;
				case T2: v.task(2, new RecordingEnricher, receipts[kind]); break;
				case T3: v.task(3, new RecordingEnricher, receipts[kind]); break;
				}
			int outQid;
			if (mix.canFind(Ask))
			{
				v.pumpQuestions(1, askTarget);
				outQid = v.b.presentedQuestionFor(askTarget, 1);
			}
			foreach (kind; completion)
				final switch (kind)
				{
				case Answer:
					if (mix.canFind(Ask))
						v.finishChild(3);
					break;
				case Ask: v.answer(askTarget, outQid, peerReply); break;
				case T2: v.finishChild(2); break;
				case T3: v.finishChild(3); break;
				}
			foreach (kind; mix)
				assert(receipts[kind].text !is null, format("waiting: %s registration %s completion %s", kind, registration, completion));
			v.f.tasks[1].closeTurnForTest();
			v.b.pump(1);
			drainNextTicks();
			v.assertSettled();
			++schedules;
		}
	}
}
version (unittest) private final class MailboxSchedule
{
	import std.algorithm : count, min, sort, swap;
	import std.conv : to;
	import std.format : format;
	import std.random : Mt19937, uniform;

	enum Kind { ask, answer, task }
	struct Action { Kind kind; int subject; }
	struct Receipt
	{
		ToolCallCancellation token;
		RecordingEnricher call;
		bool returned;
	}

	MailboxCarrierFixture v;
	Mt19937 rng;
	bool[5] started;
	bool[5] terminal;
	int[5] asks;
	Receipt*[][5] rounds;
	bool[int] replyRequired;
	string[] expectedBatches;
	string[] delivered;
	string[] trace;
	uint pumped;

	this(string path, uint seed)
	{
		v = new MailboxCarrierFixture(path);
		rng = Mt19937(seed);
		started[1] = started[2] = true;
		v.f.tasks[2].parentTid = 0;
		v.b.host_.afterWorkspacesSettled = lookup => lookup();
	}

	int pick(size_t n) { return cast(int) uniform(0, n, rng); }

	bool blocked(int tid)
	{
		return rounds[tid].any!(receipt => !receipt.returned);
	}

	Receipt* dispatch(int tid, Action action)
	{
		auto receipt = new Receipt(new ToolCallCancellation, new RecordingEnricher);
		rounds[tid] ~= receipt;
		trace ~= format("%s %s %s", tid, action.kind, action.subject);
		Promise!McpResult pending;
		bool[int] existingQuestions;
		final switch (action.kind)
		{
		case Kind.ask:
			++asks[tid];
			foreach (qid; v.b.questions_.keys)
				existingQuestions[qid] = true;
			pending = v.b.handleAsk(tid.to!string, receipt.call, "explorer question", action.subject, receipt.token);
			foreach (qid; v.b.questions_.keys)
				if (qid !in existingQuestions)
					replyRequired[qid] = true;
			foreach (ref carrier; v.b.carriers_.get(tid, null))
				if (carrier.call is receipt.call)
				{
					auto withdraw = carrier.withdraw;
					auto qid = carrier.qid;
					carrier.withdraw = (Exception cause) {
						if (cast(WorkflowToolsBackend.CarrierReleased) cause)
							assert(!v.b.mailbox(tid).events.any!(event => event.qid == qid
								&& (event.kind == MailboxEvent.Kind.answer || event.kind == MailboxEvent.Kind.failed)),
								format("Released Ask %s with its result in custody\n%s", qid, trace.join("\n")));
						withdraw(cause);
					};
					break;
				}
			break;
		case Kind.answer:
			pending = v.b.handleAnswer(tid.to!string, receipt.call, action.subject,
				format("reply-%s:", action.subject), receipt.token);
			break;
		case Kind.task:
			started[action.subject] = true;
			v.f.tasks[action.subject].parentTid = tid;
			expectedBatches ~= format("child-%s:", action.subject);
			pending = v.b.registerBatchAndAwait(tid.to!string, receipt.call,
				[LaunchedTask(action.subject)], receipt.token);
			break;
		}
		pending.then((McpResult result) {
			receipt.returned = true;
			if (result.settleDelivery !is null)
				delivered ~= result.text.jsonParse!CarrierResult.incoming_event.json.idup;
			v.b.onToolCallDelivered(tid.to!string, result);
		}).ignoreResult();
		return receipt;
	}

	bool intervene()
	{
		int[] endings;
		Receipt*[] pending;
		int[] pendingTids;
		foreach (tid; 1 .. 5)
		{
			if (!started[tid] || terminal[tid])
				continue;
			if (tid != 1 && v.b.questions_.byValue.any!(q =>
				q.askerTid == tid && q.state == QuestionState.open))
				endings ~= tid;
			foreach (receipt; rounds[tid])
				if (!receipt.returned && !receipt.token.cancelled)
					if (v.b.carriers_.get(tid, null).any!(carrier => carrier.call is receipt.call))
					{
						pending ~= receipt;
						pendingTids ~= tid;
					}
		}
		auto choice = pick(1 + endings.length + 2 * pending.length);
		if (!choice)
			return false;
		if (choice > endings.length)
		{
			auto index = choice - endings.length - 1;
			if (index < pending.length)
			{
				trace ~= format("%s cancel pending call", pendingTids[index]);
				pending[index].token.cancel();
			}
			else
			{
				index -= pending.length;
				trace ~= format("%s background pending call", pendingTids[index]);
				assert(v.b.backgroundCarrier(pendingTids[index], pending[index].call) is null);
			}
			return true;
		}
		auto tid = endings[choice - 1];
		trace ~= format("%s end with outgoing question", tid);
		terminal[tid] = true;
		// Ending can discard unsettled replies, but they must still be unique.
		foreach (qid, question; v.b.questions_)
			if (question.askerTid == tid)
			{
				auto required = qid in replyRequired;
				assert(required !is null);
				*required = false;
			}

		v.f.tasks[tid].resultText = format("child-%s:", tid);
		v.f.tasks[tid].status = TaskStatus.completed;
		v.f.tasks[tid].closeTurnForTest();
		v.b.onTaskTerminal(tid);
		if (v.f.tasks[tid].parentTid)
			assert(v.b.recordChildTerminal(tid));
		return true;
	}

	bool step(bool generate)
	{
		if (generate && pick(6) == 0 && intervene())
		{
			drainNextTicks();
			return true;
		}
		int[] choices;
		foreach (tid; 1 .. 5)
			if (started[tid] && !terminal[tid] && !blocked(tid)
				&& v.f.tasks[tid].turns.busy)
				choices ~= tid;
		if (!choices.length)
			return false;
		auto tid = choices[pick(choices.length)];
		rounds[tid] = null;
		Action[] actions;
		foreach (qid, q; v.b.questions_)
			if (q.answererTid == tid && q.state == QuestionState.open && q.presented)
				actions ~= Action(Kind.answer, qid);
		if (generate && pick(4) != 0)
		{
			auto limit = 1 + pick(3);
			while (actions.length < limit)
			{
				Action[] choicesForCall;
				foreach (peer; 1 .. 5)
				{
					if (!started[peer] && !actions.canFind(Action(Kind.task, peer)))
						choicesForCall ~= Action(Kind.task, peer);
					else if (peer != tid && started[peer] && !terminal[peer]
						&& asks[tid] + actions.count!(a => a.kind == Kind.ask) < 2)
						choicesForCall ~= Action(Kind.ask, peer);
				}
				if (!choicesForCall.length)
					break;
				actions ~= choicesForCall[pick(choicesForCall.length)];
			}
		}
		if (actions.length)
		{

			actions.sort!((a, b) => a.kind != b.kind ? a.kind < b.kind : a.subject < b.subject);
			foreach (i; 0 .. actions.length)
				swap(actions[i], actions[i + pick(actions.length - i)]);
			foreach (action; actions[0 .. min(actions.length, 3)])
			{
				// Interventions can end a target after the round was planned.
				// This explorer does not model new conversations with ended peers.
				if (action.kind == Kind.ask && terminal[action.subject])
					continue;
				dispatch(tid, action);
				if (generate && pick(7) == 0)
					intervene();
				if (terminal[tid])
					break;
				if (pick(2))
					drainNextTicks();
			}
		}
		else if (!v.b.hasOutstandingWork(tid) && v.f.tasks[tid].parentTid)
		{
			trace ~= format("%s finish child", tid);
			v.f.tasks[tid].resultText = format("child-%s:", tid);
			assert(v.b.finalizeCompletedSubTask(tid));
			terminal[tid] = true;
		}
		else
		{
			trace ~= format("%s yield", tid);
			v.f.tasks[tid].closeTurnForTest();
			if (v.b.pump(tid))
				++pumped;
		}
		drainNextTicks();
		return true;
	}

	bool run()
	{
		foreach (stepNumber; 0 .. 64)
		{
			// A terminal task can still receive a previously launched child's
			// result. Model the recipient yielding again after each such turn.
			foreach (tid; 1 .. 5)
				if (terminal[tid] && !v.b.mailbox(tid).empty)
				{
					v.f.tasks[tid].closeTurnForTest();
					if (v.b.pump(tid))
						++pumped;
				}
			drainNextTicks();
			if (step(stepNumber < 16))
				continue;
			auto before = pumped;
			foreach (tid; 1 .. 5)
				if (started[tid] && !blocked(tid) && v.b.pump(tid))
					++pumped;
			drainNextTicks();
			if (pumped == before && !step(false))
				return true;
		}
		return false;
	}
}

@("Seeded mailbox schedules preserve every result")
unittest
{
	import std.algorithm : count, sort;
	import std.array : join;
	import std.conv : to;

	auto scratch = TestDir("mailbox-explorer");
	enum schedules = 512;
	foreach (seed; 0 .. schedules)
	{
		auto model = new MailboxSchedule(scratch.path, seed);
		string evidence() { return " at seed " ~ seed.to!string ~ "\n" ~ model.trace.join("\n"); }
		assert(model.run(), "Explorer exceeded its action bound" ~ evidence());
		foreach (tid; 1 .. 5)
			assert(!model.blocked(tid), "Explorer left a stuck call" ~ evidence());
		auto delivered = model.delivered ~ model.v.f.sentBodies;
		void checkDelivery(string item, size_t matches, bool required = true)
		{
			assert(matches <= 1, "Duplicate " ~ item ~ evidence());
			assert(!required || matches == 1, "Missing " ~ item ~ evidence());
		}
		foreach (result; model.expectedBatches)
			checkDelivery(result, delivered.count!(body => body.canFind(result)));
		foreach (qid; model.replyRequired.keys.sort)
		{
			auto reply = "reply-" ~ qid.to!string ~ ":";
			auto failure = "Question " ~ qid.to!string ~ ": Session ended";
			checkDelivery(reply, delivered.count!(body => body.canFind(reply) || body.canFind(failure)),
				model.replyRequired[qid]);
		}
	}
}

@("The idle pump drains free events while preserving a reservation")
unittest
{
	auto scratch = TestDir("mailbox-pump-free");
	auto v = new MailboxCarrierFixture(scratch.path);
	auto b = v.b;
	auto waiter = b.mailbox(1).register((in MailboxEvent event) => true);
	McpResult reservedAsk, freeAsk, reservedReply, freeReply;
	v.ask(3, 1, reservedAsk);
	assert(b.mailbox(1).hasReservations && b.mailbox(1).freeCount == 0);
	auto reserved = b.mailbox(1).events[0];
	v.ask(4, 1, freeAsk);
	assert(b.mailbox(1).events.length == 2 && b.mailbox(1).freeCount == 1);

	v.f.tasks[1].closeTurnForTest();
	assert(b.pump(1));
	drainNextTicks();
	assert(v.f.sentTids == [1] && v.f.sentBodies.length == 1);
	assert(v.f.sentBodies[0].canFind("question"));
	auto deliveredQid = b.presentedQuestionFor(1, 4);
	assert(deliveredQid > 0 && b.presentedQuestionFor(1, 3) == 0);
	assert(b.mailbox(1).events.array == [reserved] && b.mailbox(1).freeCount == 0);
	auto claimed = b.mailbox(1).claim(waiter);
	assert(!claimed.isNull && claimed.get == reserved && claimed.get.seq == reserved.seq);
	b.deliveryAttempt(1, [claimed.get], null, 0)(true);
	v.answer(1, reserved.qid, reservedReply);
	v.answer(1, deliveredQid, freeReply);
	assert(parseMailboxIncomingEvent!AnswerResult(reservedAsk).qid == reserved.qid);
	assert(parseMailboxIncomingEvent!AnswerResult(freeAsk).qid == deliveredQid);
	assert(b.mailbox(1).empty && !b.mailbox(1).hasWaiter);
}

@("A backgrounded Ask whose reply a sibling carried promises delivery only for outstanding work")
unittest
{
	foreach (keepWork; [false, true])
	{
		auto scratch = TestDir("mailbox-background-carried-reply");
		auto v = new MailboxCarrierFixture(scratch.path);
		auto b = v.b;
		auto askCall = new RecordingEnricher;
		McpResult taskResult, askResult, peerAnswer, batchResult;
		if (keepWork)
			v.f.createHeldBatch(b, 1, [3]);
		b.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation)
			.then((McpResult result) { taskResult = result; }).ignoreResult();
		// Once Task takes the reply, this earlier waiter takes the completed batch.
		b.awaitEvent(1, new RecordingEnricher)
			.then((McpResult result) { batchResult = result; }).ignoreResult();
		v.track(1, b.handleAsk("1", askCall, "question", 4,
			new ToolCallCancellation), askResult);
		drainNextTicks();
		v.pumpQuestions(1, 4);
		auto qid = b.presentedQuestionFor(4, 1);
		v.answer(4, qid, peerAnswer);
		auto reply = parseMailboxIncomingEvent!AnswerResult(taskResult);
		assert(reply.status == "answered" && reply.qid == qid && reply.tid == 4);
		v.finishChild(2);
		assert(parseMailboxIncomingEvent!BatchResultEnvelope(batchResult).tasks[0]
			.json.jsonParse!TaskResult.tid == 2);

		// Both results left custody, but their delivery acknowledgements are pending.
		assert(askResult.text is null && b.hasOutstandingWork(1) && b.mailbox(1).empty);
		assert(b.backgroundCarrier(1, askCall) is null && 1 !in b.carriers_);
		drainNextTicks();
		auto backgrounded = askResult.text.jsonParse!CarrierResult;
		assert(backgrounded.result.isNull && backgrounded.incoming_event.json is null);
		assert(backgrounded.interruption == "This call was manually backgrounded by the user.");
		b.onToolCallDelivered("1", taskResult);
		b.onToolCallDelivered("1", batchResult);
		if (keepWork)
		{
			assert(backgrounded.note == "Results of your outstanding sub-tasks and questions will be returned by a later blocking Ask or Answer call, "
				~ "or delivered to you as a system message when you end your turn. "
				~ "Ending your turn does not end your task while they are pending.");
			v.finishChild(3);
			v.f.tasks[1].closeTurnForTest();
			assert(b.pump(1));
			drainNextTicks();
		}
		else
			assert(backgrounded.note is null);
		v.assertSettled();
	}
}

version (unittest) private enum CreateProjectAdmissionCase { fulfilled, callerDeleted, cancelled }

version (unittest) private void testCreateProjectAdmission(CreateProjectAdmissionCase scenario)
{
	import std.path : buildPath;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("create-project-admission");
	auto f = new BatchInvariantFixture(scratch.path);
	f.offerUserEntryPoint();
	auto backend = f.makeBackend();
	auto project = canonicalProjectPath(scratch.path);
	f.projectWorkspaces[project] = ["remote"];
	f.entryPointsByProject[project] = [UserEntryPointDef("review", "child", "Review")];

	auto admission = new Promise!void;
	auto workspacesSettled = resolve();
	backend.host_.afterWorkspacesSettled = lookup => workspacesSettled.then(lookup);
	string[][] admitted;
	backend.host_.admitProjects = (const(string)[] paths) {
		admitted ~= paths.dup;
		return admission;
	};
	auto cancellation = new ToolCallCancellation;
	McpResult[] results;
	auto tid = f.nextTid;
	backend.handleCreateUserTask("1", "Review this", "", "", buildPath(scratch.path, "."),
		false, cancellation).then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(admitted == [[project]]);
	assert(results.length == 0 && f.createdUserTasks.length == 0);

	final switch (scenario)
	{
		case CreateProjectAdmissionCase.fulfilled:
			workspacesSettled = new Promise!void;
			f.projectWorkspaces.remove(project);
			break;
		case CreateProjectAdmissionCase.callerDeleted: f.tasks.remove(1); break;
		case CreateProjectAdmissionCase.cancelled: cancellation.cancel(); break;
	}
	admission.fulfill();
	drainNextTicks();
	if (scenario == CreateProjectAdmissionCase.fulfilled)
	{
		assert(results.length == 0 && f.createdUserTasks.length == 0);
		f.projectWorkspaces[project] = ["remote"];
		workspacesSettled.fulfill();
		drainNextTicks();
	}
	assert(results.length == 1);
	final switch (scenario)
	{
		case CreateProjectAdmissionCase.fulfilled:
			assert(f.createdUserTasks.length == 1 && f.createdUserTasks[0].projectPath == project);
			assertCreatedTaskResult(results[0], tid, "remote", project, "draft");
			break;
		case CreateProjectAdmissionCase.callerDeleted:
			assert(f.createdUserTasks.length == 0);
			assert(results[0].isError && results[0].text == "Task not found");
			break;
		case CreateProjectAdmissionCase.cancelled:
			assert(f.createdUserTasks.length == 0);
			assert(results[0].isError && results[0].text == "Cancelled by the agent");
			break;
	}
}

@("Explicit-project CreateTask waits for discovery restarted during admission")
unittest { testCreateProjectAdmission(CreateProjectAdmissionCase.fulfilled); }

@("Explicit-project CreateTask rechecks caller existence after admission")
unittest { testCreateProjectAdmission(CreateProjectAdmissionCase.callerDeleted); }

@("Explicit-project CreateTask rechecks cancellation after admission")
unittest { testCreateProjectAdmission(CreateProjectAdmissionCase.cancelled); }

@("Explicit-project CreateTask returns probe failures through MCP dispatch")
unittest
{
	auto scratch = TestDir("create-project-admission-error");
	auto f = new BatchInvariantFixture(scratch.path);
	f.offerUserEntryPoint();
	auto backend = f.makeBackend();
	backend.host_.liveToolCalls.openTask(1);
	auto project = canonicalProjectPath(scratch.path);
	f.projectWorkspaces[project] = ["remote"];

	enum message = "Git could not be spawned";
	backend.host_.admitProjects = (const(string)[] paths) {
		assert(paths == [project]);
		return reject!void(new Exception(message));
	};
	auto args = JSONFragment(`{"prompt":"Review this","project":` ~ toJson(project) ~ "}");
	auto result = awaitCreateTaskResult(backend.dispatchTool("CreateTask", "1",
		"create-with-failed-admission", args, new ToolCallCancellation));
	assert(result.isError && result.text == message, result.text);
	assert(f.createdUserTasks.length == 0 && f.tasks.length == 2);
}

@("A queued Ask failure is reported as an available result")
unittest
{
	import std.json : parseJSON;

	auto scratch = TestDir("bi");
	auto f = new BatchInvariantFixture(scratch.path);
	f.tasks[1].observeTurn();
	f.tasks[3] = TaskData(3, "local", f.projectPath);
	f.tasks[3].status = TaskStatus.active;
	f.tasks[3].firstSubmissionAccepted = true;
	auto b = f.makeBackend();
	f.createHeldBatch(b, 1, [2]);

	McpResult[] asked, follow;
	McpResult question;
	b.handleAsk("1", new RecordingEnricher, "speech — 東京?", 3, new ToolCallCancellation)
		.then((McpResult result) { asked ~= result; }).ignoreResult();
	b.awaitEvent(3, new RecordingEnricher)
		.then((McpResult result) { question = result; }).ignoreResult();
	drainNextTicks();
	auto qid = parseMailboxIncomingEvent!QuestionResult(question).qid;
	b.onToolCallDelivered("3", question);
	assert(asked.length == 0);
	f.tasks[2].status = TaskStatus.failed;
	f.tasks[2].resultText = "failed batch first";
	assert(b.recordChildTerminal(2));
	advanceSubtaskResultToDelivery();
	f.tasks[3].status = TaskStatus.failed;
	b.onTaskTerminal(3);
	drainNextTicks();
	assert(asked.length == 1 && asked[0].isError);
	auto payload = parseJSON(asked[0].text);
	assert(payload["incoming_event"]["tasks"][0]["status"].str == "error");
	assert(payload.object.length == 2);
	assert(payload["result"].object.length == 4);
	assert(payload["result"]["qid"].integer == qid && payload["result"]["tid"].integer == 3);
	assert(payload["result"]["status"].str == "complete");
	const note = payload["result"]["note"].str;
	b.onToolCallDelivered("1", asked[0]);
	b.awaitEvent(1, new RecordingEnricher)
		.then((McpResult result) { follow ~= result; }).ignoreResult();
	drainNextTicks();
	assert(follow.length == 1 && follow[0].isError);
	assert(parseJSON(follow[0].text).object.length == 1);
	auto failed = parseMailboxIncomingEvent!FailedQuestionResult(follow[0]);
	assert(failed.status == "failed" && failed.qid == qid);
	assert(note.canFind("its reply has arrived. It will be returned"), note);
	b.onToolCallDelivered("1", follow[0]);
	assert(!b.hasOutstandingWork(1));
}

@("A queued incoming question is not an outstanding result for Answer")
unittest
{
	auto scratch = TestDir("mailbox-answer-queued-question");
	auto v = new MailboxCarrierFixture(scratch.path);
	v.startBackgroundChild();
	McpResult originalAsk, answer, unrelatedAsk;
	v.ask(3, 1, originalAsk);
	v.pumpQuestions(1);
	auto qid = v.b.presentedQuestionFor(1, 3);
	v.answer(1, qid, answer);
	assert(answer.text is null && v.b.mailbox(1).hasWaiter);

	v.f.tasks[2].status = TaskStatus.completed;
	v.f.tasks[2].resultText = "last child result";
	assert(v.b.recordChildTerminal(2));
	advanceSubtaskResultToDelivery();
	assert(v.b.mailbox(1).hasReservations);
	v.b.host_.afterWorkspacesSettled = lookup => lookup();
	v.track(4, v.b.handleAsk("4", new RecordingEnricher, "new incoming question", 1,
		new ToolCallCancellation), unrelatedAsk);
	assert(v.b.mailbox(1).events.length == 2);
	drainNextTicks();

	auto carrier = answer.text.jsonParse!CarrierResult;
	assert(carrier.interruption is null);
	assert(parseMailboxIncomingEvent!BatchResultEnvelope(answer).tasks.length == 1);
	assert(!v.b.hasPendingAnswerWork(1));
	assert(v.b.mailbox(1).events.array.length == 1);
	assert(v.b.mailbox(1).events[0].kind == MailboxEvent.Kind.question);
	assert(carrier.result.get.note == "Your answer was delivered to task 3.", carrier.result.get.note);
}
