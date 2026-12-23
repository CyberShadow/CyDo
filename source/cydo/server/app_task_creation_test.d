module cydo.server.app_task_creation_test;

version (unittest):

version (unittest) import cydo.runtime.launch.types : NativeHistoryProfile, testLaunch;
import cydo.server.task_creation : outsideWorkspaceReason, taskCreationRefusal;

import cydo.protocol : TasksListMessage, TaskUpdatedMessage, TaskCatalogRow;

import cydo.foundation.testing.websocket : TestWebSocket;

import cydo.server.drafts : DraftTestLogger;

version (unittest) import cydo.workflow.sessions.task_runner : GitMetadataSource, makeTestTaskSessionRunner, withTestAdmissionDefaults;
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
import cydo.foundation.client : Client;
import ae.sys.data : Data;
import ae.sys.dataset : DataVec;
import ae.sys.pidfile : createPidFile;
import ae.sys.timing : setInterval, TimerTask;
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
import cydo.protocol : CydoMeta, TaskStateMessage;
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, AgentAvailability, CompactOperation, CompactionMechanism, ErrorMessage, FocusHintMessage, HistoryOperations, ModelChoice, ProjectTaskTypesListMessage, TaskCreatedMessage, TaskHistoryEndMessage, TaskHistoryStartMessage, TaskStatus, TaskTypesListMessage, TaskUpdatedMessage, WsMessage, WsRequestType;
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
	import std.algorithm : any, canFind, count, countUntil;
	import std.conv : to;
	import std.exception : assertThrown;
	import std.file : exists, mkdirRecurse, readText, remove, rmdirRecurse, tempDir, write;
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

@("Workspace-scoped entry points are offered and accepted only in the configured workspace")
unittest
{
	testWorkspaceEntryPoints(false);
}

@("A workspace offers and accepts only its allowed entry points")
unittest
{
	testWorkspaceEntryPoints(true);
}

/// Limits the `scoped` entry point to workspace `a`, through either the
/// entry point's `workspaces` or workspace `b`'s `allowed_entry_points`.
private void testWorkspaceEntryPoints(bool limitedByWorkspace)
{
	auto scratch = TestDir(limitedByWorkspace ? "workspace-entries" : "entry-workspaces");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto defs = buildPath(scratch.path, "task-types.yaml");
	write(defs, q"EOS
task_types:
  general: {}
  scoped: {}
user_entry_points:
  general:
    description: Start a general task
    prompt_template: prompts/blank.md
  scoped:
    description: Start a scoped task
    prompt_template: prompts/blank.md
EOS" ~ (limitedByWorkspace ? "" : "    workspaces: [a]\n"));
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"), defs,
		name => agentLeaves(app.config, name));
	app.taskTypeCatalog.reloadGlobal();

	auto projectA = buildPath(scratch.path, "a");
	auto projectB = buildPath(scratch.path, "b");
	mkdirRecurse(projectA);
	mkdirRecurse(projectB);
	app.runtimeState.testConfig.workspaces = [
		WorkspaceConfig(name: "a", root: projectA),
		WorkspaceConfig(name: "b", root: projectB),
	];
	if (limitedByWorkspace)
		app.runtimeState.testConfig.workspaces[1].allowed_entry_points =
			SetInfo!(string[])(["general"], true);

	app.projectRepos.admitBeforeLoop([canonicalProjectPath(projectA), canonicalProjectPath(projectB)]);
	app.taskList.publisher.taskChangedAll();
	app.taskList.publisher.flush();

	void send(WsMessage request)
	{
		fixture.base.socket.sent = null;
		fixture.send(request);
		drainNextTicks();
	}

	int create(string workspace, string project, string entryPoint, string expectedError = null)
	{
		auto request = WsMessage(type: WsRequestType.create_task, workspace: workspace, project_path: project,
			entry_point: entryPoint, agent_name: "claude", correlation_id: workspace ~ "-" ~ entryPoint);
		const before = app.persistence.loadTasks();
		send(request);
		if (expectedError.length)
		{
			assert(fixture.base.socket.sent.length == 1, toJson(fixture.base.socket.sent));
			auto result = jsonParse!TaskWriteResultMessage(fixture.base.socket.sent[0]);
			assert(result.type == "task_write_result" && result.tid == -1
				&& result.correlation_id == request.correlation_id && result.error == expectedError,
				fixture.base.socket.sent[0]);
			assert(app.persistence.loadTasks() == before);
			return -1;
		}

		auto created = jsonParse!TaskCreatedMessage(fixture.base.socket.sent[0]);
		assert(created.type == "task_created" && created.correlation_id == request.correlation_id
			&& created.workspace == workspace, fixture.base.socket.sent[0]);
		assert(app.tasks[created.tid].entryPoint == entryPoint);
		return created.tid;
	}

	foreach (workspace; app.config.workspaces)
	{
		string[] agentErrors;
		auto listing = jsonParse!TaskTypesListMessage(buildTaskTypesList(
			app.taskTypeCatalog.getTaskTypesForProject(workspace.root),
			app.taskTypeCatalog.getEntryPointsForProject(workspace.root),
			"general", workspace.name, app.config, agentErrors));
		assert(listing.entry_points.canFind!(entry => entry.name == "general"));
		assert(listing.entry_points.canFind!(entry => entry.name == "scoped") == (workspace.name == "a"),
			toJson(listing));
	}

	enum unknownScoped = "Unknown entry point: scoped";
	create("a", projectA, "scoped");
	create("b", projectB, "scoped", unknownScoped);
	auto refusal = collectException(app.taskCreation.createUserTask(
		UserTaskSpec("b", projectB, "scoped", "Scoped", "prompt", 0)));
	assert(refusal !is null && refusal.msg == "Entry point 'scoped' is not available in workspace 'b'");
	auto generalA = create("a", projectA, "general");
	auto generalB = create("b", projectB, "general");

	auto selection = WsMessage(type: WsRequestType.set_draft_selection, tid: generalB,
		entry_point: "scoped", correlation_id: "draft-scoped");
	const beforeSelection = app.persistence.loadTasks();
	send(selection);
	assert(fixture.base.socket.sent.length == 1, toJson(fixture.base.socket.sent));
	assertTaskWriteResult(fixture.base.socket.sent[0], selection, unknownScoped);
	assert(jsonParse!TaskWriteResultMessage(fixture.base.socket.sent[0]).error_field == "entry_point");
	assert(app.persistence.loadTasks() == beforeSelection);
	assert(app.tasks[generalB].entryPoint == "general");

	// Model two stopped tasks that already accepted a first submission.
	app.taskSessionRunner = new GatedSubmissionRunner(app, fixture.base.session, true);
	app.taskList.publisher.taskChangedAll();
	app.taskList.publisher.flush();
	foreach (tid; [generalA, generalB])
	{
		app.tasks[tid].firstSubmissionAccepted = true;
		app.tasks[tid].status = TaskStatus.completed;
		app.taskList.publisher.flush();
		send(WsMessage(type: WsRequestType.request_task_settings, tid: tid));
		assert(fixture.base.socket.sent.length == 1);
		auto settings = jsonParse!TaskSettingsMessage(fixture.base.socket.sent[0]);
		assert(settings.type == "task_settings", fixture.base.socket.sent[0]);
		assert(settings.task_types.options.canFind("general"));
		assert(settings.task_types.options.canFind("scoped") == (tid == generalA),
			fixture.base.socket.sent[0]);
	}

	auto change = WsMessage(type: WsRequestType.set_task_type, tid: generalB,
		task_type: "scoped", correlation_id: "type-scoped");
	const beforeChange = app.persistence.loadTasks();
	send(change);
	assert(fixture.base.socket.sent.length == 1, toJson(fixture.base.socket.sent));
	assertTaskWriteResult(fixture.base.socket.sent[0], change, "Task type 'scoped' is not interactive");
	assert(jsonParse!TaskWriteResultMessage(fixture.base.socket.sent[0]).error_field == "task_type");
	assert(app.persistence.loadTasks() == beforeChange);
	assert(app.tasks[generalB].taskType == "general");
}

@("A started task can switch away from a type whose entry point becomes workspace scoped")
unittest
{
	auto scratch = TestDir("scope-started-entry");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto defs = buildPath(scratch.path, "task-types.yaml");
	enum catalog = q"EOS
task_types:
  general: {}
user_entry_points:
  general:
    description: Start a general task
    prompt_template: prompts/blank.md
EOS";
	write(defs, catalog);
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"), defs,
		name => agentLeaves(app.config, name));
	app.taskTypeCatalog.reloadGlobal();
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
		validateContinuationLaunch: &app.taskSettings.validateContinuationLaunch,
	));
	auto task = fixture.task;
	task.taskType = "general";
	task.entryPoint = "general";
	task.firstSubmissionAccepted = true;
	app.persistence.setTaskType(task.tid, task.taskType);
	app.persistence.setEntryPoint(task.tid, task.entryPoint);

	write(defs, catalog ~ "    workspaces: [other]\n");
	app.taskTypeCatalog.reloadGlobal();
	app.taskList.publisher.flush();
	fixture.base.socket.sent = null;
	fixture.send(WsMessage(type: WsRequestType.request_task_settings, tid: task.tid));
	auto settings = jsonParse!TaskSettingsMessage(fixture.base.socket.sent[0]);
	assert(settings.task_types.options.canFind("blank"), fixture.base.socket.sent[0]);

	fixture.base.socket.sent = null;
	auto change = WsMessage(type: WsRequestType.set_task_type, tid: task.tid,
		task_type: "blank", correlation_id: "change-scoped-source");
	fixture.send(change);
	assertTaskWriteResult(fixture.base.socket.sent[$ - 1], change);
	assert(task.taskType == "blank" && task.entryPoint == "general");
}

@("The shipped Configure entry point creates a user-facing task in the injected workspace")
unittest
{
	import cydo.domain.tasks.audience : TaskAudience, taskAudience;

	auto scratch = TestDir("configure-task");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto configRoot = canonicalProjectPath(scratch.sub("config"));
	auto ordinaryRoot = canonicalProjectPath(scratch.sub("ordinary"));
	write(configPath(app.configDir), "ui: {config_editor: true}\n"
		~ "workspaces: {ordinary: {root: " ~ toJson(ordinaryRoot) ~ "}}\n");
	app.runtimeState.testConfig = loadRuntimeConfig(app.configDir);
	assert(app.config.workspaces.canFind!(workspace => workspace.name == "cydo-config"
		&& workspace.default_task_type == "configure"));

	auto defs = repositoryTestPath("defs");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, buildPath(defs, "task-types.yaml"),
		name => agentLeaves(app.config, name));
	app.taskTypeCatalog.reloadGlobal();

	app.projectRepos.admitBeforeLoop([configRoot, ordinaryRoot]);
	app.taskList.publisher.taskChangedAll();
	app.taskList.publisher.flush();
	fixture.base.socket.sent = null;
	fixture.send(WsMessage(type: WsRequestType.create_task, workspace: "cydo-config", project_path: configRoot,
		entry_point: "configure", agent_name: "claude", correlation_id: "configure-settings"));
	drainNextTicks();
	assert(fixture.base.socket.sent.length > 0);
	auto created = jsonParse!TaskCreatedMessage(fixture.base.socket.sent[0]);
	assert(created.type == "task_created" && created.correlation_id == "configure-settings"
		&& created.workspace == "cydo-config" && created.project_path == configRoot,
		fixture.base.socket.sent[0]);
	auto task = created.tid in app.tasks;
	assert(task !is null && task.entryPoint == "configure" && task.taskType == "configure");
	assert(taskAudience(task, id => id in app.tasks,
		app.taskTypeCatalog.getTaskTypesForProject(configRoot),
		app.taskTypeCatalog.getEntryPointsForProject(configRoot),
		app.taskTypeCatalog.singletonsForProject(configRoot)) == TaskAudience.userFacing);

	const before = app.persistence.loadTasks();
	fixture.base.socket.sent = null;
	fixture.send(WsMessage(type: WsRequestType.create_task, workspace: "ordinary", project_path: ordinaryRoot,
		entry_point: "configure", agent_name: "claude", correlation_id: "configure-ordinary"));
	drainNextTicks();
	assert(fixture.base.socket.sent.length == 1, toJson(fixture.base.socket.sent));
	auto refused = jsonParse!TaskWriteResultMessage(fixture.base.socket.sent[0]);
	assert(refused.type == "task_write_result" && refused.tid == -1
		&& refused.correlation_id == "configure-ordinary" && refused.error == "Unknown entry point: configure",
		fixture.base.socket.sent[0]);
	assert(app.persistence.loadTasks() == before);
}

@("Archive errors can complete after the requesting WebSocket disconnects")
unittest
{
	import std.algorithm : canFind;
	import ae.net.http.common : HttpStatusCode;
	import cydo.web.endpoints : webSocketResource;
	import cydo.web.transport : WebSocketTestObserver, requestOverUnixSocket;

	auto scratch = TestDir("a");
	auto app = new App(scratch.path);
	enum tid = 1;

	bool completed;
	auto response = requestOverUnixSocket(false, webSocketResource,
		"localhost:3940", "http://localhost:3940", webSocketPayload: "ready",
		observer: WebSocketTestObserver(
			hub: app.clientHub,
			onAccepted: (Client client, string frontendBuildId) {
				app.clientHub.add(client);
				assert(app.clientHub.isConnected(client));
				assert(app.clientHub.snapshotConnections().canFind(client));
			},
			onDisconnected: (Client client, string reason, DisconnectType type) {
				app.onWebSocketDisconnected(client, reason, type);
				assert(!app.clientHub.snapshotConnections().canFind(client));
				onNextTick(socketManager, {
					assert(!app.clientHub.isConnected(client));
					app.sendAsyncArchiveError(client, tid, "Archive failed");
					completed = true;
				});
			}));
	assert(response.status == HttpStatusCode.SwitchingProtocols && completed);
}

@("Blank prompt previews embed the master for Codex and preserve the original description")
unittest
{
	import cydo.foundation.system.framing : ParsedSystemFraming, tryParseSystemFraming;
	import cydo.protocol.user_event : UserEventInput;
	import std.string : strip;

	auto scratch = TestDir("blank-preview");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);
	auto app = fixture.app;
	app.runtimeState.testConfig.system_keyword = "SYSTEM";

	auto defs = buildPath(scratch.path, "defs");
	enum master = "Blank preview master";
	mkdirRecurse(buildPath(defs, "system_prompts"));
	write(buildPath(defs, "system_prompts", "master.md"), master);
	mkdirRecurse(buildPath(defs, "prompts"));
	write(buildPath(defs, "prompts", "blank.md"), "{{ task_description }}");
	auto definitions = buildPath(defs, "task-types.yaml");
	write(definitions, "task_types: {}\n");
	auto catalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string name) => [name]);
	app.taskTypeCatalog = catalog;
	catalog.reloadGlobal();
	app.systemMessageNormalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => app.config.system_keyword,
		projectPathForTask: (int tid) => app.tasks[tid].projectPath,
		entryPointsForProject: &catalog.getEntryPointsForProject,
		loadTemplateText: &app.taskPrompts.loadTemplateText,
	));

	auto task = &app.tasks[fixture.tid];
	task.taskType = "blank";
	task.entryPoint = "blank";
	task.status = TaskStatus.pending;
	task.firstSubmissionAccepted = false;
	enum description = "Original blank preview request";
	auto request = WsMessage(type: WsRequestType.request_task_prompts, tid: task.tid,
		content: JSONFragment(toJson(description)));

	foreach (agentName; ["test", "claude"])
	{
		task.agentName = agentName;
		app.taskList.publisher.flush();
		fixture.socket.sent = null;
		app.handleWsMessage(fixture.socket.client, toJson(request));
		assert(fixture.socket.sent.length == 1);
		auto preview = jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
		assert(preview.system_prompt.outcome == TaskPromptOutcome.rendered, toJson(preview));
		assert(preview.system_prompt.text == master && preview.system_prompt_template.isNull);
		assert(preview.first_message.outcome == TaskPromptOutcome.rendered, toJson(preview));

		ParsedSystemFraming framing;
		assert(tryParseSystemFraming("SYSTEM", preview.first_message.text, framing), preview.first_message.text);
		assert(framing.subject == sessionStartSubject("blank"));
		if (agentName == "test")
		{
			assert(framing.body.strip == "[TASK DESCRIPTION]\n" ~ master
				~ "\n\n[END TASK DESCRIPTION]\n\n[TASK PROMPT]\n" ~ description, framing.body);
			auto event = UserEventInput(type: "item/started", item_type: "user_message",
				text: JSONFragment(toJson(preview.first_message.text)));
			auto replayMeta = app.systemMessageNormalizer.replayMetaJson(event, task.tid);
			assert(replayMeta !is null);
			assert(jsonParse!(CydoMeta[])(replayMeta)[0].vars.get("task_description", "") == description);
		}
		else
			assert(framing.body.strip == description, framing.body);
	}
}

private final class FirstSendWorktreeFixture
{
	import cydo.domain.tasks.model : ArchiveState;
	import cydo.workflow.workspace.archive_manager : ArchiveExecutionPlan;
	import cydo.workflow.workspace.worktree_allocator : PreparedWorktree;

	App app;
	GatedSubmissionFixture fixture;
	int tid;
	string definitions;
	TreeTurns turns;
	size_t launches;
	string launchCwd;
	size_t preparations;
	Exception ownershipFailure;
	ArchiveExecutionPlan[] archives;
	Promise!ArchiveState archiveGate;
	private PreparedWorktree delegate() preparation;
	private Promise!PreparedWorktree gate;
	private Exception delegate() rollbackJob;
	private Promise!Exception rollbackGate;

	bool rollingBack() const { return rollbackJob !is null; }

	this(string root, scope ref const(ScopedEnv) gitEnv, bool unborn = false, bool holdRollback = false)
	{
		auto project = buildPath(root, "project");
		mkdirRecurse(project);
		initTestRepo(gitEnv, project);
		if (!unborn)
			checkedTestGit(["-C", project, "commit", "--allow-empty", "-qm", "initial"]);

		turns = new TreeTurns;
		definitions = buildPath(root, "task-types.yaml");
		write(definitions,
			"user_entry_points:\n"
			~ "  isolated:\n"
			~ "    task_type: direct_test\n"
			~ "    description: Isolated\n"
			~ "    prompt_template: prompts/blank.md\n"
			~ "    worktree: require\n"
			~ "task_types:\n"
			~ "  direct_test: {}\n");

		fixture = new GatedSubmissionFixture(":memory:", root);
		fixture.configureInitialSubmission(root);
		app = fixture.app;
		app.runtimeState.testConfig.system_keyword = "SYSTEM";
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"),
			definitions, (string name) => [name]);
		app.taskTypeCatalog.reloadGlobal();
		auto runner = new GatedSubmissionRunner(app, fixture.session, true,
			TaskSessionRunnerHost(
				persistFailureText: &app.persistence.setFailureText,
				appendTaskDiagnostic: &app.historyPipeline.appendTaskDiagnostic,
				recordChildTerminal: (int) => false,
			));
		app.taskSessionRunner = runner;
		app.taskList.catalogChanged(fixture.tid);
		app.taskList.publisher.flush();
		fixture.socket.sent = null;
		app.worktreeAllocator = new WorktreeAllocator(WorktreeAllocatorHost(
			getTask: (int tid) => tid in app.tasks,
			shuttingDown: () => app.shuttingDown,
			persistWorktreeTid: (int tid, int ownerTid) {
				if (ownershipFailure !is null)
					throw ownershipFailure;
				app.persistence.setWorktreeTid(tid, ownerTid);
			},
			findRootTid: &app.findRootTid,
			taskDirFor: &app.taskPathResolver.resolveTaskDirForTask,
			worktreePath: &app.taskPathResolver.worktreePath,
		), turns, (PreparedWorktree delegate() job) {
			++preparations;
			assert(preparation is null);
			preparation = job;
			gate = new Promise!PreparedWorktree;
			return gate;
		}, null, holdRollback ? (Exception delegate() job) {
			rollbackJob = job;
			rollbackGate = new Promise!Exception;
			return rollbackGate;
		} : null);

		app.archiveManager = new ArchiveManager(ArchiveManagerHost(
			sharedTmpBase: root,
			tryGetTask: &app.tryGetArchiveTask,
			snapshotTasks: &app.snapshotArchiveTasks,
			tryTaskDir: &app.taskPathResolver.tryResolveTaskDir,
			updateTaskState: &app.updateArchiveTaskState,
			persistArchived: &app.persistence.setArchived,

			sendError: &app.sendAsyncArchiveError,
			sendAsyncError: &app.sendAsyncArchiveError,
			markArchiveQueued: &app.markArchiveQueued,
			pendingBatchParent: (int) => 0,
		), turns, (ArchiveExecutionPlan plan) {
			archives ~= plan;
			return archiveGate is null ? resolve(plan.goal) : archiveGate;
		});
		runner.onLaunch = (int launchTid) {
			assert(launchTid == tid);
			launchCwd = app.taskPathResolver.effectiveCwd(tid in app.tasks);
			if (app.taskTypeCatalog.getEntryPointsForProject(app.tasks[tid].projectPath)
				.byName(app.tasks[tid].entryPoint).worktree != WorktreeMode.inherit)
			{
				assert(app.tasks[tid].worktreeTid == tid);
				assert(exists(app.taskPathResolver.worktreePath(tid in app.tasks)));
			}
			++launches;
		};
		auto create = WsMessage(type: WsRequestType.create_task, workspace: "local", project_path: project,
			entry_point: "isolated", agent_name: "claude", correlation_id: "worktree-draft");
		app.projectRepos.admitBeforeLoop([canonicalProjectPath(project)]);
		app.handleWsMessage(fixture.socket.client, toJson(create));
		drainNextTicks();
		assert(fixture.socket.sent.length > 0);
		auto created = jsonParse!TaskCreatedMessage(fixture.socket.sent[0]);
		assert(created.type == "task_created" && created.correlation_id == create.correlation_id);
		app.handleWsMessage(fixture.socket.client, toJson(RequestHistory(tid: created.tid)));
		drainNextTicks();
		fixture.socket.sent = null;

		tid = created.tid;

	}

	void completePreparation()
	{
		assert(preparation !is null);
		auto result = preparation();
		preparation = null;
		gate.fulfill(result);
		drainNextTicks();
	}

	void completeRollback()
	{
		assert(rollingBack());
		auto failure = rollbackJob();
		rollbackJob = null;
		rollbackGate.fulfill(failure);
		drainNextTicks();
	}

	/// Wait for rollback to reach the checkpoint while the event loop services Git I/O.
	void waitForRollback(bool delegate() finished)
	{
		import core.time : msecs;
		import cydo.foundation.testing : HangGuard;

		static final class RollbackObserved : Exception
		{
			this() { super("Worktree rollback observed"); }
		}

		auto guard = HangGuard("first-send worktree rollback", {
			assert(false, "First-send rollback did not reach its checkpoint");
		});
		scope (exit) guard.cancel();
		auto poll = setInterval({
			if (finished())
				onNextTick(socketManager, { throw new RollbackObserved; });
		}, 1.msecs);
		scope (exit) poll.cancel();
		try
			socketManager.loop();
		catch (RollbackObserved)
		{
			return;
		}
		assert(false, "Event loop exited before observing first-send rollback");
	}

	void send(WsMessage request)
	{
		app.handleWsMessage(fixture.socket.client, toJson(request));
		drainNextTicks();
	}

	string worktreePath()
	{
		import cydo.domain.tasks.model : worktreePathForTaskDir;

		auto task = tid in app.tasks;
		return worktreePathForTaskDir(
			app.taskPathResolver.resolveTaskDirForTask(tid, task.workspace, task.projectPath));
	}

	void assertWaiting()
	{
		assert(preparations == 1 && launches == 0 && fixture.session.sendCalls == 0);
		assert(!app.taskAlive(tid) && app.tasks[tid].worktreeTid == 0);
	}
}

@("Sealed first messages return together when a required worktree cannot be created")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv, true);
	scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);

	auto message = testSealDraft(f.app, f.tid, "First message in an unborn repository",
		"00000000-0000-4000-8000-00000000005f");
	f.send(message);
	auto second = testSealDraft(f.app, f.tid, "Second message in an unborn repository",
		"00000000-0000-4000-8000-000000000070");
	f.send(second);
	f.assertWaiting();
	f.completePreparation();

	auto returns = testOutboxReturns(f.fixture.socket.sent);
	assert(returns.length == 1 && returns[0].reason is null);
	auto task = f.tid in f.app.tasks;
	assert(task.failureText.canFind("Failed to create required worktree"));
	assert(task.status == TaskStatus.pending && task.worktreeTid == 0);
	assert(task.sending.isNull && task.draft == message.text ~ "\n\n" ~ second.text);
	assert(f.app.persistence.loadOutbox().length == 0);
	f.assertWaiting();
	assert(f.fixture.socket.state == ConnectionState.connected);
}

@("Direct first sends report an expected preparation failure")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv, true);
	scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	Exception failure;
	f.app.startUserTask(f.tid, "First direct message in an unborn repository").then((SubmissionOutcome outcome) {
		failure = outcome.rejection;
	}).ignoreResult();
	drainNextTicks();
	f.assertWaiting();
	f.completePreparation();

	assert(failure !is null && failure.msg.canFind("Failed to create required worktree"));
	assert(f.app.tasks[f.tid].status == TaskStatus.failed && f.app.tasks[f.tid].failureText == failure.msg);
	assert(f.launches == 0);
}

@("Seals received during first-send worktree preparation drain once in FIFO order")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv);
	scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto session = f.fixture.session;

	auto first = testSealDraft(f.app, f.tid, "First sealed prompt",
		"00000000-0000-4000-8000-000000000061");
	f.send(first);
	f.assertWaiting();

	f.send(testSealDraft(f.app, f.tid, first.text, first.item_id));
	auto second = testSealDraft(f.app, f.tid, "Second sealed prompt",
		"00000000-0000-4000-8000-000000000062");
	f.send(second);
	f.assertWaiting();
	assert(f.app.persistence.loadOutbox().get(f.tid, null).length == 2);
	f.completePreparation();

	assert(session.correlations == [first.item_id]);
	assert(session.contents[0][0].text.canFind(first.text));
	session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(session.correlations == [first.item_id, second.item_id]);
	assert(session.contents[1][0].text == second.text);
	session.accept(1, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();

	assert(f.preparations == 1 && f.launches == 1 && session.sendCalls == 2);
	assert(f.app.persistence.loadOutbox().length == 0);
	assert(testOutboxReturns(f.fixture.socket.sent).length == 0);
}

@("A queued archive does not cancel first-send preparation")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv);
	scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto task = f.tid in f.app.tasks;

	auto first = testSealDraft(f.app, f.tid, "Send once despite the pending archive",
		"00000000-0000-4000-8000-000000000063");
	f.send(first);
	f.assertWaiting();
	f.send(WsMessage(type: WsRequestType.set_archived, tid: f.tid, content: JSONFragment(toJson("true"))));
	assert(task.archiving && !task.archived && f.archives.length == 0);
	f.completePreparation();

	assert(!task.archived && !task.archiving && f.archives.length == 0);
	assert(f.launches == 1 && f.fixture.session.correlations == [first.item_id]);
	assert(task.worktreeTid == f.tid && exists(f.worktreePath()));
	assert(testOutboxReturns(f.fixture.socket.sent).length == 0);
	f.fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(f.app.persistence.loadOutbox().length == 0);
}

@("A first-send reservation blocks archive ahead of its turn and draft deletion")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv);
	scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	f.turns.acquire(f.tid);
	auto first = testSealDraft(f.app, f.tid, "Archive before the worktree turn",
		"00000000-0000-4000-8000-000000000067");
	f.app.handleWsMessage(f.fixture.socket.client, toJson(first));
	f.send(WsMessage(type: WsRequestType.set_archived, tid: f.tid, content: JSONFragment(toJson("true"))));
	assert(f.app.worktreeAllocator.reserved(f.tid) && f.archives.length == 0);

	f.turns.release(f.tid);
	drainNextTicks();
	f.assertWaiting();
	assert(!f.app.tasks[f.tid].archived && !f.app.tasks[f.tid].archiving && f.archives.length == 0);
	assert(f.fixture.socket.sent.any!(frame => frame.canFind("is still running")));
	f.app.handleDeleteTaskMsg(WsMessage(type: WsRequestType.delete_task, tid: f.tid));
	assert(f.tid in f.app.tasks);
	f.completePreparation();
	assert(f.fixture.session.correlations == [first.item_id]);
	f.fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(f.app.persistence.loadOutbox().length == 0);
}

@("Archive refuses first-send tasks during the launch probe")
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (sealed; [true, false])
	{
		auto scratch = TestDir("a");
		auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv);
		scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto launched = new Promise!void;
		bool probing;
		auto runner = cast(GatedSubmissionRunner) f.app.taskSessionRunner;
		runner.beforeLaunch = (int tid) {
			assert(tid == f.tid);
			probing = true;
			return launched;
		};
		if (sealed)
			f.send(testSealDraft(f.app, f.tid, "Sealed first message with a pending launch",
				"00000000-0000-4000-8000-00000000006e"));
		else
		{
			f.app.startUserTask(f.tid, "Direct first message with a pending launch")
				.then((SubmissionOutcome outcome) { assert(outcome.rejection is null); }).ignoreResult();
			drainNextTicks();
		}
		f.assertWaiting();
		f.send(WsMessage(type: WsRequestType.set_archived, tid: f.tid, content: JSONFragment(toJson("true"))));
		assert(f.app.tasks[f.tid].archiving && f.archives.length == 0);

		f.completePreparation();
		assert(probing && f.launches == 0 && runner.sessionForTask(f.tid) is null);
		assert(!f.turns.held(f.tid) && !f.app.worktreeAllocator.reserved(f.tid));
		assert(f.app.tasks[f.tid].processQueue.alivePending && exists(f.worktreePath()));
		assert(!f.app.tasks[f.tid].archived && !f.app.tasks[f.tid].archiving && f.archives.length == 0);
		assert(f.fixture.socket.sent.any!(frame => frame.canFind("is still running")));

		launched.fulfill();
		drainNextTicks();
		assert(f.launches == 1 && f.fixture.session.sendCalls == 1);
		f.fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
	}
}

@("Recalling preparation admits a reseal with or without switching the entry point")
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (switchEntryPoint; [false, true])
	{
		auto scratch = TestDir("a");
		auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv, holdRollback: true);
		scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto first = testSealDraft(f.app, f.tid, "Recall before worktree creation finishes",
			"00000000-0000-4000-8000-000000000068");
		f.send(first);
		f.assertWaiting();
		f.send(WsMessage(type: WsRequestType.recall_outbox_item, tid: f.tid, item_id: first.item_id));
		auto second = testSealDraft(f.app, f.tid, "Send once after rollback",
			"00000000-0000-4000-8000-000000000069");
		if (switchEntryPoint)
		{
			assert(f.app.worktreeAllocator.reserved(f.tid));
			f.send(WsMessage(type: WsRequestType.set_draft_selection, tid: f.tid, entry_point: "blank",
				correlation_id: "replace-recalled-entry-point"));
			assert(f.app.tasks[f.tid].entryPoint == "blank");
			second = testSealDraft(f.app, f.tid, second.text, second.item_id);
			f.send(second);
			f.assertWaiting();
		}
		f.completePreparation();
		assert(f.rollingBack() && f.turns.held(f.tid));
		assert(!f.app.worktreeAllocator.reserved(f.tid));
		if (!switchEntryPoint)
		{
			f.assertWaiting();
			f.send(second);
			assert(f.launches == 0 && f.preparations == 1);
		}
		else
			assert(f.launches == 1 && f.preparations == 1);

		f.completeRollback();
		if (!switchEntryPoint)
		{
			assert(f.preparations == 2 && f.launches == 0);
			f.completePreparation();
		}
		else
		{
			auto task = f.tid in f.app.tasks;
			assert(f.preparations == 1 && task.worktreeTid == 0 && !exists(f.worktreePath()));
			assert(f.launchCwd == task.projectPath);
		}

		assert(f.launches == 1 && f.fixture.session.correlations == [second.item_id]);
		assert(testOutboxReturns(f.fixture.socket.sent).length == 0);
		f.fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(f.fixture.session.sendCalls == 1 && f.app.persistence.loadOutbox().length == 0);
	}
}

@("Failure to persist first-send worktree failure settlement reaches failFast")
unittest
{
	import std.exception : collectException;

	enum Path { sealedReport, sealedReturn, directReport }
	auto gitEnv = testGitEnvironment();
	foreach (path; [Path.sealedReport, Path.sealedReturn, Path.directReport])
	{
		auto scratch = TestDir("a");
		auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv, true);
		scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		if (path == Path.directReport)
		{
			f.app.startUserTask(f.tid, "Direct first message").then((SubmissionOutcome) {
				assert(false, "Unexpected settlement failure was reported as a submission outcome");
			}).ignoreResult();
			drainNextTicks();
		}
		else
			f.send(testSealDraft(f.app, f.tid, "Sealed first message",
				"00000000-0000-4000-8000-00000000006a"));
		f.assertWaiting();

		enum failure = "injected first-send settlement write failure";
		auto write = path == Path.sealedReturn ? "DELETE ON outbox_items"
			: path == Path.sealedReport ? "UPDATE OF failure_text ON tasks" : "UPDATE OF status ON tasks";
		f.app.persistence.db.db.exec("CREATE TEMP TRIGGER fail_settlement BEFORE " ~ write
			~ " BEGIN SELECT RAISE(ABORT, '" ~ failure ~ "'); END;");
		auto surfaced = collectException(f.completePreparation());
		assert(surfaced !is null && surfaced.msg.canFind(failure));
		assert(f.launches == 0 && testOutboxReturns(f.fixture.socket.sent).length == 0);
	}
}

@("First-send worktree ownership persistence failures reach failFast")
unittest
{
	import std.exception : collectException;

	auto gitEnv = testGitEnvironment();
	foreach (sealed; [true, false])
	{
		auto scratch = TestDir("a");
		auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv);
		scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		f.ownershipFailure = new Exception("injected first-send ownership failure");
		if (sealed)
			f.send(testSealDraft(f.app, f.tid, "Sealed first message",
				"00000000-0000-4000-8000-000000000064"));
		else
		{
			f.app.startUserTask(f.tid, "Direct first message").then((SubmissionOutcome) {
				assert(false, "Unexpected ownership failure was reported as a submission outcome");
			}).ignoreResult();
			drainNextTicks();
		}
		f.assertWaiting();
		assert(collectException(f.completePreparation()) is f.ownershipFailure);
		f.assertWaiting();
		assert(f.app.tasks[f.tid].status == TaskStatus.pending);
		assert(testOutboxReturns(f.fixture.socket.sent).length == 0);
	}
}

@("A sealed first send waits for an unarchive in the same task tree")
unittest
{
	import cydo.domain.tasks.model : ArchiveState;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv);
	scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = f.app;
	auto childTid = app.createTask("local", app.tasks[f.tid].projectPath, "claude");
	app.tasks[childTid].parentTid = f.tid;
	app.persistence.setParentTid(childTid, f.tid);
	f.send(WsMessage(type: WsRequestType.set_archived, tid: childTid, content: JSONFragment(toJson("true"))));
	assert(app.tasks[childTid].archived && !app.tasks[childTid].archiving);

	f.archiveGate = new Promise!ArchiveState;
	f.send(WsMessage(type: WsRequestType.set_archived, tid: childTid, content: JSONFragment(toJson("false"))));
	assert(app.tasks[childTid].archiving && f.archives.length == 2);
	auto first = testSealDraft(app, f.tid, "Wait for the tree to become available",
		"00000000-0000-4000-8000-000000000066");
	f.send(first);
	assert(f.preparations == 0 && f.launches == 0);
	assert(app.persistence.loadOutbox().get(f.tid, null).length == 1);

	f.archiveGate.fulfill(ArchiveState.Unarchived);
	drainNextTicks();
	assert(!app.tasks[childTid].archived && !app.tasks[childTid].archiving);
	f.assertWaiting();
	f.completePreparation();
	assert(f.launches == 1 && f.fixture.session.correlations == [first.item_id]);
	f.fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(app.persistence.loadOutbox().length == 0);
}

@("A queued send waits during unarchive only when it reserves worktree preparation")
unittest
{
	import cydo.domain.tasks.model : ArchiveState;
	import std.traits : EnumMembers;

	enum Path { prepare, assigned, resume }
	auto gitEnv = testGitEnvironment();
	foreach (path; [EnumMembers!Path])
	{
		auto scratch = TestDir("a");
		auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv);
		scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto task = f.tid in f.app.tasks;
		if (path != Path.prepare)
			task.worktreeTid = f.tid;
		if (path == Path.resume)
		{
			task.firstSubmissionAccepted = true;
			task.agentSessionId = "saved-test-session";
			task.status = TaskStatus.completed;
		}
		f.send(WsMessage(type: WsRequestType.set_archived, tid: f.tid, content: JSONFragment(toJson("true"))));
		f.archiveGate = new Promise!ArchiveState;
		f.send(WsMessage(type: WsRequestType.set_archived, tid: f.tid, content: JSONFragment(toJson("false"))));
		assert(!task.archived && task.archiving && f.turns.held(f.tid));

		// Drive the drain of an already sealed item independently of seal admission.
		auto first = testSealDraft(f.app, f.tid, "Send after my worktree is available",
			"00000000-0000-4000-8000-00000000006f");
		auto error = f.app.outbox.seal(*task, first);
		assert(error is null);
		f.app.outbox.schedule(f.tid);
		drainNextTicks();
		assert(f.preparations == 0 && f.launches == 0);
		assert(f.app.worktreeAllocator.reserved(f.tid) == (path == Path.prepare));
		auto returns = testOutboxReturns(f.fixture.socket.sent);
		if (path == Path.prepare)
			assert(returns.length == 0);
		else
			assert(returns.length == 1 && returns[0].reason == "Task is being archived"
				&& f.app.persistence.loadOutbox().length == 0);

		f.archiveGate.fulfill(ArchiveState.Unarchived);
		drainNextTicks();
		if (path != Path.prepare)
		{
			assert(f.preparations == 0 && f.launches == 0 && task.draft == first.text);
			continue;
		}
		f.assertWaiting();
		f.completePreparation();
		assert(f.launches == 1 && f.fixture.session.correlations == [first.item_id]);
		f.fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(f.app.persistence.loadOutbox().length == 0);
	}
}

@("First-send worktree preparation settles Stop, entry-point invalidation, and shutdown")
unittest
{
	import cydo.agent.process : withAgentProcessRegistryForTest;
	import std.array : replace;
	import std.traits : EnumMembers;

	enum Change { stop, invalid, shutdown }
	auto gitEnv = testGitEnvironment();
	foreach (sealed; [true, false])
	foreach (change; [EnumMembers!Change])
	withAgentProcessRegistryForTest({
		auto scratch = TestDir("a");
		auto f = new FirstSendWorktreeFixture(scratch.path, gitEnv, holdRollback: true);
		scope (exit) f.fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto first = testSealDraft(f.app, f.tid, "First message before preparation cancellation",
			"00000000-0000-4000-8000-00000000006b");
		Exception cancellation;
		if (sealed)
			f.send(first);
		else
		{
			f.app.startUserTask(f.tid, first.text).then((SubmissionOutcome outcome) {
				cancellation = outcome.rejection;
			}).ignoreResult();
			drainNextTicks();
		}
		f.assertWaiting();
		string reason;
		ulong shutdownRev;
		enum laterText = "Second sealed before shutdown";
		final switch (change)
		{
		case Change.stop:
			f.send(WsMessage(type: WsRequestType.close_stdin, tid: f.tid));
			reason = sealed ? "The task was stopped before the message was sent" : "The task was stopped before it started";
			break;
		case Change.invalid:
			write(f.definitions, readText(f.definitions).replace("worktree: require", "worktree: inherit"));
			f.app.taskTypeCatalog.reloadGlobal();
			auto project = f.app.tasks[f.tid].projectPath;
			f.app.taskTypeCatalog.reloadProject(project);
			assert(f.app.taskTypeCatalog.getEntryPointsForProject(project).byName("isolated").worktree == WorktreeMode.inherit);
			reason = "The task entry point changed while preparing its worktree";
			break;
		case Change.shutdown:
			if (sealed)
			{
				f.send(testSealDraft(f.app, f.tid, laterText, "00000000-0000-4000-8000-00000000006d"));
				shutdownRev = f.app.tasks[f.tid].draftRev;
			}
			f.app.shutdown();
			drainNextTicks();
			reason = "CyDo is shutting down";
			break;
		}
		auto next = testSealDraft(f.app, f.tid, "Newer sealed item",
			"00000000-0000-4000-8000-00000000006c");
		if (sealed && change == Change.invalid)
			f.send(next);

		f.completePreparation();
		assert(f.rollingBack() && f.turns.held(f.tid));
		if (!sealed)
			assert(cast(SessionSubmissionCancelled) cancellation && cancellation.msg == reason);
		else if (change != Change.shutdown)
		{
			auto returns = testOutboxReturns(f.fixture.socket.sent);
			assert(returns.length == 1 && returns[0].reason == reason);
		}

		f.completeRollback();
		assert(!exists(f.worktreePath()));
		auto project = f.app.tasks[f.tid].projectPath;
		assert(checkedTestGit(["-C", project, "branch", "--list", format!"cydo/%d"(f.tid)]).length == 0);
		if (sealed && change == Change.invalid)
		{
			assert(f.preparations == 1 && f.launches == 1 && f.fixture.session.correlations == [next.item_id]);
			f.fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
		}
		else
			f.assertWaiting();
		if (sealed && change == Change.shutdown)
		{
			auto task = f.tid in f.app.tasks;
			assert(task.draft == "" && task.draftRev == shutdownRev);
			assert(!testOutboxReturns(f.fixture.socket.sent).length);
			auto saved = f.app.persistence.loadOutbox().get(f.tid, null);
			assert(saved.length == 2 && saved[0].text == first.text && saved[1].text == laterText);
		}
		else
			assert(f.app.persistence.loadOutbox().length == 0);
	});
}

unittest
{
	auto gitEnv = testGitEnvironment();

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-create-submission-acceptance");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	mkdirRecurse(root);

	auto home = buildPath(root, "home");
	mkdirRecurse(home);
	auto env = ScopedEnv(["HOME": home]);

	auto projectPath = buildPath(root, "project");
	mkdirRecurse(projectPath);
	initTestRepo(gitEnv, projectPath);

	write(buildPath(projectPath, "README.md"), "initial\n");
	checkedTestGit(["-C", projectPath, "add", "."]);
	checkedTestGit(["-C", projectPath, "commit", "-qm", "init"]);

	auto defs = buildPath(root, "defs");
	mkdirRecurse(buildPath(defs, "prompts"));
	write(buildPath(defs, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(defs, "prompts", "start.md"), "Review request: {{task_description}}\n");
	write(buildPath(defs, "prompts", "created_by_task.md"),
		"{{prompt}}\n\nCreated by task {{creator_tid}}.\n");
	mkdirRecurse(buildPath(defs, "system_prompts"));
	write(buildPath(defs, "system_prompts", "master.md"), "Role: {{ role_prompt }}\n");
	write(buildPath(defs, "task-types.yaml"),
		"user_entry_points:\n"
		~ "  isolated:\n"
		~ "    task_type: direct_test\n"
		~ "    description: Isolated\n"
		~ "    prompt_template: prompts/start.md\n"
		~ "    worktree: require\n"
		~ "  isolated_alias:\n"
		~ "    task_type: direct_test\n"
		~ "    description: Isolated alias\n"
		~ "    prompt_template: prompts/start.md\n"
		~ "    worktree: require\n"
		~ "task_types:\n"
		~ "  direct_test:\n"
		~ "    model_class: \"{{ 'small' if agent == 'copilot' else 'large' }}\"\n"
		~ "    creatable_entry_points: { isolated: {} }\n"
		~ "  child_test:\n"
		~ "    read_only: true\n"
		~ "singletons:\n"
		~ "  internal:\n"
		~ "    task_type: direct_test\n"
		~ "    title: Internal\n"
		~ "    description: Internal\n"
		~ "    prompt_template: prompts/start.md\n");

	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-create-submission-acceptance.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.runtimeState.testConfig.system_keyword = "SYSTEM";
	fixture.app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "create", root: root)];
	fixture.app.taskDirTemplate = parsePromptTemplateText("{{ workspace_root }}/tasks/{{ tid }}");
	fixture.app.taskTypeCatalog = new TaskTypeCatalog(fixture.app.configDir, defs,
		buildPath(defs, "task-types.yaml"), (string name) => (name == "claude") ? [name] : null);
	fixture.app.runtimeState.testAgentsByName["claude"] = new TestClaudePromptAgent;
	size_t taskDirReads;
	fixture.app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		projectRepo: path => fixture.app.projectRepos.lookup(path),
		getTask: (int lookupTid) {
			auto task = lookupTid in fixture.app.tasks;
			return task is null ? null : task;
		},
		workspaces: () => fixture.app.runtimeState.testConfig.workspaces,
		dataDir: () => fixture.app.dataDir,
		taskDirTemplate: () {
			taskDirReads++;
			return fixture.app.taskDirTemplate;
		},
		entryPointsForProject: &fixture.app.taskTypeCatalog.getEntryPointsForProject,
	));
	import cydo.workflow.workspace.worktree_allocator : PreparedWorktree;
	auto turns = new TreeTurns;
	fixture.app.worktreeAllocator = new WorktreeAllocator(WorktreeAllocatorHost(
		getTask: (int lookupTid) {
			auto task = lookupTid in fixture.app.tasks;
			return task is null ? null : task;
		},
		persistWorktreeTid: (int lookupTid, int worktreeTid) {
			fixture.app.persistence.setWorktreeTid(lookupTid, worktreeTid);
		},
		findRootTid: (int lookupTid) {
			return fixture.app.findRootTid(lookupTid);
		},
		taskDirFor: &fixture.app.taskPathResolver.resolveTaskDirForTask,
		worktreePath: (const TaskData* task) => fixture.app.taskPathResolver.worktreePath(task),
	), turns, (PreparedWorktree delegate() job) => resolve(job()));
	fixture.app.taskLifecycle = TaskLifecycle(
		getTask: (int lookupTid) {
			auto task = lookupTid in fixture.app.tasks;
			return task is null ? null : task;
		},
		persistStatus: &fixture.app.persistence.setLifecycleStatus,
		persistNeedsAttention: (int lookupTid, bool needsAttention) {
			fixture.app.persistence.setNeedsAttention(lookupTid, needsAttention);
		},
	);
	fixture.app.systemMessageNormalizer = new SystemMessageNormalizer(
		SystemMessageNormalizerHost(
			systemKeyword: () => fixture.app.runtimeState.testConfig.system_keyword,
			projectPathForTask: (int lookupTid) {
				auto task = lookupTid in fixture.app.tasks;
				return task is null ? null : task.projectPath;
			},
			taskTypesForProject: (string lookupProjectPath) =>
				fixture.app.taskTypeCatalog.getTaskTypesForProject(lookupProjectPath),
			entryPointsForProject: (string lookupProjectPath) =>
				fixture.app.taskTypeCatalog.getEntryPointsForProject(lookupProjectPath),
			loadTemplateText: (string templateName, string lookupProjectPath) => "",
		));
	fixture.app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		sharedTmpBase: root,
		tryGetTask: (int lookupTid, out ArchiveTaskSnapshot snapshot) {
			auto task = lookupTid in fixture.app.tasks;
			if (task is null)
				return false;
			snapshot = ArchiveTaskSnapshot(
				tid: lookupTid,
				parentTid: task.parentTid,
				archived: task.archived,
				archiving: task.archiving,
				running: false,
				workspace: task.workspace,
				projectPath: task.projectPath,
				worktreeTid: task.worktreeTid,
			);
			return true;
		},
		snapshotTasks: () {
			ArchiveTaskSnapshot[int] snapshots;
			foreach (lookupTid, ref task; fixture.app.tasks)
				snapshots[lookupTid] = ArchiveTaskSnapshot(
					tid: lookupTid,
					parentTid: task.parentTid,
					archived: task.archived,
					archiving: task.archiving,
					running: false,
					workspace: task.workspace,
					projectPath: task.projectPath,
					worktreeTid: task.worktreeTid,
				);
			return snapshots;
		},
	), turns);
	fixture.app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(canReceiveAsk: (int tid) => true, getTask: (int tid) => withTestProcessQueue(tid in fixture.app.tasks)));
	auto runner = new GatedSubmissionRunner(fixture.app, fixture.session, true,
		TaskSessionRunnerHost(
			persistResultText: &fixture.app.persistence.setResultText,
			appendTaskDiagnostic: &fixture.app.historyPipeline.appendTaskDiagnostic,
			recordChildTerminal: (int) => false,
		));
	bool launchSawAssignedWorktree;
	runner.onLaunch = (int launchTid) {
		auto launched = &fixture.app.tasks[launchTid];
		launchSawAssignedWorktree = launched.worktreeTid == launchTid
			&& exists(fixture.app.taskPathResolver.worktreePath(launched));

	};
	fixture.app.taskSessionRunner = runner;
	fixture.app.taskList.catalogChanged(fixture.tid);
	fixture.app.taskList.publisher.flush();
	fixture.socket.sent = null;

	Persistence.TaskRow rowFor(int lookupTid)
	{
		foreach (row; fixture.app.persistence.loadTasks())
			if (row.tid == lookupTid)
				return row;
		assert(false, "Expected persisted task row");
	}

	int latestTid()
	{
		int result;
		foreach (row; fixture.app.persistence.loadTasks())
			if (row.tid > result)
				result = row.tid;
		return result;
	}

	WsMessage createMessage(string draft, string correlationId = "")
	{
		WsMessage message;
		message.type = WsRequestType.create_task;
		message.workspace = "create";
		message.project_path = projectPath;
		message.agent_name = "claude";
		message.entry_point = "isolated";
		if (draft.length)
			message.draft = JSONFragment(toJson(draft));
		message.correlation_id = correlationId;
		return message;
	}

	fixture.app.projectRepos.admitBeforeLoop([projectPath]);

	void assertCreateValidationRejected(WsMessage message, string reason, string field = null)
	{
		auto previousTid = latestTid();
		fixture.socket.sent = null;
		fixture.app.taskCreation.createTask(fixture.socket.client, message);
		drainNextTicks();
		assert(fixture.socket.sent.length == 1);
		if (message.correlation_id.length == 0)
		{
			auto error = jsonParse!ErrorMessage(fixture.socket.sent[0]);
			assert(error.type == "error" && error.message == reason);
		}
		else
		{
			auto result = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
			assert(result.type == "task_write_result" && result.tid == -1
				&& result.correlation_id == message.correlation_id
				&& result.error == reason && result.error_field == field, fixture.socket.sent[0]);
		}
		assert(latestTid() == previousTid);
	}

	auto invalid = createMessage("invalid submission", "create-invalid-path-nonce");
	invalid.project_path = buildPath(root, "missing-project");
	assertCreateValidationRejected(invalid, "Project path must be an existing directory");
	invalid.correlation_id = "";
	assertCreateValidationRejected(invalid, "Project path must be an existing directory");

	invalid = createMessage("invalid submission", "create-validation-nonce");
	invalid.entry_point = "";
	const beforeMissingEntryPoint = latestTid();
	fixture.socket.sent = null;
	assertThrown(fixture.app.taskCreation.createTask(fixture.socket.client, invalid));
	assert(fixture.socket.sent.length == 0 && latestTid() == beforeMissingEntryPoint);

	invalid = createMessage("invalid submission", "create-unknown-entry-point-nonce");
	invalid.entry_point = "unknown";
	assertCreateValidationRejected(invalid, "Unknown entry point: unknown");

	invalid = createMessage("invalid submission", "10000000-0000-4000-8000-000000000200");
	invalid.title = "first line\nsecond line";
	assertCreateValidationRejected(invalid, "Title must be a single line without control characters", "title");

	invalid = createMessage("invalid submission", "10000000-0000-4000-8000-000000000201");
	invalid.agent_name = "deleted-agent";
	assertCreateValidationRejected(invalid, "Unknown configured agent: deleted-agent", "agent");

	invalid = createMessage("invalid submission", "10000000-0000-4000-8000-000000000209");
	invalid.agent_name = "";
	assertCreateValidationRejected(invalid, "Unknown configured agent: ", "agent");

	invalid = createMessage("invalid submission", "10000000-0000-4000-8000-000000000202");
	invalid.workspace = "deleted-workspace";
	assertCreateValidationRejected(invalid, outsideWorkspaceReason);

	invalid = createMessage("invalid submission", "10000000-0000-4000-8000-000000000203");
	invalid.workspace = "";
	invalid.entry_point = "removed-entry-point";
	assertCreateValidationRejected(invalid, outsideWorkspaceReason);
	invalid.project_path = "";

	assertCreateValidationRejected(invalid, outsideWorkspaceReason);

	invalid = createMessage("invalid draft", "10000000-0000-4000-8000-000000000204");
	auto outsideProject = TestDir("outside-project");
	mkdirRecurse(buildPath(outsideProject.path, ".cydo"));
	write(buildPath(outsideProject.path, ".cydo", "task-types.yaml"), "task_types: [");
	invalid.project_path = outsideProject.path;
	fixture.app.projectRepos.admitBeforeLoop([canonicalProjectPath(outsideProject.path)]);

	assertCreateValidationRejected(invalid, outsideWorkspaceReason);

	auto systemEntryPoint = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath)
		.byName("internal");
	assert(systemEntryPoint !is null && systemEntryPoint.system);
	invalid = createMessage("invalid submission", "create-system-entry-point-nonce");
	invalid.entry_point = "internal";
	assertCreateValidationRejected(invalid, "Unknown entry point: internal");

	enum launchFailure = "test session launch failed";
	static class FailingLaunchRunner : TaskSessionRunner
	{
		int launchAttempts;

		this(TaskSessionRunnerHost host)
		{
			super(withTestAdmissionDefaults(host));
		}

		override TaskSessionLaunch prepareTaskSessionLaunch(int tid, TaskAgent taskAgent,
			const(TaskTypeDef)* typeDef, GitMetadataSource gitMetadata)
		{
			++launchAttempts;
			throw new Exception(launchFailure);
		}
	}

	{
		import cydo.protocol : RequestHistory;
		import std.algorithm : any;
		import std.range : iota;

		auto failingRunner = new FailingLaunchRunner(TaskSessionRunnerHost(
			currentConfig: () => &fixture.app.runtimeState.testConfig(),
			getTask: (int tid) => tid in fixture.app.tasks,
			worktreePath: &fixture.app.taskPathResolver.worktreePath,
			taskAgent: &fixture.app.taskAgent,
			shuttingDown: () => false,
			hasLiveBatchOwner: (int tid) => false,
			pump: (int tid) => false,
			catalogChanged: (int tid) {},
			taskTypeCatalog: fixture.app.taskTypeCatalog,
			persistFailureText: &fixture.app.persistence.setFailureText,
			persistResultText: &fixture.app.persistence.setResultText,
			transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to,
				TaskNotificationChange notification) {
				fixture.app.taskLifecycle.transitionTask(tid, from, to, notification);
			},
			appendTaskDiagnostic: &fixture.app.historyPipeline.appendTaskDiagnostic,
			recordChildTerminal: (int tid) => false,
			resetHistoryWatermarkAfterExit: &fixture.app.historyLineage.resetHistoryWatermarkAfterExit,
		));
		fixture.app.taskSessionRunner = failingRunner;
		fixture.app.taskList.publisher.taskChangedAll();
		fixture.app.taskList.publisher.flush();
		scope (exit)
		{
			fixture.app.taskSessionRunner = runner;
			fixture.app.taskList.publisher.taskChangedAll();
		}

		auto tid = fixture.app.createTask("create", projectPath, "claude", "isolated");
		fixture.app.tasks[tid].taskType = "direct_test";
		fixture.app.persistence.setTaskType(tid, "direct_test");
		fixture.app.handleWsMessage(fixture.socket.client, toJson(RequestHistory(tid: tid)));
		drainNextTicks();
		fixture.socket.sent = null;

		auto sends = fixture.session.sendCalls;
		auto message = testSealDraft(fixture.app, tid, "normal launch failure",
			"00000000-0000-4000-8000-000000000010");
		fixture.app.handleWsMessage(fixture.socket.client, toJson(message));
		drainNextTicks();

		auto task = &fixture.app.tasks[tid];
		assert(task.status == TaskStatus.pending && task.failureText == launchFailure);
		assert(rowFor(tid).status == TaskStatus.pending && rowFor(tid).resultText == "" && rowFor(tid).failureText == launchFailure);
		assert(iota(task.history.length).any!(i =>
			(cast(const(char)[]) task.history[i].unsafeContents).canFind(`"subject":"Failed to resume session"`)));
		assert(failingRunner.launchAttempts == 1 && fixture.session.sendCalls == sends);
		auto returns = testOutboxReturns(fixture.socket.sent);
		assert(returns.length == 1 && returns[0].tid == tid && returns[0].reason is null);
		assert(task.draft == message.text);
	}

	fixture.app.runtimeState.testConfig.default_agent = "test";
	fixture.app.runtimeState.testConfig.workspaces[0].default_agent = "claude";
	fixture.app.tasks[fixture.tid].agentName = "test";

	void assertUserTaskDraft()
	{
		import std.conv : to;

		fixture.app.taskList.publisher.flush();
		fixture.socket.sent = null;
		auto sendCount = fixture.session.sendCalls;
		launchSawAssignedWorktree = false;
		auto spec = UserTaskSpec("create", projectPath, "isolated", "Review draft",
			"Please review the changes", fixture.tid);
		auto workspaceAgent = fixture.app.defaultAgentName(spec.workspace);
		assert(workspaceAgent != fixture.app.tasks[spec.creatorTid].agentName);
		assert(workspaceAgent != fixture.app.defaultAgentName(""));
		auto previousLogger = stdThreadLocalLog;
		scope (exit) stdThreadLocalLog = previousLogger;
		auto logger = new DraftTestLogger;
		stdThreadLocalLog = logger;
		auto tid = fixture.app.taskCreation.createUserTask(spec);
		drainNextTicks();
		assert(logger.writes == [
			format!"draft-write tid=%d status=pending site=task-create old_len=0 old_hash=e3b0c442 new_len=0 new_hash=e3b0c442"(tid),
			format!"draft-write tid=%d status=pending site=create-task-seed old_len=0 old_hash=e3b0c442 new_len=25 new_hash=78eefed2"(tid),
		], logger.writes.to!string);

		auto task = &fixture.app.tasks[tid];
		assert(task.status == TaskStatus.pending && task.entryPoint == spec.entryPoint);
		assert(task.agentName == "claude"
			&& task.agentName == workspaceAgent);
		assert(task.title == spec.title && task.creatorTid == spec.creatorTid
			&& task.draft == spec.draft);
		auto row = rowFor(tid);
		assert(row.status == TaskStatus.pending && row.entryPoint == spec.entryPoint
			&& row.agentName == task.agentName && row.title == spec.title
			&& row.creatorTid == spec.creatorTid && row.draft == spec.draft);
		assert(!launchSawAssignedWorktree && !fixture.app.taskAlive(tid)
			&& fixture.session.sendCalls == sendCount);

		assert(fixture.socket.sent.length == 2, toJson(fixture.socket.sent));
		auto created = parseJSON(fixture.socket.sent[0]);
		assert(created["type"].str == "task_created" && created["tid"].integer == tid);
		auto updated = parseJSON(fixture.socket.sent[1]);
		assert(updated["type"].str == "task_updated");
		auto snapshot = updated["task"];
		assert(snapshot["tid"].integer == tid && snapshot["draft"].str == spec.draft
			&& updated["details"]["creator_tid"].integer == spec.creatorTid);

		fixture.app.handleDeleteTaskMsg(WsMessage(type: WsRequestType.delete_task, tid: tid));
		assert(tid !in fixture.app.tasks);
		assert(logger.writes.length == 3);
		assert(logger.writes[$ - 1] ==
			format!"draft-write tid=%d status=pending site=task-delete old_len=25 old_hash=78eefed2 new_len=0 new_hash=e3b0c442"(tid));
	}

	void assertUserTaskStart(string title)
	{
		import cydo.foundation.system.framing : ParsedSystemFraming, tryParseSystemFraming;
		import std.string : strip;

		enum prompt = "Review the changes and document all findings, including the full reproduction steps and suggested fixes.";
		auto tid = fixture.app.taskCreation.createUserTask(
			UserTaskSpec("create", projectPath, "isolated", title, "", fixture.tid));
		auto sendIndex = fixture.session.sendCalls;
		bool finished;
		fixture.app.startUserTask(tid, prompt).then((SubmissionOutcome outcome) {
			assert(outcome.rejection is null);
			finished = true;
		}).ignoreResult();
		drainNextTicks();

		assert(fixture.session.sendCalls == sendIndex + 1 && !finished);
		auto blocks = fixture.session.contents[sendIndex];
		assert(blocks.length == 1 && blocks[0].type == "text");
		ParsedSystemFraming framing;
		assert(tryParseSystemFraming("SYSTEM", blocks[0].text, framing));
		assert(framing.subject == sessionStartSubject("isolated"));
		assert(framing.body.strip == "Review request: " ~ prompt);
		assert(fixture.session.sources[sendIndex] == MessageSource.harness);

		fixture.session.accept(sendIndex, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(finished && fixture.session.sendCalls == sendIndex + 1);
		auto expectedTitle = title.length ? title : truncateTitle(prompt, 80);
		assert(fixture.app.tasks[tid].title == expectedTitle && rowFor(tid).title == expectedTitle);
	}

	assertUserTaskDraft();
	assertUserTaskStart("Keep this title");
	assertUserTaskStart("");

	import configy.attributes : SetInfo;
	{
		auto type = copyTaskTypeDefinition(*fixture.app.taskTypeCatalog.getTaskTypesForProject(projectPath).byName("direct_test"));
		auto original = type.agent;
		scope (exit)
		{
			type.agent = original;
			type.allowed_agents = typeof(type.allowed_agents).init;
			fixture.app.taskTypeCatalog.installTaskTypeForTest(projectPath, type);
		}
		auto spec = UserTaskSpec("create", projectPath, "isolated", "Review draft",
			"Review these changes", fixture.tid);
		type.agent = "test";
		type.allowed_agents = SetInfo!(string[])(["test"], true);
		fixture.app.taskTypeCatalog.installTaskTypeForTest(projectPath, type);
		auto tid = fixture.app.taskCreation.createUserTask(spec);
		assert(fixture.app.tasks[tid].agentName == "test" && rowFor(tid).agentName == "test");
		auto beforeRejected = latestTid();
		type.agent = original;
		fixture.app.taskTypeCatalog.installTaskTypeForTest(projectPath, type);
		auto error = collectException(fixture.app.taskCreation.createUserTask(spec));
		assert(error !is null && error.msg.canFind("resolved to 'claude'"), error is null ? "" : error.msg);
		assert(latestTid() == beforeRejected);
	}
	auto gate = &fixture.app.runtimeState.testConfig.workspaces[0].sandbox.allow_privileged_task_overrides;
	enum gateKey = "sandbox.allow_privileged_task_overrides";
	void setTestGate(SetInfo!bool allowed)
	{
		*gate = allowed;
		fixture.app.taskList.publisher.taskChangedAll();
	}

	foreach (field, stored; [
		"prompt_template": `{"prompt_template":"First message override"}`,
		"system_prompt_template": `{"system_prompt_template":"Role override"}`,
	])
	{
		auto type = copyTaskTypeDefinition(*fixture.app.taskTypeCatalog.getTaskTypesForProject(projectPath).byName("direct_test"));
		auto inheritedRole = type.system_prompt_template;
		type.system_prompt_template = "prompts/gate-preview-role.md";
		fixture.app.taskTypeCatalog.installTaskTypeForTest(projectPath, type);
		write(buildPath(defs, type.system_prompt_template), "Fixture role");
		scope (exit)
		{
			type.system_prompt_template = inheritedRole;
			fixture.app.taskTypeCatalog.installTaskTypeForTest(projectPath, type);
		}
		auto replacement = jsonParse!TaskOverrides(stored);
		auto draft = createMessage("", "privileged-template-" ~ field);

		draft.overrides = replacement;
		auto beforeCreate = latestTid();
		fixture.app.taskList.publisher.flush();
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(draft));
		drainNextTicks();
		assert(latestTid() == beforeCreate && fixture.socket.sent.length == 1);
		auto createRejection = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
		assert(createRejection.type == "task_write_result" && createRejection.tid == -1
			&& createRejection.correlation_id == draft.correlation_id);
		auto reason = createRejection.error;
		assert(createRejection.error_field == field && reason.canFind(taskOverrideLabel(field)) && reason.canFind(gateKey), reason);

		setTestGate(SetInfo!bool(true));
		fixture.app.handleWsMessage(fixture.socket.client, toJson(draft));
		drainNextTicks();
		auto tid = latestTid();
		assert(tid > beforeCreate && jsonParse!TaskOverrides(rowFor(tid).overrides) == replacement);

		setTestGate(SetInfo!bool(false));
		fixture.app.taskList.publisher.flush();
		foreach (request; [
			WsMessage(type: WsRequestType.set_entry_point, tid: tid,
				entry_point: draft.entry_point, correlation_id: "same-entry-point"),
			WsMessage(type: WsRequestType.set_agent_name, tid: tid,
				agent_name: draft.agent_name, correlation_id: "same-agent"),
		])
		{
			fixture.socket.sent = null;
			fixture.app.handleWsMessage(fixture.socket.client, toJson(request));
			assert(fixture.socket.sent.length == 1);
			assertTaskWriteResult(fixture.socket.sent[0], request);
			assert(fixture.app.tasks[tid].overrides == replacement
				&& jsonParse!TaskOverrides(rowFor(tid).overrides) == replacement);
		}
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.request_task_prompts,
			tid: tid, content: JSONFragment(toJson("Preview the stored override")))));
		assert(fixture.socket.sent.length == 1);
		auto preview = jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
		assert(preview.type == "task_prompts" && preview.tid == tid);
		if (field == "system_prompt_template")
		{
			assert(preview.system_prompt.outcome == TaskPromptOutcome.refused);
			assert(preview.first_message.outcome == TaskPromptOutcome.rendered);
			assert(preview.first_message.text.canFind("Preview the stored override"));
		}
		else
		{
			assert(preview.first_message.outcome == TaskPromptOutcome.refused);
			assert(preview.system_prompt.outcome == TaskPromptOutcome.rendered);
			assert(preview.system_prompt.text.canFind("Fixture role"));
		}
		assert(jsonParse!TaskOverrides(rowFor(tid).overrides) == replacement);

		auto settings = WsMessage(type: WsRequestType.set_task_overrides, correlation_id: "settings-gate-test", tid: tid);
		fixture.app.handleWsMessage(fixture.socket.client, toJson(settings));
		assert(jsonParse!TaskOverrides(rowFor(tid).overrides) == TaskOverrides.init);

		settings.overrides = replacement;
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(settings));
		assert(fixture.socket.sent.length == 1);
		auto setError = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
		assert(setError.type == "task_write_result" && setError.tid == tid);
		assert(setError.error_field == field && setError.error.canFind(taskOverrideLabel(field)) && setError.error.canFind(gateKey), setError.error);
		assert(jsonParse!TaskOverrides(rowFor(tid).overrides) == TaskOverrides.init);

		setTestGate(SetInfo!bool(true));
		fixture.app.handleWsMessage(fixture.socket.client, toJson(settings));
		assert(jsonParse!TaskOverrides(rowFor(tid).overrides) == replacement);
		setTestGate(SetInfo!bool(false));
	}

	setTestGate(SetInfo!bool(true));
	// Validate direct creation before inserting a task, and preserve the preset through launch.
	auto invalidTemplate = createMessage("", "10000000-0000-4000-8000-000000000203");
	invalidTemplate.overrides.prompt_template = "{{ unknown_variable }}";
	auto beforeInvalid = latestTid();
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket.client, toJson(invalidTemplate));
	drainNextTicks();
	assert(latestTid() == beforeInvalid && fixture.socket.sent.length == 1);
	auto rejection = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
	assert(rejection.type == "task_write_result" && rejection.tid == -1
		&& rejection.correlation_id == invalidTemplate.correlation_id);
	assert(rejection.error_field == "prompt_template" && rejection.error.canFind("First message template")
		&& rejection.error.canFind("unknown_variable"), rejection.error);

	auto preset = createMessage("review with a preset", "10000000-0000-4000-8000-000000000204");
	preset.title = "  Preset title  ";
	auto markerPath = buildPath(root, "template-marker.md");
	write(markerPath, "File read by the override");
	preset.overrides.prompt_template = "Send to {{ output_file }}\n{{ default }}\n"
		~ "{{ read_file(" ~ toJson(markerPath) ~ ") }}";
	auto presetSendIndex = fixture.session.sendCalls;
	auto titleReadsBeforePreset = fixture.titlePromptReads;
	fixture.app.handleWsMessage(fixture.socket.client, toJson(preset));
	drainNextTicks();
	auto presetTid = latestTid();
	assert(presetTid > beforeInvalid);
	assert(rowFor(presetTid).title == "Preset title"
		&& jsonParse!TaskOverrides(rowFor(presetTid).overrides) == preset.overrides);
	fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, presetTid,
		"review with a preset", "10000000-0000-4000-8000-000000000204")));
	drainNextTicks();
	assert(fixture.session.sendCalls == presetSendIndex + 1);
	auto presetText = extractContentText(fixture.session.contents[presetSendIndex]);
	assert(presetText.canFind(fixture.app.taskPathResolver.outputPath(fixture.app.tasks[presetTid]))
		&& presetText.canFind("Review request: review with a preset")
		&& presetText.canFind("File read by the override"));
	fixture.session.accept(presetSendIndex, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(rowFor(presetTid).title == "Preset title"
		&& fixture.titlePromptReads == titleReadsBeforePreset);

	// Correlated writes finish after publishing their observations.
	{
		auto create = createMessage("", "write-result-draft");

		create.draft = JSONFragment(toJson("seeded by the browser"));
		fixture.app.handleWsMessage(fixture.socket.client, toJson(create));
		drainNextTicks();
		auto tid = latestTid();
		assert(rowFor(tid).draft == "seeded by the browser" && rowFor(tid).draftRev == 1);
		assert(fixture.app.tasks[tid].draft == "seeded by the browser" && fixture.app.tasks[tid].draftRev == 1);
		void expectResult(WsMessage request, string prior = null, string error = null)
		{
			fixture.app.taskList.publisher.flush();
			fixture.socket.sent = null;
			request.correlation_id = "write-result-test";
			fixture.app.handleWsMessage(fixture.socket.client, toJson(request));
			const rowFirst = prior == "draft_updated" || prior == "title_update";
			assert(fixture.socket.sent.length == 1 + (prior.length != 0) + rowFirst, toJson(fixture.socket.sent));
			if (rowFirst)
				assert(jsonParse!TestCatalogPublication(fixture.socket.sent[0]).task.tid == tid);
			if (prior == "catalog")
				assert(jsonParse!TestPublicationProbe(fixture.socket.sent[$ - 2]).isCatalogUpdate);
			else if (prior.length)
				assert(parseJSON(fixture.socket.sent[$ - 2])["type"].str == prior);
			assertTaskWriteResult(fixture.socket.sent[$ - 1], request, error);
		}
		fixture.socket.sent = null;
		assertThrown(fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.set_draft, tid: tid,
			content: JSONFragment(toJson("must not overwrite"))))));
		assert(fixture.socket.sent.length == 0);
		assert(rowFor(tid).draft == "seeded by the browser" && rowFor(tid).draftRev == 1);
		assert(fixture.app.tasks[tid].draft == "seeded by the browser" && fixture.app.tasks[tid].draftRev == 1);
		expectResult(WsMessage(type: WsRequestType.set_draft, tid: tid, base_rev: Nullable!long(1),
			content: JSONFragment(toJson("description"))), "draft_updated");
		expectResult(WsMessage(type: WsRequestType.set_task_title, correlation_id: "settings-test", tid: tid, title: "Preset"), "title_update");
		expectResult(WsMessage(type: WsRequestType.set_agent_name, correlation_id: "settings-test", tid: tid, agent_name: "claude"));
		expectResult(WsMessage(type: WsRequestType.set_agent_name, correlation_id: "settings-test", tid: tid, agent_name: "test"), "catalog");
		auto agentUpdate = jsonParse!TestCatalogPublication(fixture.socket.sent[0]);
		assert(agentUpdate.task.tid == tid && agentUpdate.task.agent_name == "test");
		expectResult(WsMessage(type: WsRequestType.set_entry_point, correlation_id: "settings-test", tid: tid, entry_point: "blank"), "catalog");
		auto overrides = WsMessage(type: WsRequestType.set_task_overrides, correlation_id: "settings-test", tid: tid);
		overrides.overrides.model_class = "small";
		expectResult(overrides, "catalog");
		expectResult(overrides);
		expectResult(WsMessage(type: WsRequestType.set_draft, tid: -1, base_rev: Nullable!long(0), content: JSONFragment(`""`)),
			null, "Task does not exist");
		foreach (command; ["set_task_title", "set_agent_name", "set_entry_point", "set_task_overrides"])
			expectResult(WsMessage(type: to!WsRequestType(command), correlation_id: "settings-test", tid: -1), null, "Task does not exist");
		expectResult(WsMessage(type: WsRequestType.set_task_title, correlation_id: "settings-test", tid: tid, title: "one\ntwo"),
			null, "Title must be a single line without control characters");
		expectResult(WsMessage(type: WsRequestType.set_agent_name, correlation_id: "settings-test", tid: tid, agent_name: "unknown"),
			null, "Unknown agent: unknown");
		foreach (entry; ["", "unknown"])
			expectResult(WsMessage(type: WsRequestType.set_entry_point, correlation_id: "settings-test", tid: tid, entry_point: entry),
				null, "Unknown entry point: " ~ entry);
		const before = rowFor(tid);
		foreach (command; ["set_task_title", "set_agent_name", "set_entry_point", "set_task_overrides", "set_task_type",
			"ask_user_response", "permission_prompt_response"])
		{
			fixture.socket.sent = null;
			import std.exception : assertThrown;
			auto request = WsMessage(type: to!WsRequestType(command), tid: tid);
			assertThrown(fixture.app.handleWsMessage(fixture.socket.client, toJson(request)));
			assert(fixture.socket.sent.length == 0);
			assert(rowFor(tid) == before);
		}
		fixture.app.tasks[tid].entryPoint = "";
		expectResult(WsMessage(type: WsRequestType.set_entry_point, correlation_id: "settings-test", tid: tid, entry_point: ""),
			null, "Unknown entry point: ");
		// An orphaned task still validates the requested agent name.
		fixture.app.tasks[tid].agentName = "";
		expectResult(WsMessage(type: WsRequestType.set_agent_name, correlation_id: "settings-test", tid: tid, agent_name: ""),
			null, "Unknown agent: ");
		fixture.app.tasks[tid].status = TaskStatus.importable;
		expectResult(WsMessage(type: WsRequestType.set_draft, tid: tid, base_rev: Nullable!long(2), content: JSONFragment(`""`)),
			null, "Import this session before using task commands");
		foreach (command; ["set_task_title", "set_agent_name", "set_entry_point", "set_task_overrides", "set_task_type",
			"ask_user_response", "permission_prompt_response"])
			expectResult(WsMessage(type: to!WsRequestType(command), correlation_id: "settings-test", tid: tid), null, "Import this session before using task commands");
	}

	// A pending task's preview and first submission share framing and the actual task path.
	auto draft = createMessage("", "override-draft-nonce");

	fixture.app.handleWsMessage(fixture.socket.client, toJson(draft));
	drainNextTicks();
	auto draftTid = latestTid();
	auto taskTypes = fixture.app.taskTypeCatalog.getTaskTypesForProject(projectPath);
	auto memoryType = copyTaskTypeDefinition(*taskTypes.byName("direct_test"));
	memoryType.memory = true;
	fixture.app.taskTypeCatalog.installTaskTypeForTest(projectPath, memoryType);
	taskTypes = fixture.app.taskTypeCatalog.getTaskTypesForProject(projectPath);
	fixture.app.taskList.publisher.flush();

	auto setOverrides = WsMessage(type: WsRequestType.set_task_overrides, correlation_id: "settings-test", tid: draftTid);
	foreach (case_; [
		["{% if task_description %}{{ undeclared_variable }}{% endif %}", "undeclared_variable"],
		["{% filter missing_block_filter %}text{% endfilter %}", "missing_block_filter"],
		["{{ task_description | missing_filter }}", "missing_filter"],
		["{{ missing_function() }}", "missing_function"],
		["{{ task_description.missing_method() }}", "missing_method"],
		["{{ task_description is missing_test }}", "missing_test"],
		["{% call missing_macro() %}text{% endcall %}", "missing_macro"],
	])
	{
		setOverrides.overrides.prompt_template = case_[0];
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(setOverrides));
		assert(fixture.socket.sent.length == 1);
		auto validation = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
		assert(validation.type == "task_write_result" && validation.tid == draftTid);
		assert(validation.error_field == "prompt_template" && validation.error.canFind("First message template") && validation.error.canFind(case_[1]));
		assert(jsonParse!TaskOverrides(rowFor(draftTid).overrides) == TaskOverrides.init);
	}
	setOverrides.overrides.prompt_template.nullify();
	setOverrides.overrides.system_prompt_template =
		"{% if generated_guidance %}{{ hidden_role_function() }}{% endif %}";
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket.client, toJson(setOverrides));
	assert(fixture.socket.sent.length == 1);
	auto roleError = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
	assert(roleError.type == "task_write_result" && roleError.tid == draftTid);
	assert(roleError.error_field == "system_prompt_template" && roleError.error.canFind("System prompt template")
		&& roleError.error.canFind("hidden_role_function"));
	assert(jsonParse!TaskOverrides(rowFor(draftTid).overrides) == TaskOverrides.init);
	setOverrides.overrides.system_prompt_template.nullify();
	setOverrides.overrides.model_class = "small";
	fixture.app.handleWsMessage(fixture.socket.client, toJson(setOverrides));
	assert(jsonParse!TaskOverrides(rowFor(draftTid).overrides) == setOverrides.overrides);
	setOverrides.overrides.model_class.nullify();
	setOverrides.overrides.prompt_template = preset.overrides.prompt_template;
	setOverrides.overrides.system_prompt_template = "Preview role {{ output_file }}";
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket.client, toJson(setOverrides));
	assert(fixture.socket.sent.length == 2);
	auto publishedOverrides = jsonParse!TestCatalogPublication(fixture.socket.sent[0]);
	assert((publishedOverrides.type == "task_updated" || publishedOverrides.type == "task_catalog_updated") && publishedOverrides.task.tid == draftTid
		&& publishedOverrides.task.overrides == setOverrides.overrides);
	assertTaskWriteResult(fixture.socket.sent[1], setOverrides);
	assert(jsonParse!TaskOverrides(rowFor(draftTid).overrides) == setOverrides.overrides);

	auto memoryPath = buildPath(projectPath, ".cydo", "memory", "MEMORY.md");
	assert(!exists(memoryPath));
	enum previewContent = "description for preview";
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.request_task_prompts,
		tid: draftTid, content: JSONFragment(toJson(previewContent)))));
	assert(fixture.socket.sent.length == 1);
	auto preview = jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
	assert(preview.first_message.outcome == TaskPromptOutcome.rendered);
	assert(preview.first_message_template == preset.overrides.prompt_template.get);
	assert(!exists(memoryPath));

	foreach (field; ["prompt_template", "system_prompt_template"])
	{
		auto td = &fixture.app.tasks[draftTid];
		auto previous = td.overrides;
		scope (exit) td.overrides = previous;
		if (field == "prompt_template")
			{
				TaskOverrides updatedOverrides = td.overrides;
				updatedOverrides.prompt_template = "{% if %}";
				td.overrides = updatedOverrides;
			}
		else
			{
				TaskOverrides updatedOverrides = td.overrides;
				updatedOverrides.system_prompt_template = "{% if %}";
				td.overrides = updatedOverrides;
			}
		fixture.app.taskList.publisher.flush();
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.request_task_prompts,
			tid: draftTid, content: JSONFragment(toJson(previewContent)))));
		assert(fixture.socket.sent.length == 1);
		auto failed = jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
		if (field == "prompt_template")
		{
			assert(failed.first_message.outcome == TaskPromptOutcome.diagnostic);
			assert(failed.system_prompt == preview.system_prompt);
		}
		else
		{
			assert(failed.system_prompt.outcome == TaskPromptOutcome.diagnostic);
			assert(failed.first_message == preview.first_message);
		}
	}

	{
		import std.file : mkdirRecurse, remove;
		mkdirRecurse(buildPath(projectPath, ".cydo", "memory"));
		write(memoryPath, [cast(ubyte) 0xFF]);
		scope (exit) remove(memoryPath);
		fixture.app.taskList.publisher.flush();
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.request_task_prompts,
			tid: draftTid, content: JSONFragment(toJson(previewContent)))));
		assert(fixture.socket.sent.length == 1);
		auto failed = jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
		assert(failed.first_message.outcome == TaskPromptOutcome.diagnostic);
		assert(failed.first_message.message.canFind("Invalid UTF-8 in project memory"));
		assert(failed.system_prompt == preview.system_prompt);
	}

	enum rolePrefix = "Role: Preview role ";
	auto outputPath = fixture.app.taskPathResolver.outputPath(&fixture.app.tasks[draftTid]);
	assert(preview.system_prompt == TaskPromptPreview.rendered(rolePrefix ~ outputPath ~ "\n"));
	assert(!preview.first_message.text.canFind(rolePrefix));
	fixture.app.tasks[draftTid].agentName = "test";
	fixture.app.taskList.publisher.flush();
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.request_task_prompts,
		tid: draftTid, content: JSONFragment(toJson(previewContent)))));
	assert(fixture.socket.sent.length == 1);
	auto codexPreview = jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
	assert(codexPreview.system_prompt == preview.system_prompt);
	assert(codexPreview.first_message.outcome == TaskPromptOutcome.rendered);
	assert(codexPreview.first_message.text.canFind(rolePrefix ~ outputPath));
	assert(!exists(memoryPath));
	foreach (expected; [TaskPromptOutcome.diagnostic, TaskPromptOutcome.refused])
	{
		auto td = &fixture.app.tasks[draftTid];
		auto previous = td.overrides;
		auto previousGate = *gate;
		scope (exit)
		{
			td.overrides = previous;
			setTestGate(previousGate);
		}
		{
			TaskOverrides updatedOverrides = td.overrides;
			updatedOverrides.prompt_template.nullify();
			td.overrides = updatedOverrides;
		}
		if (expected == TaskPromptOutcome.diagnostic)
			{
				TaskOverrides updatedOverrides = td.overrides;
				updatedOverrides.system_prompt_template = "{% if %}";
				td.overrides = updatedOverrides;
			}
		else
			setTestGate(SetInfo!bool(false));

		fixture.app.taskList.publisher.flush();
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.request_task_prompts,
			tid: draftTid, content: JSONFragment(toJson(previewContent)))));
		assert(fixture.socket.sent.length == 1);
		auto failed = jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
		assert(failed.system_prompt.outcome == expected);
		assert(failed.first_message.outcome == TaskPromptOutcome.diagnostic);
		assert(failed.first_message.message.canFind("See the System prompt tab"));
	}
	fixture.app.tasks[draftTid].agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");

	fixture.app.clientHub.subscribe(fixture.socket.client, draftTid, Nullable!HistoryOperations.init, fixture.app.tasks[draftTid].history.deliveryGeneration);
	auto previewSendIndex = fixture.session.sendCalls;
	fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, draftTid, previewContent, "10000000-0000-4000-8000-000000000207")));
	drainNextTicks();
	assert(fixture.session.sendCalls == previewSendIndex + 1);
	assert(extractContentText(fixture.session.contents[previewSendIndex]) == preview.first_message.text);
	assert(exists(memoryPath));
	fixture.session.accept(previewSendIndex, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();

	setTestGate(SetInfo!bool.init);
	// Settings requested by task ID match the entry-point snapshot on the same scope.
	import cydo.runtime.config : ModelSpec, ModelSpecFields;
	auto config = &fixture.app.runtimeState.testConfig();
	auto settingsType = copyTaskTypeDefinition(*taskTypes.byName("direct_test"));
	void installSettingsType()
	{
		fixture.app.taskTypeCatalog.installTaskTypeForTest(projectPath, settingsType);
		taskTypes = fixture.app.taskTypeCatalog.getTaskTypesForProject(projectPath);
		fixture.app.taskList.publisher.taskChangedAll();
		fixture.app.taskList.publisher.flush();
	}
	auto entryPoints = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath);
	auto dirs = fixture.app.taskTypeCatalog.promptSearchPath(projectPath);
	TaskSettingsDefaults defaultsFor(string agentName)
	{
		import cydo.domain.tasks.audience : TaskAudience;

		const interactive = taskTypes.isInteractive(entryPoints, settingsType.name);
		auto modelClass = resolveModelClass(settingsType.model_class, "create", agentName);
		return fixture.app.taskSettings.resolveTaskSettingsDefaults(settingsType, entryPoints.byName("isolated").prompt_template,
			interactive, "create", agentName,
			fixture.app.runtimeState.testAgentsByName.get(agentName, fixture.app.runtimeState.tryCreateConfiguredAppAgent(agentName)), modelClass, dirs,
			interactive ? TaskAudience.userFacing : TaskAudience.agentic);
	}
	auto baseline = defaultsFor("claude");
	assert(baseline.isolate_filesystem && baseline.isolate_processes && baseline.isolate_environment);
	assert(!baseline.allow_privileged_overrides);
	config.sandbox.isolate_filesystem = SetInfo!bool(false, true);
	config.agents["claude"].sandbox.isolate_environment = SetInfo!bool(false, true);
	config.workspaces[0].sandbox.isolate_processes = SetInfo!bool(false, true);
	config.workspaces[0].sandbox.allow_privileged_task_overrides = SetInfo!bool(true, true);
	config.workspaces[0].sandbox.unsandboxed_command_execution = SetInfo!string("ask", true);
	auto aliasSpec = ModelSpec(ModelSpecFields("fixture-model", "high"));
	config.agents["claude"].model_aliases = ["large": aliasSpec, "special": aliasSpec];
	fixture.app.runtimeState.registeredAgent("claude").setModelAliases(config.agents["claude"].model_aliases);
	config.agents["copilot"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.copilot, true));
	settingsType.read_only = true;
	settingsType.allow_native_subagents = true;
	settingsType.system_prompt_template = "prompts/settings-role.md";
	installSettingsType();
	write(buildPath(defs, settingsType.system_prompt_template), "Fixture role {{ output_file }}");

	auto defaults = defaultsFor("claude");
	assert(defaults == TaskSettingsDefaults(model_class: "large", model: "fixture-model",
		effort: "high", supports_effort: true, read_only: true, allow_native_subagents: true,
		native_subagents_permitted: true,
		unsandboxed_command_execution: "ask", allow_privileged_overrides: true,
		prompt_template: "Review request: {{task_description}}\n",
		system_prompt_template: Nullable!string("Fixture role {{ output_file }}")));
	settingsType.allowed_agents = SetInfo!(string[])(["copilot"], true);
	installSettingsType();
	string[] agentErrors;
	auto projectSnapshot = jsonParse!ProjectTaskTypesListMessage(buildTaskTypesListForProject(
		projectPath, taskTypes, entryPoints, "create", *config, agentErrors,
		fixture.app.taskSettings.resolveSnapshotSettings(dirs)));
	import std.algorithm : find;
	auto isolated = projectSnapshot.entry_points.find!(ep => ep.name == "isolated");
	assert(isolated.length > 0 && isolated[0].allowed_agents == ["copilot"]);
	assert(isolated[0].settings_defaults["claude"] == defaults);
	assert(isolated[0].model_classes["claude"] == "large");
	settingsType.allowed_agents = typeof(settingsType.allowed_agents).init;
	installSettingsType();
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.request_task_settings,
		tid: draftTid)));
	assert(fixture.socket.sent.length == 1);
	auto settings = jsonParse!TaskSettingsMessage(fixture.socket.sent[0]);
	assert(settings.agent_name == "claude");
	assert(settings.defaults == defaults && settings.overrides == setOverrides.overrides);

	// An invalid verdict for a single type/agent stays local to that snapshot pair.
	config.workspaces[0].sandbox.unsandboxed_command_execution = SetInfo!string.init;
	config.agents["copilot"].sandbox.unsandboxed_command_execution = SetInfo!string(
		`{{ "invalid-verdict" if task_type == "direct_test" else "no" }}`, true);
	config.workspaces[0].default_agent = "copilot";
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.request_task_types,
		workspace: "create")));
	assert(fixture.socket.sent.length == 1);
	auto partial = jsonParse!TaskTypesListMessage(fixture.socket.sent[0]);
	assert(partial.type == "task_types_list");
	auto affected = partial.entry_points.find!(ep => ep.name == "isolated");
	assert(affected.length > 0);
	assert(affected[0].model_classes["copilot"] == "small" && affected[0].model_class == "small");
	auto issue = affected[0].settings_defaults["copilot"].error;
	assert(issue.canFind("unsandboxed commands") && issue.canFind("invalid-verdict"));
	assert(affected[0].settings_defaults["claude"].error.length == 0);
	auto unaffected = partial.entry_points.find!(ep => ep.name == "blank");
	assert(unaffected.length > 0 && unaffected[0].settings_defaults["copilot"].error.length == 0);
	config.workspaces[0].default_agent = "claude";
	config.agents["copilot"].sandbox.unsandboxed_command_execution = SetInfo!string.init;
	config.workspaces[0].sandbox.unsandboxed_command_execution = SetInfo!string("ask", true);


	{
		import cydo.foundation.testing : ScopedEnv;
		auto missing = ScopedEnv(["CYDO_COPILOT_BIN": "/nonexistent/cydo-copilot"]);
		auto entries = fixture.app.runtimeState.snapshotAgentEntries();
		auto copilot = entries.find!(agent => agent.name == "copilot");
		assert(copilot.length > 0 && copilot[0].availability == AgentAvailability.not_installed);
	}

	config.agents["agy"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.agy, true));
	auto agentEntries = fixture.app.runtimeState.snapshotAgentEntries();
	foreach (name, driver; ["agy": "agy", "claude": "claude", "copilot": "copilot", "test": "codex"])
	{
		auto configured = agentEntries.find!(agent => agent.name == name);
		assert(configured.length > 0 && configured[0].driver == driver);
		auto agent = configured[0];
		assert(agent.supports_effort == (driver != "copilot"));
		assert(agent.supports_live_model_change == (driver != "copilot"));
		assert(agent.supports_steering == (driver != "copilot"));
		if (name == "claude")
		{
			assert(agent.models.length == 4);
			assert(agent.models.canFind(ModelChoice("large", "fixture-model", "high")));
			assert(agent.models.canFind(ModelChoice("special", "fixture-model", "high")));
		}
		else
			assert(agent.models.length == 3);
	}

	import cydo.domain.task_types.definition : CreatableTaskDef;
	settingsType.creatable_tasks = [CreatableTaskDef("delegate", "blank")];
	installSettingsType();
	auto constrained = defaultsFor("copilot");
	assert(!constrained.native_subagents_permitted && !constrained.supports_effort);
	settingsType.creatable_tasks = null;
	installSettingsType();

	settingsType.read_only = false;
	settingsType.allow_native_subagents = false;
	settingsType.system_prompt_template = "";
	installSettingsType();

	// Keep replacements for unchanged defaults and drop the first-message replacement when its default changes.
	draft.correlation_id = "entry-point-draft-nonce";
	fixture.app.handleWsMessage(fixture.socket.client, toJson(draft));
	drainNextTicks();
	auto switchTid = latestTid();
	auto switchOverrides = WsMessage(type: WsRequestType.set_task_overrides, correlation_id: "settings-test", tid: switchTid);
	switchOverrides.overrides.model_class = "small";
	switchOverrides.overrides.prompt_template = "Old first message {{ task_description }}";
	switchOverrides.overrides.system_prompt_template = "Old role";
	fixture.app.handleWsMessage(fixture.socket.client, toJson(switchOverrides));
	assert(jsonParse!TaskOverrides(rowFor(switchTid).overrides) == switchOverrides.overrides);
	foreach (entry; ["isolated_alias", "blank"])
	{
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.set_entry_point, correlation_id: "settings-test",
			tid: switchTid, entry_point: entry)));
		if (entry == "blank")
			switchOverrides.overrides.prompt_template.nullify();
		auto switchRow = rowFor(switchTid);
		assert(switchRow.entryPoint == entry && jsonParse!TaskOverrides(switchRow.overrides) == switchOverrides.overrides);
		assert(fixture.socket.sent.length == 2);
		auto published = jsonParse!TestCatalogPublication(fixture.socket.sent[0]);
		assert(published.task.tid == switchTid && published.task.entry_point == entry);
		assert(published.task.overrides == switchOverrides.overrides);
	}

	{
		draft.correlation_id = "amendment-destination-nonce";
		fixture.app.handleWsMessage(fixture.socket.client, toJson(draft));
		drainNextTicks();
		auto amendmentTid = latestTid();
		auto amendment = WsMessage(type: WsRequestType.set_task_overrides, correlation_id: "settings-test", tid: amendmentTid);
		amendment.overrides.prompt_template =
			`{% macro show() %}{{ later }}{% endmacro %}{% set later = "later binding" %}{{ show() }} {{ default }}`;
		settingsType.system_prompt_template = "prompts/settings-role.md";
		installSettingsType();
		scope (exit)
		{
			settingsType.system_prompt_template = "";
			installSettingsType();
		}
		amendment.overrides.system_prompt_template = "Amended role: {{ default }}";
		fixture.app.handleWsMessage(fixture.socket.client, toJson(amendment));
		assert(jsonParse!TaskOverrides(rowFor(amendmentTid).overrides) == amendment.overrides);
		auto previewRequest = WsMessage(type: WsRequestType.request_task_prompts, tid: amendmentTid,
			content: JSONFragment(toJson("description after type switch")));
		TaskPromptsMessage readPreview()
		{
			fixture.socket.sent = null;
			fixture.app.handleWsMessage(fixture.socket.client, toJson(previewRequest));
			assert(fixture.socket.sent.length == 1);
			return jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
		}
		auto beforeSwitch = readPreview();
		assert(beforeSwitch.first_message.outcome == TaskPromptOutcome.rendered);
		assert(beforeSwitch.first_message.text.canFind("later binding Review request:"));
		assert(beforeSwitch.system_prompt.text.canFind("Amended role: Fixture role"));

		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.set_entry_point, correlation_id: "settings-test",
			tid: amendmentTid, entry_point: "blank")));
		amendment.overrides.system_prompt_template.nullify();
		assert(rowFor(amendmentTid).entryPoint == "blank");
		assert(jsonParse!TaskOverrides(rowFor(amendmentTid).overrides) == amendment.overrides);
		assert(fixture.socket.sent.length == 2);
		assert(jsonParse!TestCatalogPublication(fixture.socket.sent[0]).task.overrides == amendment.overrides);
		auto afterSwitch = readPreview();
		assert(afterSwitch.first_message.outcome == TaskPromptOutcome.rendered);
		assert(afterSwitch.system_prompt.outcome == TaskPromptOutcome.rendered && afterSwitch.system_prompt_template.isNull);
		assert(afterSwitch.first_message.text.canFind("later binding Blank prompt"));
		fixture.app.clientHub.subscribe(fixture.socket.client, amendmentTid, Nullable!HistoryOperations.init, fixture.app.tasks[amendmentTid].history.deliveryGeneration);
		auto sendIndex = fixture.session.sendCalls;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, amendmentTid, "description after type switch", "10000000-0000-4000-8000-000000000208")));
		drainNextTicks();
		assert(fixture.session.sendCalls == sendIndex + 1);
		assert(extractContentText(fixture.session.contents[sendIndex]) == afterSwitch.first_message.text);
		fixture.session.accept(sendIndex, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
	}

	// A reload can remove an agent while the task row still refers to it.
	{
		auto orphan = &fixture.app.tasks[switchTid];
		auto claudeConfig = config.agents["claude"];
		auto claude = fixture.app.runtimeState.registeredAgent("claude");
		config.agents.remove("claude");
		fixture.app.runtimeState.testAgentsByName.remove("claude");
		scope (exit)
		{
			config.agents["claude"] = claudeConfig;
			fixture.app.runtimeState.testAgentsByName["claude"] = claude;
		}
		switchOverrides.overrides.model_class = "medium";
		foreach (request; [WsMessage(type: WsRequestType.request_task_settings, tid: orphan.tid), switchOverrides])
		{
			fixture.socket.sent = null;
			fixture.app.handleWsMessage(fixture.socket.client, toJson(request));
			assert(fixture.socket.sent.length == 1);
			if (request.type == "set_task_overrides")
			{
				auto result = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
				assert(result.type == "task_write_result" && result.tid == orphan.tid);
				assert(result.error.canFind("Unknown configured agent: claude"), result.error);
			}
			else
			{
				auto error = jsonParse!ErrorMessage(fixture.socket.sent[0]);
				assert(error.type == "error" && error.tid == orphan.tid);
				assert(error.message.canFind("Unknown configured agent: claude"), error.message);
			}
		}
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.request_task_prompts,
			tid: orphan.tid, content: JSONFragment(toJson("description")))));
		assert(fixture.socket.sent.length == 1);
		auto error = jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
		assert(error.type == "task_prompts" && error.tid == orphan.tid);
		assert(error.first_message.outcome == TaskPromptOutcome.diagnostic);
		assert(error.first_message.message.canFind("Unknown configured agent: claude"));
		assert(error.system_prompt == error.first_message);
	}

	// Removing the entry point from the catalog leaves a stored amendment without its default.
	{
		draft.correlation_id = "same-type-entry-point-removal";
		fixture.app.handleWsMessage(fixture.socket.client, toJson(draft));
		drainNextTicks();
		auto tid = latestTid();
		assert(rowFor(tid).entryPoint == "isolated" && rowFor(tid).taskType == "direct_test");
		auto amendment = WsMessage(type: WsRequestType.set_task_overrides, correlation_id: "settings-test", tid: tid);
		amendment.overrides.prompt_template = "Amendment: {{ default }}";
		fixture.app.handleWsMessage(fixture.socket.client, toJson(amendment));
		assert(jsonParse!TaskOverrides(rowFor(tid).overrides) == amendment.overrides);

		enum description = "description after entry-point removal";
		auto request = WsMessage(type: WsRequestType.request_task_prompts, tid: tid,
			content: JSONFragment(toJson(description)));
		TaskPromptsMessage readPreview()
		{
			fixture.socket.sent = null;
			fixture.app.handleWsMessage(fixture.socket.client, toJson(request));
			assert(fixture.socket.sent.length == 1);
			auto preview = jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
			return preview;
		}
		assert(readPreview().first_message.text.canFind("Amendment: Review request: " ~ description));

		auto definitions = buildPath(defs, "task-types.yaml");
		import std.file : readText;
		auto original = readText(definitions);
		auto removed = "  isolated:\n"
			~ "    task_type: direct_test\n"
			~ "    description: Isolated\n"
			~ "    prompt_template: prompts/start.md\n"
			~ "    worktree: require\n";
		scope (exit)
		{
			write(definitions, original);
			fixture.app.taskTypeCatalog.reloadGlobal();
			fixture.app.taskTypeCatalog.reloadProjects();
		}
		import std.array : replace;
		write(definitions, original.replace(removed, "")
			.replace("creatable_entry_points: { isolated: {} }", "creatable_entry_points: { isolated_alias: {} }"));
		fixture.app.taskTypeCatalog.reloadGlobal();
		fixture.app.taskTypeCatalog.reloadProjects();
		auto row = rowFor(tid);
		assert(row.entryPoint == "isolated" && row.taskType == "direct_test");
		assert(jsonParse!TaskOverrides(row.overrides) == amendment.overrides);
		auto diagnostic = readPreview().first_message;
		assert(diagnostic.outcome == TaskPromptOutcome.diagnostic);
		assert(diagnostic.message.canFind("extends {{ default }}, but nothing further down the prompt search path"), diagnostic.message);

		amendment.overrides = TaskOverrides.init;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(amendment));
		auto after = readPreview();
		assert(after.first_message.outcome == TaskPromptOutcome.rendered);
		assert(after.first_message.text.canFind(description));
		assert(!after.first_message.text.canFind("Amendment:") && !after.first_message.text.canFind("Review request:"));
		auto task = tid in fixture.app.tasks;
		auto type = copyTaskTypeDefinition(*fixture.app.taskTypeCatalog.getTaskTypesForProject(projectPath).byName(task.taskType));
		auto previousAllowedAgents = type.allowed_agents;
		scope (exit)
		{
			type.allowed_agents = previousAllowedAgents;
			fixture.app.taskTypeCatalog.installTaskTypeForTest(projectPath, type);
		}
		type.allowed_agents = SetInfo!(string[])(["test"], true);
		fixture.app.taskTypeCatalog.installTaskTypeForTest(projectPath, type);
		assert(!resolveTaskAgentPolicy(fixture.app.config, &type, task.workspace).allowed.canFind(task.agentName));

		fixture.app.clientHub.subscribe(fixture.socket.client, tid, Nullable!HistoryOperations.init, fixture.app.tasks[tid].history.deliveryGeneration);
		auto sendIndex = fixture.session.sendCalls;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, tid, description, "10000000-0000-4000-8000-000000000209")));
		drainNextTicks();
		assert(fixture.session.sendCalls == sendIndex + 1);
		assert(extractContentText(fixture.session.contents[sendIndex]) == after.first_message.text);
		fixture.session.accept(sendIndex, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
	}


	{
		auto ep = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
		auto tid = fixture.app.taskCreation.createEntryPointTask("create", projectPath, "claude", ep);
		auto task = &fixture.app.tasks[tid];
		auto path = worktreePathForTaskDir(fixture.app.taskPathResolver.taskDir(task));
		auto overrideRequest = WsMessage(type: WsRequestType.set_task_overrides, correlation_id: "settings-test", tid: tid,
			overrides: TaskOverrides(prompt_template: Nullable!string("Override {{ task_description }}")));
		setTestGate(SetInfo!bool(true));
		fixture.app.handleWsMessage(fixture.socket.client, toJson(overrideRequest));
		assert(task.overrides == overrideRequest.overrides);
		setTestGate(SetInfo!bool(false));

		auto sends = fixture.session.sendCalls;
		fixture.socket.sent = null;

		fixture.app.clientHub.subscribe(fixture.socket.client, tid, Nullable!HistoryOperations.init, fixture.app.tasks[tid].history.deliveryGeneration);
		fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, tid, "first request", "10000000-0000-4000-8000-00000000020a")));
		drainNextTicks();
		auto returns = testOutboxReturns(fixture.socket.sent);
		assert(returns.length == 1 && returns[0].reason is null);
		assert(task.failureText.canFind(gateKey));
		assert(task.status == TaskStatus.pending && rowFor(tid).status == TaskStatus.pending);
		assert(task.worktreeTid == 0 && !exists(path) && fixture.session.sendCalls == sends,
			"A refused stored first-prompt override must not create a worktree");
		assert(task.draft == "first request" && rowFor(tid).draft == task.draft);
		assert(rowFor(tid).overrides == toJson(overrideRequest.overrides));

		overrideRequest.overrides = TaskOverrides.init;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(overrideRequest));
		assert(task.overrides == TaskOverrides.init);
		fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, tid, "first request", "10000000-0000-4000-8000-00000000020b")));
		drainNextTicks();
		assert(task.worktreeTid == tid && rowFor(tid).worktreeTid == tid && exists(path));
		assert(fixture.session.sendCalls == sends + 1);
		fixture.session.accept(sends, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		setTestGate(SetInfo!bool(true));
	}

	{
		auto ep = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
		auto tid = fixture.app.taskCreation.createEntryPointTask("create", projectPath, "claude", ep);
		auto task = &fixture.app.tasks[tid];
		auto overrideRequest = WsMessage(type: WsRequestType.set_task_overrides, correlation_id: "settings-test", tid: tid,
			overrides: TaskOverrides(prompt_template: Nullable!string("Image prompt")));
		setTestGate(SetInfo!bool(true));
		fixture.app.handleWsMessage(fixture.socket.client, toJson(overrideRequest));
		assert(task.overrides == overrideRequest.overrides);

		auto sends = fixture.session.sendCalls;
		fixture.session.acceptsImages = true;
	fixture.app.taskList.publisher.taskChangedAll();
		enum imageOnlyId = "10000000-0000-4000-8000-00000000020c";
		auto image = fixture.uploadTestDraftPng(tid, imageOnlyId);
		auto imageOnly = testSealDraft(fixture.app, tid, "", imageOnlyId, [image.id]);
		fixture.app.clientHub.subscribe(fixture.socket.client, tid, Nullable!HistoryOperations.init, fixture.app.tasks[tid].history.deliveryGeneration);
		fixture.app.handleWsMessage(fixture.socket.client, toJson(imageOnly));
		drainNextTicks();
		assert(fixture.session.sendCalls == sends + 1);
		assert(!task.firstSubmissionAccepted && !rowFor(tid).firstSubmissionAccepted);
		fixture.session.accept(sends, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(task.firstSubmissionAccepted && rowFor(tid).firstSubmissionAccepted);
		assert(task.description.length == 0 && rowFor(tid).description.length == 0);

		setTestGate(SetInfo!bool(false));
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, tid, "text follow-up", "10000000-0000-4000-8000-00000000020d")));
		drainNextTicks();
		assert(fixture.session.sendCalls == sends + 2);
		assert(fixture.session.contents[sends + 1] == [ContentBlock("text", "text follow-up")]);
		fixture.session.accept(sends + 1, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(testOutboxReturns(fixture.socket.sent).length == 0);
		assert(rowFor(tid).description == "text follow-up" && rowFor(tid).overrides == toJson(overrideRequest.overrides));
		setTestGate(SetInfo!bool(true));
	}

	{
		auto sends = fixture.session.sendCalls;
		auto ep = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
		auto tid = fixture.app.taskCreation.createEntryPointTask("create", projectPath, "claude", ep);
		fixture.app.clientHub.subscribe(fixture.socket.client, tid, Nullable!HistoryOperations.init, fixture.app.tasks[tid].history.deliveryGeneration);
		enum imageSendId = "10000000-0000-4000-8000-00000000020e";
		auto image = fixture.uploadTestDraftPng(tid, imageSendId);
		auto imageSend = testSealDraft(fixture.app, tid, "", imageSendId, [image.id]);
		fixture.app.handleWsMessage(fixture.socket.client, toJson(imageSend));

		drainNextTicks();
		assert(fixture.session.sendCalls == sends + 1);
		assert(extractContentText(fixture.session.contents[sends]).canFind("Review request:"));
		assert(fixture.session.contents[sends][$ - 1] ==
			ContentBlock(type: "image", data: "iVBORw0KGgo=", media_type: "image/png"));
		fixture.session.accept(sends, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		auto task = &fixture.app.tasks[tid];
		assert(task.firstSubmissionAccepted && task.description.length == 0);
		assert(rowFor(tid).firstSubmissionAccepted && rowFor(tid).description.length == 0);

		enum firstText = "Describe the image";
		fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, tid, firstText, "10000000-0000-4000-8000-00000000020f")));
		drainNextTicks();
		assert(fixture.session.sendCalls == sends + 2);
		assert(fixture.session.contents[sends + 1] == [ContentBlock("text", firstText)]);
		assert(task.description.length == 0 && rowFor(tid).description.length == 0);
		fixture.session.accept(sends + 1, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(task.description == firstText && rowFor(tid).description == firstText);
	}

	{
		auto app = fixture.app;
		app.taskSessionRunner = new GatedSubmissionRunner(app, fixture.session, true);
		app.taskList.publisher.taskChangedAll();
		scope (exit)
		{
			app.taskSessionRunner = runner;
			app.taskList.publisher.taskChangedAll();
			app.taskList.publisher.flush();
		}
		auto previousWorkflow = app.workflowTools;
		scope (exit) app.workflowTools = previousWorkflow;
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			canReceiveAsk: (int tid) => true,
			getTask: (int tid) => tid in app.tasks,
			shuttingDown: () => false,
		));
		auto tid = app.createTask("create", projectPath, "claude");
		auto task = &app.tasks[tid];
		task.agentSessionId = "resumable-session";
		task.firstSubmissionAccepted = true;
		task.status = TaskStatus.completed;
		app.persistence.recordFirstSubmission(tid, task.description);
		app.persistence.setAgentSessionId(tid, task.agentSessionId);
		app.persistence.setStatus(tid, "completed");

		auto request = toJson(WsMessage(type: WsRequestType.resume, tid: tid));
		app.handleWsMessage(fixture.socket.client, request);
		app.handleWsMessage(fixture.socket.client, request);
		assert(task.status == TaskStatus.completed && !app.taskAlive(tid));
		drainNextTicks();
		assert(app.taskAlive(tid) && task.status == TaskStatus.alive && rowFor(tid).status == TaskStatus.alive);

		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			taskAgent: &fixture.app.taskAgent,
			getTask: (int tid) => tid in app.tasks,
			taskTypeCatalog: app.taskTypeCatalog,
			currentConfig: () => &app.runtimeState.testConfig(),
			currentAgentScopeHost: () => app.runtimeState.agentScopeHost,
			shuttingDown: () => true,
		));
		app.taskList.publisher.taskChangedAll();
		auto stoppedTid = app.createTask("create", projectPath, "claude");
		auto stopped = &app.tasks[stoppedTid];
		stopped.agentSessionId = "session-before-shutdown";
		stopped.firstSubmissionAccepted = true;
		stopped.status = TaskStatus.completed;
		app.persistence.recordFirstSubmission(stoppedTid, stopped.description);
		app.persistence.setAgentSessionId(stoppedTid, stopped.agentSessionId);
		app.persistence.setStatus(stoppedTid, "completed");

		auto shutdownResume = WsMessage(type: WsRequestType.resume, tid: stoppedTid, correlation_id: "resume-shutdown");
		app.handleWsMessage(fixture.socket.client, toJson(shutdownResume));
		assert(stopped.status == TaskStatus.completed && !app.taskAlive(stoppedTid));
		drainNextTicks();
		assertTaskWriteResult(fixture.socket.sent[$ - 1], shutdownResume, "Shutting down");
		assert(stopped.status == TaskStatus.completed && rowFor(stoppedTid).status == TaskStatus.completed);
		assert(!stopped.processQueue.alivePending && !stopped.processQueue.deadPending && !app.taskAlive(stoppedTid));
	}

	{
		auto app = fixture.app;
		auto blockedLaunchRunner = new FailingLaunchRunner(TaskSessionRunnerHost(
			getTask: (int tid) => tid in app.tasks,
			taskAgent: &app.taskAgent,
			currentConfig: () => &app.runtimeState.testConfig(),
			shuttingDown: () => false,
			hasLiveBatchOwner: (int tid) => false,
			pump: (int tid) => false,
			catalogChanged: (int tid) {},
			taskTypeCatalog: app.taskTypeCatalog,
			persistFailureText: &app.persistence.setFailureText,
			persistResultText: &app.persistence.setResultText,
			transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange notification) {
				app.taskLifecycle.transitionTask(tid, from, to, notification);
			},
			appendTaskDiagnostic: &app.historyPipeline.appendTaskDiagnostic,

			recordChildTerminal: (int tid) => false,
		));
		app.taskSessionRunner = blockedLaunchRunner;
		app.taskList.publisher.taskChangedAll();
		scope (exit)
		{
			app.taskSessionRunner = runner;
			app.taskList.publisher.taskChangedAll();
			app.taskList.publisher.flush();
		}

		enum LaunchPath { draftSend, queuedSend, resume }
		foreach (field, stored; [
			"system_prompt_template": `{"system_prompt_template":"Saved Claude role"}`,
			"isolate_environment": `{"isolate_environment":false}`,
		])
		foreach (launchPath; [LaunchPath.draftSend, LaunchPath.queuedSend, LaunchPath.resume])
		{
			setTestGate(SetInfo!bool(true));
			auto overrides = jsonParse!TaskOverrides(stored);
			auto socket = new TestWebSocket;
			scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
			registerTestWebSocket(app, socket);
			int tid;
			WsMessage resume;
			auto ep = app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
			tid = app.taskCreation.createEntryPointTask("create", projectPath, "claude", ep);
			auto task = &app.tasks[tid];
			app.handleWsMessage(socket.client, toJson(WsMessage(
				type: WsRequestType.set_task_overrides, correlation_id: "settings-test", tid: tid, overrides: overrides)));
			assert(task.overrides == overrides);
			if (launchPath == LaunchPath.resume)
			{
				// The override was already stored when the task first launched.
				task.agentSessionId = "resumable-session";
				task.firstSubmissionAccepted = true;
				task.status = TaskStatus.completed;
				app.persistence.setStatus(tid, cast(string) task.status);
			}
			if (launchPath != LaunchPath.queuedSend)
				setTestGate(SetInfo!bool(false));
			WsMessage seal;
			if (launchPath == LaunchPath.resume)
			{
				resume = WsMessage(type: WsRequestType.resume, tid: tid, correlation_id: "resume-preflight");
				app.handleWsMessage(socket.client, toJson(resume));
			}
			else
			{
				app.clientHub.subscribe(socket.client, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);
				task.draft = "first request";
				seal = testSealDraft(app, tid, task.draft, "10000000-0000-4000-8000-000000000210");
				app.handleWsMessage(socket.client, toJson(seal));
				if (launchPath == LaunchPath.queuedSend)
				{
					assert(task.outbox.length == 1);
					setTestGate(SetInfo!bool(false));
				}
			}

			drainNextTicks();
			auto expectedStatus = launchPath == LaunchPath.resume ? TaskStatus.completed : TaskStatus.pending;
			assert(task.status == expectedStatus && rowFor(tid).status == expectedStatus);
			assert(task.worktreeTid == 0 && rowFor(tid).worktreeTid == 0
				&& blockedLaunchRunner.launchAttempts == 0);
			assert(!task.processQueue.alivePending && !task.processQueue.deadPending && rowFor(tid).overrides == toJson(overrides));
			if (launchPath == LaunchPath.resume)
			{
				assertTaskWriteResult(socket.sent[$ - 1], resume);
				size_t diagnostics;
				foreach (ref const(Data) entry; task.history)
				{
					auto event = cast(const(char)[]) entry.unsafeContents;
					if (event.canFind(`"subject":"Failed to resume session"`))
					{
						assert(event.canFind(taskOverrideLabel(field)) && event.canFind(gateKey));
						++diagnostics;
					}
				}
				assert(diagnostics == 1);
			}
			else
			{
				assert(task.draft == "first request" && task.outbox.length == 0);
				if (launchPath == LaunchPath.queuedSend)
				{
					auto returns = testOutboxReturns(socket.sent);
					assert(returns.length == 1 && returns[0].reason is null);
					assert(task.failureText.canFind(taskOverrideLabel(field)) && task.failureText.canFind(gateKey));
				}
				else
				{
					auto result = jsonParse!TaskWriteResultMessage(socket.sent[$ - 1]);
					assert(result.error.canFind(taskOverrideLabel(field)) && result.error.canFind(gateKey));
					assertTaskWriteResult(socket.sent[$ - 1], seal, result.error);
				}
			}
		}
		setTestGate(SetInfo!bool(true));
	}

	{
		import cydo.domain.task_types.definition : DjinjaTemplate;
		import cydo.mcp.tools : ToolCallEnricher;
		import cydo.protocol : CydoItemEnrichedEvent;

		auto app = fixture.app;
		auto ep = app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
		auto parentTid = app.taskCreation.createEntryPointTask("create", projectPath, "claude", ep);
		auto workflow = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			taskCreationRefusal: (w, p) => taskCreationRefusal(app.config, w, p),
			canReceiveAsk: (int tid) => true,
			getTask: (int tid) => tid in app.tasks,
			shuttingDown: () => false,
			reserveTask: (string workspace, string project, string agent) => app.reserveTask(workspace, project, agent),
			registerReservedTask: (int tid, string workspace, string project, string agent) {
				app.registerReservedTask(tid, workspace, project, agent);
			},
			persistTaskType: &app.persistence.setTaskType,
			persistWorkflowAssignment: &app.persistence.recordFirstSubmission,
			persistParentTid: &app.persistence.setParentTid,
			persistRelationType: &app.persistence.setRelationType,
			persistTitle: &app.persistence.setTitle,
			persistResultText: &app.persistence.setResultText,
			taskTypesForProject: &app.taskTypeCatalog.getTaskTypesForProject,
			promptSearchPath: &app.taskTypeCatalog.promptSearchPath,
			resolveTaskAgent: (DjinjaTemplate requestedAgent, string parentAgent, string workspace) => parentAgent,
			resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) {
				return resolveTaskAgentPolicy(app.config, type, workspace).typeAgent(agent, check);
			},
			taskProducesCommitOutput: (string project, string taskType) => false,
			outputPath: (const TaskData* task) => app.taskPathResolver.outputPath(task),
			taskSystemPromptForMessage: &app.taskPrompts.taskSystemPromptForMessage,
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars, string bodyVar, int tid) => CydoMeta.init,
			systemKeyword: () => "SYSTEM",
			broadcastTaskCreated: (TaskCreatedMessage message) {},
			broadcastFocusHint: (int fromTid, int toTid) {},
			wakeSession: &app.wakeWorkflowTask,
			sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
				const(ContentBlock)[] echo, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) =>
				app.sendTaskMessage(tid, target, claim, content, echo, meta, nonce, acceptedSubmissionMutation: commit),
			persistAddTaskDep: &app.persistence.addTaskDep,
			transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange notification) {
				app.taskLifecycle.transitionTask(tid, from, to, notification);
			},
			onNextTick: (void delegate() fn) { onNextTick(socketManager, fn); },
		));

		enum assignment = "Keep the workflow assignment";
		auto enricher = new class ToolCallEnricher
		{
			void enrich(CydoItemEnrichedEvent event) {}
		};
		{
			auto configured = app.runtimeState.testConfig.workspaces;
			scope (exit)
			{
				app.runtimeState.testConfig.workspaces = configured;
				app.taskList.publisher.taskChangedAll();
			}
			app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "create", root: home)];
			app.taskList.publisher.taskChangedAll();
			auto previousTid = latestTid();
			auto reason = taskCreationRefusal(app.config, "create", projectPath);
			assert(reason.length > 0);
			auto refused = workflow.handleCreateTask(parentTid.to!string, enricher, 0,
				"Child title", "child_test", assignment);
			assert(refused.prepare is null && refused.error.isError && refused.error.text.canFind(reason));
			string singletonError;
			app.taskCreation.singletonForTask(parentTid, "internal").then((int) {
				assert(false, "Outside-project singleton unexpectedly started");
			}, (Exception e) {
				singletonError = e.msg;
			}).ignoreResult();
			drainNextTicks();
			assert(singletonError == reason && latestTid() == previousTid);
		}
		auto validated = workflow.handleCreateTask(parentTid.to!string, enricher, 0,
			"Child title", "child_test", assignment);
		assert(validated.prepare !is null && !validated.error.isError);
		auto sends = fixture.session.sendCalls;
		import cydo.workflow.tools.backend : prepareTestTask;
		auto childTid = prepareTestTask(validated)().childTid;
		drainNextTicks();
		assert(fixture.session.sendCalls == sends + 1);
		assert(extractContentText(fixture.session.contents[sends]).canFind(assignment));
		fixture.session.reject(sends, "Child assignment rejected at delivery");
		drainNextTicks();
		assert(app.tasks[childTid].status == TaskStatus.failed);

		app.clientHub.subscribe(fixture.socket.client, childTid, Nullable!HistoryOperations.init, app.tasks[childTid].history.deliveryGeneration);
		enum recovery = "Continue from the browser";
		app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(app, childTid, recovery, "10000000-0000-4000-8000-000000000211")));
		drainNextTicks();
		assert(fixture.session.sendCalls == sends + 2);
		assert(fixture.session.contents[sends + 1] == [ContentBlock("text", recovery)]);
		fixture.session.accept(sends + 1, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(app.tasks[childTid].description == assignment && rowFor(childTid).description == assignment);
		assert(rowFor(childTid).firstSubmissionAccepted);

		{
			auto batchChild = workflow.handleCreateTask(parentTid.to!string, enricher, 0,
				"Batch child", "child_test", "Run the batch assignment");
			assert(batchChild.prepare !is null && !batchChild.error.isError);
			auto launch = prepareTestTask(batchChild);
			auto sendIndex = fixture.session.sendCalls;
			auto launched = launch();
			// The Task tool registers the batch before the wake queue runs.
			workflow.registerBatchAndAwait(parentTid.to!string, enricher, [launched], new ToolCallCancellation).ignoreResult();
			assert(app.tasks[launched.childTid].status == TaskStatus.active);
			assert(app.persistence.loadTaskDeps().canFind!(batch =>
				batch.parentTid == parentTid && batch.childTids == [launched.childTid]));

			drainNextTicks();
			assert(fixture.session.sendCalls == sendIndex + 1);
			fixture.session.accept(sendIndex, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
		}
	}

	{
		import std.exception : collectException;

		enum insertFailure = "test task insert failure";
		fixture.app.persistence.db.db.exec("CREATE TEMP TRIGGER fail_task_insert BEFORE INSERT ON tasks "
			~ "BEGIN SELECT RAISE(ABORT, '" ~ insertFailure ~ "'); END;");
		scope(exit) fixture.app.persistence.db.db.exec("DROP TRIGGER fail_task_insert;");
		auto taskCount = fixture.app.tasks.length;
		auto previousTid = latestTid();
		auto sends = fixture.session.sendCalls;
		fixture.socket.sent = null;
		fixture.app.taskCreation.createTask(fixture.socket.client,
			createMessage("cannot insert text task", "00000000-0000-4000-8000-00000000005c"));
		auto failure = collectException(drainNextTicks());
		assert(failure !is null && failure.msg.canFind(insertFailure));
		assert(fixture.socket.sent.length == 0 && latestTid() == previousTid
			&& fixture.app.tasks.length == taskCount && fixture.session.sendCalls == sends);
	}

	// An unborn repository cannot supply the HEAD required by git worktree add.
	auto unbornProject = buildPath(root, "unborn");
	mkdirRecurse(unbornProject);
	initTestRepo(gitEnv, unbornProject);

	auto caller = &fixture.app.tasks[fixture.tid];
	caller.workspace = "create";
	fixture.app.projectRepos.admitBeforeLoop([unbornProject]);
	caller.projectPath = unbornProject;
	caller.taskType = "direct_test";
	fixture.app.workflowTools = makeAppDispatchTestBackend(fixture.app, WorkflowToolsHost(
		canReceiveAsk: (int tid) => true,
		validateContinuationLaunch: &fixture.app.taskSettings.validateContinuationLaunch,
		validateStoredTemplateOverrides: &fixture.app.taskSettings.validateStoredTemplateOverrides,
		getTask: (int tid) => withTestProcessQueue(tid in fixture.app.tasks),
		taskTypesForProject: &fixture.app.taskTypeCatalog.getTaskTypesForProject,
		entryPointsForProject: &fixture.app.taskTypeCatalog.getEntryPointsForProject,
		readPromptFile: &fixture.app.taskPrompts.readPromptFile,
		createUserTask: &fixture.app.taskCreation.createUserTask,
		startUserTask: &fixture.app.startUserTask,
	));
	auto previousTid = latestTid();
	auto sendsBeforePreparationFailure = fixture.session.sendCalls;
	McpResult[] toolResults;
	fixture.app.workflowTools.dispatchTool("CreateTask", format!"%d"(fixture.tid), "create-task-call",
		JSONFragment(`{"prompt":"Review the project","entry_point":"isolated","start":true}`),
		new ToolCallCancellation)
		.then((McpResult result) { toolResults ~= result; }).ignoreResult();
	drainNextTicks();
	auto failedTid = latestTid();
	assert(failedTid > previousTid);
	auto failedRow = rowFor(failedTid);
	assert(failedRow.status == TaskStatus.failed);
	assert(failedRow.resultText == "" && failedRow.failureText.canFind("Failed to create required worktree"));
	assert(toolResults.length == 1 && toolResults[0].isError
		&& toolResults[0].text == format!"Task %d was created but could not start: %s"(
			failedTid, failedRow.failureText));
	auto failedTask = &fixture.app.tasks[failedTid];
	assert(failedTask.history.length == 1);
	auto diagnostic = failedTask.history.lastEventContents();
	assert(diagnostic.canFind(`"subject":"Failed to submit initial message"`)
		&& diagnostic.canFind("Failed to create required worktree"));
	assert(fixture.session.sendCalls == sendsBeforePreparationFailure
		&& !fixture.app.taskAlive(failedTid));
}

@("Request frames a steward singleton and rejects a retry when its closing agent becomes a pool")
unittest
{
	import std.algorithm : canFind;
	import std.file : mkdirRecurse, write;
	import std.path : buildPath, dirName;
	import cydo.domain.task_types.definition : packagedTaskTypesPath;
	import cydo.protocol : PoolStrategy;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;

	auto scratch = TestDir("steward-request-startup");
	auto root = scratch.path;
	auto project = buildPath(root, "project");
	mkdirRecurse(buildPath(project, ".cydo"));
	write(buildPath(project, ".cydo", "task-types.yaml"),
		"singletons:\n"
		~ "  docs_steward:\n"
		~ "    task_type: steward\n"
		~ "    prompt_template: prompts/steward.md\n"
		~ "    title: Documentation steward\n"
		~ "    offered_to: [plan_mode, oversee]\n"
		~ "    steward_domain: User-facing documentation.\n");

	auto fixture = new GatedSubmissionFixture(":memory:", project);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	app.runtimeState.testConfig.default_agent = "claude";
	auto packagedPath = packagedTaskTypesPath();
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, dirName(packagedPath), packagedPath,
		(string name) => (name == "claude") ? [name] : null);
	auto caller = fixture.tid;
	app.projectRepos.admitBeforeLoop([project]);
	app.tasks[caller] = TaskData(caller, "local", project);
	app.tasks[caller].agentName = "claude";
	app.tasks[caller].taskType = "oversee";
	app.tasks[caller].status = TaskStatus.active;
	(cast(GatedSubmissionRunner) app.taskSessionRunner).binding.agent =
		app.runtimeState.registeredAgent("claude");
	(cast(GatedSubmissionRunner) app.taskSessionRunner).onLaunch = (int tid) {
		app.tasks[tid].status = TaskStatus.active;
	};
	app.workflowTools = makeAppDispatchTestBackend(app, WorkflowToolsHost(
		canReceiveAsk: (int tid) => true,
		getTask: (int tid) => withTestProcessQueue(tid in app.tasks),
		taskTypesForProject: &app.taskTypeCatalog.getTaskTypesForProject,
		entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
		singletonsForProject: &app.taskTypeCatalog.singletonsForProject,
		workDirectory: (const TaskData* task) => task.projectPath,
		readPromptFile: &app.taskPrompts.readPromptFile,
		findExistingSingleton: &app.taskCreation.findExistingSingleton,
		singletonForTask: &app.taskCreation.singletonForTask,
	));

	McpResult[] results;
	app.workflowTools.dispatchTool("Request", caller.to!string, "steward-request",
		JSONFragment(`{"to":"docs_steward","message":"Review docs"}`), new ToolCallCancellation)
		.then((McpResult r) { results ~= r; }).ignoreResult();
	drainNextTicks();

	assert(results.length == 0, results.length ? results[0].text : "");
	auto rows = app.persistence.loadTasks();
	assert(rows.length == 2, format!"expected caller + steward singleton, got %d"(rows.length));
	int stewardTid;
	foreach (row; rows)
		if (row.tid != caller)
			stewardTid = row.tid;
	assert(stewardTid > 0);
	auto steward = stewardTid in app.tasks;
	assert(steward !is null);
	assert(steward.entryPoint == "docs_steward", steward.entryPoint);
	assert(steward.taskType == "steward", steward.taskType);
	assert(steward.title == "Documentation steward", steward.title);
	assert(fixture.session.sendCalls >= 1);
	auto firstMessage = extractContentText(fixture.session.contents[0]);
	assert(firstMessage.canFind("You are this project's `docs_steward` steward."), firstMessage);
	assert(firstMessage.canFind("User-facing documentation."), firstMessage);

	fixture.session.reject(0, "First submission refused");
	drainNextTicks();
	assert(results.length == 1 && results[0].isError && results[0].text.canFind("First submission refused"));
	assert(steward.status == TaskStatus.failed && !steward.firstSubmissionAccepted);

	auto closing = new Promise!ProcessState;
	steward.installProcessQueue(new TaskProcessQueue((ProcessState state) {
		assert(state == ProcessState.Dead);
		fixture.session.end(EndMode.finishTurn);
		return closing;
	}, ProcessState.Alive));
	steward.processQueue.requestDead().ignoreResult();
	drainNextTicks();
	assert(steward.processQueue.deadPending && fixture.session.inputClosed && app.taskAlive(stewardTid));
	steward.installLaunch(testLaunch(profile: NativeHistoryProfile(root: root)).launch);

	// Publish a reload candidate that replaces the closing session's configured agent with a pool.
	auto config = app.runtimeState.testConfig;
	config.agents["a"] = config.agents["claude"];
	config.agents["b"] = config.agents["claude"];
	config.agents.remove("claude");
	config.agents.pools["claude"] = AgentPoolConfig(null, PoolSpec(["a", "b"], PoolStrategy.round_robin));
	auto prepared = app.runtimeState.preparePools(config);
	app.runtimeState.testConfig = config;
	app.runtimeState.poolAllocator.commit(prepared);
	app.taskList.publisher.taskChangedAll();

	app.workflowTools.dispatchTool("Request", caller.to!string, "steward-retry",
		JSONFragment(`{"to":"docs_steward","message":"Review docs"}`), new ToolCallCancellation)
		.then((McpResult r) { results ~= r; }).ignoreResult();
	drainNextTicks();

	assert(results.length == 2 && results[1].isError
		&& results[1].text.canFind("Restore the original agent under this name"));
	assert(steward.agentName == "claude" && steward.status == TaskStatus.failed
		&& steward.processQueue.deadPending && fixture.session.sendCalls == 1);
	assert(app.persistence.loadTasks().length == 2);
	assert(app.runtimeState.poolAllocator.allocate("claude", null, 0) == "a");
	closing.fulfill(ProcessState.Dead);
	drainNextTicks();
}

@("A failed removal of a prepared worktree is reported as a warning")
unittest
{
	import ae.net.asockets : DisconnectType;
	import ae.net.asockets : onNextTick;
	import ae.sys.timing : setInterval;
	import core.time : msecs;
	import cydo.foundation.testing : HangGuard;
	import std.typecons : nullable;
	import cydo.workflow.workspace.worktree_allocator : PreparationCancellation, PreparationCause,
		PreparationOutcome, PreparationRequest;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto project = buildPath(scratch.path, "project");
	mkdirRecurse(project);
	initTestRepo(gitEnv, project);
	checkedTestGit(["-C", project, "commit", "--allow-empty", "-qm", "initial"]);
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	// The App's allocator finds the root task through its archive manager.
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: &app.tryGetArchiveTask,
		snapshotTasks: &app.snapshotArchiveTasks,
	), new TreeTurns);

	size_t checks;
	auto attempt = app.worktreeAllocator.reserve(tid, {
		if (++checks == 1)
			return Nullable!PreparationCancellation.init;
		// A second checkout of the branch makes the rollback's branch deletion fail.
		checkedTestGit(["-C", project, "worktree", "add", "-q", "--force",
			buildPath(scratch.path, "holder"), format!"cydo/%d"(tid)]);
		return nullable(PreparationCancellation(PreparationCause.stop, "test stop"));
	});
	bool finished;
	app.worktreeAllocator.prepareAttempt(attempt,
		PreparationRequest(tid, 0, "local", project, WorktreeMode.fork), (PreparationOutcome outcome) {
			assert(outcome.kind == PreparationOutcome.Kind.cancelled);
		}).then(() { finished = true; }).ignoreResult();

	static final class RollbackFinished : Exception
	{
		this() { super("Worktree rollback finished"); }
	}
	auto guard = HangGuard("worktree rollback failure", {
		assert(false, "Worktree rollback did not finish");
	});
	scope (exit) guard.cancel();
	auto poll = setInterval({
		if (finished)
			onNextTick(socketManager, { throw new RollbackFinished; });
	}, 1.msecs);
	scope (exit) poll.cancel();
	try
		socketManager.loop();
	catch (RollbackFinished) {}

	auto task = tid in app.tasks;
	assert(checks == 2 && task.history.length == 1);
	auto diagnostic = jsonParse!TaskDiagnosticEvent(
		parseRawTaskEnvelope(task.history.lastEventContents()).event);
	assert(diagnostic.subject == "Failed to remove a prepared worktree", diagnostic.subject);
	assert(diagnostic.severity == TaskDiagnosticSeverity.warning);
}
