module cydo.server.app_task_settings_test;

version (unittest):

version (unittest) import cydo.runtime.launch.types : LinuxLaunchRecipe, testLaunch, testLaunchVariant;
version (unittest) import cydo.workflow.sessions.yield_probes : makeYieldProbeJob;
import cydo.protocol : TasksListMessage, TaskUpdatedMessage, TaskCatalogRow;

import cydo.foundation.testing.websocket : TestWebSocket;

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
import cydo.foundation.client : Client;
import ae.sys.data : Data;
import ae.sys.dataset : DataVec;
import ae.sys.pidfile : createPidFile;
import ae.sys.timing : setInterval, TimerTask;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise, resolve, reject;
import std.typecons : Nullable, nullable;
import cydo.protocol : LiveModelStatus, TaskLiveModel;
import cydo.agent.session : LiveSwitchSession, NativeModelRefusal, UnsupportedModelEffort;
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
import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.domain.tasks.yield_gate : NaggedGates, diskCleanupGate, outputsGate, worktreeBranchGate;
import cydo.workflow.sessions.yield_gates : GateFinding, missingOutputsFinding, checkYieldGates;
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
import cydo.protocol : CydoMeta, AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, CompactOperation, CompactionMechanism, ErrorMessage, HistoryOperations, TaskInputState, TaskStatus, TaskUpdatedMessage, WsMessage, WsRequestType;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskDiagnosticEvent, TaskResourceKind,
	TaskDiagnosticSeverity, TaskEventEnvelope, TaskEventSeqEnvelope, historyFrame,
	TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage, TaskSettingsDefaults, TaskSettingsMessage, TranslatedEvent, UnconfirmedUserEventEnvelope, UserMessageConsumedEvent,
	extractContentText, translatedEventAs;
import cydo.agent.process : ExecFailure;
import cydo.agent.session : ResourceSessionCallbacks, AbortedToolCallCorrection, AgentSession, InputState, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
	MessageSource, ModelChange, SessionSubmissionCancelled, SubmissionHistoryCancelled, SubmissionOutcome, TaskWakeFailed, betweenTurnsRejection;
import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, normalizeClaudeEffort;
import cydo.agent.drivers.codex : CodexSession;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, ModelSpec, ModelSpecFields, PathMode, SandboxConfig, WorkspaceConfig, driverSupportsEffort, agentLimitsConfigured;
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
import cydo.domain.task_types.definition : copyTaskTypeDefinition, DjinjaTemplate, parsePromptTemplateText, TaskOverrideCarry, TaskOverrideDrop, TaskTemplateSource, TaskTypeDef, UserEntryPointDef, OutputType, WorktreeMode, byName, loadTaskTypes,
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

	unittest // Saving the unchanged title leaves an in-flight generation alone.
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto td = fixture.tid in fixture.app.tasks;
		td.title = "Provisional title";
		fixture.app.persistence.setTitle(fixture.tid, td.title);
		auto pending = new Promise!string;
		td.titleGenHandle = pending;
		auto request = WsMessage(type: WsRequestType.set_task_title, tid: fixture.tid,
			title: " Provisional title ", correlation_id: "same-title");
		fixture.app.taskList.publisher.flush();
		fixture.socket.sent = null;
		fixture.app.taskSettings.setTaskTitle(fixture.socket.client, request);
		assert(fixture.socket.sent.length == 1);
		assertTaskWriteResult(fixture.socket.sent[0], request);
		assert(td.titleGenHandle is pending && !td.titleGenDone);
	}

@("Stopped task type writes preserve the entry point and carry compatible overrides")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: projectScratch.path)];
	auto defs = repositoryTestPath("defs");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, buildPath(defs, "task-types.yaml"),
		(string name) => [name]);
	app.taskTypeCatalog.reloadGlobal();
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int id) => id in app.tasks,
		entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
		validateStoredTemplateOverrides: &app.taskSettings.validateStoredTemplateOverrides,
		validateContinuationLaunch: &app.taskSettings.validateContinuationLaunch,
	));
	auto runner = new GatedSubmissionRunner(app, fixture.session, true);
	app.taskSessionRunner = runner;
	size_t launches;
	runner.onLaunch = (int) { launches++; };
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.status = TaskStatus.completed;
	task.agentName = "claude";
	task.taskType = "blank";
	task.entryPoint = "blank";
	task.overrides = jsonParse!TaskOverrides(
		`{"model_class":"small","system_prompt_template":"Previous role","allow_native_subagents":true}`);
	app.persistence.setAgentName(tid, task.agentName);
	app.persistence.setStatus(tid, cast(string) task.status);
	app.persistence.setTaskType(tid, task.taskType);
	app.persistence.setEntryPoint(tid, task.entryPoint);
	app.persistence.setOverrides(tid, toJson(task.overrides));

	auto observer = new TestWebSocket();
	scope (exit) observer.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, observer);
	app.clientHub.subscribe(observer.client, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);

	auto request = WsMessage(type: WsRequestType.set_task_type, tid: tid,
		correlation_id: "type-change", task_type: "conversation");
	auto sendCalls = fixture.session.sendCalls;
	auto historyTail = task.history.lastEventContents().idup;
	void unchanged(WsMessage write, string error = null, string field = "task_type")
	{
		auto before = app.persistence.loadTasks()[0];
		auto type = task.taskType;
		auto agentName = task.agentName;
		TaskOverrides overrides = task.overrides;
		app.taskList.publisher.flush();
		observer.sent = null;
		fixture.socket.sent = null;
		app.handleWsMessage(fixture.socket.client, toJson(write));
		assert(fixture.socket.sent.length == 1);
		assertTaskWriteResult(fixture.socket.sent[0], write, error);
		if (error !is null && field !is null)
			assert(jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]).error_field == field);
		assert(observer.sent.length == 0);
		auto after = app.persistence.loadTasks()[0];
		assert(after.taskType == before.taskType && after.entryPoint == before.entryPoint
			&& after.overrides == before.overrides);
		assert(after.agentName == before.agentName && task.agentName == agentName);
		assert(task.taskType == type && task.entryPoint == "blank" && task.overrides == overrides);
	}

	auto invalid = request;
	invalid.tid = tid + 1;
	unchanged(invalid, "Task does not exist");
	invalid = request;
	invalid.task_type = "";
	unchanged(invalid, "Unknown task type: ");
	invalid.task_type = "blank";
	unchanged(invalid);

	invalid.correlation_id = null;
	fixture.socket.sent = null;
	import std.exception : assertThrown;
	assertThrown(app.handleWsMessage(fixture.socket.client, toJson(invalid)));
	assert(fixture.socket.sent.length == 0);
	assert(observer.sent.length == 0);

	app.taskSessionRunner = new GatedSubmissionRunner(app, fixture.session);
	unchanged(request, "End the task to change type");
	app.taskSessionRunner = runner;
	task.firstSubmissionAccepted = false;
	unchanged(request, "Choose an entry point to change a draft's type");
	task.firstSubmissionAccepted = true;

	task.agentName = "test";
	enum codexRefusal = "Agent 'test' can't receive a new system prompt when its session resumes, so this task's type can't change.";
	unchanged(request, codexRefusal);
	task.agentName = "absent";
	unchanged(request, "Agent 'absent' is no longer configured; CyDo can't tell whether it can take a new system prompt");
	task.agentName = "claude";
	task.taskType = "plan";
	unchanged(request, "Only interactive tasks can change type; 'plan' is not one");

	TaskSettingsMessage settings()
	{
		app.taskList.publisher.flush();
		fixture.socket.sent = null;
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.request_task_settings, tid: tid)));
		assert(fixture.socket.sent.length == 1);
		auto result = jsonParse!TaskSettingsMessage(fixture.socket.sent[0]);
		assert(result.type == "task_settings" && result.tid == tid && result.task_type == task.taskType);
		return result;
	}
	assert(settings().task_types.options.length == 0);
	task.taskType = "blank";
	auto choices = ["blank", "conversation", "plan_mode", "bug_mode", "write_mode"];
	assert(settings().task_types.options == choices);
	task.agentName = "test";
	auto codexSettings = settings();
	assert(codexSettings.task_types.options == choices && codexSettings.task_types.refusal == codexRefusal);
	task.agentName = "claude";

	invalid = request;
	invalid.task_type = "missing";
	unchanged(invalid, "Unknown task type: missing");
	invalid.task_type = "plan";
	unchanged(invalid, "Task type 'plan' is not interactive");
	invalid.task_type = "isolated";
	unchanged(invalid, "Task type 'isolated' needs a worktree, and this task has none");

	{
		auto catalog = app.taskTypeCatalog;
		scope (exit) app.taskTypeCatalog = catalog;
		import std.file : write;

		auto config = buildPath(projectScratch.path, "single-type.yaml");
		write(config,
			"user_entry_points:\n  blank:\n    description: Blank\n    worktree: require\n    prompt_template: prompts/blank.md\n"
			~ "task_types:\n  blank:\n    model_class: large\n");
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, config, (string name) => [name]);
		app.taskTypeCatalog.reloadGlobal();
		assert(settings().task_types.options == ["blank"]);
		auto sameType = request;
		sameType.task_type = "blank";
		unchanged(sameType);
		unchanged(request, "Unknown task type: conversation");
	}

	auto saved = task.overrides;
	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.isolate_environment = false;
		task.overrides = updatedOverrides;
	}
	app.persistence.setOverrides(tid, toJson(task.overrides));
	app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
	auto refusal = privilegedTaskOverrideError(task.overrides, task.agentName, task.workspace, false,
		usesPromptTemplate: false);
	assert(refusal.length > 0);
	unchanged(request, refusal);
	app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	task.overrides = saved;
	app.persistence.setOverrides(tid, toJson(saved));

	unchanged(WsMessage(type: WsRequestType.set_entry_point, tid: tid, correlation_id: "entry-change", entry_point: "agentic"),
		"The entry point is fixed once the task has started; change its type instead", null);

	auto destinationType = copyTaskTypeDefinition(*app.taskTypeCatalog.getTaskTypesForProject(task.projectPath)
		.byName(request.task_type));
	auto workspaceConfig = &app.runtimeState.testConfig.workspaces[0];
	destinationType.allowed_agents = SetInfo!(string[])(["test"], true);
	app.taskTypeCatalog.installTaskTypeForTest(task.projectPath, destinationType);
	workspaceConfig.allowed_agents = SetInfo!(string[])(["claude"], true);
	unchanged(request,
		"task type 'conversation' cannot use agent 'claude' in workspace 'local'; allowed agents: []");

	destinationType.allowed_agents = SetInfo!(string[])(["claude", "test"], true);
	app.taskTypeCatalog.installTaskTypeForTest(task.projectPath, destinationType);
	workspaceConfig.allowed_agents = SetInfo!(string[])(["test"], true);
	unchanged(request,
		"task type 'conversation' cannot use agent 'claude' in workspace 'local'; allowed agents: [test]");
	workspaceConfig.allowed_agents = SetInfo!(string[])(["claude"], true);

	fixture.socket.sent = null;
	app.handleWsMessage(fixture.socket.client, toJson(request));
	drainNextTicks();
	auto row = app.persistence.loadTasks()[0];
	assert(task.agentName == "claude" && row.agentName == "claude");
	assert(row.tid == tid && row.taskType == "conversation" && row.entryPoint == "blank");
	auto expectedOverrides = TaskOverrides.init;
	expectedOverrides.model_class = "small";
	assert(jsonParse!TaskOverrides(row.overrides) == expectedOverrides);
	assert(observer.sent.length == 1);
	auto update = jsonParse!TestCatalogPublication(observer.sent[0]);
	assert((update.type == "task_catalog_updated" || update.type == "task_updated") && update.task.tid == tid
		&& update.task.task_type == "conversation" && update.task.entry_point == "blank"
		&& update.task.overrides == expectedOverrides);
	assert(fixture.socket.sent.length == 2);
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	assert(task.history.lastEventContents() == historyTail);
	assert(fixture.session.sendCalls == sendCalls && launches == 0);
}

@("A child batch wakes its stopped parent after the parent changes type")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto defs = repositoryTestPath("defs");
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: scratch.path)];
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, buildPath(defs, "task-types.yaml"),
		(string name) => [name]);
	app.taskTypeCatalog.reloadGlobal();

	auto parent = &app.tasks[tid];
	parent.agentName = "claude";
	parent.status = TaskStatus.completed;
	parent.taskType = "conversation";
	parent.entryPoint = "agentic";
	app.persistence.setTaskType(tid, parent.taskType);
	app.persistence.setEntryPoint(tid, parent.entryPoint);
	app.persistence.setStatus(tid, cast(string) parent.status);
	auto runner = new GatedSubmissionRunner(app, fixture.session, true);
	app.taskSessionRunner = runner;
	parent.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Dead));
	size_t launches;
	runner.onLaunch = (int launchedTid) {
		assert(launchedTid == tid && parent.taskType == "blank");
		launches++;
	};

	auto child = app.persistence.createTask();
	app.tasks[child] = TaskData(child, "local", parent.projectPath);
	app.tasks[child].parentTid = tid;
	app.tasks[child].status = TaskStatus.active;
	app.persistence.addTaskDep(tid, child, 1, 0);

	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int id) => id in app.tasks,
		entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
		loadTaskDeps: &app.persistence.loadTaskDeps,
		loadQuestions: &app.persistence.loadQuestions,
		persistTaskDepResult: &app.persistence.setTaskDepResult,
		persistRemoveTaskBatch: &app.persistence.removeTaskBatch,
		outputPath: (const TaskData*) => "",
		taskProducesCommitOutput: (string projectPath, string taskTypeName) => false,
		shuttingDown: () => false,
		wakeSession: &app.wakeWorkflowTask,
		broadcastFocusHint: (int, int) {},
		systemKeyword: () => "SYSTEM",
		buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars, string bodyVar, int tid) => CydoMeta.init,
		sendPreparedKnownSystemMessage: (int id, AgentSession target, TurnClaim claim,
			const(ContentBlock)[] blocks, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
			assert(id == tid && target is fixture.session);
			return target.sendMessage(blocks, nonce).then((AgentSubmissionReceipt) {
				commit(parent);
				parent.acceptTurn(claim);
				return SubmissionOutcome();
			});
		},
	));
	app.workflowTools.rebuildWaits();
	assert(app.workflowTools.pendingBatchParent(child) == tid);
	auto request = WsMessage(type: WsRequestType.set_task_type, tid: tid,
		correlation_id: "change-with-child", task_type: "blank");
	fixture.socket.sent = null;
	app.handleWsMessage(fixture.socket.client, toJson(request));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	drainNextTicks();
	assert(parent.taskType == "blank" && parent.entryPoint == "agentic");
	assert(launches == 0 && fixture.session.sendCalls == 0);

	app.tasks[child].status = TaskStatus.completed;
	app.tasks[child].resultText = "batch result after type change";
	assert(app.workflowTools.recordChildTerminal(child));
	drainNextTicks();
	assert(launches == 1 && fixture.session.sendCalls == 1);
	assert(extractContentText(fixture.session.contents[0]).canFind("batch result after type change"));
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(app.persistence.loadTaskDeps().length == 0);
}

unittest // A deferred first submission uses the override after its type and entry point are removed.
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto task = &fixture.app.tasks[fixture.tid];
	task.agentName = "test";
	task.taskType = "removed-type";
	task.entryPoint = "removed-entry";
	task.status = TaskStatus.pending;
	task.description = "";
	task.firstSubmissionAccepted = false;
	auto app = fixture.app;
	app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: tempDir())];
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		projectRepo: path => app.projectRepos.lookup(path),
		workspaces: () => app.runtimeState.testConfig.workspaces,
		dataDir: () => app.dataDir,
		taskDirTemplate: () => parsePromptTemplateText("{{ workspace_root }}/cydo-prompt-override/{{ tid }}"),
	));
	app.systemMessageNormalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);

	import std.exception : assertThrown;
	ContentBlock[] rendered;
	CydoMeta[] metadata;
	auto blocks = [ContentBlock("text", "first request")];
	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.prompt_template = "{{ default }}";
		task.overrides = updatedOverrides;
	}
	assertThrown!ConfigFileException(app.taskPrompts.renderSessionStartMessage(task, blocks,
		"first request", null, rendered, metadata));
	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.prompt_template.nullify();
		task.overrides = updatedOverrides;
	}
	app.taskPrompts.renderSessionStartMessage(task, blocks, "first request", null, rendered, metadata);
	assert(rendered is blocks && metadata is null);
	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.prompt_template = "{{ default }}";
		task.overrides = updatedOverrides;
	}
	app.handleWsMessage(fixture.socket.client,
		toJson(testSealDraft(app, fixture.tid, "first request", "10000000-0000-4000-8000-000000000212")));
	drainNextTicks();
	assert(fixture.session.sendCalls == 0 && task.description.length == 0);
	assert(task.sending.isNull && task.draft == "first request");
	auto returns = testOutboxReturns(fixture.socket.sent);
	assert(returns.length == 1 && returns[0].reason.canFind("nothing further down the prompt search path"));

	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.prompt_template = "Override instruction for {{ task_description }}";
		task.overrides = updatedOverrides;
	}

	fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, fixture.tid, "first request", "10000000-0000-4000-8000-000000000213")));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1);
	assert(extractContentText(fixture.session.contents[0]).canFind(
		"Override instruction for first request"));
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(task.description == "first request");
}

unittest // A read-only task can yield after its workspace is removed.
{
	import std.uuid : randomUUID;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions, "task_types: {reader: {read_only: true}}");
	mkdirRecurse(buildPath(root, "prompts"));
	write(buildPath(root, "prompts", "blank.md"), "Blank prompt");

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, definitions, (string name) => (name == "claude") ? [name] : null);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid in app.tasks,
		taskAgent: &app.taskAgent,
		taskTypeCatalog: app.taskTypeCatalog,
		currentConfig: () => &app.runtimeState.testConfig(),
	));
	app.runtimeState.testConfig.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: root)];
	enum tid = 41;
	app.tasks[tid] = TaskData(tid, "local", root);
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	task.taskType = "reader";
	task.worktreeTid = 42;
	app.runtimeState.testConfig.workspaces = [];

	auto inherited = app.taskTypeCatalog.getTaskTypesForProject(root).byName("reader");
	assert(inherited && inherited.read_only);
	auto input = app.taskSessionRunner.yieldProbeInput(tid);
	auto job = makeYieldProbeJob(input);
	assert(checkYieldGates(input, job()).isNull);
}

unittest // Subject batches cross the real CLI and report sandbox availability failures.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.path : dirName;
	import cydo.protocol : GitCommitReference, GitCommitSubject, GitCommitSubjects, GitReferenceStatus;
	import cydo.workflow.git_view : GitViewTestRepo;
	import cydo.foundation.testing : externalTestsEnabled, requiredPin;

	if (!externalTestsEnabled("real CLI Git subject batches")) return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "content\n");
	auto hash = fixture.commit("Subject through the CLI");
	auto empty = fixture.rawCommit(fixture.git("rev-parse", "HEAD^{tree}"), "", "");

	enum tid = 44;
	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[tid] = TaskData(tid, "local", fixture.repo);
	auto task = &app.tasks[tid];
	{
		// A scoped spawn would miss the wrapper below and fail here.
		task.installLaunch(testLaunch(profile: NativeHistoryProfile(AgentDriver.claude, buildPath(fixture.root, "profile")),
			recipe: LinuxLaunchRecipe(scopeArgs: ["false", "--"])));
	}
	scope (exit) task.releaseLaunch();
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: (int id, out ArchiveTaskSnapshot snapshot) {
			assert(id == tid);
			snapshot.tid = id;
			return true;
		},
	), new TreeTurns);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) {
			assert(id == tid && !task.archived, "Archived Git reads must be refused before launch");
			return task;
		},
		taskAgent: delegate TaskAgent(const TaskData*) {
			assert(0, "Git reads must reuse the existing launch");
		},
	));

	void useGitPath(string path)
	{
		// Replace the runner's executable with the freshly built test binary.
		task.installLaunch(testLaunchVariant(task.launch, null, unscopedWrapper:
			["/bin/sh", "-c",
			`export PATH="$2"; cli="$1"; shift 2; while [ "$1" != -- ]; do shift; done; shift 2; exec "$cli" "$@"`, "cydo", cli, path]));
	}

	SandboxReadResult lookup()
	{
		Nullable!SandboxReadResult result;
		app.makeSandboxFiles().lookupGitCommitSubjects(tid, GitCommitSubjectsRequest([
			GitCommitReference(hash[0 .. 12], [fixture.repo]),
			GitCommitReference(empty, [fixture.repo]),
		]), (SandboxReadResult value) { result = value; });
		socketManager.loop();
		assert(!result.isNull, "Git subject lookup did not settle");
		return result.get;
	}

	useGitPath(dirName(fixture.gitPath));
	auto success = lookup();
	assert(success.status == SandboxReadStatus.ok, success.reason);
	assert(success.mediaType == "application/json");
	auto body = cast(string) success.bytes;
	assert(jsonParse!GitCommitSubjects(body).results == [
		GitCommitSubject(GitReferenceStatus.resolved, fixture.repo, hash, "Subject through the CLI"),
		GitCommitSubject(GitReferenceStatus.resolved, fixture.repo, empty, ""),
	]);

	auto testPath = buildPath(fixture.root, "bin");
	mkdirRecurse(testPath);
	useGitPath(testPath);
	auto missing = lookup();
	assert(missing.status == SandboxReadStatus.unavailable);
	assert(missing.reason.canFind("git is not on PATH in this task's sandbox"), missing.reason);

	auto fakeGit = buildPath(testPath, "git");
	write(fakeGit, "#!/bin/sh\nprintf '%s\\n' 'git version 2.30.2'\n");
	assert(chmod((fakeGit ~ "\0").ptr, octal!755) == 0);
	auto outdated = lookup();
	assert(outdated.status == SandboxReadStatus.unavailable);
	assert(outdated.reason.canFind("older than 2.31"), outdated.reason);

	task.archived = true;
	auto archived = lookup();
	assert(archived.status == SandboxReadStatus.unavailable);
	assert(archived.reason == "The task is archived");
}

unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto task = &fixture.app.tasks[fixture.tid];
	fixture.app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		canReceiveAsk: (int tid) => true,
		getTask: (int tid) => withTestProcessQueue(tid in fixture.app.tasks),
		taskSessionRunner: () => fixture.app.taskSessionRunner,
		sessionForTask: &fixture.app.sessionForTask,
		shuttingDown: () => fixture.app.shuttingDown,
		onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
	));
	fixture.app.taskLifecycle = TaskLifecycle(
		getTask: (int tid) => tid in fixture.app.tasks,
		persistStatus: &fixture.app.persistence.setLifecycleStatus,
	);
	auto launch = new Promise!ProcessState;
	task.installProcessQueue(new TaskProcessQueue(
		(ProcessState goal) => goal == ProcessState.Alive ? launch : resolve(goal),
		ProcessState.Dead));
	fixture.app.workflowTools.requestYieldGateRetry(fixture.tid, missingOutputsFinding("missing"));
	drainNextTicksAndDueTimers();
	assert(task.processQueue.alivePending);

	task.processQueue.requestDead().ignoreResult();
	launch.fulfill(ProcessState.Alive);
	drainNextTicksAndDueTimers();

	assert(task.status == TaskStatus.active && task.failureText.length == 0);
	assert(fixture.session.sendCalls == 0 && task.history.length == 0);
}

unittest
{
	foreach (manualRecovery; [false, true])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto task = &fixture.app.tasks[fixture.tid];
		task.agentSessionId = "resume";
		fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, null, false,
			TaskSessionRunnerHost(taskStopRequested: &fixture.app.outbox.stopRequested));
		fixture.app.taskLifecycle = TaskLifecycle(
			getTask: (int tid) => tid in fixture.app.tasks,
			persistStatus: &fixture.app.persistence.setLifecycleStatus,
			persistNeedsAttention: &fixture.app.persistence.setNeedsAttention,
		);
		task.installProcessQueue(new TaskProcessQueue(
			(ProcessState goal) => resolve(goal), ProcessState.Dead));
		auto request = WsMessage(type: WsRequestType.resume, tid: fixture.tid, correlation_id: "resume");
		auto status = task.status;
		if (manualRecovery)
		{
			fixture.app.sessionSteering.resumeTask(fixture.socket.client, request);
			task.processQueue.requestDead().ignoreResult();
		}
		else
		{
			fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, fixture.tid, "superseded message", "00000000-0000-4000-8000-000000000113")));
			fixture.app.taskSessionRunner.requestTaskEnd(fixture.tid);
		}
		drainNextTicks();
		assert(task.status == status && fixture.session.sendCalls == 0);
		assert(task.sending.isNull);
		if (manualRecovery)
		{
			import std.algorithm : filter;
			auto replies = fixture.socket.sent.filter!(frame =>
				jsonParse!TestPublicationProbe(frame).type == "task_write_result");
			assert(!replies.empty);
			assertTaskWriteResult(replies.front, request);
			replies.popFront();
			assert(replies.empty);
		}
		else
			assert(task.draft == "superseded message");
	}
}

@("Copilot prompts save the live task's native ID through SDK history evidence")
unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent, TestCopilotEchoOrder;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;
	import std.algorithm : find;
	import std.range : empty, front;

	foreach (scenario; ["plain", "framed"])
	{
		auto scratch = TestDir("copilot-persisted-prompt");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = tid in app.tasks;
		task.agentName = "copilot";
		task.history.reset(Watermark.none());
		auto agent = new CopilotAgent;
		agent.setSystemKeyword("SYSTEM");
		auto profile = NativeHistoryProfile(AgentDriver.copilot, scratch.path);
		enum nativeId = "echo-order";
		auto content = scenario == "plain" ? "hello" : "[SYSTEM: Task prompt]\nhello";
		auto copilot = new TestCopilotEchoOrder(false, prompt: content);
		string[] persistedIds;
		TaskSessionRunnerHost host = TaskSessionRunnerHost(
			getTask: (int id) => id in app.tasks,
			taskTypeCatalog: app.taskTypeCatalog,
			currentConfig: () => &app.runtimeState.testConfig(),
			hasLiveBatchOwner: (int id) => false,
			pump: (int id) => true,
			setAgentSessionId: (int id, string sessionId) {
				assert(id == tid);
				app.persistence.setAgentSessionId(id, sessionId);
				persistedIds ~= sessionId;
			});
		configureControllableSessionHost(host, agent);
		auto runner = makeTestTaskSessionRunner(host);
		app.taskSessionRunner = runner;
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
		runner.installControllableSession(tid, copilot.session, agent, profile, "");
		runner.confirmNativeSessionFromHistory(tid, "unrelated-session");
		assert(task.agentSessionId.length == 0 && persistedIds.length == 0);

		auto receipt = copilot.success();
		receipt.result = jsonParse!(typeof(receipt.result))(`{"messageId":"submitted"}`);
		copilot.connection.respond(copilot.request, receipt);
		drainNextTicksAndDueTimers();
		copilot.echo("first");
		drainNextTicksAndDueTimers();
		assert(task.agentSessionId.length == 0 && persistedIds.length == 0);
		copilot.idle();
		drainNextTicksAndDueTimers();
		auto persisted = copilot.connection.takeRequest("sessions.readPersistedEvents");
		auto response = copilot.success();
		response.result = jsonParse!(typeof(response.result))(
			`{"cursorStatus":"ok","events":[{"type":"user.message","id":"first",`
			~ `"timestamp":"2026-07-24T00:00:01Z","data":{"content":` ~ toJson(content) ~ `,"messageId":"submitted"}}]}`);
		copilot.connection.respond(persisted, response);
		drainNextTicksAndDueTimers();
		assert(task.agentSessionId == nativeId && persistedIds == [nativeId]);
		auto rows = app.persistence.loadTasks().find!(row => row.tid == tid);
		assert(!rows.empty && rows.front.agentSessionId == nativeId);

		copilot.idle();
		drainNextTicksAndDueTimers();
		assert(copilot.connection.sentMessages.length == 0);
		runner.confirmNativeSessionFromHistory(tid, nativeId);
		runner.confirmNativeSessionFromHistory(tid, "unrelated-session");
		assert(task.agentSessionId == nativeId && persistedIds == [nativeId]);
	}
}

@("Pi can retry the same task after End or model selection fails before a journal exists")
unittest
{
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.agent.drivers.pi.session : FakePi;
	import cydo.protocol : translatedEventHead;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;
	import std.file : exists, write;

	foreach (rejectModel; [false, true])
	{
		auto scratch = TestDir("pi-journalless-retry");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = tid in app.tasks;
		task.agentName = "pi";
		auto agent = new PiAgent;
		auto profile = NativeHistoryProfile(AgentDriver.pi, scratch.path);
		string[] persistedIds;
		int initialized;
		TaskSessionRunnerHost host = TaskSessionRunnerHost(
			getTask: (int id) => id in app.tasks,
			taskTypeCatalog: app.taskTypeCatalog,
			hasPendingChildQuestion: (int) => false,
			hasLiveBatchOwner: (int) => false,
			pump: (int) => false,
			sendPendingChildAnswerReminder: (int, AgentSession) => false,
			onTaskTurnCompletedAlive: (int) {},
			recordChildTerminal: (int) => false,
			persistFailureText: &app.persistence.setFailureText,
			persistResultText: &app.persistence.setResultText,
			transitionTaskFrom: &app.transitionTask,
			resetHistoryWatermarkAfterExit: (int) {},

			appendTaskDiagnostic: (int id, string subject, string body, TaskDiagnosticSeverity severity) {},
			setAgentSessionId: (int id, string nativeId) {
				assert(id == tid);
				persistedIds ~= nativeId;
			});
		configureControllableSessionHost(host, agent);
		host.catalogChanged = &app.taskList.catalogChanged;
		host.broadcastTask = (int id, TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "session/init")
				++initialized;
		};
		auto runner = makeTestTaskSessionRunner(host);
		app.taskSessionRunner = runner;

		FakePi launch(string journal, string model = null)
		{
			auto peer = new FakePi(SessionConfig(model: model), journal, task.agentSessionId.length > 0);
			task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
			runner.installControllableSession(tid, peer.session, agent, profile, task.agentSessionId);
			return peer;
		}

		auto prospective = buildPath(scratch.path, "first.jsonl");
		auto first = launch(prospective, rejectModel ? "missing" : null);
		auto starting = app.taskList.publisher.detailsFor(tid);
		assert(starting.input_state == TaskInputState.starting);
		auto startupFrames = fixture.socket.sent.length;
		if (rejectModel)
		{
			first.state();
			first.reply("get_available_models", `{"models":[{"provider":"anthropic","id":"fixture"}]}`);
			assert(first.session.startupFailure == "Pi model missing is missing or ambiguous. Available models: anthropic/fixture");
		}
		else
		{
			runner.endTask(tid);
			drainNextTicks();
			first.finishStartup();
		}
		assert(first.closed && !exists(prospective) && initialized == (rejectModel ? 0 : 1));
		first.exit(0);
		assert(runner.sessionForTask(tid) is null && task.agentSessionId.length == 0 && persistedIds.length == 0);
		{
			import std.algorithm : filter, map, uniq;
			import std.array : array;

			auto observed = fixture.socket.sent[startupFrames .. $]
				.filter!(frame => jsonParse!TestPublicationProbe(frame).type == "task_updated")
				.map!(frame => jsonParse!TaskUpdatedMessage(frame).details.input_state).uniq.array;
			assert(observed == [TaskInputState.busy, TaskInputState.stopped], toJson(observed));
		}

		auto journal = buildPath(scratch.path, "second.jsonl");
		auto second = launch(journal);
		second.finishStartup();
		second.start("Retry on the same task");
		assert(!task.agentSessionId.length && !persistedIds.length);
		// Pi writes the first conversation entry after the echo and before the next reply.
		write(journal, `{"type":"session","version":3,"id":"session","cwd":` ~ toJson(scratch.path)
			~ `,"timestamp":"2026-12-05T00:00:00Z"}` ~ "\n"
			~ `{"type":"message","id":"prompt","parentId":null,"timestamp":"2026-12-05T00:00:01Z",`
			~ `"message":{"role":"user","content":[{"type":"text","text":"Retry on the same task"}]}}` ~ "\n");
		// Registration completes before any assistant event arrives.
		assert(second.command.type == "get_entries" && task.agentSessionId.length == 0);
		second.reply("get_entries", `{"entries":[],"leafId":null}`);
		assert(task.agentSessionId == "session" && persistedIds == ["session"]);
		second.event(`{"type":"message_start","message":{"role":"assistant","content":[]}}`);
		second.settle(false);
		second.verifyHistory();
		second.exit(0);
		assert(runner.sessionForTask(tid) is null && persistedIds == ["session"]);
	}
}

unittest
{
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.agent.drivers.pi.rpc : classify, RecordType;
	import cydo.agent.drivers.pi.session : FakePi;
	import cydo.domain.task_types.definition : ContinuationDef;
	import cydo.protocol : translatedEventHead;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;
	import std.array : array, join;
	import std.file : readText, write;
	import std.path : buildPath;
	import std.string : lineSplitter, startsWith;

	foreach (mode; ["same", "replace", "pi", "pi-correction-error"])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto tid = fixture.tid;
		auto app = fixture.app;
		auto replace = mode == "replace";
		FakePi initialPi, pi;
		WorkflowToolsBackend backend;
		size_t piExits;
		AgentSession source = fixture.session;
		auto journal = buildPath(projectScratch.path, "pi-session.jsonl");
		enum original = import("pi/aborted-tool.jsonl");
		enum correctionError = `{"type":"extension_error","extensionPath":"command:cydo-correct-nonce","event":"command","error":"could not append correction"}`;
		auto correctionFails = mode == "pi-correction-error";
		int correctionErrors;
		string diagnostic;
		if (mode == "pi" || correctionFails)
		{
			write(journal, original);
			initialPi = new FakePi(SessionConfig.init, journal, true);
			source = initialPi.session;
			auto agent = new PiAgent;
			auto profile = NativeHistoryProfile(AgentDriver.pi, projectScratch.path);
			agent.registerHistoryPath("session", journal, profile);
			app.tasks[tid].agentSessionId = "session";
			app.tasks[tid].agentName = "pi";
			app.runtimeState.testConfig.agents["pi"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.pi, true));
			app.runtimeState.testAgentsByName["pi"] = agent;
			auto host = TaskSessionRunnerHost(
				getTask: (int lookupTid) => lookupTid in app.tasks,
				taskTypeCatalog: app.taskTypeCatalog,
				hasPendingChildQuestion: (int) => false,
				hasLiveBatchOwner: (int) => false,
				pump: (int) => false,
				sendPendingChildAnswerReminder: (int, AgentSession) => false,
				onTaskTurnCompletedAlive: (int) {},
				recordChildTerminal: (int) => false,
				persistFailureText: &app.persistence.setFailureText,
				persistResultText: &app.persistence.setResultText,
				transitionTaskFrom: &app.transitionTask,
			);
			configureControllableSessionHost(host, agent);
			host.ensureHistoryLoadedForExit = &app.historyPipeline.ensureHistoryLoadedForExit;
			host.finalReconcileJsonlIfPresent = &app.jsonlTracker.finalReconcileJsonlIfPresent;
			host.stopJsonlWatch = &app.jsonlTracker.stopJsonlWatch;
			app.jsonlTracker.resolveTaskHistory = &app.resolveTaskHistory;
			host.broadcastTask = (int id, TranslatedEvent event) {
				auto type = translatedEventHead(event.translated).type;
				assert(type != "agent/unrecognized", event.raw);
				if (type == "agent/notice")
				{
					assert(correctionFails && event.raw == correctionError, event.raw);
					++correctionErrors;
				}
				if (type == "process/exit")
					++piExits;
			};
			TaskSessionRunner runner;
			auto entries = original.lineSplitter.array[1 .. $].join(",");
			void launchPeer(FakePi peer)
			{
				app.tasks[tid].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
				runner.installControllableSession(tid, peer.session, agent, profile, "session");
				peer.finishStartup(`{"entries":[` ~ entries ~ `],"leafId":"98af3cae"}`);
			}
			host.spawnContinuation = (int lookupTid) {
				assert(lookupTid == tid && runner.sessionForTask(tid) is null && piExits == 1);
				onNextTick(socketManager, {
					pi = new FakePi(SessionConfig.init, journal, true);
					source = pi.session;
					launchPeer(pi);
					backend.spawnContinuation(tid);
				});
			};
			runner = makeTestTaskSessionRunner(host);
			app.taskSessionRunner = runner;
			launchPeer(initialPi);
		}
		auto replacement = new GatedSubmissionSession;
		TaskTypeDef originalType, nextType;
		originalType.name = "test";
		nextType.name = "next";
		ContinuationDef continuation;
		continuation.task_type = nextType.name;
		continuation.keep_context = true;
		originalType.continuations["keep"] = continuation;
		auto types = [originalType, nextType];
		int corrections, failures;
		backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			canReceiveAsk: (int tid) => true,
			getTask: (int lookupTid) => lookupTid in app.tasks,
			shuttingDown: () => false,
			taskTypesForProject: (string path) => types,
			entryPointsForProject: (string path) => cast(const(UserEntryPointDef)[]) null,
			persistTaskType: (int taskId, string type) {},
			emitTaskReload: (int taskId, TaskReloadReason reason) {},
			promptSearchPath: (string path) => cast(string[]) null,
			taskDir: (int tid, string workspace, string projectPath) => "",
			taskSystemPromptForMessage: (const TaskData* task, const(TaskTypeDef)* type, Nullable!string source) => "",
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
				string[string] vars, string bodyVar, int tid) => CydoMeta.init,

			systemKeyword: () => "SYSTEM",
			wakeSession: (int lookupTid, TaskWakeWrite write) => app.taskSessionRunner.wakeSession(lookupTid, write),
			readPromptFile: (string path, string projectPath, string[string] vars) => "correction",
			correctAbortedToolCall: (int lookupTid, AgentSession target, string correction) {
				assert(target is source);
				++corrections;
				if (replace)
				{
					source.end(EndMode.finishTurn);
					app.taskSessionRunner = new GatedSubmissionRunner(app, replacement);
				}
				return app.correctAbortedToolCall(lookupTid, target, correction);
			},
			sendTaskMessage: (int lookupTid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
				const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
				assert(target is source);
				if (pi is null) assert(fixture.session.corrections == ["correction"]);
				return app.sendTaskMessage(lookupTid, target, claim, blocks, broadcastContent, meta, nonce, acceptedSubmissionMutation: commit);
			},
			persistResultText: (int taskId, string result) { ++failures; },
			transitionTaskFrom: &app.transitionTask,
			appendTaskDiagnostic: (int taskId, string subject, string body) {
				assert(taskId == tid && subject == "Continuation failed");
				diagnostic = body;
			},
			onNextTick: (void delegate() callback) { callback(); },
		));
		auto switchResult = backend.handleSwitchMode(tid.to!string, "keep");
		assert(!switchResult.isError);
		if (initialPi !is null)
		{
			app.taskSessionRunner.endTask(tid);
			drainNextTicks();
			assert(initialPi.closed);
			initialPi.exit(0);
			assert(pi !is null && piExits == 1);
		}
		else
			backend.spawnContinuation(tid);
		drainNextTicks();
		assert(corrections == 1 && failures == 0 && app.tasks[tid].status == TaskStatus.active);
		assert(replacement.corrections.length == 0 && replacement.sendCalls == 0);
		if (pi !is null)
		{
			enum correctionCommand = "/cydo-correct-nonce ";
			assert(pi.command.message == correctionCommand ~ "correction");
			assert(readText(journal) == original);
			if (correctionFails)
			{
				auto written = pi.writes.length;
				pi.receiveBatch([correctionError, pi.replyLine(pi.command, `{"disposition":"handled"}`)], (index) {
					assert(pi.writes.length == written);
				});
				drainNextTicks();
				assert(correctionErrors == 1 && app.tasks[tid].status == TaskStatus.failed);
				assert(diagnostic == "Pi correction failed: could not append correction", diagnostic);
				assert(pi.writes.length == written && readText(journal) == original);
				pi.exit(0);
				assert(piExits == 2 && app.taskSessionRunner.sessionForTask(tid) is null);
				continue;
			}
			auto row = pi.appendCorrectionAndReply(journal, "98af3cae");
			assert(pi.command.type == "prompt" && !pi.command.message.startsWith(correctionCommand));
			auto continuationPrompt = pi.command.message;
			pi.reply("prompt", `{"disposition":"started"}`);
			pi.echo(continuationPrompt);
			app.taskSessionRunner.endTask(tid);
			drainNextTicks();
			foreach (line; import("pi/rpc-main.ndjson").lineSplitter)
			{
				auto record = classify(line).record;
				if (record.message.role != "assistant")
					continue;
				if (record.type == RecordType.message_start || record.type == RecordType.message_end)
					pi.event(line);
				if (record.type == RecordType.message_end && record.message.stopReason == "stop")
					break;
			}
			pi.event(`{"type":"agent_settled","aborted":false}`);
			pi.verifyHistory(`{"entries":[` ~ row ~ `],"leafId":"60a84e66"}`);
			assert(pi.closed);
			pi.exit(0);
			assert(piExits == 2 && app.taskSessionRunner.sessionForTask(tid) is null);
			auto after = readText(journal);
			assert(after == original ~ row ~ "\n");
		}
		else if (replace)
			assert(fixture.session.corrections.length == 0 && fixture.session.sendCalls == 0);
		else
		{
			assert(fixture.session.corrections == ["correction"] && fixture.session.sendCalls == 1);
			fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
		}
	}
}

@("Live override writes send only the required changes from the running pair")
unittest
{

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto scratch = TestDir("a");
	auto root = scratch.path;
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto defs = repositoryTestPath("defs");
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions, "task_types:\n  fallback-mode:\n    model_class: \"\"\n");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string name) => [name]);
	app.taskTypeCatalog.reloadGlobal();
	auto task = &app.tasks[tid];
	auto session = new GatedModelChangeSession;
	app.taskSessionRunner = new GatedSubmissionRunner(app, session, false,
		TaskSessionRunnerHost(taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog));
	task.agentName = "test";
	task.taskType = "fallback-mode";
	app.runtimeState.registeredAgent("test").setModelAliases(["with-effort": ModelSpec(ModelSpecFields("resolved", "high"))]);
	assert(app.taskSessionRunner.resolveTaskModel(task).model is null);

	ModelSpec running;
	void apply(string id, TaskOverrides overrides, ModelChange expected)
	{
		auto count = session.requests.length;
		auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: tid, correlation_id: id,
			overrides: overrides);
		app.handleWsMessage(fixture.socket.client, toJson(request));
		assert(session.requests.length == count + 1);
		assert(session.requests[$ - 1] == expected);
		if (!expected.model.isNull && expected.model.get is null)
			assert(session.requests[$ - 1].model.get is null);
		running.model = expected.model.get(running.model);
		running.effort = expected.effort.get(running.effort);
		session.gate.fulfill(running);
		drainNextTicks();
		assert(app.persistence.loadTasks()[0].overrides == toJson(overrides));
		assertTaskWriteResult(writeResult(fixture.socket, request.correlation_id), request);
	}

	auto empty = TaskOverrides.init;
	auto highAlias = TaskOverrides(model_class: Nullable!string("with-effort"));
	auto low = TaskOverrides(effort: Nullable!string("low"));
	auto explicitModel = TaskOverrides(model_class: Nullable!string("with-effort"), effort: low.effort);
	apply("model-only-alias", highAlias, ModelChange(Nullable!string("resolved"), Nullable!string("high")));
	apply("both-keys", low, ModelChange(Nullable!string(cast(string) null), low.effort));
	apply("model-only-with-effort", explicitModel, ModelChange(Nullable!string("resolved"), low.effort));
	apply("reset-model", low, ModelChange(Nullable!string(cast(string) null), low.effort));
	apply("effort-only-with-default", empty, ModelChange(effort: Nullable!string("")));
	auto count = session.requests.length;
	auto identical = WsMessage(type: WsRequestType.set_task_overrides, tid: tid, correlation_id: "identical-live");
	app.handleWsMessage(fixture.socket.client, toJson(identical));
	assert(session.requests.length == count);
	assertTaskWriteResult(writeResult(fixture.socket, identical.correlation_id), identical);
}

@("Override validation rejects invalid Claude effort before live and dead writes")
unittest
{

	foreach (alive; [true, false])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(projectScratch.path);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.agentName = "claude";
		(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
			fixture.app.runtimeState.registeredAgent("claude");
		app.runtimeState.registeredAgent("claude").setModelAliases([
			"bad-alias": ModelSpec(ModelSpecFields("some-model", "invalid-effort-probe")),
		]);
		auto session = new GatedModelChangeSession;
		app.taskSessionRunner = new GatedSubmissionRunner(app, session, false,
			TaskSessionRunnerHost(taskAgent: &app.taskAgent,
				taskTypeCatalog: app.taskTypeCatalog));
		if (!alive)
			session.deliverServerExit(0);
		auto before = app.persistence.loadTasks()[0].overrides;
		foreach (field; ["effort", "model_class"])
		{
			TaskOverrides overrides;
			if (field == "effort")
				overrides.effort = "invalid-effort-probe";
			else
				overrides.model_class = "bad-alias";
			auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: tid,
				correlation_id: field, overrides: overrides);
			app.handleWsMessage(fixture.socket.client, toJson(request));
			assert(session.requests.length == 0 && task.overrides == TaskOverrides.init);
			assert(app.persistence.loadTasks()[0].overrides == before);
			auto reply = fixture.socket.sent[$ - 1];
			assertTaskWriteResult(reply, request,
				"Invalid effort 'invalid-effort-probe'. Choose low, medium, high, xhigh, max, med, ultracode.");
			assert(jsonParse!TaskWriteResultMessage(reply).error_field == field);
		}
	}
}

@("Claude override validation accepts launch-parser spellings and preserves the raw write")
unittest
{

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(projectScratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].agentName = "claude";
	auto agent = app.runtimeState.registeredAgent("claude");
	agent.setModelAliases([
		"lowercase-effort": ModelSpec(ModelSpecFields("some-model", "low")),
	]);
	auto session = new GatedModelChangeSession;
	auto runner = new GatedSubmissionRunner(app, session, false,
		TaskSessionRunnerHost(taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog));
	runner.binding.agent = agent;
	auto task = tid in app.tasks;
	auto launched = app.taskSettings.desiredModel(task, task.overrides);
	runner.binding.sessionConfig.model = launched.model;
	runner.binding.sessionConfig.effort = launched.effort;
	app.taskSessionRunner = runner;
	auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: tid, correlation_id: "effort-spelling");
	foreach (raw; ["LOW", "HIGH", "MED", "UltraCode"])
	{
		auto before = session.requests.length;
		request.correlation_id = raw;
		request.overrides.effort = raw;
		app.handleWsMessage(fixture.socket.client, toJson(request));
		assert(session.requests.length == before + 1 && session.requests[$ - 1].effort.get == raw, raw);
		auto change = session.requests[$ - 1];
		session.gate.fulfill(pair(change.model.get(runner.binding.sessionConfig.model), raw));
		drainNextTicks();
		assert(app.persistence.loadTasks()[0].overrides == toJson(request.overrides));
		assertTaskWriteResult(writeResult(fixture.socket, request.correlation_id), request);
	}

	request.correlation_id = "lowercase-effort";
	request.overrides = TaskOverrides(model_class: Nullable!string("lowercase-effort"));
	app.handleWsMessage(fixture.socket.client, toJson(request));
	assert(session.requests.length == 5 && session.requests[$ - 1].effort.get == "low");
	session.gate.fulfill(pair("some-model", "low"));
	drainNextTicks();
	assert(app.persistence.loadTasks()[0].overrides == toJson(request.overrides));
	assertTaskWriteResult(writeResult(fixture.socket, request.correlation_id), request);
}

@("Model and effort overrides reject whitespace without writing or applying")
unittest
{
	foreach (agent; ["test", "claude"])
	{
		auto f = new LiveSettingsFixture(agent);
		scope (exit) f.close();
		f.start(selection("running"));
		auto before = f.app.persistence.loadTasks()[0].overrides;
		foreach (value; [" ", " high", "high ", "\t", "\u00a0high"])
			foreach (field; ["model_class", "effort"])
			{
				TaskOverrides overrides;
				if (field == "model_class")
					overrides.model_class = value;
				else
					overrides.effort = value;
				auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: f.tid,
					correlation_id: field ~ value, overrides: overrides);
				f.app.handleWsMessage(f.base.socket.client, toJson(request));
				auto reply = jsonParse!TaskWriteResultMessage(writeResult(f.base.socket, request.correlation_id));
				assert(reply.error.canFind("leading or trailing whitespace") && reply.error_field == field,
					agent ~ ": " ~ field ~ " = " ~ value ~ ": " ~ reply.error);
				assert(f.task.overrides == selection("running"));
				assert(f.app.persistence.loadTasks()[0].overrides == before);
				assert(f.session.requests.length == 0);
			}
	}
}

@("Codex override validation accepts model-defined effort")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.start(selection("chosen-model"));
	f.save("custom-effort", TaskOverrides(model_class: nullable("chosen-model"),
		effort: nullable("model-defined-effort")));
	assert(f.session.requests == [ModelChange(effort: nullable("model-defined-effort"))]);
	f.settle();
	f.assertSynced();
}

@("An earlier browser prompt rejects a model write before it reaches the driver")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(projectScratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto session = new GatedModelChangeSession;
	app.taskSessionRunner = new GatedSubmissionRunner(app, session, false,
		TaskSessionRunnerHost(taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog));
	auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: tid,
		correlation_id: "live-model", overrides: TaskOverrides(
			model_class: Nullable!string("live-model")));

	app.tasks[tid].agentName = "test";
	enum nonce = "00000000-0000-4000-8000-000000000020";
	app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(app, tid, "prompt", nonce)));
	drainNextTicks();
	assert(session.sendCalls == 1 && app.tasks[tid].sending.get.id == nonce);
	auto before = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket.client, toJson(request));
	assert(session.requests.length == 0 && fixture.socket.sent.length == before + 1);
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request, betweenTurnsRejection);
	assert(jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]).error_field == "model_class");
	assert(app.tasks[tid].overrides == TaskOverrides.init);

	session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(app.tasks[tid].sending.isNull);
	app.handleWsMessage(fixture.socket.client, toJson(request));
	assert(session.requests.length == 1);
	session.gate.fulfill(pair("live-model", null));
	drainNextTicks();
	assert(app.tasks[tid].overrides == request.overrides);
}

private string writeResult(TestWebSocket socket, string id)
{
	foreach_reverse (frame; socket.sent)
	{
		if (jsonParse!TestPublicationProbe(frame).type == "task_write_result"
			&& jsonParse!TaskWriteResultMessage(frame).correlation_id == id)
			return frame;
	}
	assert(false, "Missing write result for " ~ id);
}

private final class LiveSettingsFixture
{
	TestDir scratch;
	GatedSubmissionFixture base;
	App app;
	GatedSubmissionRunner runner;
	GatedModelChangeSession session;
	int tid;

	this(string agent = "test")
	{
		scratch = TestDir("live-settings");
		scope (failure) destroy(scratch);
		base = new GatedSubmissionFixture(":memory:", scratch.path);
		app = base.app;
		tid = base.tid;
		base.configureInitialSubmission(scratch.path);
		task.agentName = agent;
	}

	void close()
	{
		base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		destroy(scratch);
	}

	TaskData* task() { return tid in app.tasks; }

	void setupRunner(void delegate(int) publishSnapshot = null)
	{
		import cydo.server.live_model : LiveModelSync;

		auto sync = new LiveModelSync(() => app.taskSessionRunner, (int id) => id in app.tasks,
			app.taskSettings, &app.taskList.catalogChanged, &app.outbox.schedule,
			(Exception error) { assert(false, error.msg); });
		runner = new GatedSubmissionRunner(app, null, false, TaskSessionRunnerHost(
			agentForTask: (int id) => app.taskAgent(id).require(),
			liveModelReady: &sync.reconcileReported,
			catalogChanged: publishSnapshot is null ? &app.taskList.catalogChanged : publishSnapshot));
		app.taskSessionRunner = runner;
	}

	GatedModelChangeSession launch(int id)
	{
		auto saved = id in app.tasks;
		auto desired = runner.launchModelSpec(saved);
		auto launched = new GatedModelChangeSession;
		runner.mapTestSession(id, launched, app.taskAgent(saved).require(),
			sessionConfig: SessionConfig(model: desired.model, effort: desired.effort),
			appliedOverrides: saved.overrides);
		return launched;
	}

	void start(TaskOverrides saved = TaskOverrides.init)
	{
		task.overrides = saved;
		app.persistence.setOverrides(tid, toJson(saved));
		setupRunner();
		session = launch(tid);
		app.taskList.publisher.flush();
	}

	void save(string id, TaskOverrides overrides)
	{
		auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: tid,
			correlation_id: id, overrides: overrides);
		app.handleWsMessage(base.socket.client, toJson(request));
		assertTaskWriteResult(writeResult(base.socket, id), request);
		assert(task.overrides == overrides);
		assert(jsonParse!TaskOverrides(app.persistence.loadTasks()[0].overrides) == overrides);
	}

	TaskLiveModel published()
	{
		app.taskList.publisher.flush();
		foreach_reverse (frame; base.socket.sent)
			if (jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
			{
				auto entry = jsonParse!TestCatalogPublication(frame).task;
				if (entry.tid == tid && !entry.live_model.isNull)
				{
					assert(entry.overrides == task.overrides);
					return entry.live_model.get;
				}
			}
		assert(false, "Missing live model update");
	}

	TaskLiveModel[] liveUpdatesSince(size_t offset)
	{
		app.taskList.publisher.flush();
		TaskLiveModel[] updates;
		foreach (frame; base.socket.sent[offset .. $])
		{
			if (!jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
				continue;
			auto entry = jsonParse!TestCatalogPublication(frame).task;
			if (entry.tid == tid)
			{
				assert(entry.overrides == task.overrides);
				assert(!entry.live_model.isNull);
				updates ~= entry.live_model.get;
			}
		}
		return updates;
	}

	TaskOverrides offeredRevert()
	{
		import std.json : JSONType, parseJSON;

		app.taskList.publisher.flush();
		foreach_reverse (frame; base.socket.sent)
		{
			if (!jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
				continue;
			auto entry = jsonParse!TestCatalogPublication(frame).task;
			if (entry.tid != tid)
				continue;
			auto live = entry.live_model.get;
			assert(live.status == LiveModelStatus.refused && !live.revert.isNull);
			auto raw = parseJSON(frame)["task"]["live_model"]["revert"];
			foreach (field, value; raw.object)
				assert(value.type != JSONType.null_, "Revert serialized JSON null for " ~ field);
			auto candidate = live.revert.get;
			assert(jsonParse!TaskOverrides(toJson(candidate)) == candidate);
			return candidate;
		}
		assert(false, "Missing Revert task update");
	}

	void settle(Exception refusal = null)
	{
		assert(published().status == LiveModelStatus.applying);
		if (refusal is null)
		{
			auto running = published();
			auto change = session.requests[$ - 1];
			session.gate.fulfill(pair(change.model.get(running.model), change.effort.get(running.effort)));
		}
		else
			session.gate.reject(refusal);
		drainNextTicks();
	}

	void assertSynced()
	{
		auto live = published();
		auto desired = runner.launchModelSpec(task);
		assert(live.status == LiveModelStatus.synced);
		assert(live.model == desired.model && live.effort == desired.effort);
	}

	void reloadAliases(ModelSpec[string] aliases)
	{

		app.runtimeState.registeredAgent(task.agentName).setModelAliases(aliases);
		app.liveModelSync.reconcileAll();
	app.taskList.publisher.flush();
	}
}

private void reloadInheritedModel(LiveSettingsFixture f, string modelYaml)
{
	auto projectConfig = buildPath(f.task.projectPath, ".cydo");
	mkdirRecurse(projectConfig);
	write(buildPath(projectConfig, "task-types.yaml"),
		"task_types:\n  test:\n    model_class: " ~ modelYaml ~ "\n");
	f.app.onProjectConfigChanged(f.task.projectPath);
	drainNextTicks();
}

private void assertRefusalSurvivesInvalidDefaults(LiveSettingsFixture f)
{
	auto refused = f.published();
	assert(refused.status == LiveModelStatus.refused);
	auto requests = f.session.requests.dup;

	reloadInheritedModel(f, `"{{ ' large ' }}"`);
	auto invalid = f.published();
	assert(invalid.status == LiveModelStatus.refused);
	assert(invalid.reason.canFind("leading or trailing whitespace"), invalid.reason);
	assert(invalid.model == refused.model && invalid.effort == refused.effort);
	assert(f.session.requests == requests);

	auto offset = f.base.socket.sent.length;
	reloadInheritedModel(f, "large");
	assert(f.liveUpdatesSince(offset) == [refused]);
	assert(f.session.requests == requests);
}

private ModelSpec pair(string model, string effort = null)
{
	return ModelSpec(ModelSpecFields(model, effort));
}

private TaskOverrides selection(string model)
{
	return TaskOverrides(model_class: nullable(model));
}

private final class ReportingModelSession : GatedModelChangeSession, LiveSwitchSession
{
	void delegate(ModelSpec, NativeModelRefusal) reportModel;
	bool satisfies(ModelSpec desired, ModelSpec running) { return desired == running; }
	ModelSpec canonicalDesired(ModelSpec desired) { return desired; }
	@property void onOpenedModel(void delegate(ModelSpec, NativeModelRefusal) callback) { reportModel = callback; }
}

private void checkFirstOpenedModelSnapshot(bool reloadDuringOpen)
{
	import std.json : parseJSON;

	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	auto original = pair("original", "low");
	auto latest = pair("latest", "high");
	f.reloadAliases(["large": original]);
	f.task.overrides = selection("large");
	f.app.persistence.setOverrides(f.tid, toJson(f.task.overrides));
	f.setupRunner(&f.app.taskList.catalogChanged);

	auto session = new ReportingModelSession;
	f.session = session;
	session.starting = true;
	session.setEligible(false);
	f.runner.mapTestSession(f.tid, session, f.app.taskAgent(f.task).require(),
		sessionConfig: SessionConfig(model: original.model, effort: original.effort),
		appliedOverrides: f.task.overrides);
	f.app.taskList.catalogChanged(f.tid);
	f.app.taskList.publisher.flush();
	auto startup = f.base.socket.sent[$ - 1];
	assert(jsonParse!TestCatalogPublication(startup).task.alive);
	assert("live_model" !in parseJSON(startup)["task"].object);
	assert(f.runner.liveModelView(f.tid).isNull);

	if (reloadDuringOpen)
	{
		auto offset = f.base.socket.sent.length;
		f.reloadAliases(["large": latest]);
		drainNextTicks();
		size_t snapshots;
		foreach (frame; f.base.socket.sent[offset .. $])
		{
			if (!jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
				continue;
			auto entry = jsonParse!TestCatalogPublication(frame).task;
			if (entry.tid != f.tid)
				continue;
			++snapshots;
			assert(entry.alive && f.session.publishedInputState == InputState.starting);
			assert("live_model" !in parseJSON(frame)["task"].object);
		}
		assert(snapshots == 0, "An unchanged opening row is coalesced");
		assert(f.runner.liveModelView(f.tid).isNull);
	}
	assert(session.requests.length == 0);

	auto beforeReport = f.base.socket.sent.length;
	session.reportModel(original, NativeModelRefusal.init);
	auto first = f.liveUpdatesSince(beforeReport);
	assert(first.length == 1, toJson(first));
	assert(first[0].model == original.model && first[0].effort == original.effort);
	assert(first[0].status == (reloadDuringOpen ? LiveModelStatus.waiting : LiveModelStatus.synced));
	session.starting = false;
	session.setEligible(true);
	drainNextTicks();

	auto live = f.published();
	assert(live.model == original.model && live.effort == original.effort);
	if (reloadDuringOpen)
	{
		assert(live.status == LiveModelStatus.applying);
		assert(session.requests == [ModelChange(nullable(latest.model), nullable(latest.effort))]);
		f.settle();
		f.assertSynced();
	}
	else
	{
		assert(live.status == LiveModelStatus.synced);
		assert(session.requests.length == 0);
	}
}

@("The first live model snapshot reconciles the latest saved pair after startup")
unittest
{
	checkFirstOpenedModelSnapshot(true);
}

@("An opened model matching launch settings publishes synced without another apply")
unittest
{
	checkFirstOpenedModelSnapshot(false);
}

@("A session fallback publishes refusal until the next saved model change")
unittest
{
	auto f = new LiveSettingsFixture("claude");
	scope (exit) f.close();
	auto saved = pair("original", "high");
	auto fallback = pair("fallback", "high");
	auto replacement = pair("replacement", "low");
	f.reloadAliases(["large": saved, "small": replacement]);
	reloadInheritedModel(f, "large");
	f.setupRunner(&f.app.taskList.catalogChanged);
	auto session = new ReportingModelSession;
	f.session = session;
	f.runner.mapTestSession(f.tid, session, f.app.taskAgent(f.task).require(),
		appliedOverrides: f.task.overrides);
	session.reportModel(saved, NativeModelRefusal.init);
	drainNextTicks();
	f.assertSynced();

	session.setEligible(false);
	auto beforeFallback = f.base.socket.sent.length;
	enum reason = "Claude refused; switched to the fallback model";
	session.reportModel(fallback, NativeModelRefusal(saved, reason));
	drainNextTicks();
	assert(session.requests.length == 0);
	auto live = f.published();
	assert(live.status == LiveModelStatus.refused && live.reason == reason);
	assert(live.model == fallback.model && live.effort == fallback.effort);
	session.setEligible(true);
	drainNextTicks();
	assert(session.requests.length == 0);
	foreach (update; f.liveUpdatesSince(beforeFallback))
		assert(update.status == LiveModelStatus.refused && update.reason == reason);
	assertRefusalSurvivesInvalidDefaults(f);
	f.save("replacement", selection("small"));
	assert(session.requests == [ModelChange(nullable(replacement.model), nullable(replacement.effort))]);
	assert(f.published().status == LiveModelStatus.applying);
	f.settle();
	f.assertSynced();
}

@("Antigravity keeps its rolled-back pair and effort refusal across invalid inherited defaults")
unittest
{
	import cydo.agent.drivers.agy : AgyAgent;

	auto f = new LiveSettingsFixture("agy");
	scope (exit) f.close();
	f.app.runtimeState.testConfig.agents["agy"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.agy, true));
	f.app.runtimeState.testAgentsByName["agy"] = new AgyAgent;
	auto running = pair("gemini-4-neon", "xhigh");
	auto requested = pair("gemini-3.1-pro", "xhigh");
	f.reloadAliases(["large": running]);
	reloadInheritedModel(f, "large");
	f.start();
	f.reloadAliases(["large": requested]);
	assert(f.session.requests == [ModelChange(nullable(requested.model), nullable(requested.effort))]);

	enum reason = "xhigh is unavailable on Gemini 3.1 Pro";
	f.settle(new UnsupportedModelEffort(reason));
	auto refused = f.published();
	assert(refused.model == running.model && refused.effort == running.effort);
	assert(refused.effort_unsupported && refused.reason == reason);
	assertRefusalSurvivesInvalidDefaults(f);
}

@("A refusal during a combined switch remains refused after an equivalent reload")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	auto original = pair("original", "high");
	auto requested = pair("requested", "low");
	auto fallback = pair("fallback", "low");
	f.reloadAliases(["large": original]);
	f.task.overrides = selection("large");
	f.app.persistence.setOverrides(f.tid, toJson(f.task.overrides));
	f.setupRunner(&f.app.taskList.catalogChanged);
	auto session = new ReportingModelSession;
	f.session = session;
	f.runner.mapTestSession(f.tid, session, f.app.taskAgent(f.task).require(),
		appliedOverrides: f.task.overrides);
	session.reportModel(original, NativeModelRefusal.init);
	drainNextTicks();
	f.assertSynced();

	f.reloadAliases(["large": requested]);
	assert(session.requests == [ModelChange(nullable(requested.model), nullable(requested.effort))]);
	assert(f.published().status == LiveModelStatus.applying);
	enum reason = "Requested model refused by the session";
	session.reportModel(pair(fallback.model, original.effort), NativeModelRefusal(requested, reason));
	drainNextTicks();
	session.gate.fulfill(fallback);
	drainNextTicks();

	auto refused = f.published();
	assert(refused.status == LiveModelStatus.refused && refused.reason == reason);
	assert(refused.model == fallback.model && refused.effort == fallback.effort);
	auto beforeReload = f.base.socket.sent.length;
	f.reloadAliases(["large": requested, "small": original]);
	assert(f.liveUpdatesSince(beforeReload).length == 0);
	assert(f.published() == refused);
	assert(session.requests.length == 1);
}

@("An alias reload changes effort alone and resends nonempty effort when the model changes")
unittest
{
	import cydo.agent.drivers.opencode : OpencodeAgent;

	foreach (agent; ["test", "opencode"])
	{
		auto f = new LiveSettingsFixture(agent);
		scope (exit) f.close();
		if (agent == "opencode")
		{
			f.app.runtimeState.testConfig.agents[agent] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.opencode, true));
			f.app.runtimeState.testAgentsByName[agent] = new OpencodeAgent;
		}
		f.reloadAliases(["large": pair("provider/first", "low")]);
		f.start(selection("large"));
		f.reloadAliases(["large": pair("provider/first", "high")]);
		assert(f.session.requests == [ModelChange(effort: nullable("high"))]);
		f.settle();
		f.assertSynced();

		f.save("same-resolution", TaskOverrides(model_class: nullable("large"), effort: nullable("high")));
		assert(f.session.requests.length == 1);

		f.reloadAliases(["large": pair("provider/second", "high")]);
		assert(f.session.requests.length == 2);
		assert(f.session.requests[1] == ModelChange(nullable("provider/second"), nullable("high")));
		f.settle();
		f.assertSynced();
	}
}

@("Global and project task type reloads apply inherited models and preserve explicit overrides")
unittest
{
	foreach (project; [false, true])
		foreach (explicitOverride; [false, true])
		{
			auto f = new LiveSettingsFixture;
			scope (exit) f.close();
			auto root = f.scratch.path;
			auto global = buildPath(root, "task-types.yaml");
			enum prefix = "task_types:\n  worker:\n    model_class: ";
			write(global, prefix ~ "first\n");
			f.app.taskTypeCatalog = new TaskTypeCatalog(f.app.configDir, repositoryTestPath("defs"),
				global, (string name) => [name]);
			f.app.taskTypeCatalog.reloadGlobal();
			f.task.taskType = "worker";
			mkdirRecurse(f.task.projectPath);
			f.start(explicitOverride ? selection("pinned") : TaskOverrides.init);

			if (project)
			{
				auto projectConfigDir = buildPath(f.task.projectPath, ".cydo");
				mkdirRecurse(projectConfigDir);
				write(buildPath(projectConfigDir, "task-types.yaml"), prefix ~ "second\n");
				f.app.onProjectConfigChanged(f.task.projectPath);
			}
			else
			{
				write(global, prefix ~ "second\n");
				f.app.onUserTaskTypesChanged();
			}
			if (explicitOverride)
				assert(f.session.requests.length == 0);
			else
			{
				assert(f.session.requests == [ModelChange(model: nullable("second"))]);
				f.settle();
				f.assertSynced();
			}
		}
}

@("A live override is saved and acknowledged before the driver starts applying")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.start(selection("first"));
	auto next = selection("second");
	f.session.onSetModel = () {
		assert(jsonParse!TaskOverrides(f.app.persistence.loadTasks()[0].overrides) == next);
		assertTaskWriteResult(writeResult(f.base.socket, "next"), WsMessage(
			type: WsRequestType.set_task_overrides, tid: f.tid, correlation_id: "next", overrides: next));
	};
	f.save("next", next);
	assert(f.session.requests == [ModelChange(model: nullable("second"))]);
	auto applying = f.published();
	assert(applying.status == LiveModelStatus.applying && applying.model == "first");
	f.settle();
	f.assertSynced();
}

@("A driver refusal preserves saved settings and offers the prior running overrides")
unittest
{
	foreach (unsupportedEffort; [false, true])
	{
		auto f = new LiveSettingsFixture;
		scope (exit) f.close();
		auto original = selection("running");
		f.start(original);
		auto saved = TaskOverrides(model_class: nullable("pending"), effort: nullable("xhigh"));
		f.save("pending", saved);
		enum reason = "Driver declined the saved selection";
		f.settle(unsupportedEffort ? new UnsupportedModelEffort(reason) : new Exception(reason));
		auto refused = f.published();
		assert(refused.status == LiveModelStatus.refused && refused.reason == reason);
		assert(refused.effort_unsupported == unsupportedEffort && refused.revert.get == original);
		assert(refused.model == "running");
		assert(f.task.overrides == saved);
		assert(jsonParse!TaskOverrides(f.app.persistence.loadTasks()[0].overrides) == saved);
		f.save("revert", refused.revert.get);
		assert(f.session.requests.length == 1);
		f.assertSynced();
	}
}

@("Reload refusal offers a resolution-equivalent Revert and retries only a new pair")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.reloadAliases(["large": pair("running", "low")]);
	f.start(selection("large"));

	auto effortOnly = ["large": pair("running", "high")];
	f.reloadAliases(effortOnly);
	f.settle(new Exception("Driver denied high effort"));
	auto refused = f.published();
	assert(refused.status == LiveModelStatus.refused && refused.reason == "Driver denied high effort");
	assert(refused.revert.get == TaskOverrides(model_class: nullable("large"), effort: nullable("low")));
	f.reloadAliases(effortOnly);
	assert(f.session.requests.length == 1);

	f.save("same-pair", TaskOverrides(model_class: nullable("running"), effort: nullable("high")));
	assert(f.session.requests.length == 1);
	assert(f.published().revert.get == TaskOverrides(model_class: nullable("running"), effort: nullable("low")));

	f.save("new-pair", TaskOverrides(model_class: nullable("running"), effort: nullable("medium")));
	assert(f.session.requests.length == 2);
	f.settle();
	f.assertSynced();
}

@("Revert pins the running model when a refused reload retargets its alias")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.reloadAliases(["large": pair("running", "low")]);
	f.start(selection("large"));
	f.reloadAliases(["large": pair("replacement", "low")]);
	f.settle(new Exception("Driver declined the replacement model"));

	auto refused = f.published();
	assert(refused.status == LiveModelStatus.refused);
	assert(refused.revert.get == TaskOverrides(model_class: nullable("running"), effort: nullable("low")));
	f.save("revert", refused.revert.get);
	assert(f.session.requests.length == 1);
	f.assertSynced();
}

@("Reload changes Revert candidates even while its refused desired pair stays unchanged")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.reloadAliases(["original": pair("running", "low"), "next": pair("running", "high")]);
	f.start(selection("original"));
	f.save("next", selection("next"));
	f.settle(new Exception("Driver denied high effort"));
	assert(f.published().revert.get == selection("original"));

	f.reloadAliases(["original": pair("different", "low"), "next": pair("running", "high")]);
	assert(f.session.requests.length == 1);
	assert(f.published().revert.get == TaskOverrides(model_class: nullable("next"), effort: nullable("low")));
}

@("Copilot saves a live model selection and reports that it applies on restart")
unittest
{
	auto f = new LiveSettingsFixture("copilot");
	scope (exit) f.close();
	f.app.runtimeState.testConfig.agents["copilot"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.copilot, true));
	f.app.runtimeState.testAgentsByName["copilot"] = new CopilotAgent;
	f.reloadAliases(["large": pair("first")]);
	f.start(selection("large"));
	f.reloadAliases(["large": pair("second")]);
	auto refused = f.published();
	assert(refused.status == LiveModelStatus.refused && refused.reason.canFind("apply when the task restarts"));
	assert(refused.model == "first" && f.session.requests.length == 0);

	f.save("third", selection("third"));
	assert(f.published() == refused);
	assert(f.session.requests.length == 0);

	auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: f.tid, correlation_id: "effort",
		overrides: TaskOverrides(model_class: nullable("third"), effort: nullable("high")));
	f.app.handleWsMessage(f.base.socket.client, toJson(request));
	assertTaskWriteResult(writeResult(f.base.socket, "effort"), request,
		"The configured agent does not support effort");
	assert(f.task.overrides == selection("third") && f.session.requests.length == 0);
}

private void checkCopilotRevertDuringSubmission(bool startup)
{
	auto f = new LiveSettingsFixture("copilot");
	scope (exit) f.close();
	f.app.runtimeState.testConfig.agents["copilot"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.copilot, true));
	f.app.runtimeState.testAgentsByName["copilot"] = new CopilotAgent;
	enum next = "second";
	auto aliases = ["large": pair(next)];
	auto original = selection("large");
	auto running = selection("first");
	f.reloadAliases(["large": pair("first")]);
	f.start(original);
	f.task.firstSubmissionAccepted = !startup;
	f.session.starting = startup;
	f.session.setEligible(!startup);
	if (!startup)
	{
		f.reloadAliases(aliases);
		assert(f.offeredRevert() == running);
	}

	enum item = "00000000-0000-4000-8000-000000000022";
	f.app.handleWsMessage(f.base.socket.client, toJson(testSealDraft(f.app, f.tid, "prompt", item)));
	drainNextTicks();
	if (startup)
		assert(f.session.sendCalls == 0 && f.task.outbox.length == 1 && !f.task.firstSubmissionAccepted);
	else
		assert(f.session.sendCalls == 1 && f.task.sending.get.id == item);

	f.reloadAliases(aliases);
	auto refused = f.published();
	assert(refused.status == LiveModelStatus.refused && refused.revert == nullable(running),
		"Reload must offer the running pair even while model writes are locked");
	auto write = WsMessage(type: WsRequestType.set_task_overrides, tid: f.tid,
		correlation_id: "locked-revert", overrides: running);
	f.app.handleWsMessage(f.base.socket.client, toJson(write));
	assertTaskWriteResult(writeResult(f.base.socket, write.correlation_id), write,
		startup ? "The task is starting" : betweenTurnsRejection);
	assert(f.task.overrides == original);

	if (startup)
	{
		f.session.starting = false;
		f.session.setEligible(true);
		drainNextTicks();
		assert(f.session.sendCalls == 1 && f.task.sending.get.id == item);
	}
	f.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(f.task.firstSubmissionAccepted && f.task.sending.isNull);
	f.save("unlocked-revert", f.offeredRevert());
	assert(f.session.requests.length == 0);
	f.assertSynced();
}

@("Copilot reload keeps Revert while a prompt submission is in flight")
unittest
{
	checkCopilotRevertDuringSubmission(false);
}

@("Copilot reload offers Revert while the first prompt waits for startup")
unittest
{
	checkCopilotRevertDuringSubmission(true);
}

@("Antigravity Revert explicitly clears a newly inherited effort")
unittest
{
	import cydo.agent.drivers.agy : AgyAgent;

	auto f = new LiveSettingsFixture("agy");
	scope (exit) f.close();
	f.app.runtimeState.testConfig.agents["agy"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.agy, true));
	f.app.runtimeState.testAgentsByName["agy"] = new AgyAgent;
	enum model = "gemini-3.1-pro";
	f.reloadAliases(["large": pair(model)]);
	f.start(selection("large"));
	f.reloadAliases(["large": pair(model, "xhigh"), model: pair(model, "xhigh")]);
	assert(f.session.requests == [ModelChange(effort: nullable("xhigh"))]);
	f.settle(new Exception("Thinking level xhigh is not offered"));

	auto revert = f.offeredRevert();
	assert(revert == TaskOverrides(model_class: nullable("large"), effort: nullable("")));
	f.save("revert-default-effort", revert);
	assert(f.session.requests.length == 1);
	f.assertSynced();
}

@("Copilot's offered Revert restores the running model and preserves restart-only settings")
unittest
{
	auto f = new LiveSettingsFixture("copilot");
	scope (exit) f.close();
	f.app.runtimeState.testConfig.agents["copilot"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.copilot, true));
	f.app.runtimeState.testAgentsByName["copilot"] = new CopilotAgent;
	// The native binding can represent default effort as a non-null empty string.
	f.reloadAliases(["large": pair("first", "")]);
	f.start(TaskOverrides(model_class: nullable("large"), unsandboxed_command_execution: nullable("no")));
	f.reloadAliases(["large": pair("second")]);

	f.save("revert", f.offeredRevert());
	assert(f.task.overrides == TaskOverrides(model_class: nullable("first"),
		unsandboxed_command_execution: nullable("no")));
	assert(f.session.requests.length == 0);
	f.assertSynced();
}

@("Claude can save Revert when the running alias gains invalid effort")
unittest
{
	auto f = new LiveSettingsFixture("claude");
	scope (exit) f.close();
	f.reloadAliases(["large": pair("sonnet")]);
	f.start(selection("large"));
	f.reloadAliases(["large": pair("sonnet", "invalid-effort-probe")]);

	assert(f.published().reason.canFind("Invalid effort"));
	f.save("revert", f.offeredRevert());
	assert(f.session.requests.length == 0);
	f.assertSynced();
	assert(f.published().model == "sonnet" && f.published().effort == "");
}

@("Revert restores a removed Pi or OpenCode alias running on default effort")
unittest
{
	import cydo.agent.drivers.opencode : OpencodeAgent;
	import cydo.agent.drivers.pi : PiAgent;

	foreach (driver; [AgentDriver.pi, AgentDriver.opencode])
	{
		auto name = driver == AgentDriver.pi ? "pi" : "opencode";
		auto f = new LiveSettingsFixture(name);
		scope (exit) f.close();
		f.app.runtimeState.testConfig.agents[name] = AgentConfig(driver: SetInfo!AgentDriver(driver, true));
		f.app.runtimeState.testAgentsByName[name] = driver == AgentDriver.pi ? cast(Agent) new PiAgent : new OpencodeAgent;
		f.reloadAliases(["large": pair("anthropic/sonnet")]);
		f.start(selection("large"));
		f.reloadAliases(null);
		f.settle(new Exception("Driver declined the model reset"));

		f.save("revert", f.offeredRevert());
		assert(f.session.requests.length == 1, name);
		f.assertSynced();
		assert(f.published().model == "anthropic/sonnet" && f.published().effort == "", name);
	}
}

@("Task updates serialize both live defaults as empty strings")
unittest
{
	import std.json : JSONType, parseJSON;

	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.start();
	f.app.taskList.catalogChanged(f.tid);
	f.app.taskList.publisher.flush();
	auto live = parseJSON(f.base.socket.sent[$ - 1])["task"]["live_model"];
	foreach (field; ["model", "effort"])
	{
		assert(live[field].type == JSONType.string, field ~ ": " ~ live[field].toString());
		assert(live[field].str == "");
	}
}

@("Each live model write publishes a truthful task update")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.start(selection("running"));
	auto offset = f.base.socket.sent.length;
	f.session.onSetModel = () {
		auto frames = f.base.socket.sent[offset .. $];
		assert(frames.length == 2);
		auto applying = jsonParse!TestCatalogPublication(frames[0]);
		assert(applying.task.overrides == selection("replacement"));
		assert(applying.task.live_model.get.status == LiveModelStatus.applying);
		assert(jsonParse!TaskWriteResultMessage(frames[1]).correlation_id == "next");
	};
	f.save("next", selection("replacement"));
	drainNextTicks();
	auto updates = f.liveUpdatesSince(offset);
	assert(updates.length == 1, "Expected one task_updated for the write");
	assert(updates[0].status == LiveModelStatus.applying && updates[0].model == "running");
	f.settle();
	f.assertSynced();
}

@("Each alias reload publishes a truthful task update")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.reloadAliases(["large": pair("running", "low")]);
	f.start(selection("large"));

	f.app.runtimeState.registeredAgent("test").setModelAliases(["large": pair("replacement", "high")]);
	auto offset = f.base.socket.sent.length;
	// Config reload can already have a task snapshot queued by another config change.
	f.app.liveModelSync.reconcileAll();
	f.app.taskList.publisher.flush();
	drainNextTicks();
	auto updates = f.liveUpdatesSince(offset);
	assert(updates.length == 1, "Expected one task_updated for the reload");
	assert(updates[0].status == LiveModelStatus.applying && updates[0].model == "running" && updates[0].effort == "low");
	f.settle();
	f.assertSynced();
}

@("Live model reload waits for all project snapshots despite a notice flush")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	auto app = f.app;
	auto global = buildPath(f.scratch.path, "task-types.yaml");
	enum prefix = "task_types:\n  worker:\n    model_class: ";
	write(global, prefix ~ "large\n");
	string[] installed;
	bool reloading;
	size_t[] noticeOffsets;
	GatedModelChangeSession otherSession;
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"),
		global, (string name) => [name], (string project, string error, bool kept) {
			if (!reloading)
				return;
			assert(error is null);
			assert(f.session.requests.length == 0 && otherSession.requests.length == 0);
			app.notices.reportProjectTaskTypeLoad(project, "Project reload notice fixture", true);
			noticeOffsets ~= f.base.socket.sent.length;
		}, null, (string project) {
			if (reloading && project.length)
				installed ~= project;
		});
	auto other = buildPath(f.scratch.path, "other");
	foreach (path; [f.task.projectPath, other])
	{
		mkdirRecurse(buildPath(path, ".cydo"));
		app.taskTypeCatalog.getTaskTypesForProject(path);
	}
	int otherTid = f.tid + 1;
	app.tasks[otherTid] = TaskData(otherTid, "local", other);
	app.tasks[otherTid].taskType = "worker";
	app.tasks[otherTid].agentName = "test";
	app.tasks[otherTid].status = TaskStatus.active;
	f.task.taskType = "worker";
	auto agent = app.runtimeState.registeredAgent("test");
	agent.setModelAliases(["large": pair("original")]);
	f.start();
	otherSession = f.launch(otherTid);
	app.taskList.publisher.flush();

	// Both old snapshots would now resolve to the intermediate alias. Each
	// project replaces it, so neither session should receive that selection.
	agent.setModelAliases(["large": pair("intermediate")]);
	write(buildPath(f.task.projectPath, ".cydo", "task-types.yaml"), prefix ~ "final-model\n");
	write(buildPath(other, ".cydo", "task-types.yaml"), prefix ~ "original\n");
	auto offset = f.base.socket.sent.length;
	reloading = true;
	app.onUserTaskTypesChanged();
	assert(installed.length == 2);
	assert(noticeOffsets.length == 2 && offset < noticeOffsets[0] && noticeOffsets[0] < noticeOffsets[1]);
	foreach (noticeOffset; noticeOffsets)
		assert(jsonParse!TestPublicationProbe(f.base.socket.sent[noticeOffset - 1]).type == "notices_list");
	foreach (frame; f.base.socket.sent[offset .. noticeOffsets[$ - 1]])
		if (jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
		{
			auto live = jsonParse!TestCatalogPublication(frame).task.live_model;
			assert(live.isNull || live.get.status != LiveModelStatus.applying);
		}
	assert(otherSession.requests.length == 0);
	assert(f.session.requests == [ModelChange(model: nullable("final-model"))]);
	f.settle();
	f.assertSynced();
}

@("A second alias reload coalesces an identical waiting or applying row")
unittest
{
	foreach (eligible; [false, true])
	{
		auto f = new LiveSettingsFixture;
		scope (exit) f.close();
		f.reloadAliases(["large": pair("running", "low")]);
		f.start(selection("large"));
		f.session.setEligible(eligible);
		f.reloadAliases(["large": pair("first", "medium")]);
		auto expected = eligible ? LiveModelStatus.applying : LiveModelStatus.waiting;
		assert(f.published().status == expected);

		auto offset = f.base.socket.sent.length;
		f.reloadAliases(["large": pair("latest", "high")]);
		drainNextTicks();
		auto updates = f.liveUpdatesSince(offset);
		assert(updates.length == 0, "The same phase and running pair produce no catalog delta");

		if (eligible)
			f.settle();
		else
		{
			f.session.setEligible(true);
			drainNextTicks();
		}
		assert(f.session.requests[$ - 1] == ModelChange(nullable("latest"), nullable("high")));
		f.settle();
		f.assertSynced();
	}
}

@("A refusal received while applying cannot refuse a newer saved model")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	auto fable = pair("claude-fable-5-2", "high");
	auto opus = pair("claude-opus-4-8", "high");
	auto sonnet = pair("claude-sonnet-5-5", "high");
	f.reloadAliases(["large": opus]);
	f.task.overrides = selection("large");
	f.app.persistence.setOverrides(f.tid, toJson(f.task.overrides));
	f.setupRunner(&f.app.taskList.catalogChanged);
	auto session = new ReportingModelSession;
	f.session = session;
	f.runner.mapTestSession(f.tid, session, f.app.taskAgent(f.task).require(),
		appliedOverrides: f.task.overrides);
	session.reportModel(opus, NativeModelRefusal.init);
	drainNextTicks();

	f.reloadAliases(["large": fable]);
	assert(f.published().status == LiveModelStatus.applying);
	f.reloadAliases(["large": sonnet]);
	session.reportModel(opus, NativeModelRefusal(fable, "Model refused; switched to Opus 4.8"));
	assert(f.published().status == LiveModelStatus.applying);
	session.gate.fulfill(opus);
	drainNextTicks();

	assert(session.requests == [ModelChange(nullable(fable.model), nullable("high")),
		ModelChange(nullable(sonnet.model), nullable("high"))]);
	assert(f.published().status == LiveModelStatus.applying);
	f.settle();
	f.assertSynced();
}

@("A successful native mapping settles the saved pair after one apply")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.reloadAliases(["large": pair("initial", "low")]);
	f.start(selection("large"));
	auto aliases = ["large": pair("requested", "high")];
	f.reloadAliases(aliases);
	assert(f.session.requests == [ModelChange(nullable("requested"), nullable("high"))]);
	f.session.gate.fulfill(pair("resolved", "medium"));
	drainNextTicks();

	auto settled = f.published();
	assert(settled.status == LiveModelStatus.synced);
	assert(settled.model == "resolved" && settled.effort == "medium");
	f.reloadAliases(aliases);
	drainNextTicks();
	assert(f.session.requests.length == 1);
	assert(f.published() == settled);
}

@("Model eligibility rises during apply leave success and refusal unchanged")
unittest
{
	foreach (refused; [false, true])
	{
		auto f = new LiveSettingsFixture;
		scope (exit) f.close();
		f.start(selection("running"));
		f.save("next", selection("replacement"));
		f.session.setEligible(false);
		f.session.setEligible(true);
		drainNextTicks();
		assert(f.session.requests.length == 1);
		f.settle(refused ? new Exception("Driver declined replacement") : null);
		assert(f.session.requests.length == 1);
		assert(f.published().status == (refused ? LiveModelStatus.refused : LiveModelStatus.synced));
	}
}

@("A dirty apply waits for eligibility before applying the latest reload")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.reloadAliases(["large": pair("running")]);
	f.start(selection("large"));
	f.reloadAliases(["large": pair("first")]);
	f.session.setEligible(false);
	f.reloadAliases(["large": pair("latest")]);
	f.settle();
	assert(f.published().status == LiveModelStatus.waiting);
	assert(f.session.requests == [ModelChange(model: nullable("first"))]);

	f.session.setEligible(true);
	drainNextTicks();
	assert(f.session.requests == [ModelChange(model: nullable("first")), ModelChange(model: nullable("latest"))]);
	f.settle();
	f.assertSynced();
}

@("A scheduled retry rechecks eligibility when its tick runs")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.reloadAliases(["large": pair("running")]);
	f.start(selection("large"));
	f.session.setEligible(false);
	f.reloadAliases(["large": pair("replacement")]);

	f.session.setEligible(true);
	assert(f.runner.liveModelHoldsOutbox(f.tid));
	f.session.setEligible(false);
	drainNextTicks();
	assert(f.session.requests.length == 0);
	assert(f.runner.liveModelView(f.tid).get.status == LiveModelStatus.waiting);
	assert(!f.runner.liveModelHoldsOutbox(f.tid));

	f.session.setEligible(true);
	drainNextTicks();
	assert(f.session.requests == [ModelChange(model: nullable("replacement"))]);
	f.settle();
	f.assertSynced();
}

private void checkCoalescedPublications(Exception intermediateFailure)
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.reloadAliases(["large": pair("second", "low")]);
	f.start(TaskOverrides(model_class: nullable("first"), effort: nullable("low")));
	f.save("intermediate", TaskOverrides(model_class: nullable("intermediate"), effort: nullable("medium")));
	f.save("saved", selection("large"));
	f.reloadAliases(["large": pair("latest", "high")]);
	assert(f.session.requests == [ModelChange(nullable("intermediate"), nullable("medium"))]);
	auto offset = f.base.socket.sent.length;
	f.settle(intermediateFailure);
	assert(f.session.requests.length == 2);
	assert(f.session.requests[1] == ModelChange(nullable("latest"), nullable("high")));
	auto updates = f.liveUpdatesSince(offset);
	assert(updates.length == (intermediateFailure is null ? 1 : 0),
		"Settlement publishes only a change to the running pair");
	foreach (live; updates)
	{
		assert(live.status == LiveModelStatus.applying,
			"Published a settled status while the latest switch was still gated");
		assert(live.model == (intermediateFailure is null ? "intermediate" : "first"));
		assert(live.effort == (intermediateFailure is null ? "medium" : "low"));
	}
	f.settle();
	f.assertSynced();
}

@("A coalesced successful apply does not publish the superseded pair as synced")
unittest
{
	checkCoalescedPublications(null);
}

@("A coalesced failed apply does not publish a refusal for the superseded pair")
unittest
{
	checkCoalescedPublications(new Exception("Driver declined the intermediate model"));
}

@("A discarded binding's late settlement does not overwrite its replacement")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.start(selection("first"));
	f.save("pending", selection("second"));
	auto old = f.session;
	assert(f.published().status == LiveModelStatus.applying);
	f.runner.unmapTestSession(f.tid);
	f.app.taskList.catalogChanged(f.tid);
	f.app.taskList.publisher.flush();
	auto stopped = jsonParse!TestCatalogPublication(f.base.socket.sent[$ - 1]).task;
	assert(!stopped.alive && stopped.live_model.isNull);
	f.save("stopped", selection("third"));
	f.session = f.launch(f.tid);
	f.app.taskList.catalogChanged(f.tid);
	f.app.taskList.publisher.flush();
	f.assertSynced();
	auto frames = f.base.socket.sent.length;
	old.gate.fulfill(pair("second", null));
	drainNextTicks();
	assert(f.base.socket.sent.length == frames);
	assert(f.runner.liveModelView(f.tid).get.model == "third");
	assert(f.session.requests.length == 0);
}

@("An unresolved desired model and a valid default produce different live outcomes")
unittest
{
	import cydo.agent.drivers.opencode : OpencodeAgent;

	auto f = new LiveSettingsFixture("opencode");
	scope (exit) f.close();
	f.app.runtimeState.testConfig.agents["opencode"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.opencode, true));
	f.app.runtimeState.testAgentsByName["opencode"] = new OpencodeAgent;
	f.reloadAliases(["large": pair("provider/running", "low")]);
	f.start(selection("large"));
	f.reloadAliases(["large": pair("invalid-model")]);
	auto refused = f.published();
	assert(refused.status == LiveModelStatus.refused && refused.reason.canFind("invalid-model"));
	assert(f.session.requests.length == 0);

	f.reloadAliases(null);
	assert(f.session.requests.length == 1);
	assert(!f.session.requests[0].model.isNull && f.session.requests[0].model.get.length == 0);
	assert(!f.session.requests[0].effort.isNull && f.session.requests[0].effort.get.length == 0);
	enum reason = "Model can't be cleared on a running task. Start a new task to use the default model.";
	f.settle(new Exception(reason));
	auto clear = f.published();
	assert(clear.status == LiveModelStatus.refused && clear.reason == reason);
}

@("A live OpenCode task with a missing task type can select the native default")
unittest
{
	import cydo.agent.drivers.opencode : OpencodeAgent;

	auto f = new LiveSettingsFixture("opencode");
	scope (exit) f.close();
	auto agent = new OpencodeAgent;
	agent.setModelAliases(["large": pair("provider/configured", "low"),
		"running": pair("provider/running", "high")]);
	f.app.runtimeState.testConfig.agents["opencode"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.opencode, true));
	f.app.runtimeState.testAgentsByName["opencode"] = agent;
	f.task.taskType = "removed-task-type";
	f.start(selection("running"));

	f.base.socket.sent = null;
	f.app.handleWsMessage(f.base.socket.client,
		toJson(WsMessage(type: WsRequestType.request_task_settings, tid: f.tid)));
	assert(f.base.socket.sent.length == 1);
	auto settings = jsonParse!TaskSettingsMessage(f.base.socket.sent[0]);
	assert(settings.type == "task_settings" && settings.task_type == "removed-task-type");
	assert(settings.defaults.error is null, settings.defaults.error);
	assert(settings.defaults.model_class == "", settings.defaults.model_class);
	assert(settings.defaults.model == "", settings.defaults.model);
	assert(settings.defaults.effort == "", settings.defaults.effort);

	f.save("native-default", TaskOverrides.init);
	assert(f.session.requests == [ModelChange(Nullable!string(""), Nullable!string(""))]);
}

@("A model reload reconciles sessions in task order and isolates errors")
unittest
{
	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	auto app = f.app;
	app.runtimeState.testConfig.agents["copilot"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.copilot, true));
	app.runtimeState.testAgentsByName["copilot"] = new CopilotAgent;

	int addTask(string agent)
	{
		auto id = app.persistence.createTask();
		app.tasks[id] = TaskData(id, f.task.workspace, f.task.projectPath);
		auto task = id in app.tasks;
		task.status = TaskStatus.active;
		task.firstSubmissionAccepted = true;
		task.taskType = f.task.taskType;
		task.agentName = agent;
		task.overrides = selection("configured");
		app.persistence.setOverrides(id, toJson(task.overrides));
		task.history.reset(Watermark.none());
		return id;
	}

	auto claude = addTask("claude");
	auto copilot = addTask("copilot");
	foreach (name; ["test", "claude", "copilot"])
		app.runtimeState.registeredAgent(name).setModelAliases(["configured": pair("first")]);
	f.task.overrides = selection("configured");
	app.persistence.setOverrides(f.tid, toJson(f.task.overrides));
	f.setupRunner();
	auto copilotSession = f.launch(copilot);
	auto claudeSession = f.launch(claude);
	f.session = f.launch(f.tid);
	int[] calls;
	f.session.onSetModel = () { calls ~= f.tid; };
	claudeSession.onSetModel = () { calls ~= claude; };
	copilotSession.onSetModel = () { calls ~= copilot; };

	foreach (name; ["test", "claude", "copilot"])
		app.runtimeState.registeredAgent(name).setModelAliases(["configured": pair("second")]);
	app.liveModelSync.reconcileAll();
	app.taskList.publisher.flush();
	assert(calls == [f.tid, claude]);
	assert(copilotSession.requests.length == 0);
	assert(f.runner.liveModelView(copilot).get.status == LiveModelStatus.refused);
	claudeSession.gate.reject(new Exception("Claude declined"));
	f.settle();
	f.assertSynced();
	assert(f.runner.liveModelView(claude).get.reason == "Claude declined");

	app.runtimeState.registeredAgent("claude").setModelAliases(["configured": pair("second", "invalid-effort-probe")]);
	app.runtimeState.registeredAgent("test").setModelAliases(["configured": pair("third")]);
	app.liveModelSync.reconcileAll();
	app.taskList.publisher.flush();
	assert(calls == [f.tid, claude, f.tid]);
	assert(claudeSession.requests.length == 1);
	assert(f.runner.liveModelView(claude).get.reason.canFind("Invalid effort"));
	assert(f.session.requests.length == 2);
	f.settle();
	f.assertSynced();
}

@("Reconciliation resolves aliases from the new configured agent after a sandbox change")
unittest
{
	import cydo.runtime.config : configPath;

	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	auto app = f.app;
	auto original = app.runtimeState.registeredAgent("test");
	original.setModelAliases(["configured": pair("first")]);
	f.start(selection("configured"));
	mkdirRecurse(app.configDir);
	write(configPath(app.configDir),
		"workspaces:\n  local: {root: '" ~ f.scratch.path ~ "'}\n"
		~ "default_agent: test\nagents:\n  test:\n    driver: codex\n"
		~ "    model_aliases: {configured: {model: second}}\n"
		~ "    sandbox: {env: {CYDO_MODEL_TEST_SETTING: changed}}\n");
	app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost.init);

	auto reload = app.runtimeState.testReload();
	assert(reload.rejection is null, reload.rejection);
	app.liveModelSync.reconcileAll();
	app.taskList.publisher.flush();
	assert(app.runtimeState.registeredAgent("test") !is original);
	assert(original.resolveModelSpec("configured").model == "first");
	assert(f.session.requests == [ModelChange(model: nullable("second"))]);
	f.settle();
	f.assertSynced();
}

@("Reloading an agent with a different driver leaves the current session on its running pair")
unittest
{
	import cydo.runtime.config : configPath;

	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	f.reloadAliases(["configured": pair("codex-model", "low")]);
	f.start(selection("configured"));
	auto app = f.app;
	mkdirRecurse(app.configDir);
	write(configPath(app.configDir),
		"workspaces:\n  local: {root: '" ~ f.scratch.path ~ "'}\n"
		~ "default_agent: test\nagents:\n  test:\n    driver: claude\n"
		~ "    model_aliases: {configured: {model: sonnet, effort: high}}\n");
	app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost.init);

	auto offset = f.base.socket.sent.length;
	auto reload = app.runtimeState.testReload();
	assert(reload.rejection is null, reload.rejection);
	app.liveModelSync.reconcileAll();
	app.taskList.publisher.flush();
	drainNextTicks();

	assert(app.runtimeState.registeredAgent("test").driver == AgentDriver.claude);
	assert(f.session.requests.length == 0);
	auto updates = f.liveUpdatesSince(offset);
	assert(updates.length == 1, toJson(updates));
	assert(updates[0].status != LiveModelStatus.applying);
	assert(updates[0].model == "codex-model" && updates[0].effort == "low");
}

@("A keep-context relaunch uses the destination type's model and the saved effort")
unittest
{
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	final class RelaunchAgent : CodexAgent
	{
		string resumed;
		SessionConfig launched;

		override string executableName(const string[string] env) { return "/bin/sh"; }
		override AgentSession createSession(int tid, string resumeId, ProcessLaunch launch,
			SessionConfig config = SessionConfig.init)
		{
			resumed = resumeId;
			launched = config;
			return new GatedModelChangeSession;
		}
	}

	auto f = new LiveSettingsFixture;
	scope (exit) f.close();
	auto root = f.scratch.path;
	auto env = ScopedEnv(["HOME": root, "SHELL": "/bin/sh"]);
	auto app = f.app;
	auto definitions = buildPath(root, "task-types.yaml");
	auto prompts = buildPath(app.configDir, "defs", "prompts");
	mkdirRecurse(prompts);
	write(buildPath(prompts, "next.md"), "Resume the assignment.\n");
	write(definitions, "task_types:\n  original:\n    model_class: source-model\n"
		~ "    continuations:\n      next: {task_type: successor, keep_context: true, prompt_template: prompts/next.md}\n"
		~ "  successor: {model_class: destination-model}\n");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"),
		definitions, (string name) => [name]);
	app.taskTypeCatalog.reloadGlobal();
	app.runtimeState.testConfig.workspaces[0].sandbox = SandboxConfig(
		isolate_filesystem: SetInfo!bool(false), isolate_processes: SetInfo!bool(false),
		isolate_environment: SetInfo!bool(false));
	auto agent = new RelaunchAgent;
	app.runtimeState.testAgentsByName["test"] = agent;
	auto task = f.task;
	task.taskType = "original";
	task.overrides = TaskOverrides(effort: nullable("high"));
	app.persistence.setOverrides(f.tid, toJson(task.overrides));
	task.agentSessionId = "01a1feae-9e4c-7d83-a43c-dbd595e0221d";

	auto host = TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		taskTypeCatalog: app.taskTypeCatalog,
		currentConfig: () => &app.runtimeState.testConfig(),
		runtimeBase: RuntimeDirBase(root, "cydo"),
		taskDir: (const TaskData* td) => buildPath(root, "task"),
		effectiveCwd: (const TaskData*) => root,
		mcpSocketPath: () => "",
		resolveSharedTmpPath: (int) => buildPath(root, "shared-tmp"),
		reportMcpToolDescriptionLimit: (string project, string type, ToolDescriptionViolation[] violations) {},
	);
	configureControllableSessionHost(host, agent);
	auto runner = makeTestTaskSessionRunner(host);
	app.taskSessionRunner = runner;
	assert(runner.launchModelSpec(task) == pair("source-model", "high"));

	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int id) => id in app.tasks,
		taskTypesForProject: &app.taskTypeCatalog.getTaskTypesForProject,
		entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
		promptSearchPath: &app.taskTypeCatalog.promptSearchPath,
		persistTaskType: &app.persistence.setTaskType,
		persistTaskOverrides: (int id, TaskOverrides overrides) => app.persistence.setOverrides(id, toJson(overrides)),
		taskDir: (int, string workspace, string project) => root,
		taskSystemPromptForMessage: (const TaskData*, const(TaskTypeDef)*, Nullable!string) => "",
		buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
			string[string] vars, string bodyVar, int id) => CydoMeta.init,
		emitTaskReload: (int id, TaskReloadReason reason) {},
		transitionTaskFrom: &app.transitionTask,
		persistResultText: &app.persistence.setResultText,
		appendTaskDiagnostic: (int id, string subject, string message) { assert(false, subject ~ " — " ~ message); },
		systemKeyword: () => "SYSTEM",
		readPromptFile: (string path, string project, string[string] vars) => "correction",
		correctAbortedToolCall: &app.correctAbortedToolCall,
		wakeSession: (int id, TaskWakeWrite send) {
			assert(runner.sessionForTask(id) is null);
			runner.spawnTaskSession(id);
			return send(runner.sessionForTask(id));
		},
		sendTaskMessage: (int id, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
			const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce,
			void delegate(TaskData*) commit) =>
			app.sendTaskMessage(id, target, claim, content, broadcastContent, meta, nonce, acceptedSubmissionMutation: commit),
	));
	auto switchMode = backend.handleSwitchMode(f.tid.to!string, "next");
	assert(!switchMode.isError, switchMode.text);
	backend.spawnContinuation(f.tid);
	drainNextTicks();
	assert(task.taskType == "successor");
	assert(app.persistence.loadTasks()[0].taskType == "successor");
	assert(agent.resumed == task.agentSessionId);
	assert(agent.launched.model == "destination-model" && agent.launched.effort == "high");
	auto live = runner.liveModelView(f.tid).get;
	assert(live.status == LiveModelStatus.synced && live.model == agent.launched.model && live.effort == agent.launched.effort);
	auto session = cast(GatedModelChangeSession) runner.sessionForTask(f.tid);
	assert(session.requests.length == 0);
	assert(session.sendCalls == 1 && session.corrections == ["correction"]);
	session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
}

private GatedSubmissionFixture statusFileSettingsFixture(string root, string agentName)
{
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	const defs = repositoryTestPath("defs");
	auto app = fixture.app;
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, buildPath(defs, "task-types.yaml"),
		(string name) => [name]);
	app.taskTypeCatalog.reloadGlobal();
	auto task = &app.tasks[fixture.tid];
	app.projectRepos.admitBeforeLoop([root]);
	task.projectPath = root;
	task.taskType = "blank";
	task.entryPoint = "blank";
	task.agentName = agentName;
	task.status = TaskStatus.completed;
	return fixture;
}

private TaskSettingsMessage requestStatusFileSettings(GatedSubmissionFixture fixture)
{
	fixture.app.taskList.publisher.flush();
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket.client,
		toJson(WsMessage(type: WsRequestType.request_task_settings, tid: fixture.tid)));
	assert(fixture.socket.sent.length == 1);
	auto settings = jsonParse!TaskSettingsMessage(fixture.socket.sent[0]);
	assert(settings.type == "task_settings" && settings.tid == fixture.tid);
	assert(settings.defaults.error is null, settings.defaults.error);
	return settings;
}

private final class StatusFilePromptRecordingAgent : ClaudeCodeAgent
{
	string prompt;

	override string executableName(const string[string] env) { return "/bin/true"; }

	override AgentSession createSession(int tid, string resumeId, ProcessLaunch launch,
		SessionConfig config)
	{
		prompt = config.appendSystemPrompt;
		return new GatedSubmissionSession;
	}
}

@("Stopped Claude task status file settings persist, affect launch, and reset to inherit")
unittest
{
	import cydo.workflow.sessions.task_runner : GitMetadataLaunchFixture, gitMetadataTestRunner,
		unrestrictedLaunchTestSandbox;

	auto scratch = TestDir("a");
	auto fixture = statusFileSettingsFixture(scratch.path, "claude");
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = &app.tasks[tid];
	auto agent = new StatusFilePromptRecordingAgent;
	app.runtimeState.testAgentsByName["claude"] = agent;
	const taskDir = buildPath(scratch.path, "task");
	auto runner = gitMetadataTestRunner(&app.tasks, app.taskTypeCatalog,
		GitMetadataLaunchFixture(root: scratch.path, workspaceRoot: scratch.path),
		unrestrictedLaunchTestSandbox(), "", scratch.path,
		taskDirPath: taskDir, lookupAgent: (int) => agent);
	runner.host_.catalogChanged = (int) {};
	app.taskSessionRunner = runner;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid)));
	scope (exit) task.releaseLaunch();

	void writeOverrides(string id, TaskOverrides overrides)
	{
		auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: tid, correlation_id: id,
			overrides: overrides);
		app.handleWsMessage(fixture.socket.client, toJson(request));
		assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
		assert(jsonParse!TaskOverrides(app.persistence.loadTasks()[0].overrides) == overrides);
		auto settings = requestStatusFileSettings(fixture);
		assert(!settings.defaults.status_file);
		assert(settings.overrides == overrides);
	}

	auto inherited = requestStatusFileSettings(fixture);
	assert(!inherited.defaults.status_file && inherited.overrides.status_file.isNull);
	auto enabled = TaskOverrides(status_file: Nullable!bool(true));
	writeOverrides("enable-status-file", enabled);
	writeOverrides("inherit-status-file", TaskOverrides.init);
	writeOverrides("enable-again-for-launch", enabled);

	runner.spawnTaskSession(tid);
	assert(runner.taskAlive(tid));
	assert(agent.prompt.canFind("## Status File\n\nKeep a short Markdown status in `"),
		agent.prompt);
	assert(agent.prompt.canFind("`" ~ buildPath(taskDir, "STATUS.md") ~ "`"), agent.prompt);
}

@("A live Claude task and a stopped started Codex task refuse status file changes")
unittest
{
	foreach (agentName; ["claude", "test"])
	{
		auto scratch = TestDir("a");
		auto fixture = statusFileSettingsFixture(scratch.path, agentName);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		const tid = fixture.tid;
		const live = agentName == "claude";
		auto runner = new GatedSubmissionRunner(app, live ? fixture.session : null);
		runner.binding.agent = app.runtimeState.registeredAgent(agentName);
		app.taskSessionRunner = runner;
		assert(runner.taskAlive(tid) == live);

		auto before = app.persistence.loadTasks()[0].overrides;
		auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: tid, correlation_id: "status-file",
			overrides: TaskOverrides(status_file: Nullable!bool(true)));
		app.handleWsMessage(fixture.socket.client, toJson(request));
		auto response = fixture.socket.sent[$ - 1];
		auto result = jsonParse!TaskWriteResultMessage(response);
		assertTaskWriteResult(response, request, result.error);
		assert(result.error_field == "status_file");
		if (live)
			assert(result.error == "End the task to change Status file", result.error);
		else
			assert(result.error.canFind("can't receive a new system prompt when its session resumes"), result.error);
		assert(app.persistence.loadTasks()[0].overrides == before);
		assert(requestStatusFileSettings(fixture).overrides.status_file.isNull);
	}
}

@("A pending Codex task embeds the enabled status file guidance in its first message")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = statusFileSettingsFixture(scratch.path, "test");
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.status = TaskStatus.pending;
	task.firstSubmissionAccepted = false;
	task.description = "";
	auto runner = new GatedSubmissionRunner(app, fixture.session, true);
	app.taskSessionRunner = runner;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Dead));

	auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: tid, correlation_id: "enable-status-file",
		overrides: TaskOverrides(status_file: Nullable!bool(true)));
	app.handleWsMessage(fixture.socket.client, toJson(request));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);

	enum prompt = "First Codex request";
	enum nonce = "10000000-0000-4000-8000-000000000214";
	app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(app, tid, prompt, nonce)));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1);
	auto submitted = extractContentText(fixture.session.contents[0]);
	assert(submitted.canFind(prompt), submitted);
	assert(submitted.canFind("## Status File") && submitted.canFind("/STATUS.md`"), submitted);
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
}

@("A stopped task with a disabled type refuses status file changes")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = statusFileSettingsFixture(scratch.path, "claude");
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	app.taskSessionRunner = new GatedSubmissionRunner(app, null);
	assert(!app.taskSessionRunner.taskAlive(fixture.tid));
	auto task = &app.tasks[fixture.tid];
	task.taskType = "status_probe";

	auto projectConfig = buildPath(scratch.path, ".cydo");
	mkdirRecurse(projectConfig);
	auto definitions = buildPath(projectConfig, "task-types.yaml");
	write(definitions, "task_types: {status_probe: {status_file: 'yes'}}");
	app.taskTypeCatalog.reloadProject(scratch.path);
	auto enabled = requestStatusFileSettings(fixture);
	assert(enabled.defaults.status_file && !enabled.defaults.status_file_refusal.length);

	write(definitions, "task_types: {status_probe: {enabled: false}}");
	app.taskTypeCatalog.reloadProject(scratch.path);
	assert(app.taskTypeCatalog.getTaskTypesForProject(scratch.path).byName(task.taskType) is null);
	auto disabled = requestStatusFileSettings(fixture);
	assert(!disabled.defaults.status_file);
	assert(disabled.defaults.status_file_refusal.canFind("This task has no system prompt"));

	auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: fixture.tid,
		correlation_id: "disabled-type-status-file", overrides: TaskOverrides(status_file: Nullable!bool(true)));
	app.handleWsMessage(fixture.socket.client, toJson(request));
	auto response = fixture.socket.sent[$ - 1];
	assertTaskWriteResult(response, request, disabled.defaults.status_file_refusal);
	assert(jsonParse!TaskWriteResultMessage(response).error_field == "status_file");
	assert(task.overrides.status_file.isNull);
	assert(jsonParse!TaskOverrides(app.persistence.loadTasks()[0].overrides).status_file.isNull);
}
