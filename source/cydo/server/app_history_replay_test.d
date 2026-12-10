module cydo.server.app_history_replay_test;

version (unittest):

version (unittest) import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner, withTestAdmissionDefaults;
import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
version (unittest) import cydo.foundation.testing : ScopedEnv, initTestRepo, repositoryTestPath, testGitEnvironment, checkedTestGit, TestDir;
import core.lifetime : move;
import core.time : MonoTime, seconds;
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
import ae.net.http.websocket : WebSocketAdapter;
import ae.net.ssl.openssl;
import ae.sys.data : Data;
import ae.sys.dataset : DataVec;
import ae.sys.pidfile : createPidFile;
import ae.sys.timing : setInterval, TimerTask;
import ae.utils.json : JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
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
	buildServerStatus, buildTaskEntry, buildTasksListPackets, buildTaskTypesList,
	buildTaskTypesListForProject, buildWorkspacesList, TaskSettingsDefaultsScope;
import cydo.workflow.tools.live_calls : LiveToolCalls, LiveToolCallsHost;
import cydo.workflow.history.pipeline : HistoryBroadcastPlan, HistoryEventPipeline,
	HistoryEventPipelineHost, LocalUserProvenance;
import cydo.workflow.history.native_history : ConfiguredNativeHistoryContext, PreparedNativeHistoryEnv, ResolvedNativeHistoryContext, resolveNativeHistoryContext, unavailableHistoryBody;
import cydo.agent.contract : HistoryAccess, LiveHistoryWatchResolution, LiveHistoryWatchResolutionKind, LiveHistoryWatchTarget, TaskHistoryResolution, TaskHistoryResolutionKind, UnavailableHistory, UnavailableHistoryKind;
import cydo.workflow.history.abbrev : MessageTextFields, messageText;
import cydo.domain.tasks.history_operations : CompactOperation, CompactionMechanism, HistoryOperations, NativeSessionState;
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
import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.domain.tasks.yield_gate : NaggedYieldGates, YieldGate;
import cydo.workflow.sessions.yield_gates : YieldGateFinding, failureNote, evaluateWorktreeBranchGate;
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
	TaskAgent, TaskAgentName, TaskAgentState, TaskAgentUnavailable, resolveTaskAgentName, agentMembers, effectiveDefaultAgentName, TaskAgentCheck, isPoolName, isConfiguredAgentName, isSelectableAgentName, viewAgentName, PrivilegedTaskOverrideRefusal, privilegedTaskOverrideError, taskOverrideLabel,
	renderEntryDefaultAgent, resolveAllowPrivilegedTaskOverrides, resolveConfiguredAgent, resolveTaskAgentPolicy, resolvePermissionSettings, tryCreateConfiguredAgent;
import cydo.agent.contract : HistoryTarget, Agent;
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	BrowserSubmissionDuplicateEvent, BrowserSubmissionRejectedEvent, BrowserSubmissionRejectionKind, ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskCapabilities, TaskDiagnosticEvent, TaskResourceKind,
	TaskDiagnosticSeverity, TaskEventEnvelope, TaskEventSeqEnvelope, historyFrame,
	TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage, TaskSettingsDefaults, TaskSettingsMessage, TranslatedEvent, UnconfirmedUserEventEnvelope, UserMessageConsumedEvent, UserMessageMergedEvent,
	extractContentText, translatedEventAs;
import cydo.agent.process : ExecFailure, SandboxInitLaunch;
import cydo.agent.session : ResourceSessionCallbacks, AbortedToolCallCorrection, AgentSession, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
	MessageSource, ModelChange, SessionSubmissionCancelled, SubmissionHistoryCancelled, SubmissionOutcome, TaskWakeFailed, betweenTurnsRejection;
import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, normalizeClaudeEffort;
import cydo.agent.drivers.codex : CodexSession;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, ModelSpec, PathMode, SandboxConfig, WorkspaceConfig, driverSupportsEffort, memoryLimitingInUse;
import cydo.runtime.config.paths : configPath;
import cydo.domain.storage.persistence : Durability, LoadedHistory, Persistence, draftHash, logDraftWrite, openDatabase;
import cydo.server.config_resolution : loadRuntimeConfig;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
import cydo.runtime.image.converter : HeicConverter, createHeicConverter;
import cydo.runtime.launch.sandbox_resolver : globalUsesBwrap, renderResolvedEnv, resolveIsolationFlags;
version (unittest) import cydo.workflow.tools.backend : RecordingEnricher, awaitTestMailboxEvent, makeTestWorkflowToolsBackend;
import cydo.server.draft_images : DraftImageService, draftImageSubmissionBlock;
import cydo.server.environment : consumeServerEnvironment;
import cydo.runtime.launch.sandbox : cleanup, resolveExecutablePath, sharedTmpBaseDir, selectRuntimeDirBase;
import cydo.runtime.launch.types : RuntimeDirBase, AgentScopeHost, NativeHistoryProfile, NativeHistoryRule, ResolvedSandbox, TaskIsolationOverrides;
import cydo.domain.task_types.definition : DjinjaTemplate, parsePromptTemplateText, TaskOverrideCarry, TaskOverrideDrop, TaskTemplateSource, TaskTypeDef, UserEntryPointDef, OutputType, WorktreeMode, byName, loadTaskTypes,
	loadTaskTypeSystemPrompt, formatCompactSingletonToolSummary, singletonsOfferedTo, promptTemplateSource, resolvePromptSource, renderPromptSource, substituteVars,
	isInteractive, taskTypeChangeDestinationRefusal, taskTypeChangeDestinations, taskTypeChangeInteractiveSet, loadProjectMemory, readProjectMemory,
	resolveAgent, resolveModelClass, resolveSystemPromptSource;
import cydo.foundation.text.template_functions : PromptConfigException;
import cydo.foundation.system.framing : isSystemFramed, prependTaskFraming, validateTemplateSource;
import cydo.foundation.system.known_messages : KnownSystemMessageKind,
	sessionStartSubject, systemMessagePrefix, wrapKnownSystemMessage,
	tryKnownSystemMessageMatch, KnownSystemMessageMatch;
import cydo.foundation.platform.path : bestEffortProjectPathIdentity, canonicalProjectPath;
import cydo.agent.queue_operation : isQueueOperationType;
import cydo.agent.session : NativeRunOutcome, NativeRunView;
import cydo.agent.contract : ResourceDiscovery, TaskResource, ResourceRunState, RawHistorySource;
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
	import std.file : exists, mkdirRecurse, remove, rmdirRecurse, tempDir, write;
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
	import cydo.agent.contract : DriverHistory, DriverHistoryLaunch, DriverServedHistoryAgent;
version (unittest)
	import cydo.server.draft_images : testHeicBytes, testJpegBytes;
version (unittest) private import cydo.foundation.testing : drainNextTicks;
version (unittest) import cydo.runtime.config : PoolStrategy;
version (unittest) import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

import cydo.server.app;
import cydo.server.app_test_support;

// Regression: a rejected initial Codex turn/start can settle before a later
// process-exit callback observes the same task.
@("Kill after process reap leaves exit classification and the Kill control unchanged")
unittest
{
	testSubmissionThroughExit("kill during reap drain");
	testSubmissionThroughExit("kill during failed startup drain");
}

unittest
{
	foreach (scenario; ["queued sends during startup failure", "initial wake superseded", "atomic create then end", "first message then end", "send then delete", "stale tab", "same nonce after exit", "carried submission ends",
		"terminal mailbox wake", "yield retry wake", "unrelated history reset",
		"manual resume first", "manual resume loses workspace", "manual resume second", "manual resume after drain",
		"pre-exit wake after reset", "same tick", "two stale sends", "kill after send",
		"kill before send", "send before end", "healthy send", "live subtask steering", "undo before exit",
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

@("refusing the initial message closes the idle failed session")
unittest { testSubmissionThroughExit("initial rejection"); }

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

@("a refused End gate closes despite an accepted browser follow-up")
unittest { testSubmissionThroughExit("held End gate refusal with follow-up"); }

@("transport loss cancels a queued End gate and preserves the browser wake")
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

@("End now cancels a browser submission waiting for its wake grant")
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

@("Already-ending duplicate must preserve the queued successor")
unittest
{
	testSubmissionThroughExit("held End with successor control");
	testSubmissionThroughExit("held End with successor duplicate");
}

@("held End already ending")
unittest { testSubmissionThroughExit("held End already ending"); }

@("a user message extends a held End through its result")
unittest { testSubmissionThroughExit("held End extended by browser message"); }

@("held End with pending continuation")
unittest { testSubmissionThroughExit("held End with pending continuation"); }

@("held End overtaken by exit")
unittest { testSubmissionThroughExit("held End overtaken by exit"); }

@("A completed browser turn starts a fresh held-End disk scan")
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

@("A pending End scan survives a rejected browser claim")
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
		fixture.app.agentsByName["claude"];

	foreach (index, nonce; ["queue-one-nonce", "queue-two-nonce",
		"queue-three-nonce"])
	{
		fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
			[ContentBlock("text", "accepted queue message " ~ nonce)], null, null,
			nonce).ignoreResult();
		fixture.session.accept(index, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
	}
	assert(td.nativeSubmissionCount == 3 && td.pendingSubmissions == [
		PendingSubmission("accepted queue message queue-one-nonce",
			fixture.session.nativeSubmissionUuids[0]),
		PendingSubmission("accepted queue message queue-two-nonce",
			fixture.session.nativeSubmissionUuids[1]),
		PendingSubmission("accepted queue message queue-three-nonce",
			fixture.session.nativeSubmissionUuids[2]),
	]);

	auto pendingSubmissions = td.pendingSubmissions.dup;
	auto nativeSubmissionCount = td.nativeSubmissionCount;
	auto historyGeneration = td.history.generation;
	string[] historyPrefix;
	foreach (index; 0 .. td.history.length)
		historyPrefix ~= cast(string) td.history.opIndex(index).toGC().as!string;

	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"rejected newer message", "00000000-0000-4000-8000-000000000011"));
	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"unrelated pending message", "00000000-0000-4000-8000-000000000012"));
	drainNextTicks();
	assert(fixture.session.sendCalls == 5);
	assert(("00000000-0000-4000-8000-000000000011" in td.inFlightUiNonceLineage) !is null
		&& ("00000000-0000-4000-8000-000000000012" in td.inFlightUiNonceLineage) !is null);

	fixture.session.reject(3, "newer submission rejected");
	drainNextTicks();
	assert(td.pendingSubmissions == pendingSubmissions);
	assert(td.nativeSubmissionCount == nativeSubmissionCount + 1);
	assert(td.history.generation == historyGeneration
		&& td.history.length == historyPrefix.length + 1);
	foreach (index; 0 .. historyPrefix.length)
		assert(cast(string) td.history.opIndex(index).toGC().as!string == historyPrefix[index]);
	auto storedEvent = jsonParse!TestPublicationProbe(td.history.lastEventContents()).event;
	auto diagnostic = jsonParse!TestDiagnosticProbe(storedEvent.json);
	assert(diagnostic.type == "cydo/task_diagnostic"
		&& diagnostic.subject == "Failed to submit message"
		&& diagnostic.body == "newer submission rejected");
	assert(("00000000-0000-4000-8000-000000000011" in td.inFlightUiNonceLineage) is null);
	assert(("00000000-0000-4000-8000-000000000011" in td.recentNonces) is null);
	assert(("00000000-0000-4000-8000-000000000012" in td.inFlightUiNonceLineage) !is null);

	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"rejected newer message", "00000000-0000-4000-8000-000000000011"));
	drainNextTicks();
	assert(fixture.session.sendCalls == 6 && fixture.session.gates.length == 6);
	assert(("00000000-0000-4000-8000-000000000011" in td.inFlightUiNonceLineage) !is null);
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
		fixture.app.agentsByName["claude"];
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "first local prompt")], null, null,
		"first-local-nonce").ignoreResult();
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "[SYSTEM: internal reminder]")]).ignoreResult();
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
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
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "first app-server prompt")], null, null,
		"first-app-server-nonce").ignoreResult();
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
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
		null, nonce, null, nonce, true, fixture.socket);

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
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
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
		fixture.app.agentsByName["claude"];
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

@("Claude admission rejection freezes the current mirror batch")
unittest
{
	import cydo.domain.tasks.model : parseTaskEnvelope;
	import std.algorithm : startsWith;
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto td = &app.tasks[tid];
	td.agentName = "claude";
	auto mirrorScratch = fixture.attachClaudeMirror(tid);
	scope(exit) app.jsonlTracker.stopJsonlWatch(tid);
	enum canonical = "00000000-0000-4000-8000-000000000001";
	td.reserveNativeSubmission(canonical, true, td.history.generation);
	enum later = "00000000-0000-4000-8000-000000000002";
	td.reserveNativeSubmission(later, true, td.history.generation);

	string[] resolved;
	app.jsonlTracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, bool, ulong) {
		resolved ~= boundary.anchor;
	};
	app.jsonlTracker.noteLiveBoundaryCandidate(tid, 0, `{"type":"item/started","item_type":"user_message","uuid":"` ~ later ~ `"}`);
	app.jsonlTracker.noteLiveBoundaryCandidate(tid, 1, `{"type":"turn/stop","uuid":"M","api_block_count":1}`);
	auto start = fixture.socket.sent.length;
	app.jsonlTracker.ingestMirrorRows(tid, [
		`{"type":"user","uuid":"` ~ canonical ~ `","mergedSendUuids":["` ~ canonical ~ `"],"message":{"content":"invalid merge"}}`,
		`{"type":"user","uuid":"` ~ later ~ `","message":{"content":"next prompt"}}`,
		`{"type":"assistant","uuid":"reply","parentUuid":"` ~ later ~ `","apiBlockIndex":0,"message":{"id":"M","content":[{"type":"text","text":"reply"}]}}`,
		`{"type":"attachment","uuid":"context","parentUuid":"` ~ later ~ `","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`,
	]);

	@JSONPartial static struct Diagnostic { string type, subject, body; }
	Diagnostic[] diagnostics;
	foreach (payload; fixture.socket.sent[start .. $])
	{
		auto view = parseTaskEnvelope!Diagnostic(payload);
		if (!view.isUnconfirmed && view.event.type == "cydo/task_diagnostic")
			diagnostics ~= view.event;
	}
	assert(td.nativeSubmission(canonical).tailState == SubmissionTailState.pending);
	assert(td.nativeSubmission(later).tailState == SubmissionTailState.pending);
	assert(collectClaudeContext(fixture).length == 0);
	assert(resolved.length == 0 && diagnostics.length == 1
		&& diagnostics[0].subject == "Failed to load session history"
		&& diagnostics[0].body.startsWith("Live mirror row " ~ canonical ~ ": "),
		toJson(resolved) ~ " " ~ toJson(diagnostics));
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
	auto agent = fixture.app.agentsByName["claude"];
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, projectScratch.path), "attachment-session", path)));
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	fixture.app.clientHub.subscribe(fixture.socket, tid);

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
	string[] indexed;
	foreach (payload; fixture.submissionMessages)
		if (!jsonParse!TestPublicationProbe(payload).type.length)
			indexed ~= payload;
	assert(td.history.length == 3 && indexed.length == 3);
	foreach (i, uuid; ["prompt", "first", "second"])
	{
		auto wire = parseRawTaskEnvelope(indexed[i]);
		auto stored = parseRawTaskEnvelope(cast(string) td.history[i].toGC());
		auto record = jsonParse!Record(wire.event);
		assert(record.uuid == uuid && jsonParse!Record(stored.event) == record);
		if (i > 0)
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
		fixture.app.agentsByName["claude"];
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum prompt = `{"type":"user","uuid":"prompt","message":{"role":"user","content":"Run the hook"}}`;
	enum mirrored = `{"type":"attachment","uuid":"hook","parentUuid":"prompt","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_additional_context","content":"hook output"}}`;
	enum unmirrored = `{"type":"attachment","uuid":"exit-hook","parentUuid":"hook","timestamp":"2026-11-25T15:44:37.686Z","attachment":{"type":"hook_success","stdout":"exit output"}}`;
	auto agent = fixture.app.agentsByName["claude"];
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
		assert(td.history.length == 2);

		auto generation = td.history.generation;
		fixture.app.emitTaskReload(tid, TaskReloadReason.continuation);
		assert(td.history.generation == generation);
		write(path, prompt ~ "\n" ~ mirrored ~ "\n" ~ unmirrored ~ "\n");
		fixture.app.jsonlTracker.finalReconcileJsonlIfPresent(tid);
		fixture.app.jsonlTracker.finalReconcileJsonlIfPresent(tid);
		assert(td.history.length == 3);

		auto live = collectClaudeContext(fixture);
		fixture.app.jsonlTracker.invalidateLineage(tid);
		td.history.reset(watermarkFromPath(path));
		assert(live.length == 2 && live == collectClaudeContext(fixture));

	}
}

@("Claude native undo waits for a separate marker after an in-flight queue removal")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.separateFrames); }

@("Claude native undo admits a post-marker merge from the same frame once")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.sameFrame); }

@("Claude native undo releases a queue reservation made before dispatch")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.reservedBeforeUndo); }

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
		fixture.app.agentsByName["claude"];
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	scope(exit) remove(path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	auto agent = fixture.app.agentsByName["claude"];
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
		fixture.app.jsonlTracker.invalidateLineage(tid);
		td.history.reset(watermarkFromPath(path));
		auto catchUpEnd = split + (rows.length - split) / 2;
		write(path, rows[0 .. catchUpEnd].join("\n") ~ "\n");
		auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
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

@("Claude continuation reattach retains deferred context in the history pipeline")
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
		fixture.app.agentsByName["claude"];
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum unread = `{"type":"attachment","uuid":"deferred","parentUuid":null,"timestamp":"2026-11-25T15:44:37.684Z","attachment":{"type":"hook_success"}}`;
	enum prior = `{"type":"user","uuid":"prior","message":{"content":"prior"}}`;
	enum child = `{"type":"attachment","uuid":"child","parentUuid":"prior","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	write(path, "");
	scope(exit) remove(path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	auto agent = fixture.app.agentsByName["claude"];
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, historyScratch.path), "attachment-session", path)));
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	write(path, unread ~ "\n");
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [unread]);
	fixture.app.emitTaskReload(tid, TaskReloadReason.continuation);
	fixture.app.jsonlTracker.finalReconcileJsonlIfPresent(tid);
	write(path, unread ~ "\n" ~ prior ~ "\n" ~ child ~ "\n");
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [prior, child]);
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
		fixture.app.agentsByName["claude"];
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum malformed = `{"type":"attachment","uuid":{},"timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"prompt"}}`;
	write(path, malformed ~ "\n" ~ prompt ~ "\n");
	scope(exit) remove(path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	publishClaudeFixtureOwners(fixture, [prompt]);
	auto replay = fixture.app.agentsByName["claude"].createHistoryReplay();
	assert(td.history.length == 2);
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
			fixture.app.agentsByName["claude"];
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
		fixture.app.agentsByName["claude"];
	auto tracker = &fixture.app.jsonlTracker;
	auto agent = fixture.app.agentsByName["claude"];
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

	tracker.invalidateLineage(tid);
	content ~= unread ~ "\n";
	write(path, content);
	before = ClaudeCodeAgent.historyRowClassifications;
	tracker.startJsonlWatch(tid);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 3, "same-generation reattach");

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
		fixture.app.agentsByName["claude"];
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
			fixture.app.agentsByName["claude"];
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
			fixture.app.jsonlTracker.invalidateLineage(tid);
		}
		fixture.app.historyPipeline.broadcastTask(tid,
			fixture.session.nativeUserEcho("turn opener", null, "native-user"));
		if (split)
		{
			write(path, rows[0 .. 10].join("\n") ~ "\n");
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows[2 .. 10]);
			assert(td.nativeSubmission(nativeOne).tailState == SubmissionTailState.pending
				&& td.nativeSubmission(nativeTwo).tailState == SubmissionTailState.pending);
			foreach (message; fixture.submissionMessages[publicationStart .. $])
				assert(!message.canFind(`"type":"task_history_boundary_replaced"`));
			fixture.app.jsonlTracker.startJsonlWatch(tid);
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows[10 .. $]);
		}
		else
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows);
		assert(td.nativeSubmission(nativeOne).tailState == SubmissionTailState.absorbed
			&& td.nativeSubmission(nativeTwo).tailState == SubmissionTailState.absorbed);
		import cydo.protocol : HistoryBoundaryKind, TaskHistoryBoundaryReplacedEnvelope;

		size_t canonicalBoundaries;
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
				++canonicalBoundaries;
		}
		assert(canonicalBoundaries == 1);
		size_t canonicalReplacements;
		foreach (message; fixture.submissionMessages[publicationStart .. $])
		{
			if (jsonParse!TestPublicationProbe(message).type != "task_history_boundary_replaced")
				continue;
			auto envelope = jsonParse!TaskHistoryBoundaryReplacedEnvelope(message);
			auto item = jsonParse!ItemStartedEvent(envelope.event.json);
			assert(item.uuid == "native-user" && item.history_boundary.kind == HistoryBoundaryKind.user
				&& item.history_boundary.anchor == "native-user");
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
		fixture.app.agentsByName["claude"];
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "old echoed prompt")], null, null,
		"old-echo-nonce").ignoreResult();
	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(fixture.app.tasks[fixture.tid].history.length == 1);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 1);

	bool oldReceiptRejected;
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "old receipt prompt")], null, null,
		"old-receipt-nonce").then((SubmissionOutcome outcome) {
		assert(cast(SubmissionHistoryCancelled) outcome.rejection !is null);
		oldReceiptRejected = true;
	}).ignoreResult();
	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"old rejected prompt", "00000000-0000-4000-8000-000000000013"));
	drainNextTicks();
	assert(fixture.session.gates.length == 3);
	assert(("00000000-0000-4000-8000-000000000013" in fixture.app.tasks[fixture.tid]
		.inFlightUiNonceLineage) !is null);

	auto oldGeneration = fixture.app.tasks[fixture.tid].history.generation;
	fixture.app.resetHistoryWatermarkOnly(fixture.tid);
	assert(fixture.app.tasks[fixture.tid].history.generation != oldGeneration);
	assert(fixture.app.tasks[fixture.tid].history.length == 0);
	// The old local echo record must not label the first native echo of the
	// replacement lineage.
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);
	assert(browserNonce in fixture.app.tasks[fixture.tid].inFlightUiNonceLineage);

	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"old rejected prompt", browserNonce));
	drainNextTicks();
	assert(fixture.session.gates.length == 3);
	assert(fixture.session.nativeSubmissionUuids[2] == browserNonce);

	auto beforeStaleReceipts = fixture.socket.sent.length;
	fixture.session.gates[1].reject(new SubmissionHistoryCancelled("Message submission invalidated"));
	drainNextTicks();
	assert(fixture.socket.sent.length == beforeStaleReceipts);
	assert(oldReceiptRejected);

	fixture.session.closed_ = true;
	fixture.session.gates[2].reject(new SubmissionHistoryCancelled("Message submission invalidated"));
	drainNextTicks();
	fixture.session.closed_ = false;
	assert(fixture.socket.sent.length == beforeStaleReceipts + 1);
	auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(receipt.kind == "history_cancelled" && receipt.correlation_id == browserNonce);
	assert(fixture.app.tasks[fixture.tid].history.length == 0);
	assert("old-receipt-nonce" !in fixture.app.tasks[fixture.tid].recentNonces);
	assert(browserNonce !in fixture.app.tasks[fixture.tid].recentNonces);
	assert(browserNonce !in fixture.app.tasks[fixture.tid].inFlightUiNonceLineage);

	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"old rejected prompt", browserNonce));
	drainNextTicks();
	assert(fixture.session.gates.length == 3);
	auto replay = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(replay == receipt);

	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"new generation prompt", freshNonce));
	drainNextTicks();
	assert(fixture.session.gates.length == 4);
	assert(fixture.session.nativeSubmissionUuids[3] == freshNonce);
	assert(fixture.app.tasks[fixture.tid].nativeSubmission(freshNonce).found);

	fixture.session.accept(3, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(fixture.app.tasks[fixture.tid].history.length == 1);
	assert((freshNonce in fixture.app.tasks[fixture.tid].recentNonces)
		!is null);
	assert((freshNonce in fixture.app.tasks[fixture.tid]
		.inFlightUiNonceLineage) is null);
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
	app.handleUnsendMessage(fixture.socket,
		WsMessage(type: "unsend_message", tid: fixture.tid, correlation_id: nonce));
	assert(session.withdrawnUuid == uuid);
	app.resetHistoryWatermarkOnly(fixture.tid);
	td.reserveNativeSubmission(uuid, true, td.history.generation, nonce);
	auto frames = fixture.socket.sent.length;
	session.withdrawal.fulfill(true);
	drainNextTicks();
	assert(td.unconsumedNativeSubmission(uuid));
	assert(td.history.length == 0 && fixture.socket.sent.length == frames);
}

unittest
{
	auto tmpScratch = TestDir("a");
	auto tmp = buildPath(tmpScratch.path, "cydo-app-empty-prompt");
	scope (exit)
	{
		if (exists(tmp))
			rmdirRecurse(tmp);
	}
	mkdirRecurse(buildPath(tmp, "prompts"));
	write(buildPath(tmp, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(tmp, "prompts", "empty.md"), " \n\t");

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, tmp,
		buildPath(tmp, "task-types.yaml"), &isKnownPromptParityAgent);
	assert(app.readPromptFile("prompts/empty.md", "", null) == "");
}

unittest
{
	import std.path : dirName;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-missing-output-template");
	scope (exit) if (exists(root)) rmdirRecurse(root);

	auto configDir = buildPath(root, "config");

	auto bundled = repositoryTestPath("defs");
	assert(exists(buildPath(bundled, "gates", "missing_outputs.md")),
		"bundled missing-output template is required");
	auto app = new App(configDir);
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, bundled,
		buildPath(bundled, "task-types.yaml"), &isKnownPromptParityAgent);
	auto project = buildPath(root, "project");
	mkdirRecurse(project);
	string details = "- /output/report.md\n- {{another_placeholder}}";
	auto body = app.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]);
	assert(body == "Your task type declares outputs that were not produced:\n"
		~ details ~ "\n\n"
		~ "Please produce the missing output(s) before finishing. "
		~ "Write your report to your output file if you haven't already.\n\n"
		~ "Your earlier final message stays your result. End this turn with a one-line\n"
		~ "note about what you did in response to this check.\n");
	auto message = wrapKnownSystemMessage("SYSTEM",
		KnownSystemMessageKind.missingRequiredOutputs, body);
	assert(message == "[SYSTEM: Missing required outputs]\n\n" ~ body ~ "\n\n[/SYSTEM]");
	KnownSystemMessageMatch match;
	assert(tryKnownSystemMessageMatch("Missing required outputs", match));
	assert(match.kind == KnownSystemMessageKind.missingRequiredOutputs);

	auto userTemplate = buildPath(configDir, "defs", "gates", "missing_outputs.md");
	mkdirRecurse(dirName(userTemplate));
	write(userTemplate, "user {{missing_outputs}}");
	assert(app.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]) == "user " ~ details);
	auto projectTemplate = buildPath(project, ".cydo", "defs", "gates", "missing_outputs.md");
	mkdirRecurse(dirName(projectTemplate));
	write(projectTemplate, "project one {{missing_outputs}}");
	assert(app.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]) == "project one " ~ details);
	write(projectTemplate, "project two {{missing_outputs}}");
	assert(app.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]) == "project two " ~ details);
	assertThrown!Exception(app.readPromptFile("gates/absent.md", project, null));
}

@("The disk scan uses fork accounting for a root hosting its child's worktree")
unittest
{
	import std.string : strip;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("hosted-worktree");
	auto project = buildPath(scratch.path, "project");
	mkdirRecurse(project);
	initTestRepo(gitEnv, project);
	write(buildPath(project, "tracked"), "base");
	checkedTestGit(["-C", project, "add", "tracked"]);
	checkedTestGit(["-C", project, "commit", "-qm", "base"]);
	auto base = checkedTestGit(["-C", project, "rev-parse", "HEAD"]).strip;

	enum rootTid = 1;
	enum childTid = 2;
	auto app = new App(buildPath(scratch.path, "config"));
	app.sharedTmpBase = scratch.path;
	app.config.workspaces = [WorkspaceConfig(name: "local", root: scratch.path)];
	app.tasks[rootTid] = TaskData(rootTid, "local", project);
	app.tasks[childTid] = TaskData(childTid, "local", project);
	app.tasks[childTid].parentTid = rootTid;
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		getTask: (int tid) => tid in app.tasks,
		workspaces: () => app.config.workspaces,
		taskDirTemplate: () => parsePromptTemplateText("{{ workspace_root }}/tasks/{{ tid }}"),
	));
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost.init);
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		snapshotTasks: &app.snapshotArchiveTasks,
	), new TreeTurns);

	auto taskDir = app.taskPathResolver.taskDir(app.tasks[rootTid]);
	auto fork = worktreePathForTaskDir(taskDir);
	mkdirRecurse(taskDir);
	checkedTestGit(["-C", project, "worktree", "add", "-q", "--detach", fork]);
	assert(app.diskScanInput(rootTid, null).forkWorktree.length == 0,
		"A checkout at the managed path needs a task reference");

	app.tasks[childTid].worktreeTid = rootTid;
	auto rootScan = app.diskScanInput(rootTid, null);
	assert(rootScan.forkWorktree == fork);
	assert(rootScan.forkBaseSha == base);
	assert(rootScan.forkRepository == project);

	auto childScan = app.diskScanInput(childTid, null);
	assert(childScan.forkWorktree.length == 0);
	assert(childScan.forkBaseSha.length == 0);
	assert(childScan.forkRepository.length == 0);
}

unittest
{
	import std.algorithm : canFind;
	import std.format : format;
	import std.path : dirName;
	import cydo.workflow.sessions.disk_usage : DiskEvaluation;
	import cydo.workflow.sessions.shared_tmp_runs : SharedTmpExclusivity;
	import cydo.workflow.sessions.yield_gates : checkDiskCleanupGate;
	import cydo.runtime.storage.disk_usage : DiskCategory, DiskSymlink, DiskTopPath, DiskUnmeasured;
	import cydo.runtime.storage.nix_roots : NixClosureEntry, nixClosureLabel;
	import std.array : replace;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-disk-cleanup-template");
	if (exists(root)) rmdirRecurse(root);
	scope (exit) if (exists(root)) rmdirRecurse(root);
	auto configDir = buildPath(root, "config");
	auto bundled = repositoryTestPath("defs");
	assert(exists(buildPath(bundled, "gates", "disk_cleanup.md")));
	auto app = new App(configDir);
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, bundled,
		buildPath(bundled, "task-types.yaml"), &isKnownPromptParityAgent);
	auto project = buildPath(root, "project");
	mkdirRecurse(project);
	DiskEvaluation minimal;
	minimal.usage.taskBytes = 12;
	minimal.usage.totalBytes = 12;
	auto minimalVars = checkDiskCleanupGate(minimal, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto minimalBody = app.readPromptFile("gates/disk_cleanup.md", project, minimalVars);
	enum managedWorktreeSentence = "CyDo manages this worktree directory, so leave it in place and clean up only stray files inside it.";
	assert(!minimalBody.replace("\n", " ").canFind(managedWorktreeSentence), minimalBody);
	assert(minimalBody.canFind("Task directory /task: 12 bytes"));
	assert(minimalBody.canFind("Signed total: 12 bytes"));
	assert(minimalBody.replace("\n", " ").canFind("Apparent size overstates physical use of sparse files."));
	enum remainderLine = "Smaller untracked files elsewhere: 4, holding 9 apparent bytes in total.";
	foreach (optional; ["Temporary directory", "Shared temporary directory",
		"Largest paths to review for cleanup", "Paths whose size could not be measured",
		"Smaller untracked files",
		"chmod", "shared temporary total", nixClosureLabel,
		"does not guarantee reclamation", "fork-base blob size", "Deleted tracked files",
		"(none)", "{{", "{%", "\n\n\n"])
		assert(!minimalBody.canFind(optional), minimalBody);

	auto remainderOnly = minimal;
	remainderOnly.usage.remainingFileCount = 4;
	remainderOnly.usage.remainingFileBytes = 9;
	auto remainderVars = checkDiskCleanupGate(remainderOnly, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto remainderBody = app.readPromptFile("gates/disk_cleanup.md", project, remainderVars);
	assert(remainderBody.canFind("Largest paths to review for cleanup:\n" ~ remainderLine),
		remainderBody);

	DiskEvaluation sharedTemporary;
	sharedTemporary.usage.sharedTemporaryBytes = 12;
	sharedTemporary.usage.totalBytes = 12;
	enum own = "These entries appeared in the shared temporary directory while this task";
	enum ownAndSubtasks = "These entries appeared in the shared temporary directory while only this";
	enum sharedWording = "Other tasks in this tree may have created some of them, so remove only files";
	auto wording = [
		SharedTmpExclusivity.alone: own,
		SharedTmpExclusivity.withDescendants: ownAndSubtasks,
		SharedTmpExclusivity.withOthers: sharedWording,
	];
	foreach (exclusivity, expected; wording)
	{
		auto attributionVars = checkDiskCleanupGate(sharedTemporary, 10,
			"/task", "/tmp/task", "/tmp", "/host-tmp/task", exclusivity).vars;
		auto body = app.readPromptFile("gates/disk_cleanup.md", project, attributionVars);
		assert(body.canFind("Shared temporary directory /tmp: 12 bytes"), body);
		foreach (candidate; wording.byValue)
			assert(body.canFind(candidate) == (candidate == expected), body);
		foreach (artifact; ["{{", "{%", "\n\n\n"])
			assert(!body.canFind(artifact), body);
	}

	DiskEvaluation zeroByteTemporary;
	zeroByteTemporary.usage.taskBytes = 12;
	zeroByteTemporary.usage.totalBytes = 12;
	zeroByteTemporary.usage.topPaths = [
		DiskTopPath(DiskCategory.temporary, "scratch", 15),
	];
	zeroByteTemporary.usage.unmeasured = [
		DiskUnmeasured(DiskCategory.sharedTemporary, "blocked", "Permission denied"),
	];
	auto zeroByteVars = checkDiskCleanupGate(zeroByteTemporary, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto zeroByteBody = app.readPromptFile("gates/disk_cleanup.md", project, zeroByteVars);
	assert(zeroByteBody.canFind("Temporary directory /tmp/task: 0 bytes"));
	assert(zeroByteBody.canFind("15 temporary scratch"));
	assert(!zeroByteBody.canFind("Smaller untracked files"));
	assert(zeroByteBody.canFind("Shared temporary directory /tmp: 0 bytes"));
	assert(zeroByteBody.canFind("sharedTemporary /tmp/blocked"));
	assert(zeroByteBody.canFind("shared temporary total"));

	DiskEvaluation truncatedUnmeasured;
	foreach (index; 0 .. 10)
		truncatedUnmeasured.usage.unmeasured ~= DiskUnmeasured(
			DiskCategory.sharedTemporary, format("blocked-%d", index), "Permission denied");
	truncatedUnmeasured.usage.unmeasured ~= DiskUnmeasured(
		DiskCategory.temporary, "omitted-scratch", "Permission denied");
	auto truncatedVars = checkDiskCleanupGate(truncatedUnmeasured, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto truncatedBody = app.readPromptFile("gates/disk_cleanup.md", project, truncatedVars);
	assert(truncatedBody.canFind("Shared temporary directory /tmp: 0 bytes"), truncatedBody);
	assert(truncatedBody.canFind("shared temporary total"), truncatedBody);
	assert(truncatedBody.canFind("sharedTemporary /tmp/blocked-9\n... and 1 more"), truncatedBody);
	assert(!truncatedBody.canFind("omitted-scratch"), truncatedBody);
	assert(!truncatedBody.canFind("Temporary directory /tmp/task"), truncatedBody);

	DiskEvaluation temporaryClosure;
	temporaryClosure.usage.symlinks = [
		DiskSymlink("/host-tmp/task/result", "/nix/store/example", ""),
	];
	temporaryClosure.nix.entries = [
		NixClosureEntry(["/host-tmp/task/result"], "/nix/store/example", 100),
	];
	auto closureVars = checkDiskCleanupGate(temporaryClosure, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto closureBody = app.readPromptFile("gates/disk_cleanup.md", project, closureVars);
	assert(closureBody.canFind("100 /nix/store/example /tmp/task/result"), closureBody);
	assert(closureBody.canFind("Temporary directory /tmp/task: 0 bytes"), closureBody);

	DiskEvaluation evaluation;
	evaluation.hasForkWorktree = true;
	evaluation.usage.taskBytes = -10;
	evaluation.usage.temporaryBytes = 15;
	evaluation.usage.sharedTemporaryBytes = 7;
	evaluation.usage.totalBytes = 12;
	evaluation.usage.topPaths = [DiskTopPath(DiskCategory.temporary, "build{{x}}", 15)];
	evaluation.usage.remainingFileCount = 4;
	evaluation.usage.remainingFileBytes = 9;
	evaluation.usage.unmeasured = [
		DiskUnmeasured(DiskCategory.task, "blocked", "Permission denied"),
	];
	evaluation.usage.symlinks = [
		DiskSymlink("/host-tmp/nested/result", "../target", "nested/result"),
	];
	evaluation.nix.entries = [
		NixClosureEntry(["/task/result", "/host-tmp/nested/result"], "/nix/store/example", 100),
	];
	auto vars = checkDiskCleanupGate(evaluation, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	vars["x"] = "must-not-expand";
	auto bundledBody = app.readPromptFile("gates/disk_cleanup.md", project, vars);
	assert(bundledBody.canFind("Task directory /task: -10 bytes"));
	assert(bundledBody.canFind("Temporary directory /tmp/task: 15 bytes"));
	assert(bundledBody.canFind("Shared temporary directory /tmp: 7 bytes"));
	assert(bundledBody.canFind("Signed total: 12 bytes"));
	assert(bundledBody.canFind("Largest paths to review for cleanup"));
	assert(bundledBody.canFind("15 temporary build{{x}}\n" ~ remainderLine), bundledBody);
	assert(!bundledBody.canFind("must-not-expand"));
	assert(!bundledBody.replace("build{{x}}", "").canFind("{{"));
	assert(bundledBody.canFind("Paths whose size could not be measured"));
	assert(bundledBody.canFind("task blocked"));
	assert(bundledBody.canFind("chmod -R u+rwx"));
	assert(bundledBody.canFind("shared temporary total"));
	assert(bundledBody.canFind("fork-base blob size"));
	assert(bundledBody.replace("\n", " ").canFind(managedWorktreeSentence), bundledBody);
	assert(bundledBody.replace("\n", " ").canFind("Apparent size overstates physical use of sparse files."));
	assert(bundledBody.canFind(nixClosureLabel));
	assert(bundledBody.canFind("100 /nix/store/example /task/result, /tmp/nested/result"));
	assert(!bundledBody.canFind("/host-tmp/nested/result"));
	auto nonIsolatedVars = checkDiskCleanupGate(evaluation, 10,
		"/task", "/host-tmp/task", "/host-tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto nonIsolatedBody = app.readPromptFile("gates/disk_cleanup.md", project, nonIsolatedVars);
	assert(nonIsolatedBody.canFind("100 /nix/store/example /host-tmp/nested/result, /task/result"));
	assert(bundledBody.canFind("Retain required outputs, shared inputs, and needed build"));
	assert(!bundledBody.canFind("will not be repeated"));
	assert(bundledBody.canFind("Other independent requirements"));
	assert(bundledBody.canFind("does not guarantee reclamation"));
	auto userTemplate = buildPath(configDir, "defs", "gates", "disk_cleanup.md");
	mkdirRecurse(dirName(userTemplate));
	write(userTemplate, "user {{total_bytes}}");
	assert(app.readPromptFile("gates/disk_cleanup.md", project, vars) == "user 12");
	auto projectTemplate = buildPath(project, ".cydo", "defs", "gates", "disk_cleanup.md");
	mkdirRecurse(dirName(projectTemplate));
	write(projectTemplate, "project {{total_bytes}}");
	assert(app.readPromptFile("gates/disk_cleanup.md", project, vars) == "project 12");
	write(projectTemplate, "updated {{total_bytes}}");
	assert(app.readPromptFile("gates/disk_cleanup.md", project, vars) == "updated 12");
	assertThrown!Exception(app.readPromptFile("gates/missing-required-disk.md", project, vars));
}
