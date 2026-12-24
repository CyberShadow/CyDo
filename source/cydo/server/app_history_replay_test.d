module cydo.server.app_history_replay_test;

version (unittest) import cydo.workflow.history.pipeline : taskDetailsFrameForTest;

version (unittest):

version (unittest) import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner, withTestAdmissionDefaults;
import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
version (unittest) import cydo.foundation.testing : ScopedEnv, initTestRepo, testGitEnvironment, checkedTestGit, TestDir;
import core.lifetime : move;
import core.time : MonoTime, minutes, seconds;
import std.algorithm : sort, uniq;
import std.array : appender, join;
import std.exception : collectException, enforce;
import std.file : FileException, exists, isFile, thisExePath;
import std.format : format;
import std.logger : tracef, infof, warningf, errorf, fatalf;
import std.stdio : File, stderr;
import std.string : representation, strip;
import ae.utils.funopt : funopt, funoptDispatch, funoptDispatchUsage, FunOptConfig, Option, Parameter;
import ae.utils.main : main;
import ae.net.asockets : socketManager, DisconnectType, onNextTick;
import cydo.foundation.client : Client;
import ae.sys.data : Data;
import ae.sys.dataset : DataVec;
import ae.sys.pidfile : createPidFile;
import ae.sys.timing : setInterval, Timer, TimerTask;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise, resolve, reject;
import std.typecons : Nullable;
import ae.utils.promise.concurrency : threadAsync;
import cydo.agent.process : closeAgentProcesses, killAllAgentProcesses, liveAgentProcesses, LiveAgentProcess;
import cydo.mcp : McpResult, ToolCallCancellation;
import cydo.mcp.tool_descriptions : RenderedCydoToolsOptions,
	ToolDescriptionViolation, checkRenderedCydoToolDescriptionViolations,
	mcpToolDescriptionMaxChars;
import cydo.mcp.tools;
import cydo.workflow.workspace.tree_turns : TreeTurns;
import cydo.workflow.workspace.archive_manager : ArchiveManager, ArchiveManagerHost, ArchiveTaskSnapshot;
import cydo.workflow.workspace.task_path_resolver : TaskPathResolver, TaskPathResolverHost;
import cydo.workflow.sessions.disk_usage : DiskUsageHost, buildDiskScanInput, measureDiskUsageAsync;
import cydo.runtime.storage.disk_usage : DiskScanInput, SharedTmpBaseline;
import cydo.workflow.workspace.worktree_allocator : WorktreeAllocator, WorktreeAllocatorHost,
	WorktreePreparationFailure;
import cydo.web.client_hub : ClientHub;
import cydo.runtime.launch.control_directory : controlDirectory, prepareControlDirectory;
import cydo.web.control : ControlServer;
import cydo.runtime.config.watcher : ConfigWatcher, ConfigWatcherHost;
import cydo.workflow.discovery.service : DiscoveryService, DiscoveryServiceHost, NativeSessionKey,
	NativeSessionCandidates, NativeSessionOwners,
	DiscoveryTaskSnapshot, ImportableReconciliationCommit, ImportableScanRecord,
	ImportableTaskSpec;
import cydo.web.request_policy : isLoopbackListenAddress;
import cydo.web.snapshots : buildAgentsList, buildNoticesList,
	buildServerStatus, buildCatalogRow, buildTaskTypesList,
	buildTaskTypesListForProject, buildWorkspacesList, TaskSettingsDefaultsScope;
import cydo.workflow.tools.live_calls : LiveToolCalls, LiveToolCallsHost;
import cydo.workflow.history.pipeline : HistoryBroadcastPlan, HistoryEventPipeline,
	HistoryEventPipelineHost, LocalUserProvenance;
import cydo.workflow.history.native_history : ConfiguredNativeHistoryContext, PreparedNativeHistoryEnv, ResolvedNativeHistoryContext, resolveNativeHistoryContext, unavailableHistoryBody;
import cydo.agent.contract : HistoryAccess, LiveHistoryWatchResolution, LiveHistoryWatchResolutionKind, LiveHistoryWatchTarget, TaskHistoryResolution, TaskHistoryResolutionKind, UnavailableHistory, UnavailableHistoryKind;
import cydo.protocol.user_event : MessageTextFields, messageText;
import cydo.domain.tasks.history_operations : NativeSessionState;
import cydo.workflow.history.operations : compactionMechanism, HistoryBoundaryEvent, selectHistoryOperations;
import cydo.runtime.logging : installRobustLogger;
import cydo.workflow.system_message_normalizer : SystemMessageNormalizer,
	SystemMessageNormalizerHost;
import cydo.workflow.tasks.derived_text : DerivedTextJobs, DerivedTextJobsHost;
version (unittest) import cydo.workflow.tasks.derived_text : makeTestDerivedTextJobs;
import cydo.workflow.sessions.capabilities : taskCapabilities;
import cydo.workflow.tasks.mutations : MutationReplySocket, TaskMutationService, TaskMutationServiceHost;
version (unittest) import cydo.workflow.tasks.mutations : makeTestTaskMutationService;
import cydo.workflow.tools.backend : taskTypeChangeResetReasons, UserTaskSpec, WorkflowToolsBackend, WorkflowToolsHost;
import cydo.domain.agents.pool_selection : MemberFacts, PoolAllocator;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt,
	PermissionSettings, ToolCallRuling;
import cydo.domain.tasks.yield_gate : NaggedGates, diskCleanupGate, outputsGate, worktreeBranchGate;
import cydo.workflow.sessions.yield_gates : GateFinding, evaluateWorktreeBranchGate;
import cydo.workflow.sessions.task_runner : TaskAction, TaskRefusal, TaskActionDecision, HistoryOperationLaunchContext, HistoryOwner, LiveHistoryBinding, MemoryKillNotice, maxMemoryKillResumes, TaskSessionLaunch, TaskSessionRunner,
	TaskSessionRunnerHost, resolveCheckedTaskSandboxPolicy, resolveTaskSandboxPolicy, validateTaskReadOnly;
import cydo.web.transport : ContentFileReady, ContentFileResult, ContentRoutes, DraftImageUploadReady,
	SandboxReadResult, SandboxReadStatus, SandboxReadReady, GitRoutes,
	McpCallbacks, RawSourceLookupResult, RawSourceLookupStatus,
	RawSourceReady, TransportAdapter, WebSocketCallbacks;
import cydo.workflow.git_view : GitCommitQuery, GitCommitFileQuery, readGitCommit, readGitCommitFile,
	readGitCommitSubjects;
import cydo.workflow.usage.service : PlanUsageService;
version (unittest) import cydo.agent.resolver : testTaskAgent;
import cydo.agent.resolver : createConfiguredAgent, displayNameForDriver,
	TaskAgent, TaskAgentName, TaskAgentState, TaskAgentUnavailable, resolveTaskAgentName, agentLeaves, effectiveDefaultAgentName, TaskAgentCheck, isPoolName, isConfiguredAgentName, isSelectableAgentName, PrivilegedTaskOverrideRefusal, privilegedTaskOverrideError, taskOverrideLabel,
	renderEntryDefaultAgent, resolveAllowPrivilegedTaskOverrides, resolveConfiguredAgent, resolveTaskAgentPolicy, resolvePermissionSettings, tryCreateConfiguredAgent;
import cydo.agent.contract : HistoryTarget, Agent;
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, CompactOperation, CompactionMechanism, HistoryOperations, TaskStatus, WsMessage, WsRequestType;
import ae.utils.time.types : AbsTime;
import cydo.foundation.server_epoch : serverEpoch;
import cydo.web.client_hub : addTestClient;
import cydo.protocol : ErrorMessage, HistoryOutlineKind, ItemDeltaEvent, ResumePoint, TaskHistoryEndMessage, TaskHistoryResumeMessage, TaskHistoryStartMessage, TaskStateMessage;
import cydo.workflow.history.pipeline : DriverHistoryPipelineFixture;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskDiagnosticEvent, TaskResourceKind,
	TaskDiagnosticSeverity, TaskEventEnvelope, TaskEventSeqEnvelope, historyFrame,
	TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage, TaskSettingsDefaults, TaskSettingsMessage, TranslatedEvent, UnconfirmedUserEventEnvelope, UserMessageConsumedEvent,
	extractContentText, translatedEventAs;
import cydo.agent.process : ExecFailure;
import cydo.agent.session : ResourceSessionCallbacks, AbortedToolCallCorrection, AgentSession, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
	MessageSource, ModelChange, SessionSubmissionCancelled, SubmissionHistoryCancelled, SubmissionOutcome, TaskWakeFailed, betweenTurnsRejection;
import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, normalizeClaudeEffort;
import cydo.agent.drivers.codex : CodexSession;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, ModelSpec, PathMode, SandboxConfig, WorkspaceConfig, driverSupportsEffort, agentLimitsConfigured;
import cydo.runtime.config.paths : configPath;
import cydo.domain.storage.persistence : Durability, LoadedHistory, Persistence, draftHash, logDraftWrite, openDatabase;
import cydo.server.config_resolution : loadRuntimeConfig;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
import cydo.runtime.image.converter : HeicConverter, createHeicConverter;
import cydo.runtime.launch.sandbox_resolver : globalUsesBwrap, renderResolvedEnv, resolveIsolationFlags;
version (unittest) import cydo.workflow.tools.backend : RecordingEnricher, awaitTestMailboxEvent, makeTestWorkflowToolsBackend;
import cydo.server.draft_images : DraftImageService, draftImageSubmissionBlock;
import cydo.server.environment : consumeServerEnvironment;
import cydo.runtime.launch.sandbox : resolveExecutablePath, sharedTmpBaseDir, selectRuntimeDirBase;
import cydo.runtime.launch.types : RuntimeDirBase, AgentScopeHost, NativeHistoryProfile, NativeHistoryRule, ResolvedSandbox, TaskIsolationOverrides;
import cydo.domain.task_types.definition : DjinjaTemplate, parsePromptTemplateText, TaskOverrideCarry, TaskOverrideDrop, TaskTemplateSource, TaskTypeDef, UserEntryPointDef, OutputType, WorktreeMode, byName, loadTaskTypes,
	loadTaskTypeSystemPrompt, formatCompactSingletonToolSummary, singletonsOfferedTo, promptTemplateSource, resolvePromptSource, renderPromptSource, substituteVars,
	isInteractive, taskTypeChangeDestinationRefusal, taskTypeChangeDestinations, taskTypeChangeInteractiveSet, loadProjectMemory, readProjectMemory,
	resolveAgent, resolveModelClass, resolveSystemPromptSource;
import cydo.foundation.text.template_functions : PromptConfigException;
import cydo.foundation.system.framing : isSystemFramed, prependTaskFraming, validateTemplateSource;
import cydo.foundation.platform.path : bestEffortProjectPathIdentity, canonicalProjectPath;
import cydo.agent.queue_operation : isQueueOperationType;
import cydo.agent.session : NativeRunOutcome, NativeRunView;
import cydo.agent.contract : ResourceDiscovery, TaskResource, ResourceRunState;
import cydo.protocol : RawHistorySource;
import cydo.domain.tasks.model;
import cydo.domain.tasks.lifecycle : TaskLifecycle, TaskNotificationChange, TaskTypeChange;
import cydo.foundation.text.title : truncateTitle;
import cydo.workflow.history.jsonl_store : HistoryForkDestination, findNextUserUuid;
import cydo.workflow.workspace.worktree;
version (unittest) import ae.net.http.server : HttpServer;
version (unittest)
{
	import std.json : parseJSON;
	import configy.attributes : SetInfo;
	import core.exception : AssertError;
	import std.algorithm : canFind, count, countUntil;
	import std.conv : to;
	import std.exception : assertThrown;
	import std.file : exists, mkdirRecurse, remove, tempDir, write;
	import std.path : buildPath;
	import std.process : environment, execute;
	import ae.net.asockets : ConnectionState, IConnection;
	import ae.sys.dataset : joinData;
	import ae.utils.array : as;

	import cydo.agent.contract : SessionConfig;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.runtime.launch.types : ProcessLaunch;
}
version (unittest)
	version (unittest)
	import cydo.agent.contract : DriverHistory, DriverHistoryLaunch, DriverServedHistoryAgent;
version (unittest)
	import cydo.server.draft_images : testHeicBytes, testJpegBytes;
version (unittest) private import cydo.foundation.testing : drainNextTicks;
version (unittest) import cydo.protocol : PoolStrategy;
version (unittest) import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

import cydo.server.app;
import cydo.server.app_test_support;
import cydo.foundation.testing.websocket : TestWebSocket;

// Regression: a rejected initial Codex turn/start can settle before a later
// process-exit callback observes the same task.
@("Kill after process reap leaves exit classification and the Kill control unchanged")
unittest
{
	testSubmissionThroughExit("kill during reap drain");
	testSubmissionThroughExit("kill during failed startup drain");
}

@("End and Kill cancel Resumes queued behind a mapped exit")
unittest
{
	testSubmissionThroughExit("End cancels Resumes behind mapped exit");
	testSubmissionThroughExit("Kill cancels Resumes after reap");
}

@("Resume joins a replacement queued behind a retiring accepted task with no native ID")
unittest { testSubmissionThroughExit("Resume joins behind retiring session"); }

@("Resume requires a saved session once End or Kill supersedes the queued replacement")
unittest
{
	foreach (stop; ["End", "Kill", "reaped Kill"])
		testSubmissionThroughExit("Resume refuses after superseding " ~ stop);
}

unittest
{
	foreach (scenario; ["queued sends during startup failure", "initial wake superseded", "first message then end", "send then delete", "stale tab", "carried submission ends",
		"terminal mailbox wake", "yield retry wake", "unrelated history reset",
		"manual resume first", "manual resume loses workspace", "manual resume second", "manual resume after drain",
		"pre-exit wake after reset", "same tick", "two stale sends", "kill after send",
		"kill before send", "send before end", "healthy send", "live subtask steering", "undo before exit",
		"undo before exit with saved native ID",
		"reopen finished subtask by message", "reopen finished subtask interactive", "reopen finished subtask via Resume",
		"reopen failed subtask by message",
		"transport closed", "transport closes after wake", "transport closes after wake with reset",
		"transport exits between grants", "transport late third send",
		"transport closes after wake and queues a late send", "retry genuine delivery failure",
		"crash supersedes send", "restart nudge", "shutdown wake",
		"question during auto-end", "question during auto-end then crash", "question during consumer auto-end",
		"question during failed consumer auto-end", "mailbox rejected after exit"])
		testSubmissionThroughExit(scenario);
	foreach (scenario; ["kill-reload-wire", "end-reload-wire", "pending-successor-kill-wire"])
		testSubmissionThroughExit(scenario);
}

@("refusing mailbox delivery parks the batch while a browser claim is pending")
unittest { testSubmissionThroughExit("refused overlapping mailbox delivery"); }

@("refusing mailbox delivery parks the batch while a top-level session stays open")
unittest { testSubmissionThroughExit("refused top-level mailbox delivery"); }

@("refusing mailbox delivery parks the batch while the idle awaited child closes")
unittest { testSubmissionThroughExit("refused awaited mailbox delivery"); }

@("refusing a follow-up closes the idle session and preserves the completed child")
unittest { testSubmissionThroughExit("refused completed child follow-up"); }

@("End returns a pending mailbox delivery for the replacement session")
unittest { testSubmissionThroughExit("mailbox rejected before exit"); }

@("refusing the initial sealed message returns it to the composer")
unittest { testSubmissionThroughExit("initial rejection"); }

@("A blank initial rejection records the diagnostic subject")
unittest { testSubmissionThroughExit("blank initial rejection"); }

@("An initial submission rejection stores its reason separately")
unittest { testSubmissionThroughExit("direct initial rejection"); }

@("a pending browser message holds an Ask until the message is refused")
unittest { testSubmissionThroughExit("browser refusal pumps Ask"); }

@("a mailbox Ask is presented before its barrier releases the turn result")
unittest { testSubmissionThroughExit("answer reminder after receipt barrier"); }

@("an accepted standalone answer reminder preserves the report")
unittest { testSubmissionThroughExit("accepted answer reminder"); }

@("refusing an answer reminder advances to the next reminder and then closes")
unittest { testSubmissionThroughExit("refused answer reminders"); }

@("a missing answer reminder template settles and closes the awaited child")
unittest { testSubmissionThroughExit("missing answer reminder template"); }

@("a refused answer reminder waits for a pending browser message to settle")
unittest { testSubmissionThroughExit("answer reminder with pending browser message"); }

@("an empty mailbox at wake grant yields and closes the idle awaited child")
unittest { testSubmissionThroughExit("empty mailbox at grant"); }

@("Copilot Ask after auto-end waits for the replacement session")
unittest
{
	testSubmissionThroughExit("copilot ask during shutdown");
}

@("Consumer auto-end fails a queued Ask and delivers the queued batch after exit")
unittest
{
	testSubmissionThroughExit("question and batch during consumer auto-end");
}

@("Ordinary Codex exits keep their launch classification independently of status")
unittest
{
	foreach (scenario; ["ordinary status 1", "ordinary status 143", "bare status 143",
		"ordinary 143 during startup"])
		testSubmissionThroughExit(scenario);
}

@("A Codex startup wait notice cannot classify an ordinary exit as a missing executable")
unittest
{
	testSubmissionThroughExit("startup notice only");
}

@("every App sender carries its turn purpose")
unittest
{
	foreach (sender; ["approve retry", "compaction", "background", "browser before yield",
		"browser after yield", "gate retry"])
		testSubmissionThroughExit("purpose: " ~ sender);
}

@("held End gate refused by native undo")
unittest { testSubmissionThroughExit("held End gate refused by native undo"); }

@("held End gate history cancellation closes the writable owner without rechecking")
unittest { testSubmissionThroughExit("held End gate history cancelled after send"); }

@("held End gate native undo refusal closes even after undo becomes idle")
unittest { testSubmissionThroughExit("held End gate refused before undo becomes idle"); }

@("held End during native undo")
unittest { testSubmissionThroughExit("held End gate during native undo"); }

@("held End gate retry refused")
unittest { testSubmissionThroughExit("held End gate retry refused"); }

@("shutdown cancels a queued End gate without failing the task")
unittest { testSubmissionThroughExit("held End gate queued at shutdown"); }

@("End now cancels an End gate before its queued wake grant")
unittest { testSubmissionThroughExit("held End gate cancelled by End now"); }

@("a refused End gate closes and returns the queued follow-up")
unittest { testSubmissionThroughExit("held End gate refusal with follow-up"); }

@("transport loss cancels a queued End gate and a later seal reaches the successor")
unittest { testSubmissionThroughExit("held End gate queued at transport loss"); }

@("a late End gate receipt leaves the replacement session alone")
unittest { testSubmissionThroughExit("held End gate late receipt after transport loss"); }

@("held End gate turn")
unittest { testSubmissionThroughExit("held End gate turn"); }

@("held End during turn")
unittest { testSubmissionThroughExit("held End during turn"); }

@("held End during turn with question")
unittest { testSubmissionThroughExit("held End during turn with question"); }

@("held End idle with question")
unittest { testSubmissionThroughExit("held End idle with question"); }

@("held End idle with two questions")
unittest { testSubmissionThroughExit("held End idle with two questions"); }

@("held End with refused browser claim")
unittest { testSubmissionThroughExit("held End with refused browser claim"); }

@("held End with refused delivery")
unittest { testSubmissionThroughExit("held End with refused delivery"); }

@("held End keeps its user intent after a terminal mailbox refusal")
unittest { testSubmissionThroughExit("held End with refused terminal delivery"); }

@("held End with rejected wake")
unittest { testSubmissionThroughExit("held End with rejected wake"); }

@("End now keeps a seal made after End for the replacement session")
unittest { testSubmissionThroughExit("held End with queued browser wake"); }

@("held End from two tabs")
unittest { testSubmissionThroughExit("held End from two tabs"); }

@("held End with background already reminded")
unittest { testSubmissionThroughExit("held End with background already reminded"); }

@("held End with new background work")
unittest { testSubmissionThroughExit("held End with new background work"); }

@("held End with accepted browser claim")
unittest { testSubmissionThroughExit("held End with accepted browser claim"); }

@("held End with background and question")
unittest { testSubmissionThroughExit("held End with background and question"); }

@("held End during shutdown")
unittest { testSubmissionThroughExit("held End during shutdown"); }

@("Another End cancels a submission queued behind the retiring session")
unittest
{
	testSubmissionThroughExit("held End with successor control");
	testSubmissionThroughExit("held End with successor duplicate");
}

@("held End already ending")
unittest { testSubmissionThroughExit("held End already ending"); }

@("a sealed message in flight extends a held End through its result")
unittest { testSubmissionThroughExit("held End extended by browser message"); }

@("held End with pending continuation")
unittest { testSubmissionThroughExit("held End with pending continuation"); }

@("held End overtaken by exit")
unittest { testSubmissionThroughExit("held End overtaken by exit"); }

@("A completed native turn starts a fresh held-End disk scan")
unittest
{
	foreach (outcome; [ObsoleteEndScanOutcome.pass, ObsoleteEndScanOutcome.retry, ObsoleteEndScanOutcome.fail])
		testSubmissionThroughExit("held End disk scan superseded by browser turn", true, outcome);
}

@("Disk refusal starts a held-End gate turn and still closes")
unittest { testSubmissionThroughExit("held End disk scan refusal retries"); }

@("An answer reminder precedes a fresh held-End disk scan")
unittest { testSubmissionThroughExit("held End disk scan precedes owed question"); }

@("MCP-first native turns invalidate a pending End scan")
unittest { testSubmissionThroughExit("held End MCP first"); }

@("A pending End scan survives a queued seal")
unittest { testSubmissionThroughExit("held End disk scan with rejected claim"); }

@("Held End runs after MCP-first answer delivery")
unittest { testSubmissionThroughExit("held End MCP first with delivery"); }

@("Withdrawing a parked Ask runs the answer reminder before fresh End gates")
unittest
{
	foreach (withdrawFirst; [false, true])
		foreach (outcome; [ObsoleteEndScanOutcome.pass, ObsoleteEndScanOutcome.retry, ObsoleteEndScanOutcome.fail])
			testSubmissionThroughExit("held End disk scan with parked Ask and owed question", withdrawFirst, outcome);
}

@("Withdrawal alone preserves waiting after a refused Ask without a later turn")
unittest { testSubmissionThroughExit("held End fixture only mailbox withdrawal without a later turn"); }

@("An interactive task settles after mailbox withdrawal during a rejected browser claim")
unittest
{
	foreach (withdrawFirst; [false, true])
		testSubmissionThroughExit("held End fixture only mailbox withdrawal during browser claim", withdrawFirst);
}

@("A queued browser message wins when End checks get the worktree")
unittest { testSubmissionThroughExit("held End disk scan at lock grant, message before"); }

@("A rejected browser message at the End grant leaves the checks eligible")
unittest { testSubmissionThroughExit("held End disk scan at lock grant, refused message"); }

@("Two browser messages sealed before the End grant keep their order through the exit")
unittest { testSubmissionThroughExit("held End disk scan at lock grant, two messages"); }

@("A message held before End checks queue stays before later browser messages")
unittest { testSubmissionThroughExit("held End disk scan at lock grant, held head"); }

@("A user message sent during the End scan reaches the successor once")
unittest { testSubmissionThroughExit("held End disk scan at lock grant, message after"); }

@("A user message sent after the End checks commit reaches the successor once")
unittest { testSubmissionThroughExit("held End disk scan at lock grant, message after commit"); }

@("MCP admission with a pending rejected browser claim holds End without opening a turn")
unittest { testSubmissionThroughExit("held End MCP first with pending browser claim"); }

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-rejected-newer.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");

	foreach (index, nonce; ["queue-one-nonce", "queue-two-nonce",
		"queue-three-nonce"])
	{
		fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].claimTurn(TurnPurpose.mainWork),
			[ContentBlock("text", "accepted queue message " ~ nonce)], null, null,
			nonce).ignoreResult();
		fixture.session.accept(index, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
	}
	assert(td.nativeSubmissionCount == 3 && td.pendingSubmissions[] == [
		PendingSubmission("accepted queue message queue-one-nonce",
			fixture.session.nativeSubmissionUuids[0]),
		PendingSubmission("accepted queue message queue-two-nonce",
			fixture.session.nativeSubmissionUuids[1]),
		PendingSubmission("accepted queue message queue-three-nonce",
			fixture.session.nativeSubmissionUuids[2]),
	]);

	auto pendingSubmissions = td.pendingSubmissions[].dup;
	auto nativeSubmissionCount = td.nativeSubmissionCount;
	auto historyGeneration = td.history.generation;
	string[] historyPrefix;
	foreach (index; 0 .. td.history.length)
		historyPrefix ~= cast(string) td.history.opIndex(index).toGC().as!string;

	enum rejected = "00000000-0000-4000-8000-000000000011";
	enum unrelated = "00000000-0000-4000-8000-000000000012";
	fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, fixture.tid,
		"rejected newer message", rejected)));
	fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, fixture.tid,
		"unrelated pending message", unrelated)));
	drainNextTicks();
	assert(fixture.session.sendCalls == 4 && td.sending.get.id == rejected);
	assert(td.outbox.length == 1 && td.outbox[0].id == unrelated);

	fixture.session.reject(3, "newer submission rejected");
	drainNextTicks();
	assert(td.pendingSubmissions[] == pendingSubmissions);
	assert(td.nativeSubmissionCount == nativeSubmissionCount);
	assert(td.history.generation == historyGeneration);
	foreach (index; 0 .. historyPrefix.length)
		assert(cast(string) td.history.opIndex(index).toGC().as!string == historyPrefix[index]);
	auto returns = testOutboxReturns(fixture.socket.sent);
	assert(returns.length == 1 && returns[0].reason == "newer submission rejected");
	assert(td.sending.isNull && td.outbox.length == 0);
	assert(td.draft.canFind("rejected newer message") && td.draft.canFind("unrelated pending message"));
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-local-receipt-echoes.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].claimTurn(TurnPurpose.mainWork),
		[ContentBlock("text", "first local prompt")], null, null,
		"first-local-nonce").ignoreResult();
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].claimTurn(TurnPurpose.mainWork),
		[ContentBlock("text", "[SYSTEM: internal reminder]")]).ignoreResult();
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].claimTurn(TurnPurpose.mainWork),
		[ContentBlock("text", "second local prompt")], null, null,
		"second-local-nonce").ignoreResult();
	assert(fixture.session.sendCalls == 3);

	foreach (index; 0 .. fixture.session.gates.length)
	{
		fixture.session.accept(index, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
	}
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 3);
	assert(fixture.session.nativeSubmissionUuids.length == 3);
	assert(fixture.submissionMessages.length == 3);
	foreach (payload; fixture.submissionMessages)
		assert(!jsonParse!UnconfirmedUserEventEnvelope(payload).agent_acked);

	auto first = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("first local prompt", null,
			fixture.session.nativeSubmissionUuids[0]));
	assert(testUserCorrelation(first.currentEvent) == "first-local-nonce");
	auto system = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("[SYSTEM: internal reminder]", null,
			fixture.session.nativeSubmissionUuids[1]));
	assert(testUserCorrelation(system.currentEvent).length == 0);
	auto second = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("second local prompt", null,
			fixture.session.nativeSubmissionUuids[2]));
	assert(testUserCorrelation(second.currentEvent) == "second-local-nonce");
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 3);
	foreach (uuid; fixture.session.nativeSubmissionUuids)
		assert(fixture.app.tasks[fixture.tid].nativeSubmission(uuid).stdoutSeen);
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-server-receipt-echoes.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "test";
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].claimTurn(TurnPurpose.mainWork),
		[ContentBlock("text", "first app-server prompt")], null, null,
		"first-app-server-nonce").ignoreResult();
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].claimTurn(TurnPurpose.mainWork),
		[ContentBlock("text", "second app-server prompt")], null, null,
		"second-app-server-nonce").ignoreResult();
	drainNextTicks();
	assert(fixture.session.sendCalls == 2);

	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	fixture.session.accept(1, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);
	assertThrown!AssertError(fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("unknown app-server prompt", "unknown-nonce")));
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);

	auto second = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("second app-server prompt",
			"second-app-server-nonce"));
	assert(testUserCorrelation(second.currentEvent) == "second-app-server-nonce");
	auto first = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("first app-server prompt",
			"first-app-server-nonce"));
	assert(testUserCorrelation(first.currentEvent) == "first-app-server-nonce");
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);
	assertThrown!AssertError(fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("second app-server prompt",
			"second-app-server-nonce")));
}

@("An accepted Pi browser echo with no native UUID is stamped by correlation")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(buildPath(scratch.path, "pi-receipt.sqlite"), scratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto task = &fixture.app.tasks[fixture.tid];
	enum nonce = "00000000-0000-4000-8000-000000000033";
	task.history.configureDriver("pi");
	auto receiptSeq = task.history.length;
	task.reserveAppServerAcceptedCorrelation(nonce, task.history.generation, true);
	fixture.app.historyPipeline.appendUnconfirmedUserMessage(fixture.tid,
		[ContentBlock("text", "Pi prompt")], [ContentBlock("text", "Pi prompt")],
		null, nonce, null, nonce, true);

	fixture.app.historyPipeline.broadcastTask(fixture.tid,
		fixture.session.nativeUserEcho("Pi prompt", nonce));
	auto user = jsonParse!ItemStartedEvent(
		parseRawTaskEnvelope(task.history.lastEventContents()).event);
	assert(user.browser_nonce == nonce && user.correlation_id == nonce && !user.uuid.length);
	assert(task.history.baseAt(task.history.length - 1).primary == receiptSeq);
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-replay-app-server-receipt.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "test";
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].claimTurn(TurnPurpose.mainWork),
		[ContentBlock("text", "receipt prompt")], null, null,
		"replay-receipt-nonce").ignoreResult();
	drainNextTicks();
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();

	ItemStartedEvent replay;
	replay.item_id = "replay-user";
	replay.item_type = "user_message";
	replay.content = [ContentBlock("text", "receipt prompt")];
	replay.correlation_id = "replay-receipt-nonce";
	replay.is_replay = true;
	fixture.app.planHistoryBroadcast(fixture.tid,
		TranslatedEvent(toJson(replay), null));

	// Replay can retain public correlation metadata, but it cannot consume the
	// one-shot app-server receipt belonging to a live echo.
	auto live = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("receipt prompt", "replay-receipt-nonce"));
	assert(testUserCorrelation(live.currentEvent) == "replay-receipt-nonce");
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-attachment-absorption.sqlite");
	if (exists(dbPath)) remove(dbPath);
	scope(exit) if (exists(dbPath)) remove(dbPath);
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	auto mirrorScratch = fixture.attachClaudeMirror(fixture.tid);
	enum localOne = "20000000-0000-4000-8000-000000000001";
	enum localTwo = "20000000-0000-4000-8000-000000000002";
	enum unknown = "20000000-0000-4000-8000-000000000003";
	td.reserveNativeSubmission(localOne, true, td.history.generation);
	td.publishNativeSubmissionReceipt(localOne, td.history.generation);
	td.reserveNativeSubmission(localTwo, true, td.history.generation);
	td.publishNativeSubmissionReceipt(localTwo, td.history.generation);

	// Attachments carry the only native identity for absorption. Their order is
	// independent from queue presentation, so each retires only its exact UUID.
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"attachment","uuid":"attach-two","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command","source_uuid":"` ~ localTwo ~ `"}}`]);
	assert(td.nativeSubmissionCount == 2
		&& td.nativeSubmission(localTwo).tailState == SubmissionTailState.absorbed
		&& td.nativeSubmission(localOne).tailState == SubmissionTailState.pending);
	fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("two", null, localTwo));
	assert(td.nativeSubmissionCount == 1 && td.nativeSubmission(localOne).tailState
		== SubmissionTailState.pending);
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"attachment","uuid":"attach-one","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command","source_uuid":"` ~ localOne ~ `"}}`]);
	assert(td.nativeSubmissionCount == 1
		&& td.nativeSubmission(localOne).tailState == SubmissionTailState.absorbed);
	fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("one", null, localOne));
	assert(td.nativeSubmissionCount == 0);
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"attachment","uuid":"attach-unknown","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command","source_uuid":"` ~ unknown ~ `"}}`]);
	assert(td.nativeSubmissionCount == 0);
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"attachment","uuid":"attach-no-source","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command"}}`]);
	assert(td.nativeSubmissionCount == 0);
}

@("Claude live malformed attachments stop the mirror")
unittest
{
	verifyClaudeAttachmentDiagnostics(true);
}

@("Claude malformed attachments stop disk catch-up")
unittest
{
	verifyClaudeAttachmentDiagnostics(false);
}

@("Claude context waits for its stored owner and follows it on the wire")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.protocol.context_order : ContextTarget;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	auto path = buildPath(projectScratch.path, "cydo-app-context-owner-order.jsonl");
	write(path, "");
	scope(exit) remove(path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	auto agent = fixture.app.runtimeState.registeredAgent("claude");
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, projectScratch.path), "attachment-session", path)));
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	fixture.app.clientHub.subscribe(fixture.socket.client, tid, Nullable!HistoryOperations.init, fixture.app.tasks[tid].history.deliveryGeneration);

	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"Run the hook"}}`;
	enum first = `{"type":"attachment","uuid":"first","parentUuid":"prompt","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum second = `{"type":"attachment","uuid":"second","parentUuid":"first","timestamp":"2026-11-25T15:44:37.686Z","attachment":{"type":"hook_success"}}`;
	auto replay = agent.createHistoryReplay();
	auto owner = replay.translateHistoryLine(prompt, 1)[0];
	write(path, prompt ~ "\n" ~ first ~ "\n");
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [prompt, first]);
	assert(td.history.length == 0 && fixture.submissionMessages.length == 0);
	fixture.app.historyPipeline.appendAndBroadcastTaskEvent(tid, owner);
	write(path, prompt ~ "\n" ~ first ~ "\n" ~ second ~ "\n");
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [second]);

	@JSONPartial static struct Record
	{
		string type;
		string uuid;
		@JSONOptional ContextTarget owner;
	}
	import cydo.protocol : EventPatchEvent;

	string[] indexed;
	foreach (payload; fixture.submissionMessages)
		if (!jsonParse!TestPublicationProbe(payload).type.length)
			indexed ~= payload;
	assert(td.history.length == 4 && indexed.length == 4);
	auto frame = jsonParse!TaskEventSeqEnvelope(indexed[1]);
	auto patch = jsonParse!EventPatchEvent(frame.event.json);
	assert(frame.seq == 1 && jsonParse!int(frame.base.json) == 0);
	assert(patch.type == "cydo/event_patch" && patch.boundary.get.anchor == "prompt");
	foreach (i, seq; [0, 2, 3])
	{
		auto uuid = ["prompt", "first", "second"][i];
		auto wire = parseRawTaskEnvelope(indexed[seq]);
		auto stored = parseRawTaskEnvelope(cast(string) td.history[seq].toGC());
		auto record = jsonParse!Record(wire.event);
		assert(record.uuid == uuid && jsonParse!Record(stored.event) == record);
		if (seq > 0)
			assert(record.type == "agent/context" && record.owner.id == "prompt" && wire.event == stored.event);
	}
}

@("Claude exit reattaches the context chain across a lineage change")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum prompt = `{"type":"user","uuid":"prompt","message":{"role":"user","content":"Run the hook"}}`;
	enum mirrored = `{"type":"attachment","uuid":"hook","parentUuid":"prompt","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_additional_context","content":"hook output"}}`;
	enum unmirrored = `{"type":"attachment","uuid":"exit-hook","parentUuid":"hook","timestamp":"2026-11-25T15:44:37.686Z","attachment":{"type":"hook_success","stdout":"exit output"}}`;
	auto agent = fixture.app.runtimeState.registeredAgent("claude");
	fixture.resolveHistoryWith((int lookupTid) {
		assert(lookupTid == tid);
		return TaskHistoryResolution.access(HistoryAccess(agent,
			NativeHistoryProfile(agent.driver, historyScratch.path), "attachment-session", path));
	});
	foreach (resuming; [false, true])
	{
		write(path, prompt ~ "\n");
		scope(exit) remove(path);
		scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
		td.history.reset(Watermark.none());
		auto mirrorScratch = fixture.attachClaudeMirror(tid, path, resuming);
		publishClaudeFixtureOwners(fixture, [prompt]);
		write(path, prompt ~ "\n" ~ mirrored ~ "\n");
		fixture.app.jsonlTracker.ingestMirrorRows(tid, [mirrored]);
		assert(collectClaudeContext(fixture).length == 1);

		auto generation = td.history.generation;
		fixture.app.emitTaskReload(tid, TaskReloadReason.continuation);
		assert(td.history.generation == generation);
		write(path, prompt ~ "\n" ~ mirrored ~ "\n" ~ unmirrored ~ "\n");
		fixture.app.jsonlTracker.finalReconcileJsonlIfPresent(tid);
		fixture.app.jsonlTracker.finalReconcileJsonlIfPresent(tid);

		auto live = collectClaudeContext(fixture);
		fixture.app.jsonlTracker.invalidateLineage(tid);
		td.history.reset(watermarkFromPath(path));
		assert(live.length == 2 && live == collectClaudeContext(fixture));

	}
}

@("Claude native undo waits for a separate marker after an in-flight queue removal")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.separateFrames); }

@("Claude native undo admits a post-marker prompt from the same frame once")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.sameFrame); }

@("Claude native undo blocks sends after an answered rewind exits without a marker")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.exitBeforeMarker); }

@("Claude native undo is unverified when its mirror marker is missing on disk")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.markerMissingOnDisk); }

@("Claude native undo returns to idle when Claude refuses the rewind")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.refusal); }

@("Claude context after native rewind matches pipeline replay at every captured split")
unittest
{
	import std.array : array, join;
	import std.json : JSONType;
	import cydo.agent.drivers.claude_transcript_fixtures : nativeRewind;
	import cydo.foundation.text.jsonl : jsonlRows;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	scope(exit) remove(path);
	auto agent = fixture.app.runtimeState.registeredAgent("claude");
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, historyScratch.path), "attachment-session", path)));

	auto rows = nativeRewind.jsonlRows.array;
	enum marker = 28;
	auto cutParent = parseJSON(rows[18])["uuid"].str;
	assert(parseJSON(rows[marker - 1])["rewound"].type == JSONType.true_);
	foreach (split; marker .. rows.length + 1)
	{
		auto prefix = rows[0 .. split].join("\n") ~ "\n";
		write(path, prefix);
		td.history.reset(watermarkFromPath(path));
		auto catchUpEnd = split + (rows.length - split) / 2;
		write(path, rows[0 .. catchUpEnd].join("\n") ~ "\n");
		auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
		scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
		write(path, nativeRewind);
		fixture.app.jsonlTracker.ingestMirrorRows(tid, rows[catchUpEnd .. $]);
		publishClaudeFixtureOwners(fixture, rows[split .. $]);

		auto live = collectClaudeContext(fixture);
		fixture.app.jsonlTracker.invalidateLineage(tid);
		td.history.reset(watermarkFromPath(path));
		assert(live == collectClaudeContext(fixture),
			format("context mismatch after rewind at split %s", split));
		assert(live.count!(entry => parseJSON(entry)["uuid"].str == cutParent) == 1);
	}
}

@("Claude exit catch-up excludes rewound attachments and their ownership")
unittest
{
	verifyClaudeRewindCatchUp(false);
}

@("Claude fresh attach excludes rewound ownership when the marker follows the watermark")
unittest
{
	verifyClaudeRewindCatchUp(true);
}

@("Raw source reports a deferred file read failure once")
unittest
{
	import cydo.web.transport : RawSourceLookupResult, RawSourceLookupStatus;
	import cydo.workflow.history.file_load : FileHistoryRead;
	import cydo.workflow.history.pipeline : FileHistoryDone;
	import std.file : mkdir;

	auto scratch = TestDir("raw-source");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	task.agentSessionId = "raw-source";
	auto agent = app.runtimeState.registeredAgent("claude");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, "{}\n");
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path), task.agentSessionId, path);
	auto resolution = TaskHistoryResolution.access(access);
	task.history.reset(historyWatermark(access));
	remove(path);
	mkdir(path);

	void delegate() completeRead;
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: &app.lookupTask,
		resolveTaskHistory: (int id) {
			assert(id == tid);
			return resolution;
		},
		runFileHistoryJob: (FileHistoryRead delegate() job, FileHistoryDone done) {
			assert(completeRead is null);
			FileException failure;
			try job();
			catch (FileException error) failure = error;
			assert(failure !is null);
			completeRead = () => done(null, failure);
		},
	));

	RawSourceLookupResult[] replies;
	app.lookupRawSource(tid, 0, (RawSourceLookupResult result) { replies ~= result; });
	assert(completeRead !is null && replies.length == 0);
	completeRead();
	drainNextTicks();
	assert(replies.length == 1 && replies[0].status == RawSourceLookupStatus.historyLoadFailed);
	assert(replies[0].raw is null);
	assert(!task.history.isLoaded && !task.history.isLoading);
}

@("Claude exit after continuation reload retains deferred context in the history pipeline")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum unread = `{"type":"attachment","uuid":"deferred","parentUuid":null,"timestamp":"2026-11-25T15:44:37.684Z","attachment":{"type":"hook_success"}}`;
	enum prior = `{"type":"user","uuid":"prior","message":{"content":"prior"}}`;
	enum child = `{"type":"attachment","uuid":"child","parentUuid":"prior","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	write(path, "");
	scope(exit) remove(path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	auto agent = fixture.app.runtimeState.registeredAgent("claude");
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, historyScratch.path), "attachment-session", path)));
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	write(path, unread ~ "\n");
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [unread]);
	fixture.app.emitTaskReload(tid, TaskReloadReason.continuation);
	write(path, unread ~ "\n" ~ prior ~ "\n" ~ child ~ "\n");
	fixture.app.jsonlTracker.finalReconcileJsonlIfPresent(tid);
	publishClaudeFixtureOwners(fixture, [prior]);

	auto live = collectClaudeContext(fixture);
	assert(live.length == 2);
	foreach (entry; live)
	{
		auto event = parseJSON(entry);
		assert(event["owner"]["id"].str == "prior" && event["setup_anchor"].str == "prior");
	}
	fixture.app.jsonlTracker.invalidateLineage(tid);
	td.history.reset(watermarkFromPath(path));
	assert(live == collectClaudeContext(fixture));
}

@("Claude file catch-up diagnoses an invalid attachment identity and keeps a following prompt")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum malformed = `{"type":"attachment","uuid":{},"timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"prompt"}}`;
	write(path, malformed ~ "\n" ~ prompt ~ "\n");
	scope(exit) remove(path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	publishClaudeFixtureOwners(fixture, [prompt]);
	auto replay = fixture.app.runtimeState.registeredAgent("claude").createHistoryReplay();
	auto promptEvent = jsonParse!ItemStartedEvent(
		extractEventFromEnvelope(cast(string) td.history[1].toGC()));
	assert(promptEvent.item_type == "user_message" && promptEvent.uuid == "prompt");
	auto envelope = cast(string) td.history[0].toGC();
	assert(extractEventFromEnvelope(envelope) == replay.translateHistoryLine(malformed, 1)[0].translated);
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [
		`{"type":"attachment","uuid":"child","parentUuid":"prompt","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`,
	]);
	auto context = collectClaudeContext(fixture);
	assert(context.length == 1);
	auto event = parseJSON(context[0]);
	assert(event["uuid"].str == "child" && event["owner"]["id"].str == "prompt"
		&& event["setup_anchor"].str == "prompt");
}

@("Claude absorbs a queued command independently of its context timestamp")
unittest
{
	enum sourceUuid = "f96f6388-129f-4963-baed-e7e948ad324e";
	foreach (timestamp; ["", `"timestamp":"now",`])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto tid = fixture.tid;
		auto td = &fixture.app.tasks[tid];
		td.agentName = "claude";
		(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
			fixture.app.runtimeState.registeredAgent("claude");
		auto mirrorScratch = fixture.attachClaudeMirror(tid);
		scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);

		td.reserveNativeSubmission(sourceUuid, true, td.history.generation);
		auto row = `{"type":"attachment","uuid":"rejected",` ~ timestamp
			~ `"attachment":{"type":"queued_command","source_uuid":"` ~ sourceUuid ~ `"}}`;
		fixture.app.jsonlTracker.ingestMirrorRows(tid, [row]);
		assert(td.nativeSubmission(sourceUuid).tailState == SubmissionTailState.absorbed);
		assert(td.history.length == 1);
		auto event = extractEventFromEnvelope(cast(string) td.history.lastEventContents());
		assert(parseJSON(event)["type"].str == "agent/unrecognized");
	}
}

@("Claude tracker classifies each file or mirror row once with queue admission wired")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_store : loadTaskHistory, translateTestHistoryRow;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	auto tracker = &fixture.app.jsonlTracker;
	auto agent = fixture.app.runtimeState.registeredAgent("claude");
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum baseline = `{"type":"user","uuid":"baseline","message":{"content":"baseline"}}`;
	enum canonical = "00000000-0000-0000-0000-000000000001";
	enum mirrored = `{"type":"user","uuid":"` ~ canonical ~ `","message":{"content":"mirrored"}}`;
	enum unread = `{"type":"user","uuid":"unread","message":{"content":"unread"}}`;
	enum finalRow = `{"type":"user","uuid":"final","message":{"content":"final"}}`;
	enum detachedRow = `{"type":"user","uuid":"detached","message":{"content":"detached"}}`;

	string content = baseline ~ "\n\n";
	write(path, content);
	scope(exit) remove(path);
	scope(exit) tracker.stopJsonlWatch(tid);
	td.history.reset(watermarkFromPath(path));
	td.history.load(maxBytes => loadTaskHistory(tid, path, translateTestHistoryRow, maxBytes));
	tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, historyScratch.path), "attachment-session", path));

	auto before = ClaudeCodeAgent.historyRowClassifications;
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 1, "fresh attach");

	td.reserveNativeSubmission(canonical, true, td.history.generation);
	content ~= mirrored ~ "\n";
	write(path, content);
	before = ClaudeCodeAgent.historyRowClassifications;
	tracker.ingestMirrorRows(tid, [mirrored]);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 1, "registered mirror row");
	assert(td.nativeSubmission(canonical).tailState == SubmissionTailState.canonical);

	content ~= unread ~ "\n";
	write(path, content);
	before = ClaudeCodeAgent.historyRowClassifications;
	tracker.startJsonlWatch(tid);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 0, "Claude turn-result watch does not reattach");

	content ~= finalRow ~ "\n";
	write(path, content);
	before = ClaudeCodeAgent.historyRowClassifications;
	tracker.finalReconcileJsonlIfPresent(tid);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 4, "exit with attached feed");

	tracker.invalidateLineage(tid);
	content ~= detachedRow ~ "\n";
	write(path, content);
	before = ClaudeCodeAgent.historyRowClassifications;
	tracker.finalReconcileJsonlIfPresent(tid);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 5, "exit with detached feed");
}

@("Claude 2.1.330 queued_command mirror row absorbs the registered native submission")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	auto mirrorScratch = fixture.attachClaudeMirror(tid);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);

	enum nativeUuid = "f96f6388-129f-4963-baed-e7e948ad324e";
	enum prompt = `reply with "PROBE_QUEUED"`;
	auto generation = td.history.generation;
	td.reserveNativeSubmission(nativeUuid, true, generation, prompt);

	// Verbatim Claude 2.1.330 transcript row 52.
	enum row = `{"parentUuid":"289afce4-cadb-49fa-a850-205c12a295d7","isSidechain":false,"attachment":{"type":"queued_command","prompt":"reply with \"PROBE_QUEUED\"","source_uuid":"f96f6388-129f-4963-baed-e7e948ad324e","delivery_id":"70b68cc9-3df5-449a-855f-f7c6db97d313","commandMode":"prompt","timestamp":"2026-11-25T15:44:37.685Z"},"type":"attachment","uuid":"d2b2bf68-3899-49e2-ae1e-75e74e8688e0","timestamp":"2026-11-25T15:44:37.685Z","rendered":[{"content":"<system-reminder>\nThe user sent a new message while you were working:\nreply with \"PROBE_QUEUED\"\n\nThis is how Claude Code surfaces messages the user sends mid-turn — within the running turn, often alongside the next tool result, rather than as a separate conversation turn. Address the message above as you continue this turn.\n</system-reminder>"}],"renderedRole":"system","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49282/v2-mirror-combined/project","sessionId":"55ce65d4-abd4-4034-ab9d-ba02aa758c14","version":"2.1.330","gitBranch":"HEAD"}`;
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [row]);

	assert(td.nativeSubmission(nativeUuid).tailState == SubmissionTailState.absorbed);
	assert(td.history.length == 0);
	// The tracker rejects a canonical identity it has already recorded as absorbed.
	assertThrown!AssertError(fixture.app.jsonlTracker.noteQueueCanonicalIdentity(
		tid, nativeUuid, row, generation));
}

@("Claude submission reconciliation is independent of mirror frame batching")
unittest
{
	import std.array : join;
	import std.file : write;

	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-attachment-frame-equivalence.sqlite");
	if (exists(dbPath)) remove(dbPath);
	scope(exit) if (exists(dbPath)) remove(dbPath);
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto splitTid = fixture.app.persistence.createTask();
	fixture.app.tasks[splitTid] = TaskData(splitTid, "local", fixture.app.tasks[fixture.tid].projectPath);
	fixture.app.tasks[splitTid].taskType = "test";
	fixture.app.tasks[splitTid].status = TaskStatus.active;
	fixture.app.tasks[splitTid].history.reset(Watermark.none());

	size_t run(int tid, bool split)
	{
		auto td = &fixture.app.tasks[tid];
		td.agentName = "claude";
		(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
			fixture.app.runtimeState.registeredAgent("claude");
		enum nativeOne = "20000000-0000-4000-8000-000000000004";
		enum nativeTwo = "20000000-0000-4000-8000-000000000005";
		td.reserveNativeSubmission(nativeOne, true, td.history.generation);
		td.reserveNativeSubmission(nativeTwo, true, td.history.generation);
		auto pathScratch = TestDir("a");
		auto path = buildPath(pathScratch.path, "cydo-app-attachment-frame-equivalence.jsonl");
		if (split)
			write(path, "");
		scope(exit) if (split) remove(path);
		auto mirrorScratch = fixture.attachClaudeMirror(tid, split ? path : null);
		scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
		td.reserveNativeSubmission("native-user", true, td.history.generation);
		td.publishNativeSubmissionReceipt("native-user", td.history.generation);
		auto publicationStart = fixture.submissionMessages.length;
		string[] rows = [
			`{"type":"queue-operation","operation":"enqueue","timestamp":"2026-06-11T06:00:00Z","sessionId":"S","content":"turn opener"}`,
			`{"type":"queue-operation","operation":"dequeue","timestamp":"2026-06-11T06:00:01Z","sessionId":"S"}`,
			`{"parentUuid":"p","isSidechain":false,"type":"user","uuid":"tool-result-1","toolUseResult":{"stdout":"ok"},"message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"ok"}]}}`,
			`{"type":"atis-latch","atis":"","sessionId":"S"}`,
			`{"type":"user","uuid":"native-user","message":{"role":"user","content":"turn opener"}}`,
			`{"type":"assistant","uuid":"asst-1","apiBlockIndex":0,"message":{"id":"asst-1","content":[{"type":"text","text":"after steer"}],"model":"m","usage":{"input_tokens":1,"output_tokens":1}}}`,
			`{"type":"queue-operation","operation":"enqueue","content":"one"}`,
			`{"type":"queue-operation","operation":"enqueue","content":"two"}`,
			`{"type":"attachment","uuid":"attachment-two","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command","source_uuid":"` ~ nativeTwo ~ `"}}`,
			`{"type":"attachment","uuid":"attachment-one","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command","source_uuid":"` ~ nativeOne ~ `"}}`,
			`{"type":"queue-operation","operation":"remove"}`,
			`{"type":"queue-operation","operation":"remove"}`,
		];
		if (split)
		{
			write(path, rows[0 .. 2].join("\n") ~ "\n");
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows[0 .. 2]);
		}
		fixture.app.historyPipeline.broadcastTask(tid,
			fixture.session.nativeUserEcho("turn opener", null, "native-user"));
		if (split)
		{
			write(path, rows.join("\n") ~ "\n");
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows[2 .. 8]);
			assert(td.nativeSubmission(nativeOne).tailState == SubmissionTailState.pending
				&& td.nativeSubmission(nativeTwo).tailState == SubmissionTailState.pending);
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows[8 .. $]);
		}
		else
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows);
		assert(td.nativeSubmission(nativeOne).tailState == SubmissionTailState.absorbed
			&& td.nativeSubmission(nativeTwo).tailState == SubmissionTailState.absorbed);
		import cydo.protocol : HistoryBoundaryKind, EventPatchEvent;

		size_t canonicalBoundaries;
		size_t canonicalSeq;
		foreach (index; 0 .. td.history.length)
		{
			auto envelope = jsonParse!TestPublicationProbe(cast(string) td.history.opIndex(index).unsafeContents);
			if (envelope.event.json.length == 0)
				continue;
			auto type = jsonParse!TestPublicationProbe(envelope.event.json).type;
			// The live queue lifecycle is read from stdout; the tail reports none.
			assert(type != "user_message/consumed");
			if (type != "item/started")
				continue;
			auto item = jsonParse!ItemStartedEvent(envelope.event.json);
			if (item.history_boundary.anchor.length == 0)
				continue;
			assert(item.uuid != nativeOne && item.uuid != nativeTwo);
			assert(item.history_boundary.anchor != nativeOne
				&& item.history_boundary.anchor != nativeTwo);
			if (item.item_type == "user_message" && item.uuid == "native-user"
				&& item.history_boundary.kind == HistoryBoundaryKind.user
				&& item.history_boundary.anchor == "native-user")
			{
				canonicalSeq = index;
				++canonicalBoundaries;
			}
		}
		assert(canonicalBoundaries == 1);
		size_t canonicalReplacements;
		foreach (message; fixture.submissionMessages[publicationStart .. $])
		{
			auto probe = jsonParse!TestPublicationProbe(message);
			if (!probe.event.json.length || jsonParse!TestPublicationProbe(probe.event.json).type != "cydo/event_patch")
				continue;
			auto frame = jsonParse!TaskEventSeqEnvelope(message);
			auto patch = jsonParse!EventPatchEvent(frame.event.json);
			assert(frame.tid == tid && frame.seq > canonicalSeq && frame.seq < td.history.length
				&& jsonParse!int(frame.base.json) == canonicalSeq);
			assert(!patch.native_uuid_ambiguous && patch.boundary.get.kind == HistoryBoundaryKind.user
				&& patch.boundary.get.anchor == "native-user");
			++canonicalReplacements;
		}
		assert(canonicalReplacements == 1);
		// The live queue lifecycle is read from stdout; the mirror reports none.
		foreach (index; 0 .. td.history.length)
			assert(!(cast(string) td.history.opIndex(index).unsafeContents)
				.canFind(`"type":"user_message/consumed"`));
		return canonicalBoundaries;
	}

	assert(run(fixture.tid, false) == run(splitTid, true));
}

unittest
{
	enum browserNonce = "00000000-0000-4000-8000-000000000013";
	enum freshNonce = "00000000-0000-4000-8000-000000000014";
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-submission-lineage.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].claimTurn(TurnPurpose.mainWork),
		[ContentBlock("text", "old echoed prompt")], null, null,
		"old-echo-nonce").ignoreResult();
	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(fixture.app.tasks[fixture.tid].history.length == 1);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 1);

	bool oldReceiptRejected;
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].claimTurn(TurnPurpose.mainWork),
		[ContentBlock("text", "old receipt prompt")], null, null,
		"old-receipt-nonce").then((SubmissionOutcome outcome) {
		assert(cast(SubmissionHistoryCancelled) outcome.rejection !is null);
		oldReceiptRejected = true;
	}).ignoreResult();
	fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, fixture.tid,
		"old rejected prompt", "00000000-0000-4000-8000-000000000013")));
	drainNextTicks();
	assert(fixture.session.gates.length == 3);
	assert(fixture.app.tasks[fixture.tid].sending.get.id == browserNonce);

	auto oldGeneration = fixture.app.tasks[fixture.tid].history.generation;
	fixture.app.historyLineage.resetSubmissionLineage(fixture.tid, Watermark.none(), TaskReloadReason.exit);
	assert(fixture.app.tasks[fixture.tid].history.generation != oldGeneration);
	assert(fixture.app.tasks[fixture.tid].history.length == 0);
	// The old local echo record must not label the first native echo of the
	// replacement lineage.
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);
	assert(fixture.app.tasks[fixture.tid].sending.get.id == browserNonce);
	assert(fixture.session.nativeSubmissionUuids[2] == browserNonce);

	auto beforeStaleReceipts = fixture.socket.sent.length;
	fixture.session.gates[1].reject(new SubmissionHistoryCancelled("Message submission invalidated"));
	drainNextTicks();
	assert(fixture.socket.sent.length == beforeStaleReceipts);
	assert(oldReceiptRejected);

	fixture.session.gates[2].reject(new SubmissionHistoryCancelled("Message submission invalidated"));
	drainNextTicks();
	auto returns = testOutboxReturns(fixture.socket.sent[beforeStaleReceipts .. $]);
	assert(returns.length == 1 && returns[0].reason == "Message submission invalidated");
	assert(fixture.app.tasks[fixture.tid].sending.isNull);

	fixture.app.clientHub.subscribe(fixture.socket.client, fixture.tid, Nullable!HistoryOperations.init,
		fixture.app.tasks[fixture.tid].history.deliveryGeneration);
	fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, fixture.tid,
		"new generation prompt", freshNonce)));
	drainNextTicks();
	assert(fixture.session.gates.length == 4);
	assert(fixture.session.nativeSubmissionUuids[3] == freshNonce);
	assert(fixture.app.tasks[fixture.tid].nativeSubmission(freshNonce).found);

	fixture.session.accept(3, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(fixture.app.tasks[fixture.tid].history.length == 2);
	assert(fixture.app.tasks[fixture.tid].sending.isNull);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 1);

	auto newEcho = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("new generation prompt", null,
			fixture.session.nativeSubmissionUuids[3]));
	assert(testUserCorrelation(newEcho.currentEvent) == freshNonce);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 1
		&& fixture.app.tasks[fixture.tid].nativeSubmission(
			fixture.session.nativeSubmissionUuids[3]).stdoutSeen);
}

@("stale Claude withdrawals cannot settle a reused UUID")
unittest
{
	import cydo.agent.drivers.claude : killAndAwaitExit;

	static class WithdrawalSession : ClaudeCodeSession
	{
		Promise!bool withdrawal;
		string withdrawnUuid;
		this() { super("true"); }
		override Promise!bool withdrawQueuedMessage(string uuid)
		{
			withdrawnUuid = uuid;
			withdrawal = new Promise!bool;
			return withdrawal;
		}
	}

	auto projectScratch = TestDir("a");
	auto session = new WithdrawalSession;
	scope (exit) killAndAwaitExit(session);
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	app.taskSessionRunner = new GatedSubmissionRunner(app, session);
	auto td = &app.tasks[fixture.tid];
	enum uuid = "00000000-0000-4000-8000-000000000099";
	enum nonce = "00000000-0000-4000-8000-000000000098";
	td.reserveNativeSubmission(uuid, true, td.history.generation, nonce);
	app.sessionSteering.unsendMessage(fixture.socket.client,
		WsMessage(type: WsRequestType.unsend_message, tid: fixture.tid, correlation_id: nonce));
	assert(session.withdrawnUuid == uuid);
	app.historyLineage.resetSubmissionLineage(fixture.tid, Watermark.none(), TaskReloadReason.exit);
	td.reserveNativeSubmission(uuid, true, td.history.generation, nonce);
	auto frames = fixture.socket.sent.length;
	session.withdrawal.fulfill(true);
	drainNextTicks();
	assert(td.unconsumedNativeSubmission(uuid));
	assert(td.history.length == 0 && fixture.socket.sent.length == frames);
}

@("Send now acknowledges Claude outcomes without consuming the submission or appending history")
unittest
{
	import cydo.agent.drivers.claude : SendNowOutcome, killAndAwaitExit;
	import cydo.protocol : SendNowRequest;

	static class SendNowSession : ClaudeCodeSession
	{
		Promise!SendNowOutcome pending;
		string[] requestedUuids;
		bool frozenForTest;
		override @property bool frozen() const { return frozenForTest; }
		this() { super("true"); }

		override @property bool supportsSendNow() const { return true; }

		override Promise!SendNowOutcome sendQueuedNow(string uuid)
		{
			requestedUuids ~= uuid;
			pending = new Promise!SendNowOutcome;
			return pending;
		}
	}

	auto scratch = TestDir("send-now");
	auto session = new SendNowSession;
	scope (exit) killAndAwaitExit(session);
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "claude";
	auto runner = new GatedSubmissionRunner(app, session);
	runner.binding.agent = app.runtimeState.registeredAgent("claude");
	app.taskSessionRunner = runner;

	enum uuid = "00000000-0000-4000-8000-000000000091";
	enum itemId = "00000000-0000-4000-8000-000000000092";
	enum unknownItemId = "00000000-0000-4000-8000-000000000093";
	enum deliveredNotice = "The message is already being delivered.";
	const generation = task.history.generation;
	task.reserveNativeSubmission(uuid, true, generation, itemId);
	task.publishNativeSubmissionReceipt(uuid, generation);
	const historyLength = task.history.length;
	void submit(string id)
	{
		app.handleWsMessage(fixture.socket.client, toJson(SendNowRequest(tid: tid,
			item_id: id, correlation_id: "send-now-request")));
	}
	void assertReply(size_t before, string error = null, string notice = null)
	{
		drainNextTicks();
		assert(fixture.socket.sent.length == before + 1);
		auto payload = fixture.socket.sent[before];
		auto reply = jsonParse!TaskWriteResultMessage(payload);
		assert(reply.type == "task_write_result" && reply.tid == tid
			&& reply.correlation_id == "send-now-request", payload);
		assert(reply.error == error && reply.notice == notice && !reply.error_field.length, payload);
		assert(task.history.length == historyLength && task.history.generation == generation);
	}

	assert(app.currentTaskRefusals(*task).send_now.isNull);
	app.taskList.publisher.flush();
	foreach (outcome; [SendNowOutcome.delivering, SendNowOutcome.stopped, SendNowOutcome.nothing_waiting])
	{
		auto before = fixture.socket.sent.length;
		auto calls = session.requestedUuids.length;
		submit(itemId);
		assert(fixture.socket.sent.length == before);
		assert(session.requestedUuids[calls .. $] == [uuid]);
		session.pending.fulfill(outcome);
		assertReply(before, null, outcome == SendNowOutcome.nothing_waiting ? deliveredNotice : null);
		assert(task.unconsumedBrowserNativeSubmission(itemId) == uuid);
	}

	auto before = fixture.socket.sent.length;
	auto calls = session.requestedUuids.length;
	submit(itemId);
	assert(fixture.socket.sent.length == before);
	assert(session.requestedUuids[calls .. $] == [uuid]);
	session.pending.reject(new Exception("control request refused"));
	assertReply(before, "Send now failed: control request refused");
	assert(task.unconsumedBrowserNativeSubmission(itemId) == uuid);

	calls = session.requestedUuids.length;
	before = fixture.socket.sent.length;
	submit(unknownItemId);
	assertReply(before, null, deliveredNotice);
	assert(session.requestedUuids.length == calls);
	assert(task.unconsumedBrowserNativeSubmission(itemId) == uuid);

	session.frozenForTest = true;
	task.paused = true;
	const paused = app.currentTaskRefusals(*task);
	assert(paused.send_now.get == "Task is paused");
	app.taskList.publisher.flush();
	before = fixture.socket.sent.length;
	submit(itemId);
	assertReply(before, "Task is paused");
	assert(session.requestedUuids.length == calls);
	assert(task.unconsumedBrowserNativeSubmission(itemId) == uuid);
	task.paused = false;
	session.frozenForTest = false;

	task.observeNativeStdout(uuid, generation);
	app.taskList.publisher.flush();
	before = fixture.socket.sent.length;
	submit(itemId);
	assertReply(before, null, deliveredNotice);
	assert(session.requestedUuids.length == calls);
	assert(!task.unconsumedBrowserNativeSubmission(itemId).length);
}

@("Send now is refused for a live Codex task")
unittest
{
	import cydo.protocol : SendNowRequest;

	auto scratch = TestDir("send-now-codex");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	assert(app.taskAlive(tid) && !app.currentTaskRefusals(*task).send_now.isNull);
	app.taskList.publisher.flush();

	auto before = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket.client, toJson(SendNowRequest(tid: tid,
		item_id: "00000000-0000-4000-8000-000000000092", correlation_id: "send-now-request")));
	drainNextTicks();
	assert(fixture.socket.sent.length == before + 1);
	auto payload = fixture.socket.sent[before];
	auto reply = jsonParse!TaskWriteResultMessage(payload);
	assert(reply.type == "task_write_result" && reply.tid == tid
		&& reply.correlation_id == "send-now-request", payload);
	assert(reply.error == "This agent does not support sending queued messages now" && !reply.notice.length, payload);
}

@("The disk scan uses fork accounting for a root hosting its child's worktree")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("hosted-worktree");
	auto project = buildPath(scratch.path, "project");
	mkdirRecurse(project);
	initTestRepo(gitEnv, project);
	write(buildPath(project, "tracked"), "base");
	checkedTestGit(["-C", project, "add", "tracked"]);
	checkedTestGit(["-C", project, "commit", "-qm", "base"]);

	enum rootTid = 1;
	enum childTid = 2;
	auto app = new App(buildPath(scratch.path, "config"));
	app.sharedTmpBase = scratch.path;
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: scratch.path)];
	app.projectRepos.admitBeforeLoop([project]);
	app.tasks[rootTid] = TaskData(rootTid, "local", project);
	app.tasks[childTid] = TaskData(childTid, "local", project);
	app.tasks[childTid].parentTid = rootTid;
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		projectRepo: path => app.projectRepos.lookup(path),
		getTask: (int tid) => tid in app.tasks,
		workspaces: () => app.config.workspaces,
		dataDir: () => buildPath(scratch.path, "data"),
		taskDirTemplate: () => parsePromptTemplateText("{{ workspace_root }}/tasks/{{ tid }}"),
	));
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid in app.tasks,
		taskDir: &app.taskPathResolver.taskDir,
		resolveSharedTmpPath: tid => app.resolveSharedTmpPath(tid),
		inspectionSharedTmpPath: tid => app.resolveSharedTmpPath(tid, false),
		snapshotTaskIds: () => app.tasks.keys,
	));
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		snapshotTasks: &app.snapshotArchiveTasks,
	), new TreeTurns);

	auto taskDir = app.taskPathResolver.taskDir(app.tasks[rootTid]);
	auto fork = worktreePathForTaskDir(taskDir);
	mkdirRecurse(taskDir);
	checkedTestGit(["-C", project, "worktree", "add", "-q", "--detach", fork]);
	assert(app.taskSessionRunner.diskScanInput(rootTid, null).forkWorktree.length == 0,
		"A checkout at the managed path needs a task reference");

	app.tasks[childTid].worktreeTid = rootTid;
	auto rootScan = app.taskSessionRunner.diskScanInput(rootTid, null);
	assert(rootScan.forkWorktree == fork);
	assert(rootScan.forkBasePath == project);
	assert(rootScan.forkRepository == project);

	auto childScan = app.taskSessionRunner.diskScanInput(childTid, null);
	assert(childScan.forkWorktree.length == 0);
	assert(childScan.forkBasePath.length == 0);
	assert(childScan.forkRepository.length == 0);
	// Archiving removes the shared tree. An inspection may read its former path
	// but must leave both the tree and its per-task temporary directory absent.
	import std.algorithm : canFind;
	import std.path : dirName;
	import std.file : rmdirRecurse;
	import cydo.runtime.storage.disk_usage : DiskCategory, measureDiskUsage;

	app.tasks[rootTid].archived = true;
	auto sharedPath = app.resolveSharedTmpPath(rootTid);
	rmdirRecurse(sharedPath);
	auto inspection = app.taskSessionRunner.inspectionScanInput(rootTid);
	assert(dirName(inspection.temporaryDir) == sharedPath);
	auto reading = measureDiskUsage(inspection);
	assert(reading.absentRoots.canFind(DiskCategory.temporary));
	assert(!exists(sharedPath));

	// A reboot may remove the base directory too.
	rmdirRecurse(dirName(sharedPath));
	reading = measureDiskUsage(app.taskSessionRunner.inspectionScanInput(rootTid));
	assert(reading.absentRoots.canFind(DiskCategory.temporary));
	assert(!exists(dirName(sharedPath)));

}

version (unittest)
{
	import cydo.agent.contract : DriverHistory;
	import cydo.foundation.testing : TestDir, drainNextTicks;
	import cydo.server.app_test_support : GatedSubmissionFixture, GatedSubmissionRunner;

	import cydo.workflow.history.pipeline : FileHistoryRunner;

	private final class IdleHistoryTest
	{
		GatedSubmissionFixture fixture;
		App app;
		Timer timer;
		int tid;
		TaskData* task;
		TestWebSocket socket;
		Agent fileAgent;
		NativeHistoryProfile fileProfile;
		string path;
		TaskHistoryResolution resolution;
		Promise!DriverHistory read;

		this(string root, FileHistoryRunner runFileHistoryJob = null)
		{
			import std.file : write;
			import std.path : buildPath;

			fixture = new GatedSubmissionFixture(":memory:", root);
			app = fixture.app;
			app.historyLineage.testTimer = timer = new Timer;
			tid = fixture.tid;
			task = tid in app.tasks;
			socket = fixture.socket;
			auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
			runner.binding = typeof(runner.binding).init;

			task.agentName = "claude";
			task.agentSessionId = "idle-history";
			fileAgent = app.runtimeState.registeredAgent("claude");
			fileProfile = NativeHistoryProfile(fileAgent.driver, root);
			path = buildPath(root, "history.jsonl");
			write(path, `{"type":"user","uuid":"prompt","timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"hello"}}` ~ "\n");
			auto access = HistoryAccess(fileAgent, fileProfile, task.agentSessionId, path);
			resolution = TaskHistoryResolution.access(access);
			fixture.resolveHistoryWith((int) => resolution);
			app.clientHub.unsubscribeAll(tid);
			task.history.reset(historyWatermark(access));

			app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
				sendTo: &app.clientHub.sendTo,
				runFileHistoryJob: runFileHistoryJob,
				sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
				clientConnected: &app.clientHub.isConnected,
				getTask: &app.lookupTask,
				resolveTaskHistory: &app.resolveTaskHistory,
				reportUnavailableHistory: &app.historyLineage.reportUnavailableHistory,
				normalizeKnownSystemMessageMeta: (string event, int) => event,
				planBroadcast: (int, TranslatedEvent event) => HistoryBroadcastPlan(currentEvent: event),
				historyOperations: (int, Agent) => HistoryOperations.init,
				broadcastHistoryOperations: (int) {},
				sendToSubscribed: &app.clientHub.sendToSubscribed,
				subscribe: &app.clientHub.subscribe,
				isSubscribed: &app.clientHub.isSubscribed,
				lastHistoryDelivery: &app.clientHub.lastHistoryDelivery,
				recordHistoryDelivery: &app.clientHub.recordHistoryDelivery,
				taskState: (int tid) => TaskStateMessage(tid: tid),

				loadDriverHistory: (int, HistoryAccess) => read,
				onHistoryQueueDrained: &app.historyLineage.schedule,
			));
			app.installSubscriptionHooks();
		}

		void request(TestWebSocket requester, Nullable!ResumePoint resume = Nullable!ResumePoint.init)
		{
			app.handleRequestHistory(requester.client, RequestHistory(tid: tid, resume: resume));
		}

		void disconnect(TestWebSocket requester)
		{
			requester.disconnect("test complete", DisconnectType.requested);
		}

		TimerTask scheduledRelease()
		{
			auto release = app.historyLineage.pendingTimer(tid);
			assert(release !is null && release.isWaiting());
			return release;
		}

		void expireRelease()
		{
			assert(timer.prod(scheduledRelease().when));
			assert(app.historyLineage.pendingTimer(tid) is null);
		}

		void loadFile()
		{
			app.taskList.publisher.flush();
			socket.sent = null;
			request(socket);
			drainNextTicks();
			assert(task.history.isLoaded && task.history.length > 0);
			assert(app.clientHub.isSubscribed(socket.client, tid));
		}
	}
}

private void unsubscribeHistory(App app, TestWebSocket socket, int tid)
{
	app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.unsubscribe_history, tid: tid)));
}

@("Deferred file history flushes catalog changes before the first reply frame")
unittest
{
	import cydo.protocol : TaskDetailsMessage;
	import cydo.server.app_test_support : TestCatalogPublication;
	import cydo.workflow.history.file_load : FileHistoryRead;
	import cydo.workflow.history.pipeline : FileHistoryDone;

	auto scratch = TestDir("catalog-history");
	void delegate() completeRead;
	auto test = new IdleHistoryTest(scratch.path,
		(FileHistoryRead delegate() job, FileHistoryDone done) {
			auto result = job();
			completeRead = () => done(result, null);
		});
	scope (exit) test.disconnect(test.socket);
	auto publisher = test.app.taskList.publisher;
	publisher.flush();
	test.socket.sent = null;

	test.request(test.socket);
	assert(completeRead !is null && test.socket.sent.length == 0);
	test.task.title = "Renamed during file history load";
	assert(publisher.hasPending && test.socket.sent.length == 0);

	completeRead();
	assert(!publisher.hasPending);
	auto update = jsonParse!TestCatalogPublication(test.socket.sent[0]);
	assert(update.type == "task_catalog_updated" && update.task.tid == test.tid
		&& update.task.title == test.task.title);
	assert(jsonParse!TaskDetailsMessage(test.socket.sent[1]).type == "task_details");
	assert(jsonParse!TaskHistoryStartMessage(test.socket.sent[2]).type == "task_history_start");
}

@("An exit during an announced focus replay leaves both replies on the post-exit history")
unittest
{
	import std.algorithm : canFind, filter, map;
	import std.array : array;
	import cydo.protocol : CatalogConnect, TasksListMessage;
	import cydo.workflow.history.file_load : FileHistoryRead;
	import cydo.workflow.history.pipeline : FileHistoryDone;

	auto scratch = TestDir("focus-exit-order");
	void delegate()[] reads;
	auto test = new IdleHistoryTest(scratch.path,
		(FileHistoryRead delegate() job, FileHistoryDone done) {
			auto result = job();
			reads ~= () => done(result, null);
		});
	scope (exit) test.disconnect(test.socket);
	auto focused = new TestWebSocket;
	registerTestWebSocket(test.app, focused);
	scope (exit) test.disconnect(focused);
	test.app.taskList.startBootstrap(focused.client, test.tid, test.app.clientHub,
		(Client socket, int tid) => test.app.handleRequestHistory(socket, RequestHistory(tid: tid)),
		CatalogConnect());
	auto packet = jsonParse!TasksListMessage(focused.sent
		.filter!(frame => jsonParse!TestPublicationProbe(frame).type == "tasks_list").front);
	assert(packet.history_tid == test.tid && reads.length == 1);
	const announcedGeneration = test.task.history.deliveryGeneration;

	const beforeExit = focused.sent.length;
	test.app.historyLineage.resetHistoryWatermarkAfterExit(test.tid);
	test.request(focused);
	drainNextTicks();
	assert(test.task.history.deliveryGeneration != announcedGeneration);
	// Complete the abandoned read alone: it must not produce any reply.
	reads[0]();
	drainNextTicks();
	assert(!focused.sent[beforeExit .. $].canFind!((frame) {
		auto type = jsonParse!TestPublicationProbe(frame).type;
		return type == "task_history_start" || type == "task_history_end";
	}));
	// The replacement read is still held, so its reply is pending.
	assert(reads.length == 2);
	reads[1]();
	drainNextTicks();
	assert(reads.length == 2);

	auto history = focused.sent[beforeExit .. $].filter!((frame) {
		auto type = jsonParse!TestPublicationProbe(frame).type;
		return type == "task_reload" || type == "task_history_start" || type == "task_history_end";
	}).array;
	assert(history.map!(frame => jsonParse!TestPublicationProbe(frame).type).array
		== ["task_reload", "task_history_start", "task_history_end",
			"task_history_start", "task_history_end"]);
	foreach (header; [history[1], history[3]])
		assert(jsonParse!TaskHistoryStartMessage(header).generation == test.task.history.deliveryGeneration);
	assert(test.app.clientHub.isSubscribed(focused.client, test.tid));
}

@("Explicit unsubscribe schedules idle release and same-socket replay cancels it")
unittest
{
	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	scope (exit) test.disconnect(test.socket);
	test.loadFile();
	auto header = jsonParse!TaskHistoryStartMessage(test.socket.sent[1]);
	auto point = ResumePoint(header.epoch, header.generation, header.history_length);
	test.socket.sent = null;

	unsubscribeHistory(test.app, test.socket, test.tid);
	auto release = test.scheduledRelease();
	assert(!test.app.clientHub.isSubscribed(test.socket.client, test.tid));
	test.request(test.socket, Nullable!ResumePoint(point));
	assert(jsonParse!TaskHistoryResumeMessage(test.socket.sent[1]).type == "task_history_resume");
	assert(!release.isWaiting() && test.app.historyLineage.pendingTimer(test.tid) is null);

	unsubscribeHistory(test.app, test.socket, test.tid);
	test.expireRelease();
	assert(!test.task.history.isLoaded && !test.task.history.isLoading);
	test.socket.sent = null;
	test.request(test.socket, Nullable!ResumePoint(point));
	drainNextTicks();
	auto freshHeader = jsonParse!TaskHistoryStartMessage(test.socket.sent[1]);
	assert(freshHeader.type == "task_history_start" && freshHeader.generation != point.generation);
	assert(jsonParse!TaskHistoryEndMessage(test.socket.sent[$ - 1]).type == "task_history_end");
}

@("Reconnecting during the idle grace period resumes the same history generation")
unittest
{
	import core.time : msecs;

	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	auto header = jsonParse!TaskHistoryStartMessage(test.socket.sent[1]);
	auto point = ResumePoint(header.epoch, header.generation, header.history_length);
	auto disconnectedAt = MonoTime.currTime;
	test.disconnect(test.socket);
	auto release = test.scheduledRelease();
	auto deadline = release.when;
	assert(disconnectedAt + 5.minutes <= deadline);
	assert(deadline <= MonoTime.currTime + 5.minutes);
	assert(!test.timer.prod(deadline - 1.msecs));
	assert(test.task.history.isLoaded);

	auto fresh = new TestWebSocket;
	registerTestWebSocket(test.app, fresh);
	scope (exit) test.disconnect(fresh);
	test.request(fresh, Nullable!ResumePoint(point));
	drainNextTicks();
	assert(fresh.sent.length == 4);
	assert(jsonParse!TaskHistoryResumeMessage(fresh.sent[1]) ==
		TaskHistoryResumeMessage("task_history_resume", test.tid, point.epoch,
			point.generation, point.length, point.length));
	assert(jsonParse!TaskHistoryEndMessage(fresh.sent[$ - 1]).type == "task_history_end");
	assert(test.app.clientHub.isSubscribed(fresh.client, test.tid));
	assert(!release.isWaiting() && test.app.historyLineage.pendingTimer(test.tid) is null);
	assert(!test.timer.prod(deadline));
}

@("Reconnecting after the idle grace period replays history for an old checkpoint")
unittest
{
	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	auto lineage = test.task.history.lineage;
	auto replay = test.socket.sent.dup;
	assert(replay.length > 3);
	auto header = jsonParse!TaskHistoryStartMessage(replay[1]);
	auto point = ResumePoint(header.epoch, header.generation, header.history_length);

	test.disconnect(test.socket);
	test.expireRelease();
	assert(!test.task.history.isLoaded && !test.task.history.isLoading);
	assert(test.task.history.lineage == lineage);

	auto fresh = new TestWebSocket;
	registerTestWebSocket(test.app, fresh);
	scope (exit) test.disconnect(fresh);
	test.request(fresh, Nullable!ResumePoint(point));
	drainNextTicks();
	assert(test.task.history.isLoaded);
	auto freshHeader = jsonParse!TaskHistoryStartMessage(fresh.sent[1]);
	assert(freshHeader.generation != header.generation);
	header.generation = freshHeader.generation;
	assert(freshHeader == header && freshHeader.type == "task_history_start");
	assert(fresh.sent[2 .. $] == replay[2 .. $]);
}

@("A title generation failure is replayed once after idle history release")
unittest
{
	import cydo.domain.tasks.model : extractEventFromEnvelope;
	import cydo.protocol : ProcessStderrEvent, TranslatedEventHead;

	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	enum message = "failed to generate title: test";
	test.app.historyPipeline.emitTitleGenerationFailure(test.tid, message);

	test.disconnect(test.socket);
	test.expireRelease();
	assert(!test.task.history.isLoaded && !test.task.history.isLoading);

	auto fresh = new TestWebSocket;
	registerTestWebSocket(test.app, fresh);
	scope (exit)
	{
		test.disconnect(fresh);
		drainNextTicks();
	}
	test.request(fresh);
	drainNextTicks();
	assert(test.task.history.isLoaded && test.app.clientHub.isSubscribed(fresh.client, test.tid));
	size_t failures;
	foreach (frame; fresh.sent)
	{
		auto event = extractEventFromEnvelope(frame);
		if (event.length && jsonParse!TranslatedEventHead(event).type == "process/stderr"
			&& jsonParse!ProcessStderrEvent(event).text == message)
			failures++;
	}
	assert(failures == 1);
}

@("A remaining subscriber keeps file history loaded")
unittest
{
	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	auto remaining = new TestWebSocket;
	registerTestWebSocket(test.app, remaining);
	test.request(remaining);
	assert(test.app.clientHub.isSubscribed(remaining.client, test.tid));

	test.disconnect(test.socket);
	assert(test.app.historyLineage.pendingTimer(test.tid) is null);
	assert(test.task.history.isLoaded);

	test.disconnect(remaining);
	test.expireRelease();
	assert(!test.task.history.isLoaded);
}

@("A mapped session keeps file history loaded after the last disconnect")
unittest
{
	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	auto runner = cast(GatedSubmissionRunner) test.app.taskSessionRunner;
	runner.binding = TaskSessionRunner.SessionBinding(test.fixture.session, test.fileAgent, test.fileProfile);
	assert(runner.historyOwner(test.tid) == HistoryOwner.unbound);

	test.disconnect(test.socket);
	test.expireRelease();
	assert(test.task.history.isLoaded);
}

@("A driver read outlives its requester and releases history once it settles")
unittest
{
	import cydo.workflow.history.native_history : DriverHistoryTestAgent;

	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	auto agent = new DriverHistoryTestAgent;
	test.resolution = TaskHistoryResolution.access(HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, scratch.path), test.task.agentSessionId));
	test.task.history.reset(Watermark.driverServed());
	test.read = new Promise!DriverHistory;
	auto generation = test.task.history.generation;
	test.request(test.socket);
	assert(test.task.history.isLoading);

	test.disconnect(test.socket);
	assert(test.app.historyLineage.pendingTimer(test.tid) is null);
	assert(test.task.history.isLoading && test.task.history.generation == generation);

	test.read.fulfill(DriverHistory([TranslatedEvent(`{"type":"turn/stop"}`, null)], 0));
	drainNextTicks();
	assert(test.task.history.isLoaded && test.task.history.generation == generation);
	test.expireRelease();
	assert(!test.task.history.isLoaded && !test.task.history.isLoading && test.task.history.generation != generation);
}

@("Deleting a task with a queued history request leaves no idle release timer")
unittest
{
	import cydo.protocol : ErrorOperation;
	import cydo.workflow.history.native_history : DriverHistoryTestAgent;

	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	test.disconnect(test.socket);
	auto release = test.scheduledRelease();
	const deadline = release.when;

	auto agent = new DriverHistoryTestAgent;
	test.resolution = TaskHistoryResolution.access(HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, scratch.path), test.task.agentSessionId));
	test.task.history.reset(Watermark.driverServed());
	test.read = new Promise!DriverHistory;
	auto requester = new TestWebSocket;
	registerTestWebSocket(test.app, requester);
	scope (exit) test.disconnect(requester);
	test.request(requester);
	assert(test.task.history.isLoading && release.isWaiting());

	test.app.deleteWorkflowTask(test.tid);
	test.app.publishTaskDeletion(test.tid);
	assert(test.tid !in test.app.tasks && !release.isWaiting());
	assert(jsonParse!ErrorMessage(requester.sent[$ - 1]).operation == ErrorOperation.request_history);
	const rearmed = test.app.historyLineage.pendingTimer(test.tid) !is null;

	test.read.fulfill(DriverHistory.init);
	drainNextTicks();
	assert(!rearmed, "Deleting a task rearmed its timer while failing a queued history request");
	assert(test.app.historyLineage.pendingTimer(test.tid) is null);
	assert(!test.timer.prod(deadline));
}

@("Internal fork cleanup cancels the idle history release without publishing deletion")
unittest
{
	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	scope (exit) test.disconnect(test.socket);
	test.loadFile();
	assert(test.app.historyLineage.pendingTimer(test.tid) is null);

	// Native Codex fork failure calls this deletion callback directly.
	test.app.deleteWorkflowTask(test.tid);
	assert(test.tid !in test.app.tasks);
	assert(!test.app.clientHub.isSubscribed(test.socket.client, test.tid));
	assert(test.app.historyLineage.pendingTimer(test.tid) is null);
	assert(!test.timer.prod(MonoTime.currTime + 5.minutes));
}

@("A vanished history file leaves live events in the loaded store")
unittest
{
	import std.file : remove;

	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	enum event = `{"type":"item/started","item_type":"text","item_id":"live-only"}`;
	test.app.historyPipeline.appendAndBroadcastTaskEvent(test.tid, TranslatedEvent(event, null));
	auto length = test.task.history.length;
	remove(test.path);

	test.disconnect(test.socket);
	test.expireRelease();
	assert(test.task.history.isLoaded && test.task.history.length == length);
	assert(jsonParse!TaskEventEnvelope(test.task.history.lastEventContents()).event.json == event);
}

@("Virtual and orphan-agent histories remain loaded after disconnect")
unittest
{
	foreach (virtualTask; [true, false])
	{
		auto scratch = TestDir("idle-history");
		auto test = new IdleHistoryTest(scratch.path);
		if (virtualTask)
		{
			auto owner = test.app.persistence.createTask(test.task.workspace, test.task.projectPath, "claude");
			test.app.tasks[owner] = TaskData(owner, test.task.workspace, test.task.projectPath);
			test.app.tasks[owner].agentName = "claude";
			test.task.parentTid = owner;
			test.task.resource = TaskResource(TaskResourceKind.claude_subagent, "child");
			test.task.installHistory(typeof(test.task.history).init);
			test.resolution = TaskHistoryResolution.unavailableResourceLookup("test resource");
			test.task.history.resetResource(test.resolution);
			LoadedHistory loaded, feeds;
			assert(test.task.history.installResource(test.task.history.generation, loaded,
				null, 0, feeds));
		}
		else
		{
			test.resolution = TaskHistoryResolution.orphanAgent("orphan", test.task.agentSessionId);
			test.task.agentName = "orphan";
			test.task.history.reset(Watermark.unreadable());
		}
		test.request(test.socket);
		assert(test.task.history.isLoaded && test.app.clientHub.isSubscribed(test.socket.client, test.tid));
		auto generation = test.task.history.generation;

		test.disconnect(test.socket);
		test.expireRelease();
		assert(test.task.history.isLoaded && test.task.history.generation == generation);
	}
}

@("An exit reload defers history before its idle release timer fires")
unittest
{
	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	test.socket.sent.length = 0;
	auto generation = test.task.history.generation;

	test.app.historyLineage.resetHistoryWatermarkAfterExit(test.tid);
	assert(!test.app.clientHub.isSubscribed(test.socket.client, test.tid));
	assert(!test.task.history.isLoaded && test.task.history.generation != generation);
	assert(test.socket.sent.length == 1);
	auto message = jsonParse!TaskReloadMessage(test.socket.sent[0]);
	assert(message.type == "task_reload" && message.tid == test.tid);

	test.expireRelease();
	assert(!test.task.history.isLoaded && !test.task.history.isLoading && test.task.history.generation != generation);
	test.disconnect(test.socket);
}


version (unittest) private final class ResumeFixture
{
	alias tid = DriverHistoryPipelineFixture.tid;
	DriverHistoryPipelineFixture driver;
	HistoryEventPipeline pipeline;
	App app;
	TestWebSocket ws;
	@property ClientHub hub() { return app.clientHub; }
	@property TaskData* task() { return tid in app.tasks; }

	this(string root)
	{
		app = new App(root);
		app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: root)];
		app.derivedTextJobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int id) => id in app.tasks,
		));
		driver = new DriverHistoryPipelineFixture;
		app.projectRepos.admitBeforeLoop([driver.task.projectPath]);
		app.tasks[tid] = move(driver.task);
		pipeline = driver.pipeline;
		app.historyPipeline = pipeline;
		pipeline.host_.getTask = (int id) => id in app.tasks;
		ws = connect();
		pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) => event;
		pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
		pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid, turn_working_ts: Nullable!long(42));
		pipeline.host_.sendTo = &hub.sendTo;
		pipeline.host_.clientConnected = &hub.isConnected;
		pipeline.host_.subscribe = &hub.subscribe;
		pipeline.host_.sendToSubscribed = &hub.sendToSubscribed;
		pipeline.host_.sendBufferedHistory = &hub.sendToSubscribedExcept;
		pipeline.host_.isSubscribed = &hub.isSubscribed;
		pipeline.host_.lastHistoryDelivery = &hub.lastHistoryDelivery;
		pipeline.host_.recordHistoryDelivery = &hub.recordHistoryDelivery;
	}

	private TestWebSocket connect()
	{
		auto socket = new TestWebSocket;
		addTestClient(hub, socket);
		return socket;
	}

	void close()
	{
		hub.remove(ws.client);
		ws.disconnectIfConnected("test complete", DisconnectType.requested);
	}

	void requestHistory(int maxEvents = 0)
	{
		app.handleWsMessage(ws.client, toJson(RequestHistory(tid: tid, max_events: maxEvents)));
	}

	TaskHistoryStartMessage open()
	{
		requestHistory();
		driver.reads[0].fulfill(DriverHistory.init);
		drainNextTicks();
		auto header = jsonParse!TaskHistoryStartMessage(ws.sent[1]);
		assert(header.type == "task_history_start" && header.epoch.length == 32);
		ws.sent = null;
		return header;
	}

	void delta(string content, string item = "x")
	{
		// Use the same byte-preserving JSON encoding as translated history.
		auto event = `{"type":"item/delta","delta_type":"text_delta","item_id":`
			~ toJson(item) ~ `,"content":` ~ (content.length ? toJson(content) : `""`) ~ "}";
		pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(event, null, AbsTime(123)));
	}

	TaskHistoryStartMessage openWindow()
	{
		open();
		foreach (event; [
			`{"type":"item/started","item_type":"text","item_id":"prefix","text":"Earlier reply"}`,
			`{"type":"turn/stop"}`,
			`{"type":"item/started","item_type":"text","item_id":"retained","text":"Retained reply"}`,
		])
			pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(event, null, AbsTime(123)));
		disconnectHistory();
		requestHistory(1);
		auto header = jsonParse!TaskHistoryStartMessage(ws.sent[1]);
		assert(header.type == "task_history_start" && header.window_start == 2 && header.history_length == 3);
		assert(header.outline.length == 1);
		assert(header.outline[0].kind == HistoryOutlineKind.agent && header.outline[0].origin == 0);
		assert(header.outline[0].text == "Earlier reply");
		return header;
	}

	void disconnectHistory()
	{
		close();
		ws = connect();
	}

	void resume(ResumePoint point, int maxEvents = 0, int taskId = tid)
	{
		app.handleWsMessage(ws.client, toJson(RequestHistory(tid: taskId,
			max_events: maxEvents, resume: Nullable!ResumePoint(point))));
	}

	TaskHistoryResumeMessage assertBundle(ResumePoint point, int length, size_t frameCount)
	{
		assert(ws.sent.length == frameCount + 4);
		auto header = jsonParse!TaskHistoryResumeMessage(ws.sent[1]);
		assert(header.type == "task_history_resume" && header.tid == tid && header.epoch == point.epoch);
		assert(header.generation == point.generation && header.from_length == point.length
			&& header.history_length == length);
		if (point.window_start == 0)
			assert(header.outline.length == 0);
		auto state = jsonParse!TaskStateMessage(ws.sent[$ - 2]);
		assert(state.type == "task_state" && state.tid == tid && state.turn_working_ts.get == 42);
		assert(jsonParse!TaskHistoryEndMessage(ws.sent[$ - 1]) == TaskHistoryEndMessage("task_history_end", tid));
		auto cut = hub.lastHistoryDelivery(ws.client, tid).get;
		assert(cut.generation == point.generation && cut.length == length);
		assert(hub.isSubscribed(ws.client, tid));
		return header;
	}

	static string assertDelta(string frame, int seq, ulong cursor)
	{
		auto envelope = jsonParse!TaskEventSeqEnvelope(frame);
		assert(envelope.seq == seq && envelope.cursor.get == cursor);
		return jsonParse!ItemDeltaEvent(envelope.event.json).content;
	}
}

@("Explicit unsubscribe stops live delivery to one socket and allows same-socket suffix replay")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope (exit) f.close();
	auto header = f.open();
	auto point = ResumePoint(header.epoch, header.generation, header.history_length);
	auto peer = new TestWebSocket;
	addTestClient(f.hub, peer);
	scope (exit)
	{
		f.hub.remove(peer.client);
		peer.disconnectIfConnected("test complete", DisconnectType.requested);
	}
	f.app.handleWsMessage(peer.client, toJson(RequestHistory(tid: f.tid)));
	peer.sent = null;

	unsubscribeHistory(f.app, f.ws, f.tid);
	assert(!f.hub.isSubscribed(f.ws.client, f.tid));
	assert(f.hub.isSubscribed(peer.client, f.tid));
	f.delta("missed");
	assert(f.ws.sent.length == 0);
	assert(peer.sent.length == 1 && f.assertDelta(peer.sent[0], point.length, 6) == "missed");

	f.resume(point);
	f.assertBundle(point, point.length + 1, 1);
	assert(f.assertDelta(f.ws.sent[2], point.length, 6) == "missed");
}

@("Explicit unsubscribe waits for a preceding queued history bundle")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope (exit) f.close();
	f.requestHistory();
	assert(f.driver.reads.length == 1 && f.ws.sent.length == 0);
	unsubscribeHistory(f.app, f.ws, f.tid);
	assert(f.ws.sent.length == 0);
	f.driver.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();
	assert(f.ws.sent.length == 4);
	assert(jsonParse!TaskHistoryStartMessage(f.ws.sent[1]).type == "task_history_start");
	assert(jsonParse!TaskHistoryEndMessage(f.ws.sent[$ - 1]).type == "task_history_end");
	assert(!f.hub.isSubscribed(f.ws.client, f.tid));
	f.delta("after bundle");
	assert(f.ws.sent.length == 4);
}

@("Explicit unsubscribe is silent for unknown, never subscribed, and inactive tasks")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope (exit) f.close();
	unsubscribeHistory(f.app, f.ws, f.tid + 1);
	unsubscribeHistory(f.app, f.ws, f.tid);
	assert(f.ws.sent.length == 0 && f.driver.reads.length == 0);
	f.open();
	f.hub.unsubscribeAll(f.tid);
	unsubscribeHistory(f.app, f.ws, f.tid);
	assert(!f.hub.isSubscribed(f.ws.client, f.tid) && f.ws.sent.length == 0);
}

@("Explicit unsubscribe is accepted for paused and importable tasks")
unittest
{
	foreach (paused; [true, false])
	{
		auto scratch = TestDir("resume");
		auto f = new ResumeFixture(scratch.path);
		scope (exit) f.close();
		f.open();
		f.task.paused = paused;
		if (!paused)
			f.task.status = TaskStatus.importable;
		unsubscribeHistory(f.app, f.ws, f.tid);
		assert(!f.hub.isSubscribed(f.ws.client, f.tid) && f.ws.sent.length == 0);
	}
}

@("resuming task history restores the pending agent dialog head in task state")
unittest
{
	import cydo.agent.drivers.pi.session : FakePi;
	import cydo.protocol : AgentDialogMessage, AgentDialogPayload;

	auto scratch = TestDir("resume-dialog");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	f.app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int tid) => tid in f.app.tasks,
		sendAgentDialog: (AgentDialogMessage) {},
		persistNeedsAttention: (int, bool) {},
		touchTask: (int) {},
		persistLastActive: (int, long) {},
	));
	f.pipeline.host_.taskState = &f.app.taskState;
	auto pi = new FakePi;
	pi.finishStartup();
	f.app.workflowTools.attachAgentDialogs(f.tid, pi.session);

	auto start = f.open();
	f.disconnectHistory();
	pi.event(`{"type":"extension_ui_request","method":"select","id":"head","title":"Pick","options":["a","b"]}`);
	pi.event(`{"type":"extension_ui_request","method":"confirm","id":"tail","title":"Confirm"}`);
	auto point = ResumePoint(start.epoch, start.generation, start.history_length);
	f.resume(point);

	assert(f.ws.sent.length == 4);
	assert(jsonParse!TaskHistoryResumeMessage(f.ws.sent[1]).type == "task_history_resume");
	auto state = jsonParse!TaskStateMessage(f.ws.sent[2]);
	assert(state.tid == f.tid && state.agent_dialog.get ==
		AgentDialogPayload(dialog_id: "head", title: "Pick", options: ["a", "b"]));
	assert(jsonParse!TaskHistoryEndMessage(f.ws.sent[3]).type == "task_history_end");
}

@("Catalog refresh does not restore dismissed extension dialog attention")
unittest
{
	import cydo.agent.drivers.pi.session : FakePi;
	import cydo.foundation.client : TestClient;
	import cydo.protocol : AgentDialogMessage, TaskAttentionMessage;

	auto scratch = TestDir("dismiss-dialog");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: &app.lookupTask,
		sendAgentDialog: (AgentDialogMessage) {},
		persistNeedsAttention: &app.persistence.setNeedsAttention,
		touchTask: (int) {},
		persistLastActive: (int, long) {},
	));
	auto attention = new TestClient;
	app.clientHub.addAttention(attention);
	auto pi = new FakePi;
	pi.finishStartup();
	app.workflowTools.attachAgentDialogs(tid, pi.session);
	pi.event(`{"type":"extension_ui_request","method":"confirm","id":"prompt","title":"Confirm"}`);
	drainNextTicks();
	assert(attention.sent.length == 1 && jsonParse!TaskAttentionMessage(attention.sent[0]).needsAttention);

	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.dismiss_attention, tid: tid)));
	drainNextTicks();
	assert(attention.sent.length == 2 && !jsonParse!TaskAttentionMessage(attention.sent[1]).needsAttention);
	assert(app.tasks[tid].hasPendingQuestion && !app.tasks[tid].needsAttention);

	app.tasks[tid].title = "Renamed";
	app.taskList.publisher.taskChangedAll();
	drainNextTicks();
	assert(attention.sent.length == 2 && !app.tasks[tid].needsAttention);
	assert(app.tasks[tid].hasPendingQuestion && !app.taskState(tid).agent_dialog.isNull);
}

@("resume refreshes the unloaded outline after a late delta")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	auto start = f.openWindow();
	auto point = ResumePoint(start.epoch, start.generation, start.history_length,
		Nullable!ulong.init, start.window_start);
	f.disconnectHistory();
	f.delta(" with a late addition", "prefix");
	f.resume(point);

	auto resumed = f.assertBundle(point, 4, 1);
	assert(resumed.outline.length == 1);
	assert(resumed.outline[0].origin == start.outline[0].origin);
	assert(resumed.outline[0].text == "Earlier reply with a late addition");

	f.disconnectHistory();
	f.requestHistory(2);
	auto replayed = jsonParse!TaskHistoryStartMessage(f.ws.sent[1]);
	assert(replayed.type == "task_history_start" && replayed.generation == start.generation);
	assert(replayed.window_start == start.window_start);
	assert(replayed.outline == resumed.outline);
}

@("resume includes the unloaded outline when history is unchanged")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	auto start = f.openWindow();
	auto point = ResumePoint(start.epoch, start.generation, start.history_length,
		Nullable!ulong.init, start.window_start);
	f.disconnectHistory();
	f.resume(point);

	auto resumed = f.assertBundle(point, start.history_length, 0);
	assert(resumed.outline == start.outline);
}

@("resume rejects window starts outside the checkpoint")
unittest
{
	import std.exception : assertThrown;

	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	auto start = f.open();
	f.disconnectHistory();
	foreach (windowStart; [-1, 1])
	{
		assertThrown(f.resume(ResumePoint(start.epoch, start.generation, 0, Nullable!ulong.init, windowStart)));
		assert(f.ws.sent.length == 0);
		assert(!f.hub.isSubscribed(f.ws.client, f.tid));
		f.ws.sent = null;
	}
}

@("resume an exact checkpoint and subscribe at its cut")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	auto header = f.open();
	f.delta("");
	assert(f.assertDelta(f.ws.sent[0], 0, 0) == "");
	f.delta("");
	assert(f.ws.sent.length == 1);
	f.disconnectHistory();
	auto point = ResumePoint(header.epoch, header.generation, 1, Nullable!ulong(0));
	f.resume(point);
	f.assertBundle(point, 1, 0);

	f.delta("post-cut", "next-item");
	assert(f.ws.sent.length == 5);
	assert(f.assertDelta(f.ws.sent[4], 1, 8) == "post-cut");
}

@("publishing a task reload invalidates resume points without resetting history")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	auto header = f.open();
	f.delta("kept");
	f.disconnectHistory();
	auto point = ResumePoint(header.epoch, header.generation, 1, Nullable!ulong(4));
	assert(f.task.history.isIssued(0, point.cursor.get));
	f.app.emitTaskReload(f.tid, TaskReloadReason.undo);
	assert(!f.task.history.isIssued(0, point.cursor.get));
	f.ws.sent = null;
	f.resume(point);
	auto start = jsonParse!TaskHistoryStartMessage(f.ws.sent[1]);
	assert(start.type == "task_history_start" && start.generation != point.generation);
	assert(f.assertDelta(f.ws.sent[2], 0, 4) == "kept");
	assert(jsonParse!TaskHistoryEndMessage(f.ws.sent[$-1]).type == "task_history_end");
	assert(f.hub.isSubscribed(f.ws.client, f.tid));
	assert(f.hub.lastHistoryDelivery(f.ws.client, f.tid).get.generation == start.generation);
	f.ws.sent = null;
	f.delta("live", "next-item");
	assert(f.assertDelta(f.ws.sent[0], 1, 4) == "live");
	f.disconnectHistory();
	auto current = ResumePoint(start.epoch, start.generation, 1, Nullable!ulong(4));
	f.resume(current);
	f.assertBundle(current, 2, 1);
}

@("resume a growing delta byte for byte")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	auto header = f.open();
	enum prefix = "é\"\n\xF0\x9F";
	enum suffix = "\x98\x80\\\t\xFF";
	f.delta(prefix);
	auto prefixOnWire = f.assertDelta(f.ws.sent[0], 0, prefix.length);
	assert(prefixOnWire == prefix);
	f.delta("");
	f.delta(suffix);
	assert(f.ws.sent.length == 2);
	assert(f.assertDelta(f.ws.sent[1], 0, prefix.length + suffix.length) == suffix);
	f.disconnectHistory();
	auto point = ResumePoint(header.epoch, header.generation, 1, Nullable!ulong(prefix.length));
	f.resume(point);
	f.assertBundle(point, 1, 1);
	auto tail = f.assertDelta(f.ws.sent[2], 0, prefix.length + suffix.length);
	assert(tail == suffix);

	f.disconnectHistory();
	f.requestHistory();
	assert(f.assertDelta(f.ws.sent[2], 0, prefix.length + suffix.length) == prefixOnWire ~ tail);
}

@("resume joins a UTF-8 sequence split across missed chunks like full replay")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	auto header = f.open();
	enum prefix = "prefix";
	f.delta(prefix);
	auto prefixOnWire = f.assertDelta(f.ws.sent[0], 0, prefix.length);
	f.disconnectHistory();

	f.delta("\xF0\x9F");
	f.delta("\x98\x80");
	enum joined = "\U0001F600";
	enum cursor = prefix.length + joined.length;
	auto point = ResumePoint(header.epoch, header.generation, 1, Nullable!ulong(prefix.length));
	f.resume(point);
	f.assertBundle(point, 1, 1);
	auto tail = f.assertDelta(f.ws.sent[2], 0, cursor);
	assert(tail == joined);

	f.disconnectHistory();
	f.requestHistory();
	assert(f.assertDelta(f.ws.sent[2], 0, cursor) == prefixOnWire ~ tail);
}

@("resume the partial row before ordered suffix rows")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	auto header = f.open();
	f.delta("one");
	f.disconnectHistory();
	f.delta("+two");
	f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(
		`{"type":"process/stderr","text":"between deltas"}`, null));
	f.delta("next", "y");
	auto point = ResumePoint(header.epoch, header.generation, 1, Nullable!ulong(3));
	f.resume(point, 2);
	f.assertBundle(point, 3, 3);
	assert(f.assertDelta(f.ws.sent[2], 0, 7) == "+two");
	auto middle = jsonParse!TaskEventSeqEnvelope(f.ws.sent[3]);
	assert(middle.seq == 1 && middle.cursor.isNull);
	assert(jsonParse!HistoryBoundaryEvent(middle.event.json).type == "process/stderr");
	assert(f.assertDelta(f.ws.sent[4], 2, 4) == "next");
}

@("invalid resume checkpoints fall back to a normal history bundle")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	auto header = f.open();
	f.delta("abc");
	f.delta("def");
	f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(
		`{"type":"process/stderr","text":"last row"}`, null));
	auto valid = ResumePoint(header.epoch, header.generation, 1, Nullable!ulong(3));
	void fallback(string name, ResumePoint point, int maxEvents = 0, bool subscribed = false)
	{
		if (!subscribed)
			f.disconnectHistory();
		f.ws.sent = null;
		f.resume(point, maxEvents);
		assert(jsonParse!TaskHistoryStartMessage(f.ws.sent[1]).type == "task_history_start", name);
		assert(jsonParse!TaskHistoryEndMessage(f.ws.sent[$-1]).type == "task_history_end", name);
	}

	fallback("already subscribed", valid, 0, true);
	fallback("epoch", ResumePoint("other epoch", valid.generation, 1, valid.cursor));
	fallback("generation", ResumePoint(valid.epoch, valid.generation + 1, 1, valid.cursor));
	fallback("length", ResumePoint(valid.epoch, valid.generation, 3));
	fallback("missing cursor", ResumePoint(valid.epoch, valid.generation, 1));
	fallback("unissued position", ResumePoint(valid.epoch, valid.generation, 1, Nullable!ulong(2)));
	fallback("past end of delta", ResumePoint(valid.epoch, valid.generation, 1, Nullable!ulong(7)));
	fallback("cursor on non-delta", ResumePoint(valid.epoch, valid.generation, 2, valid.cursor));
	fallback("budget", ResumePoint(valid.epoch, valid.generation, 0), 1);

	f.disconnectHistory();
	f.resume(valid, 0, f.tid + 1);
	assert(f.ws.sent.length == 1);
	auto error = jsonParse!ErrorMessage(f.ws.sent[0]);
	assert(error.type == "error" && error.tid == f.tid + 1 && error.operation == "request_history");
	assert(error.message == "Task history is unavailable");
}

@("resume accepts a cursor issued only by buffered delivery")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	auto observer = new TestWebSocket;
	scope(exit) observer.disconnect("test complete", DisconnectType.requested);
	addTestClient(f.hub, observer);
	const generation = f.task.history.generation;
	f.hub.subscribe(observer.client, f.tid, Nullable!HistoryOperations.init, generation);

	f.pipeline.whenHistoryLoaded(f.tid, () {});
	f.delta("abc");
	assert(observer.sent.length == 0);
	f.driver.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();
	assert(observer.sent.length == 1);
	assert(f.assertDelta(observer.sent[0], 0, 3) == "abc");

	f.hub.remove(observer.client);
	f.delta("de");
	assert(!f.task.history.isIssued(0, 5));
	auto point = ResumePoint(serverEpoch(), generation, 1, Nullable!ulong(3));
	f.resume(point);
	f.assertBundle(point, 1, 1);
	assert(f.assertDelta(f.ws.sent[2], 0, 5) == "de");

	f.disconnectHistory();
	point.cursor = 5;
	f.resume(point);
	f.assertBundle(point, 1, 0);
}

@("resume accepts a cursor issued by replay of persisted history")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope(exit) f.close();
	f.requestHistory();
	f.driver.reads[0].fulfill(DriverHistory([TranslatedEvent(
		toJson(ItemDeltaEvent(item_id: "x", delta_type: "text_delta", content: "stored")), null)], 1));
	drainNextTicks();
	auto header = jsonParse!TaskHistoryStartMessage(f.ws.sent[1]);
	assert(f.assertDelta(f.ws.sent[2], 0, 6) == "stored");

	f.disconnectHistory();
	auto point = ResumePoint(header.epoch, header.generation, 1, Nullable!ulong(6));
	f.resume(point);
	f.assertBundle(point, 1, 0);
}

@("a queued resume sends a buffered delta once and issues its cursor")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope (exit) f.close();
	auto point = ResumePoint(serverEpoch(), f.task.history.generation, 1);
	f.resume(point);
	f.delta("buffered");

	assert(f.ws.sent.length == 0);
	f.driver.reads[0].fulfill(DriverHistory([TranslatedEvent(
		`{"type":"process/stderr","text":"checkpoint prefix"}`, null)], 0));
	drainNextTicks();
	f.assertBundle(point, 2, 1);
	assert(f.assertDelta(f.ws.sent[2], 1, 8) == "buffered");
	f.delta("after", "next-item");
	assert(f.ws.sent.length == 6);
	assert(f.assertDelta(f.ws.sent[5], 2, 5) == "after");

	f.disconnectHistory();
	point.length = 2;
	point.cursor = 8;
	f.resume(point);
	f.assertBundle(point, 3, 1);
	assert(f.assertDelta(f.ws.sent[2], 2, 5) == "after");
}

@("resume falls back for a cursor from a live delta with no subscribers")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope (exit) f.close();
	auto header = f.open();
	f.disconnectHistory();
	f.delta("abcde");
	f.delta(" plus more");
	assert(!f.task.history.isIssued(0, 5));
	f.resume(ResumePoint(header.epoch, header.generation, 1, Nullable!ulong(5)));
	assert(jsonParse!TaskHistoryStartMessage(f.ws.sent[1]).type == "task_history_start");
}

@("resume falls back for a buffered cursor after its requester disconnects")
unittest
{
	auto scratch = TestDir("resume");
	auto f = new ResumeFixture(scratch.path);
	scope (exit) f.close();
	f.requestHistory();
	f.delta("abcde");
	f.disconnectHistory();
	f.driver.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();
	assert(!f.task.history.isIssued(0, 5));
	f.delta(" plus more");
	f.resume(ResumePoint(serverEpoch(), f.task.history.generation, 1, Nullable!ulong(5)));
	assert(jsonParse!TaskHistoryStartMessage(f.ws.sent[1]).type == "task_history_start");
}

@("an unavailable driver watermark reloads with a diagnostic through request_history")
unittest
{
	foreach (resume; [false, true])
	{
		auto scratch = TestDir("unavailable-driver");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = tid in app.tasks;
		task.history.reset(Watermark.driverServed());
		auto generation = task.history.deliveryGeneration;
		fixture.resolveHistoryWith((int) => TaskHistoryResolution.unavailable(UnavailableHistory(
			UnavailableHistoryKind.context, "test", "session", "workspace removed")));
		fixture.socket.sent = null;
		auto request = RequestHistory(tid: tid);
		if (resume)
			request.resume = Nullable!ResumePoint(ResumePoint(serverEpoch(), generation, 0));
		app.handleWsMessage(fixture.socket.client, toJson(request));

		auto frames = fixture.socket.sent;
		assert(frames.length == 6, toJson(frames));
		auto reload = jsonParse!TaskReloadMessage(frames[0]);
		assert(reload.tid == tid && reload.reason == TaskReloadReason.history_unavailable);
		auto start = jsonParse!TaskHistoryStartMessage(frames[2]);
		assert(start.type == "task_history_start" && start.history_length == 1);
		assert(start.generation == task.history.deliveryGeneration && start.generation != generation);
		auto event = jsonParse!TaskEventSeqEnvelope(frames[3]);
		auto diagnostic = jsonParse!TaskDiagnosticEvent(event.event.json);
		assert(diagnostic.subject == "Failed to load session history"
			&& diagnostic.body.canFind("workspace removed"));
		assert(jsonParse!TaskHistoryEndMessage(frames[5]).type == "task_history_end");
	}
}

@("Claude manual compaction publishes a live summary patch with both raw sources in either delivery order")
unittest
{
	import std.string : splitLines;
	import std.algorithm : map;
	import std.array : array;
	import cydo.agent.drivers.claude : ClaudeCodeSession, killAndAwaitExit;
	import cydo.agent.drivers.claude_transcript_fixtures : manualCompactionLive;
	import cydo.protocol : EventPatchEvent, RawHistorySource, translatedEventHead;
	import cydo.web.transport : RawSourceLookupResult, RawSourceLookupStatus;

	@JSONPartial static struct Mirror { JSONFragment[] entries; }
	auto lines = manualCompactionLive.splitLines;
	auto rows = jsonParse!Mirror(lines[4]).entries.map!(entry => entry.json.idup).array;
	TranslatedEvent[] liveEvents;
	{
		auto session = new ClaudeCodeSession("true");
		scope(exit) killAndAwaitExit(session);
		session.onOutput = (TranslatedEvent event) { liveEvents ~= event; };
		foreach (line; lines[0 .. 4])
			session.translateLiveLine(line);
	}
	foreach (mirrorFirst; [false, true])
	{
		auto project = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", project.path);
		scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto tid = fixture.tid;
		auto td = &fixture.app.tasks[tid];
		td.agentName = "claude";
		(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
			fixture.app.runtimeState.registeredAgent("claude");
		auto mirror = fixture.attachClaudeMirror(tid);
		scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
		fixture.app.clientHub.subscribe(fixture.socket.client, tid, Nullable!HistoryOperations.init,
			td.history.deliveryGeneration);

		if (mirrorFirst)
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows);
		// broadcastTask uses the app's planHistoryBroadcast callback.
		foreach (event; liveEvents)
			fixture.app.historyPipeline.broadcastTask(tid, event);
		if (!mirrorFirst)
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows);

		enum summaryUuid = "2d379d0b-edb4-4901-9573-25d855dc43ef";
		Nullable!size_t summarySeq;
		int patches;
		foreach (payload; fixture.submissionMessages)
		{
			auto probe = jsonParse!TestPublicationProbe(payload);
			if (!probe.event.json.length || probe.type.length)
				continue;
			auto frame = jsonParse!TaskEventSeqEnvelope(payload);
			auto head = translatedEventHead(frame.event.json);
			if (head.type == "item/started" && head.item_type == "user_message")
			{
				auto user = jsonParse!ItemStartedEvent(frame.event.json);
				if (user.uuid == summaryUuid)
				{
					assert(summarySeq.isNull && user.is_synthetic && !user.isCompactSummary);
					summarySeq = frame.seq;
				}
			}
			else if (head.type == "cydo/event_patch")
			{
				auto patch = jsonParse!EventPatchEvent(frame.event.json);
				if (patch.isCompactSummary)
				{
					assert(!summarySeq.isNull && jsonParse!size_t(frame.base.json) == summarySeq.get);
					assert(frame.seq > summarySeq.get);
					++patches;
				}
			}
		}
		assert(patches == 1);
		foreach (i; 0 .. td.history.length)
		{
			auto event = parseRawTaskEnvelope(cast(string) td.history[i].toGC()).event;
			if (translatedEventHead(event).type == "cydo/task_diagnostic")
				assert(jsonParse!TaskDiagnosticEvent(event).subject != "Failed to load session history");
		}
		auto seq = summarySeq.get;
		auto stored = jsonParse!ItemStartedEvent(parseRawTaskEnvelope(cast(string) td.history[seq].toGC()).event);
		assert(stored.uuid == summaryUuid && stored.isCompactSummary && stored.is_synthetic);
		bool lookedUp;
		fixture.app.lookupRawSource(tid, seq, (RawSourceLookupResult result) {
			assert(result.status == RawSourceLookupStatus.ok);
			auto raw = jsonParse!RawHistorySource(result.raw);
			assert(raw.cydo_primary.json == lines[1] && raw.cydo_attached.length == 1
				&& raw.cydo_attached[0].json == rows[1]);
			lookedUp = true;
		});
		assert(lookedUp);
	}
}

version (linux)
@("request_history snapshots STATUS.md and keeps it live until disconnect")
unittest
{
	import std.algorithm : filter;
	import std.array : array;
	import std.file : mkdirRecurse, write;
	import cydo.domain.tasks.model : statusFilePathForTaskDir;
	import cydo.protocol : TaskStatusFileMessage;
	import cydo.server.task_status_files_test : afterStatusFileEvents;

	auto scratch = TestDir("status-file-history");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	scope (exit) fixture.socket.disconnectIfConnected();
	fixture.configureInitialSubmission(scratch.path);
	app.clientHub.unsubscribeAll(tid);
	app.installSubscriptionHooks();

	auto taskDir = app.taskPathResolver.taskDir(tid in app.tasks);
	mkdirRecurse(taskDir);
	auto path = statusFilePathForTaskDir(taskDir);
	write(path, "# Snapshot");

	fixture.socket.sent = null;
	app.handleWsMessage(fixture.socket.client, toJson(RequestHistory(tid: tid)));
	drainNextTicks();
	auto snapshots = fixture.socket.sent
		.filter!(frame => jsonParse!TestPublicationProbe(frame).type == "task_state").array;
	assert(snapshots.length == 1);
	auto snapshot = jsonParse!TaskStateMessage(snapshots[0]);
	assert(snapshot.tid == tid);
	assert(snapshot.status_file.get.path == path);
	assert(snapshot.status_file.get.text.get == "# Snapshot");
	assert(app.taskStatusFiles.watchCount() == 1);

	fixture.socket.sent = null;
	write(path, "# Updated");
	bool completed;
	afterStatusFileEvents(app.taskStatusFiles, {
		assert(fixture.socket.sent.length == 1);
		auto update = jsonParse!TaskStatusFileMessage(fixture.socket.sent[0]);
		assert(update.type == "task_status_file" && update.tid == tid);
		assert(update.status_file.get.text.get == "# Updated");

		app.historyLineage.close();
		app.clientHub.disconnectAll();
		assert(app.taskStatusFiles.watchCount() == 0 && !app.taskStatusFiles.hasWatcher());
		completed = true;
	});
	socketManager.loop();
	assert(completed);
}
