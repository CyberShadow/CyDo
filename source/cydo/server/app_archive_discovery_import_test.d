module cydo.server.app_archive_discovery_import_test;

version (unittest) import cydo.foundation.client : Client;
version (unittest) import cydo.workflow.history.pipeline : taskDetailsFrameForTest;

version (unittest):

import cydo.server.task_creation : outsideWorkspaceReason;

import cydo.protocol : TasksListMessage, TaskCreatedMessage, TaskUpdatedMessage, TaskCatalogRow;

import cydo.foundation.testing.websocket : TestWebSocket;

import cydo.server.drafts : DraftTestLogger;

version (unittest) import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner, withTestAdmissionDefaults;
import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
version (unittest) import cydo.foundation.testing : ScopedEnv, initTestRepo, repositoryTestPath, testGitEnvironment, checkedTestGit, TestDir;
import core.lifetime : move;
import core.time : MonoTime, seconds;
import std.conv : to;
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
import ae.sys.data : Data;
import ae.sys.dataset : DataVec;
import ae.sys.pidfile : createPidFile;
import ae.sys.timing : setInterval, TimerTask;
import cydo.foundation.json : JSONFragment, JSONOptional, jsonParse, toJson;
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
import cydo.workflow.sessions.disk_usage : DiskUsageHost, buildDiskScanInput, measureDiskUsageAsync;
import cydo.runtime.storage.disk_usage : DiskScanInput, SharedTmpBaseline;
import cydo.workflow.workspace.worktree_allocator : WorktreeAllocator, WorktreeAllocatorHost,
	WorktreePreparationFailure;
import cydo.web.client_hub : ClientHub;
import cydo.runtime.launch.control_directory : controlDirectory, prepareControlDirectory;
import cydo.web.control : ControlServer;
import cydo.runtime.config.watcher : ConfigWatcher, ConfigWatcherHost;
import cydo.workflow.discovery.service : DiscoveryService, DiscoveryServiceHost, ImportFailure, NativeSessionKey,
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
import cydo.protocol : KillScope;
import cydo.protocol : ResumePoint, TaskHistoryStartMessage;
import cydo.foundation.server_epoch : serverEpoch;
import cydo.protocol : ErrorOperation, TaskHistoryEndMessage, AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, CompactOperation, CompactionMechanism, ErrorMessage, HistoryOperations, TaskDeletedMessage, TaskStatus, TaskUpdatedMessage, ImportUnavailableReason, WsMessage, WsRequestType;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskDiagnosticEvent, TaskResourceKind,
	TaskDiagnosticSeverity, TaskEventSeqEnvelope, historyFrame,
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
import cydo.domain.task_types.definition : DjinjaTemplate, TaskOverrideCarry, TaskOverrideDrop, TaskTemplateSource, TaskTypeDef, UserEntryPointDef, OutputType, WorktreeMode, byName, loadTaskTypes,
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
	version (unittest)
	import cydo.agent.contract : DriverHistory, DriverHistoryLaunch, DriverServedHistoryAgent;
version (unittest)
	import cydo.server.draft_images : testHeicBytes, testJpegBytes;
version (unittest) private import cydo.foundation.testing : drainNextTicks;
version (unittest) import cydo.protocol : PoolStrategy;
version (unittest) import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

import cydo.server.app;
import cydo.server.app_test_support;

@("Claude mirror recognizes the canonical echo after nested user-shaped tool input")
unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-verify-42206-tail.sqlite");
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
	td.reserveNativeSubmission("local-echo", true, td.history.generation);
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"assistant","uuid":"assistant-row","apiBlockIndex":0,"message":{"id":"msg_api","content":[{"type":"tool_use","id":"tool-id","name":"mcp__test__save","input":{"type":"user","nested":{"type":"assistant","isMeta":true,"isSidechain":true,"subtype":"compact_boundary","operation":"queue-operation"}}}]}}`]);
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"user","uuid":"local-echo","message":{"role":"user","content":"next"}}`]);
	assert(td.nativeSubmission("local-echo").tailState == SubmissionTailState.canonical);
}

unittest
{
	import std.datetime : SysTime;
	import std.file : append, setTimes, write;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	withLegacyLastActiveTask((fixture, runner, path) {
		enum timestamp = "2026-03-30T14:29:14.993Z";
		auto expected = SysTime.fromISOExtString(timestamp).stdTime;
		write(path, `{"type":"assistant","timestamp":"` ~ timestamp ~ `"}` ~ "\n"
			~ "{\"type\":\"mode\"}\n");
		auto task = &fixture.app.tasks[fixture.tid];
		auto agent = new ClaudeCodeAgent;
		runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.access(
			HistoryAccess(agent, NativeHistoryProfile(agent.driver, tempDir()),
				task.agentSessionId, path));

		fixture.app.recoverLastActive();
		assert(task.lastActive == expected);
		assert(fixture.app.persistence.loadTasks()[0].lastActive == expected);

		append(path, "{\"type\":\"last-prompt\"}\n");
		auto newer = SysTime.fromISOExtString("2026-03-31T00:00:00Z");
		setTimes(path, newer, newer);
		// Simulate reloading the persisted value on the next startup.
		task.lastActive = fixture.app.persistence.loadTasks()[0].lastActive;
		runner.resolveTaskHistoryOverride = delegate TaskHistoryResolution(int tid) {
			assert(false, "Recovered tasks must not resolve history again");
		};
		fixture.app.recoverLastActive();
		assert(task.lastActive == expected);
		assert(fixture.app.persistence.loadTasks()[0].lastActive == expected);
	});
}

unittest
{
	import std.file : write;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	foreach (malformed; ["", "invalid JSON", "{}",
		`{"type":"attachment","timestamp":"bogus"}`])
	{
		withLegacyLastActiveTask((fixture, runner, path) {
			write(path, malformed.length != 0
				? "{\"type\":\"user\",\"timestamp\":\"2026-03-30T14:29:14Z\"}\n" ~ malformed ~ "\n"
				: "{\"type\":\"last-prompt\"}\n");
			auto task = &fixture.app.tasks[fixture.tid];
			auto agent = new ClaudeCodeAgent;
			runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.access(
				HistoryAccess(agent, NativeHistoryProfile(agent.driver, tempDir()),
					task.agentSessionId, path));

			fixture.app.recoverLastActive();
			assert(task.lastActive == task.createdAt);
			assert(fixture.app.persistence.loadTasks()[0].lastActive
				== (malformed.length != 0 ? 0 : task.createdAt));
		});
	}
}

unittest
{
	import cydo.workflow.history.native_history : DriverHistoryTestAgent;

	withLegacyLastActiveTask((fixture, runner, path) {
		auto task = &fixture.app.tasks[fixture.tid];
		auto agent = new DriverHistoryTestAgent;
		runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.access(
			HistoryAccess.driverServed(agent,
				NativeHistoryProfile(agent.driver, "/unused-profile"), task.agentSessionId));

		fixture.app.recoverLastActive();
		assert(task.lastActive == task.createdAt);
		assert(fixture.app.persistence.loadTasks()[0].lastActive == task.createdAt);
	});
}

unittest
{
	withLegacyLastActiveTask((fixture, runner, path) {
		auto task = &fixture.app.tasks[fixture.tid];
		runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.unavailable(
			UnavailableHistory(UnavailableHistoryKind.context, "claude",
				task.agentSessionId, "The derived history file does not exist"));

		fixture.app.recoverLastActive();
		assert(task.lastActive == task.createdAt);
		assert(fixture.app.persistence.loadTasks()[0].lastActive == 0);
	});
}

@("A turn without result text notifies immediately without loading history")
unittest
{
	import std.typecons : tuple;

	foreach (outcome; [
		tuple(TurnResult.init, false, "Awaiting input"),
		tuple(TurnResult.init, true, "Turn interrupted"),
		tuple(TurnResult("failure"), false, "Turn failed"),
	])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new DriverHistoryTurnFixture(projectScratch.path);
		scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto td = fixture.td;
		assert(!td.history.isLoaded && !td.resultText.length);
		td.recordTurnResult(outcome[0], outcome[1]);
		td.takeTurnResult();

		fixture.base.app.workflowTools.onTaskTurnCompletedAlive(fixture.base.tid);
		drainNextTicks();

		assert(td.status == TaskStatus.alive && td.needsAttention);
		assert(td.notificationBody == outcome[2]);
		assert(!td.history.isLoaded && fixture.reads.length == 0);
	}
}

// A configured singleton finishes its turn without raising a notification.
unittest
{
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-singleton-turn");
	scope(exit) rmdirRecurse(root);
	mkdirRecurse(buildPath(root, "prompts"));
	write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(root, "prompts", "start.md"), "{{task_description}}\n");
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions,
		"task_types:\n"
		~ "  test:\n"
		~ "    model_class: large\n"
		~ "singletons:\n"
		~ "  turn_test_singleton:\n"
		~ "    task_type: test\n"
		~ "    title: Turn test singleton\n"
		~ "    description: Turn test singleton\n"
		~ "    prompt_template: prompts/start.md\n");

	auto projectScratch = TestDir("a");
	auto fixture = new DriverHistoryTurnFixture(projectScratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.base.app;
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, definitions, (string name) => [name]);
	auto td = fixture.td;
	td.projectPath = root;
	td.entryPoint = "turn_test_singleton";
	td.resultText = "Singleton finished";
	app.touchAndPersistLastActive(fixture.base.tid);
	auto lastActive = td.lastActive;

	app.workflowTools.onTaskTurnCompletedAlive(fixture.base.tid);

	assert(td.status == TaskStatus.alive);
	assert(td.lastActive == lastActive);
	assert(!td.needsAttention);
	assert(td.notificationBody.length == 0);
	auto row = app.persistence.loadTasks()[0];
	assert(row.lastActive == td.lastActive);
	assert(!row.needsAttention);
}

// A release followed by a new claim in the same transition must leave all
// subscribers busy. Replay establishes the starting policy for each socket.
unittest
{
	import cydo.protocol : HistoryOperationsMessage;
	import cydo.protocol : HistoryOperationMechanism;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	auto runner = new GatedSubmissionRunner(app, null);
	auto agent = new TestCodexPromptAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, "/unused-profile"), "driver-session");
	runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.access(access);
	app.taskSessionRunner = runner;
	enum tid = 42;
	app.tasks[tid] = TaskData(tid, "local", "/tmp");
	auto task = &app.tasks[tid];
	task.agentName = "codex";
	app.runtimeState.testConfig.agents[task.agentName] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.codex, true));
	app.runtimeState.testAgentsByName[task.agentName] = agent;
	auto ws = new TestWebSocket;
	scope (exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, ws);
	app.clientHub.subscribe(ws.client, tid, Nullable!HistoryOperations(
		app.historyOperationsPublisher.forTask(tid)), app.tasks[tid].history.deliveryGeneration);

	task.beginConfirmedNativeUndo((int) {});
	app.historyOperationsPublisher.schedule(tid);
	drainNextTicks();
	assert(ws.sent.length == 1);
	auto busy = jsonParse!HistoryOperationsMessage(ws.sent[0]);
	assert(busy.history_operations.fork.agent_turn == HistoryOperationMechanism.none);

	task.completeVerifiedNativeUndoCleanup((int) {});
	app.historyOperationsPublisher.schedule(tid);
	task.beginConfirmedNativeUndo((int) {});
	app.historyOperationsPublisher.schedule(tid);
	assert(ws.sent.length == 1, "A compound transition cannot publish synchronously");
	drainNextTicks();
	assert(ws.sent.length == 1, "A release and reacquisition must not advertise Fork");

	task.completeVerifiedNativeUndoCleanup((int) {});
	app.historyOperationsPublisher.schedule(tid);
	drainNextTicks();
	assert(ws.sent.length == 2);
	auto ready = jsonParse!HistoryOperationsMessage(ws.sent[1]);
	assert(ready.history_operations.fork.agent_turn == HistoryOperationMechanism.codex_native);
}

// Editing rewrites a history file. A driver-served history has none: both
// edits are refused, and nothing is loaded for them.
unittest
{
	import cydo.workflow.history.native_history : DriverHistoryTestAgent;
	import cydo.workflow.tasks.mutations : TaskMutationService, TaskMutationServiceHost;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto agent = new DriverHistoryTestAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, "/unused-profile"), "driver-session");
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int tid) => tid in app.tasks,
		historyOwner: (int tid) => HistoryOwner.none,
		resolveTaskHistory: (int tid) => TaskHistoryResolution.access(access),
		ensureHistoryLoaded: (int tid) {
			assert(0, "A refused edit must not load history");
		},
	));
	auto td = &app.tasks[fixture.tid];
	td.agentSessionId = "driver-session";
	td.history.reset(Watermark.driverServed());

	WsMessage message;
	message.tid = fixture.tid;
	message.seq = 0;
	message.anchor = "enqueue-1";
	service.handleEditRawEvent((Data data) => app.clientHub.reply(fixture.socket.client, data), message);
	assert(fixture.socket.sent[$ - 1].canFind("Editing events is not supported for this agent"));
	service.handleEditMessage((Data data) => app.clientHub.reply(fixture.socket.client, data), message);
	assert(fixture.socket.sent[$ - 1].canFind("Editing messages is not supported for this agent"));
	assert(!td.history.isLoaded);
}

unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import std.file : readText;

	auto pathScratch = TestDir("a");
	auto path = buildPath(pathScratch.path, "cydo-app-copilot-edit-message.jsonl");
	enum original = `{"type": "user.message", "id": "user-id", "data": {"content": "original"}}` ~ "\n";
	write(path, original);
	scope(exit) remove(path);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto agent = new CopilotAgent;
	agent.setSystemKeyword(app.config.system_keyword);
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, tempDir()), "copilot-session");
	AgentConfig config;
	config.driver = SetInfo!AgentDriver(AgentDriver.copilot, true);
	app.runtimeState.testConfig.agents["copilot"] = config;
	app.runtimeState.testAgentsByName["copilot"] = agent;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "copilot";
	task.agentSessionId = access.sessionId;
	task.history.reset(watermarkFromPath(path));
	auto runner = new GatedSubmissionRunner(app, null);
	runner.resolveTaskHistoryOverride = (int) => TaskHistoryResolution.access(access);
	app.taskSessionRunner = runner;
	app.taskMutationService = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: &app.lookupTask,
		admitTaskAction: &app.admitTaskAction,
		historyOwner: (int) => HistoryOwner.none,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		ensureHistoryLoaded: (int id) { app.historyPipeline.ensureHistoryLoaded(id); },
		invalidateJsonlLineage: (int) {},

		emitTaskReload: (int, TaskReloadReason, string) {},
	));

	auto caps = app.currentTaskRefusals(*task);
	assert(!caps.edit_message.isNull && !caps.edit_raw_event.isNull);
	app.taskList.publisher.flush();
	auto repliesBefore = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.edit_message, tid: tid,
		anchor: "user-id", content: JSONFragment(toJson("replacement")))));
	assert(fixture.socket.sent.length == repliesBefore + 1);
	auto reply = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(reply.type == "error" && reply.tid == tid
		&& reply.message == "This agent does not support editing messages");
	assert(readText(path) == original);

	enum replacement = `{"type":"user.message","id":"user-id","data":{"content":"replacement"}}`;
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.edit_raw_event, tid: tid,
		seq: 0, content: JSONFragment(toJson(replacement)))));
	reply = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(fixture.socket.sent.length == repliesBefore + 2);
	assert(reply.type == "error" && reply.tid == tid
		&& reply.message == "This agent does not support editing raw events");
	assert(readText(path) == original);
	drainNextTicksAndDueTimers();
}

unittest
{
	import cydo.agent.contract : ActionState, ActionSupport, ResourceLiveState;
	import cydo.protocol : TaskResourceKind;

	static final class CapabilityTestAgent : ClaudeCodeAgent
	{
		ActionSupport caps;

		override ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
		{
			return caps;
		}
	}

	auto scratch = TestDir("task-capabilities");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	auto app = fixture.app;
	auto socket = fixture.socket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto agent = new CapabilityTestAgent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid in app.tasks,
		taskAgent: &app.taskAgent,
		taskTypeCatalog: app.taskTypeCatalog,
	));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		getTask: (int tid) => tid in app.tasks,
	));
	AgentConfig testConfig;
	testConfig.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	app.runtimeState.testConfig.agents["test"] = testConfig;
	app.runtimeState.testAgentsByName["test"] = agent;
	app.tasks[tid] = TaskData(tid, "local", scratch.path);
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.status = TaskStatus.active;
	task.title = "original title";
	task.draft = "original draft";
	task.needsAttention = true;

	const supported = ActionSupport(
		send: ActionState.available, interrupt: ActionState.available, stop: ActionState.available, resume: ActionState.available, fork: ActionState.available,
		undo: ActionState.available, edit_message: ActionState.available, edit_raw_event: ActionState.available, unsend: ActionState.available, send_now: ActionState.available, draft: ActionState.available, configure: ActionState.available,
		respond: ActionState.available, manage: ActionState.available, promote: ActionState.available, ask_target: ActionState.available,
		file_revert: ActionState.available, background_tool_call: ActionState.available,
	);

	void assertRefused(string command, string reason, bool preview = false)
	{
		import std.algorithm : canFind;

		const correlatedWrite = ["set_entry_point", "set_agent_name", "set_task_title",
			"set_task_type", "set_task_overrides", "ask_user_response", "permission_prompt_response", "send_now"].canFind(command);
		auto message = WsMessage(type: to!WsRequestType(command), tid: tid, workspace: "local",
			scope_: command == "kill" ? Nullable!KillScope(KillScope.task) : Nullable!KillScope.init,
			title: "new title", content: JSONFragment(command == "set_archived" ? `"true"` : `"new draft"`),
			item_id: "00000000-0000-4000-8000-000000000093",
			dry_run: preview, correlation_id: preview ? "capability-preview"
				: correlatedWrite ? "capability-write" : null);
		auto before = socket.sent.length;
		app.handleWsMessage(socket.client, toJson(message));
		assert(socket.sent.length == before + 1, command);
		if (correlatedWrite)
		{
			assertTaskWriteResult(socket.sent[$ - 1], message,
				reason);
			return;
		}
		auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
		assert(error.type == "error" && error.tid == tid
			&& error.message == reason, command);
		if (preview)
			assert(error.operation == "undo_preview"
				&& error.correlation_id == "capability-preview", command);
		else
			assert(error.operation == ErrorOperation.none && error.correlation_id.length == 0, command);
	}

	void assertDenied(string capability)(string noun, string[] commands)
	{
		agent.caps = supported;
		__traits(getMember, agent.caps, capability) = ActionState.unsupported;
		foreach (command; commands)
			assertRefused(command, "This agent does not support " ~ noun);
	}

	agent.caps = supported;
	agent.caps.send = ActionState.unsupported;
	app.taskList.publisher.flush();
	socket.sent = null;
	enum nonce = "00000000-0000-4000-8000-000000000093";
	auto send = testSealDraft(app, tid, "not admitted", nonce);
	app.handleWsMessage(socket.client, toJson(send));
	assert(socket.sent.length == 1);
	assertTaskWriteResult(socket.sent[0], send, "This agent does not support sending messages");
	assertDenied!"interrupt"("interrupting turns", ["interrupt"]);
	assertDenied!"stop"("ending sessions", ["close_stdin"]);
	assertDenied!"resume"("resuming sessions", ["resume"]);
	assertDenied!"fork"("forking", ["fork_task"]);
	assertDenied!"undo"("undo", ["undo_task"]);
	assertRefused("undo_task", "This agent does not support undo", true);
	assertDenied!"edit_message"("editing messages", ["edit_message"]);
	assertDenied!"edit_raw_event"("editing raw events", ["edit_raw_event"]);
	assertDenied!"unsend"("un-sending messages", ["unsend_message"]);
	assertDenied!"send_now"("sending queued messages now", ["send_now"]);
	assertDenied!"draft"("drafts", ["set_draft"]);
	assertDenied!"configure"("task settings", ["set_task_type", "set_entry_point", "set_agent_name",
		"set_task_overrides"]);
	assertDenied!"respond"("answering prompts", ["permission_prompt_response", "permission_prompt_cancel_timeout",
		"ask_user_response"]);
	assertRefused("approve_retry", "This agent does not support approving denied tool calls");
	assertDenied!"manage"("managing tasks", ["set_task_title", "dismiss_attention",
		"delete_task"]);
	assertRefused("set_archived", "This agent does not support archiving");
	assertDenied!"promote"("importing sessions", ["promote_task"]);
	assertDenied!"background_tool_call"("moving tool calls to the background", ["background_tool_call"]);

	assert((tid in app.tasks) !is null);
	assert(task.status == TaskStatus.active && task.needsAttention && !task.archived);
	assert(task.title == "original title" && task.draft == "original draft");

	auto runner = new GatedSubmissionRunner(app, fixture.session);
	runner.binding.agent = agent;
	app.taskSessionRunner = runner;
	assert(fixture.session.canKill && !task.paused);
	agent.caps = supported;
	app.taskList.catalogChanged(tid);
	app.taskList.publisher.flush();
	assert(jsonParse!TaskUpdatedMessage(socket.sent[$ - 1]).task.canKill);

	agent.caps.stop = ActionState.unsupported;
	app.taskList.catalogChanged(tid);
	app.taskList.publisher.flush();
	const snapshot = jsonParse!TaskUpdatedMessage(socket.sent[$ - 1]).task;
	assert(!snapshot.action_refusals.get.stop.isNull && !snapshot.canKill);
	assertRefused("kill", "This task does not support kill");
	assert(fixture.session.stops == 0 && fixture.session.closes == 0);
}

@("A child history operation publishes the archive refusal for both the child and its ancestor")
unittest
{
	import cydo.domain.tasks.model : HistoryLeaseKind;

	auto scratch = TestDir("archive-history-lease");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	auto app = fixture.app;
	auto socket = fixture.socket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);

	auto parentTid = fixture.tid;
	auto childTid = app.persistence.createTask();
	auto projectPath = app.tasks[parentTid].projectPath;
	app.tasks[childTid] = TaskData(childTid, "local", projectPath);
	app.tasks[childTid].parentTid = parentTid;
	app.tasks[childTid].installProcessQueue(new TaskProcessQueue(
		(ProcessState state) => resolve(state), ProcessState.Dead,
	));
	foreach (tid; [parentTid, childTid])
	{
		app.tasks[tid].status = TaskStatus.active;
		app.tasks[tid].agentName = "claude";
		app.tasks[tid].agentSessionId = "saved-session";
	}

	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: &app.tryGetArchiveTask,
		snapshotTasks: &app.snapshotArchiveTasks,
		updateTaskState: &app.updateArchiveTaskState,

		runningWorkChanged: &app.taskList.catalogChanged,
		sendAsyncError: &app.sendAsyncArchiveError,
		markArchiveQueued: &app.markArchiveQueued,
	), new TreeTurns);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		catalogChanged: &app.taskList.catalogChanged,
		historyLeaseChanged: (int tid, bool) { app.archiveManager.taskChanged(tid); },
	));

	void assertPublishedArchiveRefusals(size_t start, Nullable!string expected)
	{
		app.taskList.publisher.flush();
		Nullable!string[int] refusals;
		foreach (frame; socket.sent[start .. $])
		{
			if (!jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
				continue;
			auto task = jsonParse!TestCatalogPublication(frame).task;
			refusals[task.tid] = task.action_refusals.get.archive;
		}
		foreach (tid; [parentTid, childTid])
		{
			auto refusal = tid in refusals;
			assert(refusal !is null && *refusal == expected,
				format!"Unexpected published archive refusal for task %d"(tid));
		}
	}

	foreach (tid; [parentTid, childTid])
		assert(app.currentTaskRefusals(app.tasks[tid]).archive.isNull);

	enum historyBusy = "Fork or undo is in progress";
	void assertPublishedUndo(size_t start, Nullable!string expected)
	{
		app.taskList.publisher.flush();
		foreach_reverse (frame; socket.sent[start .. $])
		{
			if (!jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
				continue;
			auto task = jsonParse!TestCatalogPublication(frame).task;
			if (task.tid != childTid)
				continue;
			assert(task.action_refusals.get.undo == expected);
			if (!expected.isNull)
				assert(task.action_refusals.get.file_revert == expected);
			return;
		}
		assert(false, "Missing child task update");
	}

	auto before = socket.sent.length;
	auto release = app.taskSessionRunner.beginHistoryOperation(childTid, HistoryLeaseKind.mutation);
	scope (exit) release();
	auto reason = format!"Cannot archive: task %d is still running"(childTid);
	assertPublishedArchiveRefusals(before, Nullable!string(reason));
	assertPublishedUndo(before, Nullable!string(historyBusy));

	foreach (dryRun; [true, false])
	{
		before = socket.sent.length;
		app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.undo_task,
			tid: childTid, anchor: "prompt", dry_run: dryRun, revert_conversation: true,
			correlation_id: "undo-during-lease")));
		assert(socket.sent.length == before + 1);
		auto error = jsonParse!ErrorMessage(socket.sent[before]);
		assert(error.type == "error" && error.tid == childTid && error.message == historyBusy);
		assert(error.operation == (dryRun ? "undo_preview" : "undo")
			&& error.correlation_id == "undo-during-lease");
	}

	foreach (tid; [parentTid, childTid])
	{
		before = socket.sent.length;
		app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.set_archived,
			tid: tid, content: JSONFragment(toJson("true")))));
		assert(socket.sent.length == before + 1);
		auto error = jsonParse!ErrorMessage(socket.sent[before]);
		assert(error.type == "error" && error.tid == tid && error.message == reason);
		assert(!app.tasks[tid].archived && !app.tasks[tid].archiving);
	}

	auto editRefusals = app.currentTaskRefusals(app.tasks[childTid]);
	foreach (command, refusal; [
		WsRequestType.edit_message: editRefusals.edit_message,
		WsRequestType.edit_raw_event: editRefusals.edit_raw_event,
	])
	{
		assert(refusal == "Fork or undo is in progress", command);
		before = socket.sent.length;
		app.handleWsMessage(socket.client, toJson(WsMessage(type: command,
			tid: childTid, anchor: "prompt", seq: 0, content: JSONFragment(toJson("edit")))));
		assert(socket.sent.length == before + 1);
		assert(jsonParse!ErrorMessage(socket.sent[before]).message == refusal.get);
	}

	before = socket.sent.length;
	release();
	assertPublishedArchiveRefusals(before, Nullable!string.init);
	assertPublishedUndo(before, Nullable!string.init);
	drainNextTicks();
}

@("A sleeping child publishes and returns the archive refusal for itself and its ancestor")
unittest
{
	auto scratch = TestDir("archive-sleeping-child");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	auto app = fixture.app;
	auto socket = fixture.socket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);

	const parentTid = fixture.tid;
	const childTid = app.persistence.createTask();
	app.tasks[childTid] = TaskData(childTid, "local", app.tasks[parentTid].projectPath);
	auto child = childTid in app.tasks;
	child.parentTid = parentTid;
	foreach (tid; [parentTid, childTid])
	{
		app.tasks[tid].status = TaskStatus.active;
		app.tasks[tid].agentName = "claude";
		app.tasks[tid].installProcessQueue(new TaskProcessQueue(
			(ProcessState state) => resolve(state), ProcessState.Dead,
		));
	}
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
		taskTypeCatalog: app.taskTypeCatalog,
	));
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: &app.tryGetArchiveTask,
		snapshotTasks: &app.snapshotArchiveTasks,
		updateTaskState: &app.updateArchiveTaskState,

		runningWorkChanged: &app.taskList.catalogChanged,
		sendAsyncError: &app.sendAsyncArchiveError,
		markArchiveQueued: &app.markArchiveQueued,
	), new TreeTurns);

	foreach (tid; [parentTid, childTid])
		assert(app.currentTaskRefusals(app.tasks[tid]).archive.isNull);

	Nullable!string[int] publishedArchiveRefusals(size_t start)
	{
		app.taskList.publisher.flush();
		Nullable!string[int] refusals;
		foreach (frame; socket.sent[start .. $])
		{
			if (!jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
				continue;
			auto task = jsonParse!TestCatalogPublication(frame).task;
			refusals[task.tid] = task.action_refusals.get.archive;
		}
		return refusals;
	}

	auto before = socket.sent.length;
	child.status = TaskStatus.sleeping;
	auto blocked = publishedArchiveRefusals(before);
	auto reason = format!"Cannot archive: task %d is still running"(childTid);
	foreach (tid; [parentTid, childTid])
	{
		assert(tid in blocked && blocked[tid] == reason);
		before = socket.sent.length;
		app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.set_archived,
			tid: tid, content: JSONFragment(toJson("true")))));
		assert(socket.sent.length == before + 1);
		auto error = jsonParse!ErrorMessage(socket.sent[before]);
		assert(error.type == "error" && error.tid == tid && error.message == blocked[tid].get);
		assert(!app.tasks[tid].archived && !app.tasks[tid].archiving);
	}

	before = socket.sent.length;
	child.status = TaskStatus.active;
	drainNextTicks();
	auto cleared = publishedArchiveRefusals(before);
	foreach (tid; [parentTid, childTid])
		assert(tid in cleared && cleared[tid].isNull);
}

@("An import offer cannot be promoted while another task owns its live or saved session")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	foreach (live; [true, false])
	{
		auto scratch = TestDir("owned-import-offer");
		auto fixture = new CodexOfferFixture(scratch.path);
		scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto socket = fixture.base.socket;
		auto task = &app.tasks[fixture.base.tid];
		task.agentName = "test";
		task.projectPath = app.tasks[fixture.tid].projectPath;
		task.history.reset(Watermark.none());
		auto key = fixture.specFor(1).scanRecord.key;
		NativeSessionCandidates candidates;
		candidates.sessions[key.sessionId][key.driver] = true;
		assert(app.snapshotNativeSessionOwners(candidates).length == 0);
		assert(app.resolveImportPreview(app.tasks[fixture.tid], "").sessionId == fixture.sessionId);

		bool shuttingDown;
		if (live)
		{
			auto agent = app.taskAgent(task).require();
			auto profile = NativeHistoryProfile(AgentDriver.codex, fixture.profileRoot);
			TaskSessionRunnerHost host = TaskSessionRunnerHost(
				getTask: (int tid) => tid in app.tasks,
				currentConfig: () => &app.runtimeState.testConfig(),
				taskTypeCatalog: app.taskTypeCatalog,
			);
			configureControllableSessionHost(host, agent);
			host.shuttingDown = () => shuttingDown;
			auto runner = makeTestTaskSessionRunner(host);
			app.taskSessionRunner = runner;
			task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(task.tid), ProcessState.Alive));
			runner.installControllableSession(task.tid, fixture.base.session, agent, profile, "");
			fixture.base.session.emitNativeSessionStarted(fixture.sessionId);
			assert(task.agentSessionId.length == 0);
		}
		else
			task.agentSessionId = fixture.sessionId;

		auto snapshot = app.snapshotNativeSessionOwners(candidates);
		assert(snapshot.length == 1 && snapshot[key] == task.tid);

		auto refusal = format!"This conversation is already open in task %d"(task.tid);
		socket.sent = null;
		app.handlePromoteTaskMsg(socket.client, WsMessage(type: WsRequestType.promote_task, tid: fixture.tid, workspace: "local"));
		assert(jsonParse!ErrorMessage(socket.sent[$ - 1]).message
			== refusal);
		assert(app.tasks[fixture.tid].status == TaskStatus.importable);
		auto stored = app.persistence.loadImportableIdentities();
		assert(stored.length == 1 && stored[0].tid == fixture.tid);
		auto entryUpdate = jsonParse!TaskUpdatedMessage(socket.sent[$ - 2]);
		auto entry = entryUpdate.task;
		assert(entry.tid == fixture.tid && entryUpdate.details.import_workspaces.get.length == 0
			&& entryUpdate.details.import_unavailable_reason == "owned");

		foreach (workspace; ["", "local"])
		{
			socket.sent = null;
			fixture.requestHistory(workspace);
			assert(socket.sent.length == 2 && fixture.driverReads == 0);
			auto error = jsonParse!ErrorMessage(socket.sent[1]);
			assert(error.message == refusal && error.operation == "request_history");
		}

		// File-backed offers also refuse replay when the history is already loaded.
		app.tasks[fixture.tid].history.reset(Watermark.none());
		socket.sent = null;
		fixture.requestHistory("");
		assert(socket.sent.length == 2 && jsonParse!ErrorMessage(socket.sent[1]).message == refusal);
		bool rawRefused;
		app.lookupRawSource(fixture.tid, 0, (RawSourceLookupResult result) {
			assert(result.status == RawSourceLookupStatus.importOfferOwned);
			rawRefused = true;
		});
		assert(rawRefused);

		if (live)
		{
			shuttingDown = true;
			fixture.base.session.exitsOnClose = true;
			app.taskSessionRunner.shutdownSessions();
			drainNextTicks();
			assert(app.taskSessionRunner.sessionForTask(task.tid) is null);
			assert(app.snapshotNativeSessionOwners(candidates).length == 0);
		}
	}
}

@("Live native ownership updates an existing import offer through bind, save and exit")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	foreach (persisted; [false, true])
	{
		auto scratch = TestDir("import-ownership-publication");
		auto fixture = new CodexOfferFixture(scratch.path);
		scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto socket = fixture.base.socket;
		auto task = &app.tasks[fixture.base.tid];
		task.agentName = "test";
		auto agent = app.taskAgent(task).require();
		auto host = app.taskSessionRunner.host_;
		configureControllableSessionHost(host, agent);
		host.setAgentSessionId = &app.persistence.setAgentSessionId;
		host.nativeSessionOwnershipChanged = &app.publishImportOwnershipChange;
		host.hasPendingChildQuestion = (int) => false;
		host.transitionTaskFrom = &app.transitionTask;
		host.recordChildTerminal = (int) => false;
		host.appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {};
		auto runner = makeTestTaskSessionRunner(host);
		app.taskSessionRunner = runner;
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(task.tid), ProcessState.Alive));
		auto session = fixture.base.session;
		runner.installControllableSession(task.tid, session, agent,
			NativeHistoryProfile(AgentDriver.codex, fixture.profileRoot), "");

		assert(app.taskList.publisher.detailsFor(fixture.tid).import_workspaces.get == ["local"]);
		socket.sent = null;
		session.emitNativeSessionStarted(fixture.sessionId);
		app.taskList.publisher.flush();
		assert(task.agentSessionId.length == 0);
		fixture.assertTaskFrames([CodexOfferFixture.TaskFrame("task_updated", fixture.tid)]);
		auto boundUpdate = jsonParse!TaskUpdatedMessage(socket.sent[0]);
		auto bound = boundUpdate.task;
		assert(boundUpdate.details.import_workspaces.get.length == 0 && boundUpdate.details.import_unavailable_reason == "owned");

		socket.sent = null;
		if (persisted)
		{
			session.emitNativeSessionPersisted(fixture.sessionId);
			assert(task.agentSessionId == fixture.sessionId);
			assert(socket.sent.length == 0);
		}

		bool exitSettled;
		task.killPromise = new Promise!ProcessState;
		task.killPromise.then((ProcessState state) {
			assert(state == ProcessState.Dead);
			exitSettled = true;
		}).ignoreResult();
		session.deliverServerExit(1);
		drainNextTicks();
		assert(exitSettled);
		assert(runner.sessionForTask(task.tid) is null);
		auto details = app.taskList.publisher.detailsFor(fixture.tid);
		if (persisted)
			assert(details.import_unavailable_reason == "owned");
		else
		{
			import std.algorithm : filter, map, find;
			auto releasedUpdate = socket.sent.filter!(frame => jsonParse!TestPublicationProbe(frame).type == "task_updated")
				.map!(frame => jsonParse!TaskUpdatedMessage(frame))
				.find!(frame => frame.task.tid == fixture.tid).front;
			auto released = releasedUpdate.task;
			assert(released.tid == fixture.tid && releasedUpdate.details.import_workspaces.get == ["local"]);
			assert(releasedUpdate.details.import_unavailable_reason == "none");
		}
	}
}

@("An unchanged importable rescan preserves the task and history silently")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto queue = app.tasks[tid].processQueue;
	auto generation = app.tasks[tid].history.generation;
	auto createdAt = app.tasks[tid].createdAt;
	auto rows = app.persistence.loadTasks();
	auto count = app.tasks.length;

	fixture.reconcile(2, [fixture.specFor(2)]);

	assert(app.tasks.length == count && app.persistence.loadTasks() == rows);
	assert(app.tasks[tid].processQueue is queue && app.tasks[tid].createdAt == createdAt);
	assert(app.tasks[tid].history.generation == generation);
	assert(app.importableScanRecords_[tid].scanGeneration == 2);
	assert(app.resolveTaskHistory(tid).kind == TaskHistoryResolutionKind.access);
	fixture.assertTaskFrames([]);
}

@("Changed importable metadata is persisted and broadcast on the existing task")
unittest
{
	import std.algorithm : find;
	alias TaskFrame = CodexOfferFixture.TaskFrame;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto createdAt = app.tasks[tid].createdAt;
	auto spec = fixture.specFor(2);
	spec.title = "Updated Codex thread";
	spec.lastActive++;
	spec.projectPath = buildPath(root, "other-project");
	mkdirRecurse(spec.projectPath);

	fixture.reconcile(2, [spec]);

	auto rows = app.persistence.loadTasks().find!(row => row.tid == tid);
	assert(rows.length > 0);
	auto row = rows[0];
	auto task = &app.tasks[tid];
	assert(task.title == spec.title && task.lastActive == spec.lastActive
		&& task.projectPath == spec.projectPath && task.createdAt == createdAt);
	assert(row.title == spec.title && row.lastActive == spec.lastActive
		&& row.projectPath == spec.projectPath && row.createdAt == createdAt);
	fixture.assertTaskFrames([TaskFrame("task_updated", tid)]);
}

@("Changed importable locator announces a deferred history reset")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto generation = app.tasks[tid].history.generation;
	auto spec = fixture.specFor(2);
	spec.scanRecord.discovered.mtime++;

	fixture.reconcile(2, [spec]);

	auto history = &app.tasks[tid].history();
	assert(history.generation == generation + 1);
	assert(history.watermark == historyWatermark(app.resolveTaskHistory(tid).requireAccess()));
	fixture.assertTaskFrames([CodexOfferFixture.TaskFrame("task_reload", tid)]);
}

@("Changed importable locator reloads history that was already requested")
unittest
{
	alias TaskFrame = CodexOfferFixture.TaskFrame;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	fixture.requestHistory();
	assert(fixture.driverReads == 1 && fixture.app.tasks[tid].history.isLoaded);
	fixture.base.socket.sent = null;
	auto spec = fixture.specFor(2);
	spec.scanRecord.discovered.mtime++;

	fixture.reconcile(2, [spec]);

	auto history = &fixture.app.tasks[tid].history();
	assert(!history.isLoaded && !history.isLoading && history.watermark.isDeferred);
	fixture.assertTaskFrames([TaskFrame("task_reload", tid)]);

	fixture.requestHistory();
	assert(fixture.driverReads == 2 && history.isLoaded);
}

@("In-flight import preview retries validate the current workspace")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	fixture.firstRead = new Promise!DriverHistory;
	auto disconnected = new TestWebSocket;
	scope (exit)
		disconnected.disconnectIfConnected("test complete", DisconnectType.requested);
	disconnected.client = app.clientHub.register(disconnected);
	disconnected.handleDisconnect = (reason, type) => app.clientHub.unregister(disconnected.client);
	app.handleWsMessage(disconnected.client, toJson(RequestHistory(tid: tid, workspace: "local")));
	fixture.requestHistory();
	assert(fixture.driverReads == 1 && app.tasks[tid].history.isLoading);

	auto spec = fixture.specFor(2);
	spec.scanRecord.discovered.mtime++;
	spec.scanRecord.producingContexts = [ConfiguredNativeHistoryContext("test", "remaining", "", false)];
	app.runtimeState.testConfig.workspaces[0].name = "remaining";
	app.discoveryService.workspacesInfo[0].name = "remaining";
	fixture.reconcile(2, [spec]);
	assert(!app.tasks[tid].history.isLoaded && !app.tasks[tid].history.isLoading);
	auto frames = fixture.base.socket.sent;
	assert(frames.length == 2, toJson(frames));
	auto update = jsonParse!TaskUpdatedMessage(frames[0]);
	assert(update.type == "task_updated" && update.task.tid == tid
		&& update.details.import_workspaces.get == ["remaining"]);
	auto reload = jsonParse!TaskReloadMessage(frames[1]);
	assert(reload.type == "task_reload" && reload.tid == tid);
	fixture.base.socket.sent = null;
	assert(disconnected.state == ConnectionState.connected);
	disconnected.disconnect("preview waiter disconnected", DisconnectType.requested);

	fixture.firstRead.fulfill(DriverHistory([TranslatedEvent(CodexOfferFixture.retainedEvent, null)], 0));
	drainNextTicks();
	assert(fixture.driverReads == 1 && !app.tasks[tid].history.isLoaded && !app.tasks[tid].history.isLoading);
	assert(disconnected.sent.length == 0);
	frames = fixture.base.socket.sent;
	assert(frames.length == 2, toJson(frames));
	assert(jsonParse!TestPublicationProbe(frames[0]).type == "task_details");
	auto error = jsonParse!ErrorMessage(frames[1]);
	assert(error.type == "error" && error.tid == tid
		&& error.message == "The selected workspace does not contain the import preview checkout");

	fixture.requestHistory("remaining");
	assert(fixture.driverReads == 2 && app.tasks[tid].history.isLoaded);
	assert(fixture.base.socket.sent[$ - 1].canFind(`"type":"task_history_end"`));
}

@("Import offers publish the same Pause refusal that the browser receives")
unittest
{
	auto scratch = TestDir("import-offer-pause");
	auto fixture = new CodexOfferFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto socket = fixture.base.socket;
	auto tid = fixture.tid;
	app.tasks[tid].title = "Import pause refusal fixture";
	app.taskList.publisher.flush();
	auto snapshot = jsonParse!TestCatalogPublication(socket.sent[$ - 1]).task;
	assert(snapshot.tid == tid && snapshot.status == TaskStatus.importable);
	auto reason = snapshot.action_refusals.get.pause.get;
	assert(reason == "Import this session before using task commands");

	app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.pause, tid: tid)));
	auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
	assert(error.type == "error" && error.tid == tid && error.message == reason);
}

@("A mixed importable scan publishes only the new offer")
unittest
{
	import std.algorithm : find;
	alias TaskFrame = CodexOfferFixture.TaskFrame;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto kept = fixture.specFor(2);
	auto added = kept;
	added.scanRecord.key.sessionId = "added-session";
	added.scanRecord.discovered.sessionId = "added-session";
	added.scanRecord.discovered.exactHistoryPath = buildPath(fixture.profileRoot, "sessions", "added.jsonl");
	write(added.scanRecord.discovered.exactHistoryPath, "{}\n");

	fixture.reconcile(2, [kept, added]);

	auto offers = app.persistence.loadImportableIdentities();
	assert(offers.length == 2);
	auto newOffer = offers.find!(offer => offer.sessionId == "added-session");
	assert(newOffer.length > 0);
	auto newTid = newOffer[0].tid;
	assert(newTid != fixture.tid && fixture.tid in app.tasks && newTid in app.tasks);
	assert(app.importableScanRecords_.length == 2);
	assert(app.importableScanRecords_[fixture.tid].scanGeneration == 2
		&& app.importableScanRecords_[newTid].scanGeneration == 2);
	fixture.assertTaskFrames([TaskFrame("task_created", newTid), TaskFrame("task_updated", newTid)]);
}

@("A persisted importable offer keeps its task ID after restart")
unittest
{
	import cydo.workflow.workspace.project_repos : ProjectRepoResolution;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto plain = TestDir("plain-outside-workspace");
	auto root = scratch.path;
	auto path = buildPath(root, "tasks.sqlite");
	auto repo = buildPath(root, "project");
	mkdirRecurse(repo);
	initTestRepo(gitEnv, repo);
	int tid, plainTid;
	ImportableTaskSpec spec;
	{
		auto first = new CodexOfferFixture(root, path);
		scope (exit)
		{
			first.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
			first.app.persistence = Persistence.init;
		}
		tid = first.tid;
		spec = first.specFor(1);
		plainTid = first.app.persistence.createTask("local", plain.path, "test");
	}
	auto fixture = new CodexOfferFixture(root, path, true);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	assert(app.tasks[plainTid].projectPath == plain.path);
	assert(app.projectRepos.lookup(repo) == ProjectRepoResolution(repo, true));
	assert(app.projectRepos.lookup(plain.path) == ProjectRepoResolution(plain.path, false));
	assert(app.tasks[tid].status == TaskStatus.importable);
	assert(app.resolveTaskHistory(tid).kind == TaskHistoryResolutionKind.unavailable);
	assert(!app.tasks[tid].history.isLoaded && !app.tasks[tid].history.isLoading);
	assert(app.tasks[tid].history.watermark == Watermark.unreadable());

	// Publish the restored offer to the attached client before rediscovery.
	auto socket = fixture.base.socket;
	app.taskList.publisher.flush();
	socket.sent = null;
	fixture.reconcile(1, [spec]);
	app.taskList.publisher.flush();

	auto offers = app.persistence.loadImportableIdentities();
	assert(offers.length == 1 && offers[0].tid == tid);
	assert(app.importableScanRecords_[tid].scanGeneration == 1);
	assert(app.tasks[tid].history.watermark == historyWatermark(
		app.resolveTaskHistory(tid).requireAccess()));
	string[] publications;
	foreach (frame; socket.sent)
	{
		auto type = jsonParse!TestPublicationProbe(frame).type;
		if (type == "task_updated")
		{
			auto update = jsonParse!TaskUpdatedMessage(frame);
			if (update.task.tid != tid)
				continue;
			assert(update.details.import_workspaces.get == ["local"], frame);
			publications ~= type;
		}
		else if (type == "task_reload" && jsonParse!TaskReloadMessage(frame).tid == tid)
			publications ~= type;
	}
	assert(publications == ["task_updated", "task_reload"],
		"Expected the import destination update before the offer reload. Frames: " ~ toJson(socket.sent));
}

@("The same importable session under a changed profile gets a new task ID")
unittest
{
	alias TaskFrame = CodexOfferFixture.TaskFrame;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto spec = fixture.specFor(2);
	auto profileRoot = buildPath(root, "other-profile");
	auto sessions = buildPath(profileRoot, "sessions");
	mkdirRecurse(sessions);
	spec.scanRecord.key.profileRoot = profileRoot;
	spec.scanRecord.discovered.exactHistoryPath = buildPath(sessions, "rollout.jsonl");
	write(spec.scanRecord.discovered.exactHistoryPath, "{}\n");
	app.runtimeState.testConfig.agents["test"].sandbox.env["CODEX_HOME"] = profileRoot;

	fixture.reconcile(2, [spec]);

	auto offers = app.persistence.loadImportableIdentities();
	assert(offers.length == 1);
	auto newTid = offers[0].tid;
	assert(newTid != fixture.tid && offers[0].profileRoot == profileRoot
		&& offers[0].sessionId == fixture.sessionId);
	assert(fixture.tid !in app.tasks && fixture.tid !in app.importableScanRecords_
		&& newTid in app.tasks);
	fixture.assertTaskFrames([
		TaskFrame("task_deleted", fixture.tid), TaskFrame("task_created", newTid),
		TaskFrame("task_updated", newTid),
	]);
}

@("An importable rescan leaves a promoted task in place")
unittest
{
	import std.algorithm : find;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.handleWsMessage(fixture.base.socket.client,
		toJson(WsMessage(type: WsRequestType.promote_task, tid: tid, workspace: "local")));
	assert(app.tasks[tid].status == TaskStatus.completed);
	app.taskList.publisher.flush();
	fixture.base.socket.sent = null;

	fixture.reconcile(2, []);

	assert(app.tasks[tid].status == TaskStatus.completed);
	auto rows = app.persistence.loadTasks().find!(row => row.tid == tid);
	assert(rows.length > 0 && rows[0].status == "completed");
	fixture.assertTaskFrames([]);
}

@("Stale importable scans leave committed offers untouched")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	fixture.reconcile(2, [fixture.specFor(2)]);
	auto rows = app.persistence.loadTasks();
	auto tid = fixture.tid;
	auto original = app.importableScanRecords_[tid];
	auto originalTitle = app.tasks[tid].title;
	auto stale = fixture.specFor(1);
	stale.title = "Stale title";

	app.withTaskMutationTransaction(() {
		assert(app.reconcileImportableTasks(1, [stale]) is null);
	});

	assert(app.persistence.loadTasks() == rows);
	assert(app.tasks.length == rows.length && app.tasks[tid].title == originalTitle);
	assert(app.importableScanRecords_.length == 1 && app.importableScanRecords_[tid] == original);
	fixture.assertTaskFrames([]);
}

@("Invalid history bounds leave an in-flight replay undisturbed")
unittest
{
	import cydo.protocol : ResumePoint;
	import std.algorithm : any;
	import std.exception : assertThrown;

	auto scratch = TestDir("a");
	auto fixture = new CodexOfferFixture(scratch.path);
	auto reader = fixture.base.socket;
	scope (exit) reader.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	fixture.blockedRead = new Promise!DriverHistory;
	app.handleRequestHistory(reader.client, RequestHistory(tid: tid, workspace: "local"));

	foreach (request; [
		RequestHistory(tid: tid, max_events: -1),
		RequestHistory(tid: tid, start_before: -1),
		RequestHistory(tid: tid, resume: Nullable!ResumePoint(ResumePoint(epoch: serverEpoch(), length: 1, window_start: -1))),
		RequestHistory(tid: tid, resume: Nullable!ResumePoint(ResumePoint(epoch: serverEpoch(), length: 1, window_start: 2))),
	])
		assertThrown(app.handleRequestHistory(reader.client, request));
	assert(fixture.driverReads == 1 && reader.sent.length == 0);

	fixture.blockedRead.fulfill(DriverHistory.init);
	drainNextTicks();
	assert(reader.sent.length > 0);
	assert(reader.sent.count!(frame => frame.canFind(`"type":"task_history_end"`)) == 1);
	assert(!reader.sent.any!(frame => frame.canFind(`"type":"error"`)));
}

@("A failed driver read preserves buffered frame order and recipients")
unittest
{
	import std.json : parseJSON;

	auto scratch = TestDir("a");
	auto fixture = new CodexOfferFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto reader = fixture.base.socket;
	auto subscriber = new TestWebSocket();
	scope (exit) subscriber.disconnectIfConnected("test complete", DisconnectType.requested);
	auto observer = new TestWebSocket();
	scope (exit) observer.disconnectIfConnected("test complete", DisconnectType.requested);
	auto outsider = new TestWebSocket();
	scope (exit) outsider.disconnectIfConnected("test complete", DisconnectType.requested);
	auto origin = new TestWebSocket();
	scope (exit) origin.disconnectIfConnected("test complete", DisconnectType.requested);
	foreach (socket; [subscriber, observer, outsider, origin])
		registerTestWebSocket(app, socket);
	auto tid = fixture.tid;
	app.clientHub.subscribe(subscriber.client, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);
	app.clientHub.subscribe(observer.client, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);

	fixture.blockedRead = new Promise!DriverHistory;
	auto request = format!`{"type":"request_history","tid":%d,"workspace":"local"}`(tid);
	app.handleWsMessage(reader.client, request);
	app.tasks[tid].status = TaskStatus.active;
	app.handleWsMessage(subscriber.client, request);
	enum nonce = "00000000-0000-4000-8000-000000000001";
	app.historyPipeline.appendUnconfirmedUserMessage(tid,
		[ContentBlock("text", "accepted")], null, null, nonce, null, nonce, true);
	app.historyPipeline.appendAndBroadcastTaskEvent(tid,
		TranslatedEvent(CodexOfferFixture.retainedEvent, null));
	assert(fixture.driverReads == 1 && app.tasks[tid].history.isLoading);
	foreach (socket; [reader, subscriber, observer, outsider, origin])
		assert(socket.sent.length == 0);

	fixture.blockedRead.reject(new Exception("test driver read failure"));
	drainNextTicks();

	string[] summarize(string[] sent)
	{
		import std.conv : to;
		string[] result;
		foreach (payload; sent)
		{
			if (jsonParse!TestPublicationProbe(payload).isCatalogUpdate)
				continue;
			auto frame = parseJSON(payload);
			if (auto seq = "seq" in frame)
				result ~= seq.integer.to!string;
			else if (auto type = "type" in frame)
				result ~= type.str;
		}
		return result;
	}
	assert(summarize(subscriber.sent) ==
		["task_details", "task_history_start", "0", "1", "2", "task_state", "task_history_end"], toJson(subscriber.sent));
	assert(summarize(outsider.sent).length == 0 && summarize(origin.sent).length == 0);
	assert(summarize(observer.sent) == ["0", "1", "2"]);
}

@("Deleting an importable offer settles its blocked history requests")
unittest
{
	import cydo.protocol : TaskHistoryEndMessage;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto socket = fixture.base.socket;
	auto app = fixture.app;
	fixture.blockedRead = new Promise!DriverHistory;
	socket.sent.length = 0;
	auto request = format!`{"type":"request_history","tid":%d,"workspace":"local"}`(fixture.tid);
	app.handleWsMessage(socket.client, request);
	app.handleWsMessage(socket.client, request);
	assert(fixture.driverReads == 1 && socket.sent.length == 0);

	ImportableReconciliationCommit publish;
	app.withTaskMutationTransaction(() {
		publish = app.reconcileImportableTasks(2, []);
	});
	publish();
	assert(fixture.tid !in app.tasks);
	assert(socket.sent.length == 3, "Deletion must settle the active and queued requests");
	auto deleted = jsonParse!TaskDeletedMessage(socket.sent[0]);
	assert(deleted.type == "task_deleted" && deleted.tid == fixture.tid);
	foreach (frame; socket.sent[1 .. 3])
	{
		auto reply = jsonParse!ErrorMessage(frame);
		assert(reply.type == "error" && reply.tid == fixture.tid && reply.operation == "request_history");
	}

	// The client sent this request before it received task_deleted.
	app.handleWsMessage(socket.client, request);
	assert(socket.sent.length == 4 && fixture.driverReads == 1);
	auto crossing = jsonParse!ErrorMessage(socket.sent[3]);
	assert(crossing.type == "error" && crossing.tid == fixture.tid && crossing.operation == "request_history");

	fixture.blockedRead.fulfill(DriverHistory([TranslatedEvent(CodexOfferFixture.retainedEvent, null)], 0));
	drainNextTicks();
	assert(socket.sent.length == 4, "The late driver read must not send a duplicate reply");

	auto nextTid = fixture.base.tid;
	app.tasks[nextTid].history.reset(Watermark.none());
	app.handleWsMessage(socket.client, format!`{"type":"request_history","tid":%d}`(nextTid));
	auto survivor = jsonParse!TaskHistoryEndMessage(socket.sent[$ - 1]);
	assert(survivor.type == "task_history_end" && survivor.tid == nextTid);
}

@("Rolling back importable reconciliation emits no draft audit logs")
unittest
{
	import std.algorithm : any;
	import std.conv : to;
	import std.exception : assertThrown;

	class AbortReconciliation : Exception
	{
		this() { super("Abort reconciliation"); }
	}

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto spec = fixture.specFor(2);
	auto originalTitle = spec.title;
	spec.title = "Updated during reconciliation";
	auto added = spec;
	added.scanRecord.key.sessionId = "added-session";
	added.scanRecord.discovered.sessionId = "added-session";
	auto originalRows = app.persistence.loadTasks();

	auto previousLogger = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLogger;
	auto logger = new DraftTestLogger;
	stdThreadLocalLog = logger;

	assertThrown!AbortReconciliation(app.withTaskMutationTransaction(() {
		auto publish = app.reconcileImportableTasks(2, [spec, added]);
		assert(publish !is null);
		auto staged = app.persistence.loadTasks();
		assert(staged.any!(row => row.tid == fixture.tid && row.title == spec.title));
		assert(staged.any!(row => row.status == "importable" && row.tid != fixture.tid));
		throw new AbortReconciliation;
	}));

	assert(app.persistence.loadTasks() == originalRows);
	assert(app.tasks.length == originalRows.length && app.tasks[fixture.tid].title == originalTitle);
	assert(app.importableScanRecords_.length == 1
		&& app.importableScanRecords_[fixture.tid].scanGeneration == 1);
	fixture.assertTaskFrames([]);
	assert(fixture.base.socket.sent.length == 0);
	assert(logger.writes.length == 0, logger.writes.to!string);
}

@("Refreshing importable tasks logs draft creation and deletion")
unittest
{
	import std.algorithm : any;
	import std.conv : to;

	auto previousLogger = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLogger;
	auto logger = new DraftTestLogger;
	stdThreadLocalLog = logger;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;

	ImportableReconciliationCommit publish;
	app.withTaskMutationTransaction(() {
		publish = app.reconcileImportableTasks(2, []);
	});
	assert(logger.writes.length == 1, "Draft deletion must be audited during publication");
	assert(fixture.tid in app.tasks);
	publish();
	assert(fixture.tid !in app.tasks && fixture.tid !in app.importableScanRecords_);
	assert(!app.persistence.loadTasks().any!(row => row.tid == fixture.tid));
	fixture.assertTaskFrames([CodexOfferFixture.TaskFrame("task_deleted", fixture.tid)]);
	assert(logger.writes == [
		format!"draft-write tid=%d status=importable site=importable-create old_len=0 old_hash=e3b0c442 new_len=0 new_hash=e3b0c442"(fixture.tid),
		format!"draft-write tid=%d status=importable site=importable-refresh-delete old_len=0 old_hash=e3b0c442 new_len=0 new_hash=e3b0c442"(fixture.tid),
	], logger.writes.to!string);
}

unittest
{
	import cydo.protocol : HistoryOperationsMessage;
	import cydo.protocol : HistoryOperationMechanism;

	auto rootScratch = TestDir("a");
	auto root = rootScratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto socket = fixture.base.socket;
	auto tid = fixture.tid;
	auto agent = app.taskSessionRunner.taskAgent(tid);
	auto operations = app.historyOperationsPublisher.forTask(tid);
	assert(operations == HistoryOperations.init);
	app.clientHub.subscribe(socket.client, tid, Nullable!HistoryOperations(operations), app.tasks[tid].history.deliveryGeneration);

	app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.promote_task,
		tid: tid, workspace: "local")));
	drainNextTicks();

	auto updated = jsonParse!HistoryOperationsMessage(socket.sent[$ - 1]);
	assert(updated.type == "history_operations" && updated.tid == tid);
	assert(updated.history_operations.undo.user == HistoryOperationMechanism.codex_native);
}

unittest
{
	import std.conv : to;
	import std.json : parseJSON;

	auto gitEnv = testGitEnvironment();
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-commands");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	auto socket = fixture.base.socket;
	auto message = WsMessage(tid: fixture.tid, workspace: "local");
	enum sendNonce = "00000000-0000-4000-8000-000000000094";
	auto beforeSend = socket.sent.length;
	auto send = testSealDraft(app, fixture.tid, "not admitted", sendNonce);
	app.handleWsMessage(socket.client, toJson(send));
	assert(socket.sent.length == beforeSend + 1);
	assertTaskWriteResult(socket.sent[$ - 1], send, "Import this session before using task commands");
	foreach (command; ["create_task", "resume", "interrupt", "unsend_message", "send_now",
		"background_tool_call", "compact_task", "close_stdin", "kill", "dismiss_attention", "fork_task", "undo_task",
		"edit_message", "edit_raw_event", "set_archived", "set_draft", "delete_task",
		"ask_user_response", "set_ask_user_draft", "set_permission_draft", "set_agent_dialog_draft", "permission_prompt_response", "permission_prompt_cancel_timeout",
		"approve_retry", "refresh_workspaces",
		"set_task_title", "set_task_type", "set_entry_point", "set_agent_name", "request_task_types"])
	{
		message.type = to!WsRequestType(command);
		message.scope_ = command == "kill" ? Nullable!KillScope(KillScope.task) : Nullable!KillScope.init;
		message.content = command == "set_draft" ? JSONFragment(`""`)
			: command == "set_archived" ? JSONFragment(`"true"`) : JSONFragment.init;
		foreach (dryRun; command == "undo_task" ? [false, true] : [false])
		{
			message.dry_run = dryRun;
			const correlatedWrite = command == "set_entry_point" || command == "set_agent_name"
				|| command == "set_task_title" || command == "set_task_type"
				|| command == "ask_user_response" || command == "permission_prompt_response" || command == "send_now";
			message.correlation_id = command == "undo_task" ? "offer-undo"
				: command == "send_now" ? "offer-send-now"
				: correlatedWrite ? "settings-test" : null;
			message.item_id = command == "send_now" ? sendNonce : null;
			auto before = socket.sent.length;
			app.handleWsMessage(socket.client, toJson(message));
			assert(socket.sent.length == before + 1, command);
			if (correlatedWrite)
			{
				assertTaskWriteResult(socket.sent[$ - 1], message, "Import this session before using task commands");
				continue;
			}
			auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
			assert(error.type == "error" && error.tid == fixture.tid
				&& error.message == "Import this session before using task commands", command);
			if (command == "undo_task")
				assert(error.operation == (dryRun ? "undo_preview" : "undo")
					&& error.correlation_id == "offer-undo");
			else
			{
				auto fields = parseJSON(socket.sent[$ - 1]).object;
				assert("operation" !in fields && error.correlation_id == message.correlation_id, command);
			}
		}
	}
	foreach (dryRun; [true, false])
	{
		auto before = socket.sent.length;
		assertThrown(app.handleWsMessage(socket.client, `{"type":"undo_task","tid":`
			~ to!string(fixture.tid) ~ `,"unexpected_field":true,"dry_run":`
			~ to!string(dryRun) ~ `,"correlation_id":"malformed-undo"}`));
		assert(socket.sent.length == before);
	}

	assert(task.status == TaskStatus.importable && fixture.driverReads == 0);

	app.handleWsMessage(socket.client, `{"type":"request_history","tid":`
		~ to!string(fixture.tid) ~ `,"workspace":"local"}`);
	drainNextTicks();
	assert(fixture.driverReads == 1 && task.history.isLoaded);
	assert(socket.sent[$ - 1].canFind(`"type":"task_history_end"`));
	bool readRaw;
	app.lookupRawSource(fixture.tid, 0, (RawSourceLookupResult result) {
		assert(result.status == RawSourceLookupStatus.ok && result.raw is null);
		readRaw = true;
	});
	assert(readRaw && fixture.driverReads == 1);

	message.type = WsRequestType.promote_task;
	message.correlation_id = null;
	app.handleWsMessage(socket.client, toJson(message));
	assert(task.status == TaskStatus.completed && task.workspace == "local");

	assert(task.description.length == 0);
	auto importedTitle = task.title;
	assert(importedTitle.length > 0);
	app.taskList.publisher.flush();
	auto before = socket.sent.length;
	app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.set_task_title, correlation_id: "settings-test",
		tid: fixture.tid, title: "")));
	assert(socket.sent.length == before + 1);
	auto error = jsonParse!TaskWriteResultMessage(socket.sent[$ - 1]);
	assert(error.tid == fixture.tid && error.error == "Title cannot be empty after a task has started");
	assert(task.title == importedTitle);
	foreach (row; app.persistence.loadTasks())
		if (row.tid == fixture.tid)
			assert(row.title == importedTitle);
}

unittest
{
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-history");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto resolution = fixture.app.resolveTaskHistory(fixture.tid);
	assert(resolution.kind == TaskHistoryResolutionKind.access);
	auto access = resolution.requireAccess();
	assert(access.isDriverServed, "A discovered Codex offer must resolve history through the driver");
	assert(access.sessionId == fixture.sessionId && access.profile.root == fixture.profileRoot);
	assert(fixture.app.tasks[fixture.tid].history.isDriverServed,
		"The offer's history store must match its driver-served access");
}

unittest
{
	import std.exception : assertThrown;

	auto gitEnv = testGitEnvironment();
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-selected-workspace");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	auto other = app.runtimeState.testConfig.workspaces[0];
	other.name = "other";
	other.sandbox.env["CODEX_HOME"] = buildPath(root, "other-profile");
	app.runtimeState.testConfig.workspaces = [other, app.runtimeState.testConfig.workspaces[0]];
	auto projects = app.discoveryService.workspacesInfo[0].projects;
	app.discoveryService.workspacesInfo = [WorkspaceInfo("other", projects),
		app.discoveryService.workspacesInfo[0]];

	assert(app.taskLaunchAvailability(*task).importDestinations.get == ["local"]);
	{
		auto workspaces = app.runtimeState.testConfig.workspaces;
		auto record = fixture.tid in app.importableScanRecords_;
		auto producingContexts = record.producingContexts;
		scope (exit)
		{
			app.runtimeState.testConfig.workspaces = workspaces;
			record.producingContexts = producingContexts;
		}
		record.producingContexts ~= ConfiguredNativeHistoryContext("test", "", "", false);
		app.runtimeState.testConfig.workspaces = [other];
		auto availability = app.taskLaunchAvailability(*task);
		assert(availability.importDestinations.get.length == 0);
		assert(availability.importUnavailableReason == "profile_mismatch_only");

		auto undiscovered = workspaces[1];
		undiscovered.name = "undiscovered";
		app.runtimeState.testConfig.workspaces ~= undiscovered;
		availability = app.taskLaunchAvailability(*task);
		assert(availability.importDestinations.get.length == 0);
		assert(availability.importUnavailableReason == "other");
	}

	auto access = app.resolveImportPreview(*task, "local");
	assert(access.previewWorkspace.get == "local" && access.profile.root == fixture.profileRoot);
	assertThrown!Exception(app.resolveImportPreview(*task, "other"));

	auto socket = fixture.base.socket;
	auto before = socket.sent.length;
	app.handleRequestHistory(socket.client, RequestHistory(tid: fixture.tid, workspace: "local"));
	app.handleRequestHistory(socket.client, RequestHistory(tid: fixture.tid, workspace: "other"));
	assert(socket.sent.length == before, "The rejection must wait for the older preview bundle");
	drainNextTicks();
	assert(jsonParse!TaskHistoryEndMessage(socket.sent[$ - 3]).type == "task_history_end");
	auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
	assert(error.tid == fixture.tid && error.operation == "request_history");

	app.handlePromoteTaskMsg(socket.client, WsMessage(type: WsRequestType.promote_task, tid: fixture.tid, workspace: "other"));
	error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
	assert(error.tid == fixture.tid && error.message.canFind("into workspace 'other'"));
	assert(task.status == TaskStatus.importable && task.workspace == "");
	app.handlePromoteTaskMsg(socket.client, WsMessage(type: WsRequestType.promote_task, tid: fixture.tid, workspace: "local"));
	assert(task.status == TaskStatus.completed && task.workspace == "local");
}

@("Workspace discovery publishes changed import destinations before its notice and workspace list")
unittest
{
	import cydo.protocol : NoticesListMessage;
	import cydo.workflow.discovery.scanner : discoverProjects;
	import cydo.workflow.discovery.service : WorkspaceDiscoveryJob, WorkspaceDiscoveryOutcome;

	auto scratch = TestDir("import-discovery-order");
	auto fixture = new CodexOfferFixture(scratch.path);
	auto app = fixture.app;
	auto socket = fixture.base.socket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);

	auto retained = app.runtimeState.testConfig.workspaces[0];
	retained.name = "retained";
	app.runtimeState.testConfig.workspaces ~= retained;
	app.importableScanRecords_[fixture.tid].producingContexts ~=
		ConfiguredNativeHistoryContext("test", "retained", "", false);
	mkdirRecurse(buildPath(app.tasks[fixture.tid].projectPath, ".git"));
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost(
		runtimeBase: app.runtimeBase,
		admitProjects: (const(string)[] paths) { app.projectRepos.admitBeforeLoop(paths); return resolve(); },
		snapshotTasks: &app.snapshotDiscoveryTasks,
		workspaceMembershipChanged: &app.taskList.markDiscoveryImportOffers,
		broadcastScanStatus: &app.broadcastDiscoveryScanStatus,
		broadcastWorkspaces: &app.broadcastDiscoveryWorkspaces,
		workspacesDiscovered: () {},
		reportDiscoveryFailures: &app.notices.reportDiscoveryFailures,
	), null, (WorkspaceDiscoveryJob[] jobs) {
		auto workspaces = app.runtimeState.testConfig.workspaces;
		assert(jobs.length == workspaces.length);
		WorkspaceDiscoveryOutcome[] outcomes;
		foreach (i, ref workspace; workspaces)
		{
			assert(jobs[i].workspace == workspace.name);
			try
			{
				ProjectInfo[] projects;
				foreach (project; discoverProjects(workspace.root, workspace.name,
					workspace.exclude, workspace.project_discovery))
					projects ~= ProjectInfo(project.name, project.path, false, true);
				outcomes ~= WorkspaceDiscoveryOutcome(workspace.name, true, "", projects);
			}
			catch (Exception e)
				outcomes ~= WorkspaceDiscoveryOutcome(workspace.name, false, e.msg);
		}
		return resolve(outcomes);
	});

	app.discoveryService.discoverWorkspaces(app.config);
	drainNextTicks();
	assert(app.taskList.publisher.detailsFor(fixture.tid).import_workspaces.get == ["local", "retained"]);
	socket.sent = null;

	// The successful workspace still covers the project, so discovery does not
	// restore it as a virtual project in the failed workspace.
	app.runtimeState.testConfig.workspaces[0].project_discovery.is_project =
		"{{ unknown_discovery_function() }}";
	app.discoveryService.discoverWorkspaces(app.config);
	drainNextTicks();

	string[] publications;
	foreach (frame; socket.sent)
	{
		auto type = jsonParse!TestPublicationProbe(frame).type;
		switch (type)
		{
			case "task_updated":
				auto update = jsonParse!TaskUpdatedMessage(frame);
				if (update.task.tid != fixture.tid)
					break;
				assert(update.details.import_workspaces.get == ["retained"], frame);
				publications ~= type;
				break;
			case "notices_list":
				assert("discovery:local" in jsonParse!NoticesListMessage(frame).notices, frame);
				publications ~= type;
				break;
			case "workspaces_list":
				publications ~= type;
				break;
			default:
				break;
		}
	}
	assert(publications == ["task_updated", "notices_list", "workspaces_list"], to!string(publications));
}

@("Config reload updates import destinations when a workspace is removed")
unittest
{
	import cydo.runtime.config : configPath;
	import cydo.runtime.image.converter : UnavailableHeicConverter;
	import cydo.workflow.discovery.service : WorkspaceDiscoveryJob, WorkspaceDiscoveryOutcome;

	auto scratch = TestDir("import-reload");
	auto fixture = new CodexOfferFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	auto socket = fixture.base.socket;

	app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
	app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost.init);
	auto project = ProjectInfo("project", task.projectPath, false, true);
	auto retained = app.runtimeState.testConfig.workspaces[0];
	retained.name = "retained";
	app.taskList.markDiscoveryImportOffers();
	app.broadcastDiscoveryWorkspaces(app.discoveryService.workspacesInfo);
	fixture.assertTaskFrames([]);
	socket.sent = null;
	app.runtimeState.testConfig.workspaces ~= retained;
	app.importableScanRecords_[tid].producingContexts ~=
		ConfiguredNativeHistoryContext("test", "retained", "", false);
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: (const(string)[] paths) { app.projectRepos.admitBeforeLoop(paths); return resolve(); },
		snapshotTasks: &app.snapshotDiscoveryTasks,
		snapshotNativeSessionOwners: &app.snapshotNativeSessionOwners,
		broadcastScanStatus: (bool) {},
		workspaceMembershipChanged: &app.taskList.markDiscoveryImportOffers,
		broadcastWorkspaces: &app.broadcastDiscoveryWorkspaces,
		workspacesDiscovered: () {},
		reportDiscoveryFailures: (string[string]) {},
		reportImportFailures: (ImportFailure[]) {},
	), null, (WorkspaceDiscoveryJob[] jobs) {
		assert(jobs.length == 1 && jobs[0].workspace == "retained");
		WorkspaceDiscoveryOutcome outcome;
		outcome.workspace = "retained";
		outcome.ok = true;
		outcome.projects = [project];
		return resolve([outcome]);
	});
	app.discoveryService.workspacesInfo = [
		WorkspaceInfo("local", [project]), WorkspaceInfo("retained", [project]),
	];
	assert(app.taskLaunchAvailability(*task).importDestinations.get == ["local", "retained"]);
	app.taskList.markDiscoveryImportOffers();
	app.broadcastDiscoveryWorkspaces(app.discoveryService.workspacesInfo);
	fixture.assertTaskFrames([CodexOfferFixture.TaskFrame("task_updated", tid)]);
	socket.sent = null;
	app.taskList.markDiscoveryImportOffers();
	app.broadcastDiscoveryWorkspaces(app.discoveryService.workspacesInfo);
	fixture.assertTaskFrames([]);


	mkdirRecurse(app.configDir);
	write(configPath(app.configDir),
		"default_agent: test\nagents:\n  test:\n    driver: codex\n    sandbox:\n      env:\n"
		~ "        HOME: " ~ toJson(scratch.path) ~ "\n"
		~ "        CODEX_HOME: " ~ toJson(fixture.profileRoot) ~ "\n"
		~ "sandbox: {isolate_filesystem: false, isolate_processes: false, isolate_environment: false}\n"
		~ "workspaces:\n  retained: {root: " ~ toJson(scratch.path) ~ "}\n");
	socket.sent = null;
	reloadConfigAndWaitForCommit(app);
	drainNextTicks();
	bool updated;
	foreach (payload; socket.sent)
	{
		if (jsonParse!TestPublicationProbe(payload).type != "task_updated")
			continue;
		auto entryUpdate = jsonParse!TaskUpdatedMessage(payload);
		auto entry = entryUpdate.task;
		if (entry.tid != tid)
			continue;
		assert(!entry.browse_only && entryUpdate.details.import_workspaces.get == ["retained"], payload);
		updated = true;
	}
	assert(updated, "A destination change must publish even when browse_only stays false");
	drainNextTicks();

	app.handlePromoteTaskMsg(socket.client, WsMessage(type: WsRequestType.promote_task, tid: tid, workspace: "local"));
	assert(jsonParse!ErrorMessage(socket.sent[$ - 1]).message == outsideWorkspaceReason);
	assert(task.status == TaskStatus.importable);
	app.handlePromoteTaskMsg(socket.client, WsMessage(type: WsRequestType.promote_task, tid: tid, workspace: "retained"));
	assert(task.status == TaskStatus.completed && task.workspace == "retained");
}

@("An import refusal publishes the now unavailable offer to every client")
unittest
{
	import std.exception : assertThrown;

	foreach (preview; [false, true])
	{
		auto scratch = TestDir("import-refusal");
		auto fixture = new CodexOfferFixture(scratch.path);
		scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto socket = fixture.base.socket;
		auto observer = new TestWebSocket;
		scope (exit) observer.disconnectIfConnected("test complete", DisconnectType.requested);
		registerTestWebSocket(app, observer);
		fixture.requestHistory();
		socket.sent = null;
		observer.sent = null;
		remove(fixture.rolloutPath);
		auto task = tid in app.tasks;
		if (preview)
			assertThrown!Exception(app.resolveImportPreview(*task, "local"));
		else
		{
			app.handlePromoteTaskMsg(socket.client, WsMessage(type: WsRequestType.promote_task, tid: tid, workspace: "local"));
			assert(jsonParse!ErrorMessage(socket.sent[$ - 1]).message
				== "The imported session history is no longer available");
		}
		app.taskList.publisher.flush();
		assert(task.status == TaskStatus.importable);
		assert(observer.sent.length == 1, toJson(observer.sent));
		auto entryUpdate = jsonParse!TaskUpdatedMessage(observer.sent[0]);
		auto entry = entryUpdate.task;
		assert(entry.tid == tid && entry.browse_only && entryUpdate.details.import_workspaces.get.length == 0
			&& entryUpdate.details.import_unavailable_reason == "other", observer.sent[0]);
		assert(socket.sent[0] == observer.sent[0]);

		observer.sent = null;
		app.taskList.markDiscoveryImportOffers();
		app.broadcastDiscoveryWorkspaces(app.discoveryService.workspacesInfo);
		assert(observer.sent.length == 1);
		assert(jsonParse!TestPublicationProbe(observer.sent[0]).type == "workspaces_list");
	}
}

unittest
{
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-raw-source");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	bool answered;
	fixture.app.lookupRawSource(fixture.tid, 0, (RawSourceLookupResult result) {
		assert(result.status == RawSourceLookupStatus.historyNotLoaded);
		answered = true;
	});
	assert(answered && fixture.driverReads == 0);
}

unittest
{
	auto gitEnv = testGitEnvironment();
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-promotion");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto td = fixture.tid in app.tasks;
	assert(!td.history.isLoaded && !td.history.isLoading);
	WsMessage message;
	message.tid = fixture.tid;
	message.workspace = "local";
	app.handlePromoteTaskMsg(fixture.base.socket.client, message);
	assert(td.status == TaskStatus.completed && td.workspace == "local");

	bool loaded;
	app.historyPipeline.whenHistoryLoaded(fixture.tid, () { loaded = true; });
	drainNextTicks();
	assert(loaded && fixture.driverReads == 1 && td.history.length == 1
		&& (cast(string) td.history[0].unsafeContents).canFind("retained turn"),
		"The first load after promotion must deliver the driver transcript");
}

unittest
{
	import std.file : readText;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-edits");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	size_t editLoads;
	app.taskMutationService = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int tid) => tid in app.tasks,
		historyOwner: &app.taskSessionRunner.historyOwner,
		resolveTaskHistory: &app.resolveTaskHistory,
		ensureHistoryLoaded: (int tid) {
			editLoads++;
			app.tasks[tid].history.load((ulong) => LoadedHistory.init);
		},
	));
	auto socket = fixture.base.socket;
	WsMessage message;
	message.tid = fixture.tid;
	message.anchor = "message-id";
	message.seq = 0;
	app.handleEditMessage(socket.client, message);
	auto messageReply = socket.sent[$ - 1];
	app.handleEditRawEvent(socket.client, message);
	auto eventReply = socket.sent[$ - 1];
	assert(messageReply.canFind("Editing messages is not supported for this agent")
		&& eventReply.canFind("Editing events is not supported for this agent"),
		"Expected both Codex offer edits to be refused: " ~ messageReply ~ " / " ~ eventReply);
	assert(editLoads == 0 && readText(fixture.rolloutPath) == "{}\n");
}

@("request_history resumes an importable preview with full replay")
unittest
{
	auto scratch = TestDir("resume-preview");
	auto fixture = new CodexOfferFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto point = ResumePoint(serverEpoch(), app.tasks[tid].history.generation, 0);
	app.handleWsMessage(fixture.base.socket.client, toJson(RequestHistory(tid: tid,
		resume: Nullable!ResumePoint(point))));
	drainNextTicks();
	assert(jsonParse!TaskHistoryStartMessage(fixture.base.socket.sent[1]).type == "task_history_start");
}

@("Catalog publications reconcile each mutation with the server rows")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.domain.tasks.model : TurnPurpose;
	import cydo.runtime.image.converter : UnavailableHeicConverter;
	import std.file : readText;

	auto scratch = TestDir("a");
	auto offer = new CodexOfferFixture(scratch.path);
	auto fixture = offer.base;
	auto app = fixture.app;
	auto socket = fixture.socket;
	scope (exit) socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);
	app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
	app.derivedTextJobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => tid in app.tasks,
	));
	app.tasks[fixture.tid].agentName = "test";

	auto tid = fixture.tid;
	auto child = app.persistence.createTask();
	app.tasks[child] = TaskData(child, app.tasks[tid].workspace, app.tasks[tid].projectPath);
	app.tasks[child].parentTid = tid;
	app.taskList.publisher.flush();
	socket.sent = null;

	CatalogPublicationModel model;
	foreach (row; app.taskList.buildCurrentTaskListRows(app.tasks.keys, socket.client))
		model.rows[row.tid] = row;

	void reconcile(string mutation)
	{
		drainNextTicksAndDueTimers();
		foreach (frame; socket.sent)
			model.replay(frame);
		socket.sent = null;
		model.assertMatches(app.taskList.buildCurrentTaskListRows(app.tasks.keys, socket.client), mutation);
	}

	auto claim = app.tasks[tid].claimTurn(TurnPurpose.mainWork);
	reconcile("turn ledger claim");
	assert(model.rows[tid].isProcessing);
	assert(app.tasks[tid].releaseTurn(claim));
	reconcile("turn ledger release");
	assert(!model.rows[tid].isProcessing);

	app.taskSettings.setTaskTitle(socket.client, WsMessage(type: WsRequestType.set_task_title, tid: tid, title: "Renamed"));
	reconcile("title");
	assert(model.rows[tid].title == "Renamed");

	app.draftSync.setDraft(socket.client, WsMessage(type: WsRequestType.set_draft, tid: tid,
		base_rev: Nullable!long(app.tasks[tid].draftRev),
		content: JSONFragment(toJson("Revised draft"))));
	reconcile("draft text");
	assert(model.rows[tid].draft == "Revised draft");

	auto image = fixture.uploadTestDraftPng(tid, "00000000-0000-4000-8000-000000000201");
	reconcile("draft image");
	assert(model.rows[tid].draft_images == [image]);

	auto previousActivity = model.rows[offer.tid].last_active;
	auto spec = offer.specFor(2);
	spec.lastActive += 10_000_000; // One second in D stdTime, visible in wire milliseconds.
	offer.reconcile(2, [spec]);
	reconcile("last active");
	assert(model.rows[offer.tid].last_active > previousActivity);

	assert(!model.rows[offer.tid].browse_only);
	auto rollout = readText(offer.rolloutPath);
	remove(offer.rolloutPath);
	app.taskList.markDiscoveryImportOffers();
	app.broadcastDiscoveryWorkspaces(app.discoveryService.workspacesInfo);
	reconcile("availability loss");
	assert(model.rows[offer.tid].browse_only);

	write(offer.rolloutPath, rollout);
	app.taskList.markDiscoveryImportOffers();
	app.broadcastDiscoveryWorkspaces(app.discoveryService.workspacesInfo);
	reconcile("availability restored");
	assert(!model.rows[offer.tid].browse_only);

	assert(model.rows[offer.tid].workspace.length == 0);
	app.handlePromoteTaskMsg(socket.client, WsMessage(type: WsRequestType.promote_task, tid: offer.tid, workspace: "local"));
	reconcile("promotion");
	assert(model.rows[offer.tid].workspace == "local" && model.rows[offer.tid].project_path == spec.projectPath);

	auto stoppedRunner = app.taskSessionRunner;
	auto gatedRunner = new GatedSubmissionRunner(app, fixture.session, true);
	app.taskSessionRunner = gatedRunner;
	gatedRunner.makeProcessQueueSF(tid)(ProcessState.Alive).ignoreResult();
	app.openToolCalls(tid);
	app.tasks[tid].observeTurn();
	auto beforeTool = app.tasks[tid].lastActive;
	app.workflowTools.dispatchTool("Task", format!"%d"(tid), "catalog-activity", JSONFragment(`{"tasks":[]}`),
		new ToolCallCancellation).ignoreResult();
	drainNextTicksAndDueTimers();
	reconcile("MCP admission last active");
	assert(app.tasks[tid].lastActive > beforeTool);
	app.closeToolCalls(tid);
	app.taskLifecycle.transitionTask(tid, TaskStatus.active, TaskStatus.alive);
	reconcile("live lifecycle");
	assert(model.rows[tid].alive && model.rows[tid].status == TaskStatus.alive);
	fixture.session.deliverServerExit(0);
	app.taskSessionRunner = stoppedRunner;

	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		sharedTmpBase: scratch.path,
		tryGetTask: &app.tryGetArchiveTask,
		snapshotTasks: &app.snapshotArchiveTasks,
		tryTaskDir: (int taskId, string workspace, string projectPath) => "",
		updateTaskState: &app.updateArchiveTaskState,
		persistArchived: (int taskId, bool archived) => app.persistence.setArchived(taskId, archived),
		sendError: (Client, int, string message) { assert(false, message); },
		markArchiveQueued: &app.markArchiveQueued,
		pendingBatchParent: (int) => 0,
	), new TreeTurns, plan => resolve(plan.goal));
	foreach (archived; [true, false])
	{
		app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.set_archived, tid: tid,
			content: JSONFragment(toJson(archived ? "true" : "false")))));
		drainNextTicksAndDueTimers();
		reconcile(archived ? "archive" : "unarchive");
		assert(model.rows[tid].archived == archived && !model.rows[tid].archiving);
	}

	app.taskCreation.createTask(socket.client, WsMessage(type: WsRequestType.create_task, workspace: "local",
		project_path: spec.projectPath, agent_name: "test", entry_point: "blank", title: "Created draft"));
	drainNextTicksAndDueTimers();
	assert(socket.sent.length == 3);
	auto created = jsonParse!TaskCreatedMessage(socket.sent[0]);
	assert(created.type == "task_created");
	assert(jsonParse!(CatalogPublicationModel.FrameHeader)(socket.sent[1]).type == "focus_hint");
	auto update = jsonParse!TaskUpdatedMessage(socket.sent[2]);
	assert(update.type == "task_updated" && update.task.tid == created.tid);
	reconcile("creation");
	assert(model.rows[created.tid].status == TaskStatus.pending && model.rows[created.tid].title == "Created draft");

	app.handleDeleteTaskMsg(WsMessage(type: WsRequestType.delete_task, tid: created.tid));
	reconcile("deletion");
	assert(created.tid !in model.rows);
}

@("An ancestor archive immediately sees a sleeping child")
unittest
{
	auto scratch = TestDir("archive-running-observer");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	(cast(GatedSubmissionRunner) app.taskSessionRunner).binding.session = null;
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: &app.tryGetArchiveTask,
		runningWorkChanged: &app.taskList.catalogChanged,
	), new TreeTurns);

	auto child = app.persistence.createTask("local", scratch.path);
	app.tasks[child] = TaskData(child, "local", scratch.path);
	app.tasks[child].parentTid = tid;
	app.tasks[child].status = TaskStatus.sleeping;
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.set_archived, tid: tid, content: JSONFragment(`"true"`))));
	auto reply = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(reply.tid == tid && reply.message == format!"Cannot archive: task %d is still running"(child));
	assert(!app.tasks[tid].archived && !app.tasks[tid].archiving);
	drainNextTicks();
}

private TestCatalogPublication lastAdmissionUpdate(TestWebSocket socket, int tid, size_t since)
{
	foreach_reverse (frame; socket.sent[since .. $])
	{
		if (!jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
			continue;
		auto update = jsonParse!TestCatalogPublication(frame);
		if (update.task.tid == tid)
			return update;
	}
	assert(false, "Missing task update after admission state changed");
}

@("Native Undo preview publishes no Undo refusal while loading history")
unittest
{
	import core.lifetime : move;
	import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest, readyCodexSessionForTest;
	import cydo.agent.drivers.codex.history : CodexHistoryMode;
	import cydo.domain.tasks.model : OwnHistoryLease;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto scratch = TestDir("preview-history-lease");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto socket = fixture.socket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto task = &app.tasks[tid];
	task.agentName = "test";
	task.agentSessionId = "saved-session";
	task.history.reset(Watermark.driverServed());
	LoadedHistory history;
	task.history.completeDriverLoad(task.history.beginDriverLoad(), move(history), CodexHistoryMode.paginated);
	void delegate(int) confirmedExit;
	auto session = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
	readyCodexSessionForTest(session);
	scope (exit)
	{
		confirmedExit(0);
		drainNextTicksAndDueTimers();
	}
	auto runner = new GatedSubmissionRunner(app, session, false, TaskSessionRunnerHost(
		catalogChanged: &app.taskList.catalogChanged,
		permissionSettings: (const TaskData*) => PermissionSettings.init,
	));
	app.taskSessionRunner = runner;
	runner.binding.agent = app.runtimeState.registeredAgent("test");
	runner.binding.profile = NativeHistoryProfile(AgentDriver.codex, scratch.path);
	auto access = HistoryAccess.driverServed(cast(CodexAgent) runner.binding.agent, runner.binding.profile, task.agentSessionId);
	void delegate() historyReady;
	app.taskMutationService = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: &app.lookupTask,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { historyReady = ready; },
		beginHistoryOperation: &runner.beginHistoryOperation,
		admitTaskAction: (int id, TaskAction action, OwnHistoryLease own) =>
			app.admitTaskAction(id, action, own),
		reportTaskRefusal: (MutationReplySocket reply, int id, const ref TaskActionDecision decision) {
			app.reportTaskRefusal(reply, id, decision, "undo_task");
		},
	));

	app.taskList.publisher.detailsFor(tid);
	auto before = socket.sent.length;
	app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.undo_task, tid: tid,
		anchor: "missing", dry_run: true, revert_conversation: true, correlation_id: "native-preview")));
	app.taskList.publisher.flush();
	assert(historyReady !is null);
	auto update = lastAdmissionUpdate(socket, tid, before);
	assert(!update.task.action_refusals.get.pause.isNull);
	assert(update.task.action_refusals.get.undo.isNull);

	before = socket.sent.length;
	historyReady();
	ErrorMessage[] errors;
	foreach (frame; socket.sent[before .. $])
		if (jsonParse!TestPublicationProbe(frame).type == "error")
			errors ~= jsonParse!ErrorMessage(frame);
	assert(errors.length == 1);
	auto error = errors[0];
	assert(error.tid == tid && error.operation == "undo_preview"
		&& error.correlation_id == "native-preview" && error.message == "UUID not found in task history");
	assert(task.historyOperations == 0);
}

@("End now publishes and enforces the interrupt refusal for a live Claude session")
unittest
{
	import cydo.domain.tasks.model : TurnPurpose;

	auto scratch = TestDir("ending-interrupt");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto socket = fixture.socket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	auto runner = new GatedSubmissionRunner(app, fixture.session, false, TaskSessionRunnerHost(
		catalogChanged: &app.taskList.catalogChanged,
	));
	app.taskSessionRunner = runner;
	runner.binding.agent = app.runtimeState.registeredAgent("claude");
	auto exited = new Promise!ProcessState;
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
		assert(state == ProcessState.Dead);
		return exited;
	}, ProcessState.Alive));
	scope (exit)
	{
		exited.fulfill(ProcessState.Dead);
		drainNextTicks();
	}
	auto claim = runner.claimTurn(tid, TurnPurpose.mainWork);
	task.acceptTurn(claim);

	auto interrupt = toJson(WsMessage(type: WsRequestType.interrupt, tid: tid));
	app.handleWsMessage(socket.client, interrupt);
	assert(fixture.session.interrupts == 1);

	auto end = toJson(WsMessage(type: WsRequestType.close_stdin, tid: tid));
	app.handleWsMessage(socket.client, end);
	assert(task.turns.endRequested && !task.sessionEndPending);
	auto before = socket.sent.length;
	app.handleWsMessage(socket.client, end);
	drainNextTicks();
	assert(task.sessionEndPending && fixture.session.alive && !fixture.session.inputClosed);
	auto refusal = lastAdmissionUpdate(socket, tid, before).task.action_refusals.get.interrupt;
	assert(refusal == "The session is not running");

	before = socket.sent.length;
	app.handleWsMessage(socket.client, interrupt);
	assert(socket.sent.length == before + 1);
	auto error = jsonParse!ErrorMessage(socket.sent[before]);
	assert(error.type == "error" && error.tid == tid && error.message == refusal.get);
	assert(fixture.session.interrupts == 1);
}

@("Sealing a draft publishes the starting refusal for settings writes")
unittest
{
	auto scratch = TestDir("starting-draft-admission");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	fixture.configureInitialSubmission(scratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto socket = fixture.socket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto task = &app.tasks[tid];
	task.status = TaskStatus.pending;
	task.agentName = "claude";
	task.firstSubmissionAccepted = false;
	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	runner.binding.session = null;

	auto before = socket.sent.length;
	auto seal = testSealDraft(app, tid, "start this draft", "00000000-0000-4000-8000-000000000022");
	app.handleWsMessage(socket.client, toJson(seal));
	assert(!task.firstSubmissionAccepted && task.outbox.length == 1);
	auto refusals = lastAdmissionUpdate(socket, tid, before).task.action_refusals.get;
	assert(refusals.configure == "The task is starting" && refusals.overrides == refusals.configure);
	foreach (command; [WsRequestType.set_task_overrides, WsRequestType.set_agent_name])
	{
		auto request = WsMessage(type: command, tid: tid, agent_name: "test",
			correlation_id: "starting-settings");
		before = socket.sent.length;
		app.handleWsMessage(socket.client, toJson(request));
		assert(socket.sent.length == before + 1);
		assertTaskWriteResult(socket.sent[before], request, refusals.configure.get);
	}
	// A paused launch drain leaves the seal observable without launching a process.
	task.paused = true;
	drainNextTicks();
}
