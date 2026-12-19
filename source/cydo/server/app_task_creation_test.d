module cydo.server.app_task_creation_test;

version (unittest):

import cydo.server.task_creation : outsideWorkspaceReason, taskCreationRefusal;

import cydo.foundation.testing.websocket : TestWebSocket;

import cydo.server.drafts : DraftTestLogger;

version (unittest) import cydo.workflow.sessions.task_runner : GitMetadataSource, makeTestTaskSessionRunner, withTestAdmissionDefaults;
import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
version (unittest) import cydo.foundation.testing : ScopedEnv, initTestRepo, repositoryTestPath, testGitEnvironment, checkedTestGit, TestDir;
import core.lifetime : move;
import core.time : MonoTime, seconds;
import std.algorithm : any, sort, uniq;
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
	buildServerStatus, buildTaskEntry, buildTaskTypesList,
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
import cydo.protocol : TaskStateMessage;
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, AgentAvailability, CompactOperation, CompactionMechanism, ErrorMessage, FocusHintMessage, HistoryOperations, ModelChoice, ProjectTaskTypesListMessage, TaskCreatedMessage, TaskHistoryEndMessage, TaskHistoryStartMessage, TaskStatus, TaskTypesListMessage, TaskUpdatedMessage, WsMessage;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	BrowserSubmissionDuplicateEvent, BrowserSubmissionRejectedEvent, BrowserSubmissionRejectionKind, ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskCapabilities, TaskDiagnosticEvent, TaskResourceKind,
	TaskDiagnosticSeverity, TaskEventEnvelope, TaskEventSeqEnvelope, historyFrame,
	TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage, TaskSettingsDefaults, TaskSettingsMessage, TranslatedEvent, UnconfirmedUserEventEnvelope, UserMessageConsumedEvent,
	extractContentText, translatedEventAs;
import cydo.agent.process : ExecFailure, SandboxInitLaunch;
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

@("Archive errors can complete after the requesting WebSocket disconnects")
unittest
{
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
			onAccepted: (WebSocketAdapter ws, string frontendBuildId) {
				app.clientHub.add(ws);
			},
			onDisconnected: (WebSocketAdapter ws, string reason, DisconnectType type) {
				assert(app.clientHub.snapshotConnections().canFind(ws));
				app.clientHub.remove(ws);
				onNextTick(socketManager, {
					assert(ws.state != ConnectionState.connected);
					assert(!app.clientHub.snapshotConnections().canFind(ws));
					app.sendAsyncArchiveError(ws, tid, "Archive failed");
					completed = true;
				});
			}));
	assert(response.status == HttpStatusCode.SwitchingProtocols && completed);
}

@("Blank prompt previews embed the master for Codex and preserve the original description")
unittest
{
	import cydo.foundation.system.framing : ParsedSystemFraming, tryParseSystemFraming;
	import cydo.protocol : CydoMeta;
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
	auto request = WsMessage(type: "request_task_prompts", tid: task.tid,
		content: JSONFragment(toJson(description)));

	foreach (agentName; ["test", "claude"])
	{
		task.agentName = agentName;
		fixture.socket.sent = null;
		app.handleWsMessage(fixture.socket, toJson(request));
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
			assert(jsonParse!CydoMeta(replayMeta).vars.get("task_description", "") == description);
		}
		else
			assert(framing.body.strip == description, framing.body);
	}
}

@("First browser message receives one correlated rejection when a required worktree cannot be created")
unittest
{
	import cydo.protocol : RequestHistory;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto project = buildPath(root, "unborn");
	mkdirRecurse(project);
	initTestRepo(gitEnv, project);

	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions,
		"user_entry_points:\n"
		~ "  isolated:\n"
		~ "    task_type: direct_test\n"
		~ "    description: Isolated\n"
		~ "    prompt_template: prompts/blank.md\n"
		~ "    worktree: require\n"
		~ "task_types:\n"
		~ "  direct_test: {}\n");

	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	app.runtimeState.testConfig.system_keyword = "SYSTEM";
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"),
		definitions, (string name) => [name]);
	app.taskTypeCatalog.reloadGlobal();
	app.taskSessionRunner = new GatedSubmissionRunner(app, fixture.session, true);
	app.worktreeAllocator = new WorktreeAllocator(WorktreeAllocatorHost(
		getTask: (int tid) => tid in app.tasks,
		persistWorktreeTid: &app.persistence.setWorktreeTid,
		findRootTid: (int tid) {
			assert(app.tasks[tid].parentTid == 0);
			return tid;
		},
		taskDirFor: &app.taskPathResolver.resolveTaskDirForTask,
		worktreePath: &app.taskPathResolver.worktreePath,
	), new TreeTurns);

	auto create = WsMessage(type: "create_task", workspace: "local", project_path: project,
		entry_point: "isolated", agent_name: "claude", correlation_id: "unborn-worktree-draft");
	app.handleWsMessage(fixture.socket, toJson(create));
	assert(fixture.socket.sent.length > 0);
	auto created = jsonParse!TaskCreatedMessage(fixture.socket.sent[0]);
	assert(created.type == "task_created" && created.correlation_id == create.correlation_id);
	app.handleWsMessage(fixture.socket, toJson(RequestHistory(tid: created.tid)));
	drainNextTicks();
	fixture.socket.sent = null;

	assert(!app.taskAlive(created.tid));
	enum nonce = "00000000-0000-4000-8000-00000000005f";
	auto message = testBrowserSubmission(created.tid, "First message in an unborn repository", nonce);
	app.handleWsMessage(fixture.socket, toJson(message));
	drainNextTicks();

	auto rejection = assertBrowserRejection(fixture.socket, nonce, created.tid,
		BrowserSubmissionRejectionKind.delivery_failed);
	assert(rejection["reason"].str.canFind("Failed to create required worktree"), rejection["reason"].str);
	auto task = &app.tasks[created.tid];
	assert(task.status == TaskStatus.pending && task.worktreeTid == 0);
	assert(nonce !in task.inFlightUiNonceLineage && fixture.session.sendCalls == 0);
	assert(fixture.socket.state == ConnectionState.connected);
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
		getTask: (int lookupTid) {
			auto task = lookupTid in fixture.app.tasks;
			return task is null ? null : task;
		},
		workspaces: () => fixture.app.config.workspaces,
		taskDirTemplate: () {
			taskDirReads++;
			return fixture.app.taskDirTemplate;
		},
		entryPointsForProject: &fixture.app.taskTypeCatalog.getEntryPointsForProject,
	));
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
	), new TreeTurns);
	fixture.app.taskLifecycle = TaskLifecycle(
		getTask: (int lookupTid) {
			auto task = lookupTid in fixture.app.tasks;
			return task is null ? null : task;
		},
		persistStatus: &fixture.app.persistence.setLifecycleStatus,
		persistNeedsAttention: (int lookupTid, bool needsAttention) {
			fixture.app.persistence.setNeedsAttention(lookupTid, needsAttention);
		},
		publishSnapshot: (int lookupTid) {
			fixture.app.taskList.broadcastTaskUpdate(lookupTid);
		},
	);
	fixture.app.systemMessageNormalizer = new SystemMessageNormalizer(
		SystemMessageNormalizerHost(
			systemKeyword: () => fixture.app.config.system_keyword,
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
	), new TreeTurns);
	fixture.app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(canReceiveAsk: (int tid) => true, getTask: (int tid) => withTestProcessQueue(tid in fixture.app.tasks)));
	auto runner = new GatedSubmissionRunner(fixture.app, fixture.session, true,
		TaskSessionRunnerHost(
			persistResultText: &fixture.app.persistence.setResultText,
			appendTaskDiagnostic: &fixture.app.historyPipeline.appendTaskDiagnostic,
			recordChildTerminal: (int) => false,
		));
	size_t launchCount;
	bool launchSawAssignedWorktree;
	runner.onLaunch = (int launchTid) {
		launchCount++;
		auto launched = &fixture.app.tasks[launchTid];
		launchSawAssignedWorktree = launched.worktreeTid == launchTid
			&& exists(fixture.app.taskPathResolver.worktreePath(launched));
		if (launched.status == TaskStatus.pending)
		{
			launched.status = TaskStatus.active;
			fixture.app.persistence.setStatus(launchTid, cast(string) TaskStatus.active);
		}
	};
	fixture.app.taskSessionRunner = runner;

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

	WsMessage createMessage(string content, string correlationId = "")
	{
		WsMessage message;
		message.type = "create_task";
		message.workspace = "create";
		message.project_path = projectPath;
		message.agent_name = "claude";
		message.entry_point = "isolated";
		message.content = JSONFragment(toJson([ContentBlock("text", content)]));
		message.correlation_id = correlationId;
		return message;
	}

	void assertCreateValidationRejected(WsMessage message, string reason, string field = null)
	{
		auto previousTid = latestTid();
		fixture.socket.sent = null;
		fixture.app.taskCreation.createTask(fixture.socket, message);
		assert(fixture.socket.sent.length == 1);
		if (message.correlation_id.length == 0)
		{
			auto error = jsonParse!ErrorMessage(fixture.socket.sent[0]);
			assert(error.type == "error" && error.message == reason);
		}
		else
		{
			auto rejection = parseJSON(fixture.socket.sent[0]);
			assert(rejection["type"].str == "cydo/submission_rejected"
				&& rejection["correlation_id"].str == message.correlation_id
				&& rejection["kind"].str == "validation"
				&& rejection["reason"].str == reason && "tid" !in rejection);
			if (field.length)
				assert(rejection["error_field"].str == field);
		}
		assert(latestTid() == previousTid);
	}

	auto beforeInvalidNonce = latestTid();
	fixture.app.taskCreation.createTask(fixture.socket,
		createMessage("invalid nonce submission", "invalid-create-nonce"));
	assert(latestTid() == beforeInvalidNonce
		&& fixture.socket.sent.length == 1
		&& jsonParse!SubmissionRejectionProbe(fixture.socket.sent[0]).kind == "invalid_message_nonce");

	auto invalid = createMessage("invalid submission", "create-invalid-path-nonce");
	invalid.project_path = buildPath(root, "missing-project");
	assertCreateValidationRejected(invalid, "Project path must be an existing directory");
	invalid.correlation_id = "";
	assertCreateValidationRejected(invalid, "Project path must be an existing directory");

	invalid = createMessage("invalid submission", "create-validation-nonce");
	invalid.entry_point = "";
	assertCreateValidationRejected(invalid, "Top-level task creation requires an entry point");

	invalid = createMessage("invalid submission", "create-unknown-entry-point-nonce");
	invalid.entry_point = "unknown";
	assertCreateValidationRejected(invalid, "Unknown entry point: unknown");

	invalid = createMessage("invalid submission", "10000000-0000-4000-8000-000000000200");
	invalid.title = "first line\nsecond line";
	assertCreateValidationRejected(invalid, "Title must be a single line without control characters");

	invalid = createMessage("invalid submission", "10000000-0000-4000-8000-000000000201");
	invalid.agent_name = "deleted-agent";
	assertCreateValidationRejected(invalid, "Unknown configured agent: deleted-agent");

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
	invalid.content = JSONFragment.init;
	assertCreateValidationRejected(invalid, outsideWorkspaceReason);

	invalid = createMessage("invalid draft", "10000000-0000-4000-8000-000000000204");
	auto outsideProject = TestDir("outside-project");
	mkdirRecurse(buildPath(outsideProject.path, ".cydo"));
	write(buildPath(outsideProject.path, ".cydo", "task-types.yaml"), "task_types: [");
	invalid.project_path = outsideProject.path;
	invalid.content = JSONFragment.init;
	assertCreateValidationRejected(invalid, outsideWorkspaceReason);

	auto systemEntryPoint = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath)
		.byName("internal");
	assert(systemEntryPoint !is null && systemEntryPoint.system);
	invalid = createMessage("invalid submission", "create-system-entry-point-nonce");
	invalid.entry_point = "internal";
	assertCreateValidationRejected(invalid, "Unknown entry point: internal");

	fixture.socket.sent = null;
	fixture.app.taskCreation.createTask(fixture.socket,
		createMessage("cancelled direct first message", "00000000-0000-4000-8000-000000000030"));
	assert(fixture.socket.sent.length > 0
		&& fixture.socket.sent[0].canFind(`"type":"task_created"`), "Text-only creation is synchronous");
	auto cancelledTid = latestTid();
	auto cancelled = &fixture.app.tasks[cancelledTid];
	drainNextTicks();
	assert(fixture.session.sendCalls == 1);
	fixture.app.historyLineage.resetHistoryWatermarkOnly(cancelledTid);
	fixture.session.gates[0].reject(new SubmissionHistoryCancelled("Message submission invalidated"));
	drainNextTicks();
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	assert(cancelled.status == TaskStatus.failed && cancelled.history.length == 1);
	auto cancelledReceipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(cancelledReceipt.type == "cydo/submission_rejected"
		&& cancelledReceipt.correlation_id == "00000000-0000-4000-8000-000000000030"
		&& cancelledReceipt.tid == cancelledTid && cancelledReceipt.kind == "history_cancelled");

	fixture.publicationOrder = null;
	fixture.submissionMessages = null;
	fixture.submissionTids = null;
	fixture.socket.sent = null;
	fixture.app.taskCreation.createTask(fixture.socket,
		createMessage("rejected direct first message", "00000000-0000-4000-8000-000000000031"));
	auto rejectedTid = latestTid();
	assert(fixture.app.clientHub.isSubscribed(fixture.socket, rejectedTid));
	auto rejected = &fixture.app.tasks[rejectedTid];
	auto rejectedCreationPublications = fixture.socket.sent.dup;
	assert(rejectedCreationPublications.length == 6
		&& jsonParse!TaskCreatedMessage(rejectedCreationPublications[0]).type == "task_created"
		&& jsonParse!FocusHintMessage(rejectedCreationPublications[1]).type == "focus_hint"
		&& jsonParse!TaskUpdatedMessage(rejectedCreationPublications[2]).type == "task_updated"
		&& jsonParse!TaskHistoryStartMessage(rejectedCreationPublications[3]).tid == rejectedTid
		&& jsonParse!TaskStateMessage(rejectedCreationPublications[4]).tid == rejectedTid
		&& jsonParse!TaskHistoryEndMessage(rejectedCreationPublications[5]).tid == rejectedTid);
	assert(rejected.worktreeTid == rejectedTid
		&& exists(fixture.app.taskPathResolver.worktreePath(rejected)));
	auto beforeRejectedReceipt = rowFor(rejectedTid);
	assert(rejected.description.length == 0 && rejected.title.length == 0
		&& beforeRejectedReceipt.description.length == 0
		&& beforeRejectedReceipt.title.length == 0 && beforeRejectedReceipt.draft.length == 0);
	fixture.publicationOrder = null;
	fixture.submissionMessages = null;
	fixture.submissionTids = null;
	fixture.socket.sent = null;
	drainNextTicks();
	assert(launchSawAssignedWorktree && fixture.session.sendCalls == 2);
	assert(rejected.status == TaskStatus.active && rejected.history.length == 0
		&& rejected.nativeSubmissionCount == 1
		&& rejected.pendingSubmissions.length == 0 && rejected.recentNonces.length == 0
		&& !rejected.turns.turnOpen && rejected.suggestionTraceId.length == 0
		&& fixture.titlePromptReads == 0 && fixture.socket.sent.length == 0
		&& fixture.submissionMessages.length == 0 && fixture.publicationOrder.length == 0);

	// An agent can reject its outstanding delivery before exit resets history.
	fixture.session.reject(1, "initial direct submission rejected");
	fixture.app.historyLineage.resetHistoryWatermarkOnly(rejectedTid);
	drainNextTicks();
	auto afterRejectedReceipt = rowFor(rejectedTid);
	assert(rejected.status == TaskStatus.failed && rejected.history.length == 1
		&& rejected.nativeSubmissionCount == 0
		&& rejected.description.length == 0 && rejected.title.length == 0
		&& afterRejectedReceipt.description.length == 0
		&& afterRejectedReceipt.title.length == 0
		&& rejected.worktreeTid == rejectedTid
		&& exists(fixture.app.taskPathResolver.worktreePath(rejected)));
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	auto rejectedReceipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(rejectedReceipt.type == "cydo/submission_rejected"
		&& rejectedReceipt.correlation_id == "00000000-0000-4000-8000-000000000031"
		&& rejectedReceipt.tid == rejectedTid && rejectedReceipt.kind == "delivery_failed"
		&& rejectedReceipt.reason == "initial direct submission rejected");

	// A failed, promoted task remains a valid draft target. This is what lets
	// browser recovery persist its retained editor text before a retry/reload.
	fixture.app.draftSync.setDraft(fixture.socket, WsMessage(type: "set_draft",
		tid: rejectedTid, base_rev: Nullable!long(rejected.draftRev),
		content: JSONFragment(toJson("rejected direct first message"))));
	assert(rejected.draft == "rejected direct first message"
		&& rowFor(rejectedTid).draft == "rejected direct first message");

	fixture.publicationOrder = null;
	fixture.submissionMessages = null;
	fixture.submissionTids = null;
	fixture.socket.sent = null;
	fixture.app.clientHub.subscribe(fixture.socket, rejectedTid, Nullable!HistoryOperations.init, rejected.history.deliveryGeneration);
	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(rejectedTid,
		"rejected direct first message", "00000000-0000-4000-8000-00000000000d"));
	drainNextTicks();
	assert(fixture.session.sendCalls == 3 && rejected.status == TaskStatus.failed);
	fixture.session.accept(2, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(rejected.status == TaskStatus.active
		&& rejected.description == "rejected direct first message"
		&& rejected.title == truncateTitle("rejected direct first message", 80)
		&& rejected.draft.length == 0 && rowFor(rejectedTid).draft.length == 0
		&& rejected.history.length == 2 && rejected.turns.busy
		&& ("00000000-0000-4000-8000-00000000000d" in rejected.recentNonces) !is null);

	fixture.publicationOrder = null;
	fixture.submissionMessages = null;
	fixture.submissionTids = null;
	fixture.socket.sent = null;
	fixture.titlePromptReads = 0;
	fixture.titlePromptTids = null;
	fixture.app.taskCreation.createTask(fixture.socket,
		createMessage("accepted direct first message", "00000000-0000-4000-8000-000000000032"));
	auto acceptedTid = latestTid();
	assert(fixture.app.clientHub.isSubscribed(fixture.socket, acceptedTid));
	auto accepted = &fixture.app.tasks[acceptedTid];
	auto acceptedCreationPublications = fixture.socket.sent.dup;
	auto created = jsonParse!TaskCreatedMessage(acceptedCreationPublications[0]);
	auto updated = jsonParse!TaskUpdatedMessage(acceptedCreationPublications[2]);
	assert(acceptedCreationPublications.length == 6
		&& created.type == "task_created"
		&& jsonParse!FocusHintMessage(acceptedCreationPublications[1]).type == "focus_hint"
		&& updated.type == "task_updated"
		&& jsonParse!TaskHistoryStartMessage(acceptedCreationPublications[3]).tid == acceptedTid
		&& jsonParse!TaskStateMessage(acceptedCreationPublications[4]).tid == acceptedTid
		&& jsonParse!TaskHistoryEndMessage(acceptedCreationPublications[5]).tid == acceptedTid);
	assert(created.capabilities.draft && created.capabilities.send
		&& created.capabilities == updated.task.capabilities);
	assert(accepted.worktreeTid == acceptedTid
		&& exists(fixture.app.taskPathResolver.worktreePath(accepted)));
	auto beforeAcceptedReceipt = rowFor(acceptedTid);
	assert(accepted.description.length == 0 && accepted.title.length == 0
		&& beforeAcceptedReceipt.description.length == 0
		&& beforeAcceptedReceipt.title.length == 0 && beforeAcceptedReceipt.draft.length == 0);
	fixture.publicationOrder = null;
	fixture.submissionMessages = null;
	fixture.submissionTids = null;
	fixture.socket.sent = null;
	drainNextTicks();
	assert(fixture.session.sendCalls == 4 && accepted.status == TaskStatus.active);
	assert(fixture.session.nativeSubmissionUuids[3] == "00000000-0000-4000-8000-000000000032");
	assert(accepted.history.length == 0 && accepted.nativeSubmissionCount == 1
		&& accepted.recentNonces.length == 0
		&& accepted.pendingSubmissions.length == 0 && !accepted.turns.turnOpen
		&& accepted.suggestionTraceId.length == 0 && fixture.titlePromptReads == 0
		&& fixture.socket.sent.length == 0 && fixture.submissionMessages.length == 0
		&& fixture.publicationOrder.length == 0);
	enum atomicNonce = "00000000-0000-4000-8000-000000000032";
	assert(accepted.inFlightUiNonceLineage[atomicNonce] == accepted.history.lineage);
	auto peer = new TestWebSocket;
	scope (exit) peer.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(fixture.app, peer);
	auto replay = testBrowserSubmission(acceptedTid, "duplicate first send", atomicNonce);
	fixture.app.handleUserMessage(peer, replay);
	fixture.app.handleUserMessage(fixture.socket, replay);
	drainNextTicks();
	assert(peer.sent.length == 0 && fixture.socket.sent.length == 0);
	assert(fixture.session.sendCalls == 4 && atomicNonce !in accepted.cancelledNonces);
	fixture.session.accept(3, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(atomicNonce !in accepted.inFlightUiNonceLineage && atomicNonce in accepted.recentNonces);
	auto afterAcceptedReceipt = rowFor(acceptedTid);
	assert(accepted.description == "accepted direct first message"
		&& accepted.title == truncateTitle("accepted direct first message", 80)
		&& afterAcceptedReceipt.description == accepted.description
		&& afterAcceptedReceipt.title == accepted.title);
	assert(accepted.history.length == 1 && accepted.nativeSubmissionCount == 1
		&& accepted.pendingSubmissions.length == 1);
	assert(fixture.titlePromptReads == 1 && fixture.titlePromptTids == [acceptedTid]);
	assert(fixture.submissionTids == [acceptedTid]);
	assert(fixture.publicationOrder == ["title_update", "unconfirmed", "task_update"]);
	assert(!jsonParse!UnconfirmedUserEventEnvelope(fixture.submissionMessages[0]).agent_acked);

	fixture.publicationOrder = null;
	fixture.submissionMessages = null;
	fixture.submissionTids = null;
	fixture.socket.sent = null;
	fixture.titlePromptReads = 0;
	fixture.titlePromptTids = null;
	auto orderedStart = fixture.session.sendCalls;
	fixture.app.taskCreation.createTask(fixture.socket,
		createMessage("ordered atomic first", "00000000-0000-4000-8000-00000000003a"));
	auto orderedTid = latestTid();
	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(orderedTid, "ordered normal second", "00000000-0000-4000-8000-00000000000e"));
	drainNextTicks();
	assert(fixture.session.sendCalls == orderedStart + 2);
	assert(extractContentText(fixture.session.contents[orderedStart]).canFind("ordered atomic first"));
	assert(extractContentText(fixture.session.contents[orderedStart + 1]).canFind("ordered normal second"));
	fixture.session.accept(orderedStart, AgentSubmissionReceipt.appServerAccepted);
	fixture.session.accept(orderedStart + 1, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(fixture.app.tasks[orderedTid].description == "ordered atomic first");
	assert(submissionRejectionCount(fixture.socket.sent) == 0);

	auto browserTid = fixture.app.createTask("create", projectPath, "claude", "isolated");
	fixture.app.tasks[browserTid].taskType = "direct_test";
	fixture.app.persistence.setTaskType(browserTid, "direct_test");
	fixture.app.tasks[browserTid].draft = "browser worktree retry draft";
	++fixture.app.tasks[browserTid].draftRev;
	fixture.app.persistence.writeDraft(browserTid, "browser worktree retry draft");
	fixture.app.clientHub.subscribe(fixture.socket, browserTid, Nullable!HistoryOperations.init, fixture.app.tasks[browserTid].history.deliveryGeneration);
	auto browserMessage = testBrowserSubmission(browserTid,
		"browser worktree retry message", "00000000-0000-4000-8000-00000000000f");
	fixture.app.handleUserMessage(fixture.socket, browserMessage);
	drainNextTicks();
	auto browser = &fixture.app.tasks[browserTid];
	auto browserWorktreePath = fixture.app.taskPathResolver.worktreePath(browser);
	auto beforeBrowserReceipt = rowFor(browserTid);
	assert(fixture.session.sendCalls == 7 && browser.status == TaskStatus.active
		&& browser.worktreeTid == browserTid && exists(browserWorktreePath));
	assert(browser.description.length == 0 && browser.title.length == 0
		&& browser.draft == "browser worktree retry draft"
		&& browser.history.length == 0 && !browser.turns.turnOpen
		&& beforeBrowserReceipt.description.length == 0
		&& beforeBrowserReceipt.title.length == 0
		&& beforeBrowserReceipt.draft == "browser worktree retry draft");

	fixture.session.reject(6, "browser worktree submission rejected");
	drainNextTicks();
	auto afterBrowserRejection = rowFor(browserTid);
	assert(browser.status == TaskStatus.active && browser.worktreeTid == browserTid
		&& fixture.app.taskPathResolver.worktreePath(browser) == browserWorktreePath
		&& exists(browserWorktreePath));
	assert(browser.description.length == 0 && browser.title.length == 0
		&& browser.draft == "browser worktree retry draft"
		&& afterBrowserRejection.description.length == 0
		&& afterBrowserRejection.title.length == 0
		&& afterBrowserRejection.draft == "browser worktree retry draft"
		&& ("00000000-0000-4000-8000-00000000000f" in browser.recentNonces) is null
		&& ("00000000-0000-4000-8000-00000000000f" in browser.inFlightUiNonceLineage) is null);
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(receipt.type == "cydo/submission_rejected"
		&& receipt.correlation_id == "00000000-0000-4000-8000-00000000000f"
		&& receipt.tid == browserTid
		&& receipt.kind == "delivery_failed");

	fixture.app.handleUserMessage(fixture.socket, browserMessage);
	drainNextTicks();
	assert(fixture.session.sendCalls == 8
		&& fixture.session.correlations[6] == fixture.session.correlations[7]
		&& toJson(fixture.session.contents[6]) == toJson(fixture.session.contents[7])
		&& browser.worktreeTid == browserTid
		&& fixture.app.taskPathResolver.worktreePath(browser) == browserWorktreePath);

	// A client can disconnect after create_task dispatch but before the async
	// failure surfaces. The captured ws in handleCreateTaskMsg's continuation is
	// then stale; the rejection must not be delivered to it and must not crash
	// (a bare ws.send would assert on a disconnected socket). Uses a throwaway
	// socket rather than fixture.socket, since disconnecting the shared one
	// would break every scenario after it in this test.
	auto disconnectingSocket = new TestWebSocket();
	scope (exit)
		disconnectingSocket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(fixture.app, disconnectingSocket);
	fixture.app.taskCreation.createTask(disconnectingSocket,
		createMessage("disconnected direct first message", "00000000-0000-4000-8000-000000000033"));
	auto disconnectingTid = latestTid();
	auto disconnecting = &fixture.app.tasks[disconnectingTid];
	drainNextTicks();
	assert(fixture.session.sendCalls == 9);
	assert(disconnectingSocket.state == ConnectionState.connected);
	disconnectingSocket.disconnect();
	disconnectingSocket.sent = null;
	fixture.session.reject(8, "disconnected direct first message rejected");
	drainNextTicks();
	assert(disconnectingSocket.sent.length == 0,
		"A disconnected client must not receive a submission rejection");
	assert(disconnecting.status == TaskStatus.failed && disconnecting.history.length == 1);

	{
		import std.exception : collectException;

		fixture.socket.sent = null;
		auto submissionIndex = fixture.session.sendCalls;
		fixture.app.taskCreation.createTask(fixture.socket,
			createMessage("direct first message with publication failure", "00000000-0000-4000-8000-0000000000f1"));
		auto tid = latestTid();
		drainNextTicks();
		assert(fixture.session.sendCalls == submissionIndex + 1);
		auto error = new Exception("injected first-message publication failure");
		fixture.submissionPublicationFailure = error;
		scope (exit) fixture.submissionPublicationFailure = null;
		fixture.session.accept(submissionIndex, AgentSubmissionReceipt.appServerAccepted);
		assert(collectException(drainNextTicks()) is error);
		assert(fixture.app.tasks[tid].status == TaskStatus.active);
		assert(submissionRejectionCount(fixture.socket.sent) == 0);
	}

	// Keep the production runner's launch failure bookkeeping and diagnostic.
	enum launchFailure = "test session launch failed";
	static class FailingLaunchRunner : TaskSessionRunner
	{
		int launchAttempts;

		this(TaskSessionRunnerHost host)
		{
			super(withTestAdmissionDefaults(host));
		}

		override TaskSessionLaunch prepareTaskSessionLaunch(int tid, TaskAgent taskAgent,
			TaskTypeDef* typeDef, GitMetadataSource gitMetadata)
		{
			++launchAttempts;
			throw new Exception(launchFailure);
		}
	}

	auto failingRunner = new FailingLaunchRunner(TaskSessionRunnerHost(
		currentConfig: () => &fixture.app.runtimeState.testConfig(),
		getTask: (int tid) => tid in fixture.app.tasks,
		worktreePath: &fixture.app.taskPathResolver.worktreePath,
		taskAgent: &fixture.app.taskAgent,
		shuttingDown: () => false,
		hasLiveBatchOwner: (int tid) => false,
		pump: (int tid) => false,
		publishTaskSnapshot: (int tid) {},
		taskTypeCatalog: fixture.app.taskTypeCatalog,
		persistResultText: (int tid, string result) {
			fixture.app.persistence.setResultText(tid, result);
		},
		transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to,
			TaskNotificationChange notification) {
			fixture.app.taskLifecycle.transitionTask(tid, from, to, notification);
		},
		appendTaskDiagnostic: &fixture.app.historyPipeline.appendTaskDiagnostic,
		recordChildTerminal: (int tid) => false,
		resetHistoryWatermarkOnly: &fixture.app.historyLineage.resetHistoryWatermarkOnly,

	));
	fixture.app.taskSessionRunner = failingRunner;

	auto sendsBeforeLaunchFailures = fixture.session.sendCalls;
	void assertLaunchRejected(int tid, string correlationId, bool historyCancelled = false)
	{
		drainNextTicks();
		auto task = &fixture.app.tasks[tid];
		assert(task.status == TaskStatus.pending && task.error == launchFailure);
		assert(rowFor(tid).resultText == launchFailure);
		assert(task.history.length == 1);
		auto storedEvent = jsonParse!TestPublicationProbe(task.history.lastEventContents()).event;
		assert(jsonParse!TestDiagnosticProbe(storedEvent.json).subject == "Failed to resume session");
		assert(fixture.session.sendCalls == sendsBeforeLaunchFailures);
		assert(submissionRejectionCount(fixture.socket.sent) == 1);
		auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
		assert(receipt.type == "cydo/submission_rejected" && receipt.correlation_id == correlationId
			&& receipt.tid == tid);
		assert(receipt.kind == (historyCancelled ? "history_cancelled" : "delivery_failed"));
		assert(receipt.reason == (historyCancelled
			? "Submission was cancelled because task history changed" : launchFailure));
	}

	fixture.socket.sent = null;
	fixture.app.taskCreation.createTask(fixture.socket,
		createMessage("atomic launch failure", "00000000-0000-4000-8000-000000000034"));
	assertLaunchRejected(latestTid(), "00000000-0000-4000-8000-000000000034");

	auto normalTid = fixture.app.createTask("create", projectPath, "claude", "isolated");
	fixture.app.tasks[normalTid].taskType = "direct_test";
	fixture.app.persistence.setTaskType(normalTid, "direct_test");
	fixture.app.clientHub.subscribe(fixture.socket, normalTid, Nullable!HistoryOperations.init, fixture.app.tasks[normalTid].history.deliveryGeneration);
	fixture.socket.sent = null;
	enum normalLaunchNonce = "00000000-0000-4000-8000-000000000010";
	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(normalTid, "normal launch failure", normalLaunchNonce));
	assertLaunchRejected(normalTid, normalLaunchNonce, true);
	assert(failingRunner.launchAttempts == 2 && fixture.session.sendCalls == sendsBeforeLaunchFailures);

	assert(normalLaunchNonce !in fixture.app.tasks[normalTid].inFlightUiNonceLineage);

	fixture.app.taskSessionRunner = runner;
	fixture.app.runtimeState.testConfig.default_agent = "test";
	fixture.app.runtimeState.testConfig.workspaces[0].default_agent = "claude";
	fixture.app.tasks[fixture.tid].agentName = "test";

	void assertUserTaskDraft()
	{
		import std.conv : to;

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

		assert(fixture.socket.sent.length == 2);
		auto created = parseJSON(fixture.socket.sent[0]);
		assert(created["type"].str == "task_created" && created["tid"].integer == tid);
		auto updated = parseJSON(fixture.socket.sent[1]);
		assert(updated["type"].str == "task_updated");
		auto snapshot = updated["task"];
		assert(snapshot["tid"].integer == tid && snapshot["draft"].str == spec.draft
			&& snapshot["creator_tid"].integer == spec.creatorTid);

		fixture.app.handleDeleteTaskMsg(WsMessage(type: "delete_task", tid: tid));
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
		auto type = fixture.app.taskTypeCatalog.getTaskTypesForProject(projectPath).byName("direct_test");
		auto original = type.agent;
		scope (exit)
		{
			type.agent = original;
			type.allowed_agents = typeof(type.allowed_agents).init;
		}
		auto spec = UserTaskSpec("create", projectPath, "isolated", "Review draft",
			"Review these changes", fixture.tid);
		type.agent = "test";
		type.allowed_agents = SetInfo!(string[])(["test"], true);
		auto tid = fixture.app.taskCreation.createUserTask(spec);
		assert(fixture.app.tasks[tid].agentName == "test" && rowFor(tid).agentName == "test");
		auto beforeRejected = latestTid();
		type.agent = original;
		auto error = collectException(fixture.app.taskCreation.createUserTask(spec));
		assert(error !is null && error.msg.canFind("resolved to 'claude'"), error is null ? "" : error.msg);
		assert(latestTid() == beforeRejected);
	}
	auto gate = &fixture.app.runtimeState.testConfig.workspaces[0].sandbox.allow_privileged_task_overrides;
	enum gateKey = "sandbox.allow_privileged_task_overrides";
	foreach (field, stored; [
		"prompt_template": `{"prompt_template":"First message override"}`,
		"system_prompt_template": `{"system_prompt_template":"Role override"}`,
	])
	{
		auto type = fixture.app.taskTypeCatalog.getTaskTypesForProject(projectPath).byName("direct_test");
		auto inheritedRole = type.system_prompt_template;
		type.system_prompt_template = "prompts/gate-preview-role.md";
		write(buildPath(defs, type.system_prompt_template), "Fixture role");
		scope (exit) type.system_prompt_template = inheritedRole;
		auto replacement = jsonParse!TaskOverrides(stored);
		auto draft = createMessage("", "privileged-template-" ~ field);
		draft.content = JSONFragment.init;
		draft.overrides = replacement;
		auto beforeCreate = latestTid();
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket, toJson(draft));
		assert(latestTid() == beforeCreate && fixture.socket.sent.length == 1);
		auto createRejection = parseJSON(fixture.socket.sent[0]);
		assert(createRejection["type"].str == "cydo/submission_rejected"
			&& createRejection["correlation_id"].str == draft.correlation_id
			&& createRejection["kind"].str == "validation");
		auto reason = createRejection["reason"].str;
		assert(createRejection["error_field"].str == field && reason.canFind(taskOverrideLabel(field)) && reason.canFind(gateKey), reason);

		*gate = SetInfo!bool(true);
		fixture.app.handleWsMessage(fixture.socket, toJson(draft));
		auto tid = latestTid();
		assert(tid > beforeCreate && jsonParse!TaskOverrides(rowFor(tid).overrides) == replacement);

		*gate = SetInfo!bool(false);
		foreach (request; [
			WsMessage(type: "set_entry_point", tid: tid,
				entry_point: draft.entry_point, correlation_id: "same-entry-point"),
			WsMessage(type: "set_agent_name", tid: tid,
				agent_name: draft.agent_name, correlation_id: "same-agent"),
		])
		{
			fixture.socket.sent = null;
			fixture.app.handleWsMessage(fixture.socket, toJson(request));
			assert(fixture.socket.sent.length == 1);
			assertTaskWriteResult(fixture.socket.sent[0], request);
			assert(fixture.app.tasks[tid].overrides == replacement
				&& jsonParse!TaskOverrides(rowFor(tid).overrides) == replacement);
		}
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "request_task_prompts",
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

		auto settings = WsMessage(type: "set_task_overrides", correlation_id: "settings-gate-test", tid: tid);
		fixture.app.handleWsMessage(fixture.socket, toJson(settings));
		assert(jsonParse!TaskOverrides(rowFor(tid).overrides) == TaskOverrides.init);

		settings.overrides = replacement;
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket, toJson(settings));
		assert(fixture.socket.sent.length == 1);
		auto setError = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
		assert(setError.type == "task_write_result" && setError.tid == tid);
		assert(setError.error_field == field && setError.error.canFind(taskOverrideLabel(field)) && setError.error.canFind(gateKey), setError.error);
		assert(jsonParse!TaskOverrides(rowFor(tid).overrides) == TaskOverrides.init);

		*gate = SetInfo!bool(true);
		fixture.app.handleWsMessage(fixture.socket, toJson(settings));
		assert(jsonParse!TaskOverrides(rowFor(tid).overrides) == replacement);
		*gate = SetInfo!bool(false);
	}

	*gate = SetInfo!bool(true);
	// Validate direct creation before inserting a task, and preserve the preset through launch.
	auto invalidTemplate = createMessage("invalid template", "10000000-0000-4000-8000-000000000203");
	invalidTemplate.overrides.prompt_template = "{{ unknown_variable }}";
	auto beforeInvalid = latestTid();
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket, toJson(invalidTemplate));
	assert(latestTid() == beforeInvalid && fixture.socket.sent.length == 1);
	auto rejection = parseJSON(fixture.socket.sent[0]);
	assert(rejection["type"].str == "cydo/submission_rejected"
		&& rejection["correlation_id"].str == invalidTemplate.correlation_id
		&& rejection["kind"].str == "validation" && "tid" !in rejection);
	auto rejectionReason = rejection["reason"].str;
	assert(rejection["error_field"].str == "prompt_template" && rejectionReason.canFind("First message template") && rejectionReason.canFind("unknown_variable"),
		rejectionReason);

	auto preset = createMessage("review with a preset", "10000000-0000-4000-8000-000000000204");
	preset.title = "  Preset title  ";
	auto markerPath = buildPath(root, "template-marker.md");
	write(markerPath, "File read by the override");
	preset.overrides.prompt_template = "Send to {{ output_file }}\n{{ default }}\n"
		~ "{{ read_file(" ~ toJson(markerPath) ~ ") }}";
	auto presetSendIndex = fixture.session.sendCalls;
	auto titleReadsBeforePreset = fixture.titlePromptReads;
	fixture.app.handleWsMessage(fixture.socket, toJson(preset));
	auto presetTid = latestTid();
	assert(presetTid > beforeInvalid);
	assert(rowFor(presetTid).title == "Preset title"
		&& jsonParse!TaskOverrides(rowFor(presetTid).overrides) == preset.overrides);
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
		create.content = JSONFragment.init;
		create.draft = JSONFragment(toJson("seeded by the browser"));
		fixture.app.handleWsMessage(fixture.socket, toJson(create));
		auto tid = latestTid();
		assert(rowFor(tid).draft == "seeded by the browser" && rowFor(tid).draftRev == 1);
		assert(fixture.app.tasks[tid].draft == "seeded by the browser" && fixture.app.tasks[tid].draftRev == 1);
		void expectResult(WsMessage request, string prior = null, string error = null)
		{
			fixture.socket.sent = null;
			request.correlation_id = "write-result-test";
			fixture.app.handleWsMessage(fixture.socket, toJson(request));
			assert(fixture.socket.sent.length == (prior.length ? 2 : 1));
			if (prior.length)
				assert(parseJSON(fixture.socket.sent[0])["type"].str == prior);
			assertTaskWriteResult(fixture.socket.sent[$ - 1], request, error);
		}
		expectResult(WsMessage(type: "set_draft", tid: tid,
			content: JSONFragment(toJson("must not overwrite"))), null, "validation");
		assert(rowFor(tid).draft == "seeded by the browser" && rowFor(tid).draftRev == 1);
		assert(fixture.app.tasks[tid].draft == "seeded by the browser" && fixture.app.tasks[tid].draftRev == 1);
		expectResult(WsMessage(type: "set_draft", tid: tid, base_rev: Nullable!long(1),
			content: JSONFragment(toJson("description"))), "draft_updated");
		expectResult(WsMessage(type: "set_task_title", correlation_id: "settings-test", tid: tid, title: "Preset"), "title_update");
		expectResult(WsMessage(type: "set_agent_name", correlation_id: "settings-test", tid: tid, agent_name: "claude"));
		expectResult(WsMessage(type: "set_agent_name", tid: tid, agent_name: "test"), "task_updated");
		auto agentUpdate = jsonParse!TaskUpdatedMessage(fixture.socket.sent[0]);
		assert(agentUpdate.task.tid == tid && agentUpdate.task.agent_name == "test");
		expectResult(WsMessage(type: "set_entry_point", correlation_id: "settings-test", tid: tid, entry_point: "blank"), "task_updated");
		auto overrides = WsMessage(type: "set_task_overrides", correlation_id: "settings-test", tid: tid);
		overrides.overrides.model_class = "small";
		expectResult(overrides, "task_updated");
		expectResult(overrides);
		expectResult(WsMessage(type: "set_draft", tid: -1, base_rev: Nullable!long(0), content: JSONFragment(`""`)),
			null, "Task does not exist");
		foreach (command; ["set_task_title", "set_agent_name", "set_entry_point", "set_task_overrides"])
			expectResult(WsMessage(type: command, tid: -1), null, "Task does not exist");
		expectResult(WsMessage(type: "set_task_title", correlation_id: "settings-test", tid: tid, title: "one\ntwo"),
			null, "Title must be a single line without control characters");
		expectResult(WsMessage(type: "set_agent_name", correlation_id: "settings-test", tid: tid, agent_name: "unknown"),
			null, "Unknown agent: unknown");
		foreach (entry; ["", "unknown"])
			expectResult(WsMessage(type: "set_entry_point", correlation_id: "settings-test", tid: tid, entry_point: entry),
				null, "Unknown entry point: " ~ entry);
		const before = rowFor(tid);
		foreach (command; ["set_task_title", "set_agent_name", "set_entry_point", "set_task_overrides", "set_task_type"])
		{
			fixture.socket.sent = null;
			fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: command, tid: tid)));
			assert(fixture.socket.sent.length == 1);
			auto error = jsonParse!ErrorMessage(fixture.socket.sent[0]);
			assert(error.type == "error" && error.tid == tid
				&& error.message == command ~ " requires correlation_id");
			assert(rowFor(tid) == before);
		}
		fixture.app.tasks[tid].entryPoint = "";
		expectResult(WsMessage(type: "set_entry_point", tid: tid, entry_point: ""),
			null, "Unknown entry point: ");
		// An orphaned task still validates the requested agent name.
		fixture.app.tasks[tid].agentName = "";
		expectResult(WsMessage(type: "set_agent_name", tid: tid, agent_name: ""),
			null, "Unknown agent: ");
		fixture.app.tasks[tid].status = TaskStatus.importable;
		expectResult(WsMessage(type: "set_draft", tid: tid, base_rev: Nullable!long(2), content: JSONFragment(`""`)),
			null, "Import this session before using task commands");
		foreach (command; ["set_task_title", "set_agent_name", "set_entry_point", "set_task_overrides", "set_task_type"])
			expectResult(WsMessage(type: command, tid: tid), null, "Import this session before using task commands");
	}

	// A pending task's preview and first submission share framing and the actual task path.
	auto draft = createMessage("", "override-draft-nonce");
	draft.content = JSONFragment.init;
	fixture.app.handleWsMessage(fixture.socket, toJson(draft));
	auto draftTid = latestTid();
	auto taskTypes = fixture.app.taskTypeCatalog.getTaskTypesForProject(projectPath);
	taskTypes.byName("direct_test").memory = true;

	auto setOverrides = WsMessage(type: "set_task_overrides", correlation_id: "settings-test", tid: draftTid);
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
		fixture.app.handleWsMessage(fixture.socket, toJson(setOverrides));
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
	fixture.app.handleWsMessage(fixture.socket, toJson(setOverrides));
	assert(fixture.socket.sent.length == 1);
	auto roleError = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
	assert(roleError.type == "task_write_result" && roleError.tid == draftTid);
	assert(roleError.error_field == "system_prompt_template" && roleError.error.canFind("System prompt template")
		&& roleError.error.canFind("hidden_role_function"));
	assert(jsonParse!TaskOverrides(rowFor(draftTid).overrides) == TaskOverrides.init);
	setOverrides.overrides.system_prompt_template.nullify();
	setOverrides.overrides.model_class = "small";
	fixture.app.handleWsMessage(fixture.socket, toJson(setOverrides));
	assert(jsonParse!TaskOverrides(rowFor(draftTid).overrides) == setOverrides.overrides);
	setOverrides.overrides.model_class.nullify();
	setOverrides.overrides.prompt_template = preset.overrides.prompt_template;
	setOverrides.overrides.system_prompt_template = "Preview role {{ output_file }}";
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket, toJson(setOverrides));
	assert(fixture.socket.sent.length == 2);
	auto publishedOverrides = jsonParse!TaskUpdatedMessage(fixture.socket.sent[0]);
	assert(publishedOverrides.type == "task_updated" && publishedOverrides.task.tid == draftTid
		&& publishedOverrides.task.overrides == setOverrides.overrides);
	assertTaskWriteResult(fixture.socket.sent[1], setOverrides);
	assert(jsonParse!TaskOverrides(rowFor(draftTid).overrides) == setOverrides.overrides);

	auto memoryPath = buildPath(projectPath, ".cydo", "memory", "MEMORY.md");
	assert(!exists(memoryPath));
	enum previewContent = "description for preview";
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "request_task_prompts",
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
			td.overrides.prompt_template = "{% if %}";
		else
			td.overrides.system_prompt_template = "{% if %}";
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "request_task_prompts",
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
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "request_task_prompts",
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
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "request_task_prompts",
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
			*gate = previousGate;
		}
		td.overrides.prompt_template.nullify();
		if (expected == TaskPromptOutcome.diagnostic)
			td.overrides.system_prompt_template = "{% if %}";
		else
			*gate = SetInfo!bool(false);

		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "request_task_prompts",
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

	fixture.app.clientHub.subscribe(fixture.socket, draftTid, Nullable!HistoryOperations.init, fixture.app.tasks[draftTid].history.deliveryGeneration);
	auto previewSendIndex = fixture.session.sendCalls;
	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(draftTid, previewContent, "10000000-0000-4000-8000-000000000207"));
	drainNextTicks();
	assert(fixture.session.sendCalls == previewSendIndex + 1);
	assert(extractContentText(fixture.session.contents[previewSendIndex]) == preview.first_message.text);
	assert(exists(memoryPath));
	fixture.session.accept(previewSendIndex, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();

	*gate = SetInfo!bool.init;
	// Settings requested by task ID match the entry-point snapshot on the same scope.
	import cydo.runtime.config : ModelSpec, ModelSpecFields;
	auto config = &fixture.app.runtimeState.testConfig();
	auto settingsType = taskTypes.byName("direct_test");
	auto entryPoints = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath);
	auto dirs = fixture.app.taskTypeCatalog.promptSearchPath(projectPath);
	TaskSettingsDefaults defaultsFor(string agentName)
	{
		auto modelClass = resolveModelClass(settingsType.model_class, "create", agentName);
		return fixture.app.taskSettings.resolveTaskSettingsDefaults(*settingsType, entryPoints.byName("isolated").prompt_template,
			taskTypes.isInteractive(entryPoints, settingsType.name), "create", agentName,
			fixture.app.runtimeState.testAgentsByName.get(agentName, fixture.app.runtimeState.tryCreateConfiguredAppAgent(agentName)), modelClass, dirs);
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
	write(buildPath(defs, settingsType.system_prompt_template), "Fixture role {{ output_file }}");

	auto defaults = defaultsFor("claude");
	assert(defaults == TaskSettingsDefaults(model_class: "large", model: "fixture-model",
		effort: "high", supports_effort: true, read_only: true, allow_native_subagents: true,
		native_subagents_permitted: true,
		unsandboxed_command_execution: "ask", allow_privileged_overrides: true,
		prompt_template: "Review request: {{task_description}}\n",
		system_prompt_template: Nullable!string("Fixture role {{ output_file }}")));
	settingsType.allowed_agents = SetInfo!(string[])(["copilot"], true);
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
	fixture.socket.sent = null;
	fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "request_task_settings",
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
	fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "request_task_types",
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
		assert(agent.supports_steering == (driver != "copilot" && driver != "agy"));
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
	auto constrained = defaultsFor("copilot");
	assert(!constrained.native_subagents_permitted && !constrained.supports_effort);
	settingsType.creatable_tasks = null;

	settingsType.read_only = false;
	settingsType.allow_native_subagents = false;
	settingsType.system_prompt_template = "";

	// Keep replacements for unchanged defaults and drop the first-message replacement when its default changes.
	draft.correlation_id = "entry-point-draft-nonce";
	fixture.app.handleWsMessage(fixture.socket, toJson(draft));
	auto switchTid = latestTid();
	auto switchOverrides = WsMessage(type: "set_task_overrides", correlation_id: "settings-test", tid: switchTid);
	switchOverrides.overrides.model_class = "small";
	switchOverrides.overrides.prompt_template = "Old first message {{ task_description }}";
	switchOverrides.overrides.system_prompt_template = "Old role";
	fixture.app.handleWsMessage(fixture.socket, toJson(switchOverrides));
	assert(jsonParse!TaskOverrides(rowFor(switchTid).overrides) == switchOverrides.overrides);
	foreach (entry; ["isolated_alias", "blank"])
	{
		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "set_entry_point", correlation_id: "settings-test",
			tid: switchTid, entry_point: entry)));
		if (entry == "blank")
			switchOverrides.overrides.prompt_template.nullify();
		auto switchRow = rowFor(switchTid);
		assert(switchRow.entryPoint == entry && jsonParse!TaskOverrides(switchRow.overrides) == switchOverrides.overrides);
		assert(fixture.socket.sent.length == 2);
		auto published = jsonParse!TaskUpdatedMessage(fixture.socket.sent[0]);
		assert(published.task.tid == switchTid && published.task.entry_point == entry);
		assert(published.task.overrides == switchOverrides.overrides);
	}

	{
		draft.correlation_id = "amendment-destination-nonce";
		fixture.app.handleWsMessage(fixture.socket, toJson(draft));
		auto amendmentTid = latestTid();
		auto amendment = WsMessage(type: "set_task_overrides", correlation_id: "settings-test", tid: amendmentTid);
		amendment.overrides.prompt_template =
			`{% macro show() %}{{ later }}{% endmacro %}{% set later = "later binding" %}{{ show() }} {{ default }}`;
		settingsType.system_prompt_template = "prompts/settings-role.md";
		scope (exit) settingsType.system_prompt_template = "";
		amendment.overrides.system_prompt_template = "Amended role: {{ default }}";
		fixture.app.handleWsMessage(fixture.socket, toJson(amendment));
		assert(jsonParse!TaskOverrides(rowFor(amendmentTid).overrides) == amendment.overrides);
		auto previewRequest = WsMessage(type: "request_task_prompts", tid: amendmentTid,
			content: JSONFragment(toJson("description after type switch")));
		TaskPromptsMessage readPreview()
		{
			fixture.socket.sent = null;
			fixture.app.handleWsMessage(fixture.socket, toJson(previewRequest));
			assert(fixture.socket.sent.length == 1);
			return jsonParse!TaskPromptsMessage(fixture.socket.sent[0]);
		}
		auto beforeSwitch = readPreview();
		assert(beforeSwitch.first_message.outcome == TaskPromptOutcome.rendered);
		assert(beforeSwitch.first_message.text.canFind("later binding Review request:"));
		assert(beforeSwitch.system_prompt.text.canFind("Amended role: Fixture role"));

		fixture.socket.sent = null;
		fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "set_entry_point", correlation_id: "settings-test",
			tid: amendmentTid, entry_point: "blank")));
		amendment.overrides.system_prompt_template.nullify();
		assert(rowFor(amendmentTid).entryPoint == "blank");
		assert(jsonParse!TaskOverrides(rowFor(amendmentTid).overrides) == amendment.overrides);
		assert(fixture.socket.sent.length == 2);
		assert(jsonParse!TaskUpdatedMessage(fixture.socket.sent[0]).task.overrides == amendment.overrides);
		auto afterSwitch = readPreview();
		assert(afterSwitch.first_message.outcome == TaskPromptOutcome.rendered);
		assert(afterSwitch.system_prompt.outcome == TaskPromptOutcome.rendered && afterSwitch.system_prompt_template.isNull);
		assert(afterSwitch.first_message.text.canFind("later binding Blank prompt"));
		fixture.app.clientHub.subscribe(fixture.socket, amendmentTid, Nullable!HistoryOperations.init, fixture.app.tasks[amendmentTid].history.deliveryGeneration);
		auto sendIndex = fixture.session.sendCalls;
		fixture.app.handleUserMessage(fixture.socket,
			testBrowserSubmission(amendmentTid, "description after type switch", "10000000-0000-4000-8000-000000000208"));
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
		foreach (request; [WsMessage(type: "request_task_settings", tid: orphan.tid), switchOverrides])
		{
			fixture.socket.sent = null;
			fixture.app.handleWsMessage(fixture.socket, toJson(request));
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
		fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "request_task_prompts",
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
		fixture.app.handleWsMessage(fixture.socket, toJson(draft));
		auto tid = latestTid();
		assert(rowFor(tid).entryPoint == "isolated" && rowFor(tid).taskType == "direct_test");
		auto amendment = WsMessage(type: "set_task_overrides", correlation_id: "settings-test", tid: tid);
		amendment.overrides.prompt_template = "Amendment: {{ default }}";
		fixture.app.handleWsMessage(fixture.socket, toJson(amendment));
		assert(jsonParse!TaskOverrides(rowFor(tid).overrides) == amendment.overrides);

		enum description = "description after entry-point removal";
		auto request = WsMessage(type: "request_task_prompts", tid: tid,
			content: JSONFragment(toJson(description)));
		TaskPromptsMessage readPreview()
		{
			fixture.socket.sent = null;
			fixture.app.handleWsMessage(fixture.socket, toJson(request));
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
		fixture.app.handleWsMessage(fixture.socket, toJson(amendment));
		auto after = readPreview();
		assert(after.first_message.outcome == TaskPromptOutcome.rendered);
		assert(after.first_message.text.canFind(description));
		assert(!after.first_message.text.canFind("Amendment:") && !after.first_message.text.canFind("Review request:"));
		auto task = tid in fixture.app.tasks;
		auto type = fixture.app.taskTypeCatalog.getTaskTypesForProject(projectPath).byName(task.taskType);
		auto previousAllowedAgents = type.allowed_agents;
		scope (exit) type.allowed_agents = previousAllowedAgents;
		type.allowed_agents = SetInfo!(string[])(["test"], true);
		assert(!resolveTaskAgentPolicy(fixture.app.config, type, task.workspace).allowed.canFind(task.agentName));

		fixture.app.clientHub.subscribe(fixture.socket, tid, Nullable!HistoryOperations.init, fixture.app.tasks[tid].history.deliveryGeneration);
		auto sendIndex = fixture.session.sendCalls;
		fixture.app.handleUserMessage(fixture.socket,
			testBrowserSubmission(tid, description, "10000000-0000-4000-8000-000000000209"));
		drainNextTicks();
		assert(fixture.session.sendCalls == sendIndex + 1);
		assert(extractContentText(fixture.session.contents[sendIndex]) == after.first_message.text);
		fixture.session.accept(sendIndex, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
	}

	// Reuse the valid entry point to exercise submission validation before creation.
	auto beforeAttachmentTid = latestTid();
	auto beforeAttachmentTaskCount = fixture.app.tasks.length;
	auto beforeAttachmentSends = fixture.session.sendCalls;

	auto inlineImageCreate = createMessage("first photo", "00000000-0000-4000-8000-000000000059");
	inlineImageCreate.content = JSONFragment(toJson([ContentBlock("text", "first photo"),
		ContentBlock(type: "image", data: "iVBORw0KGgo=", media_type: "image/png")]));
	fixture.socket.sent = null;
	fixture.app.taskCreation.createTask(fixture.socket, inlineImageCreate);
	drainNextTicks();
	auto inlineImageRejection = assertBrowserRejection(fixture.socket, inlineImageCreate.correlation_id, -1,
		BrowserSubmissionRejectionKind.attachment_rejected);
	assert(inlineImageRejection["attachment"].integer == 0);
	assert(inlineImageRejection["reason"].str == "inline images are not supported");
	assert(latestTid() == beforeAttachmentTid && fixture.app.tasks.length == beforeAttachmentTaskCount
		&& fixture.session.sendCalls == beforeAttachmentSends);

	auto draftImageCreate = createMessage("draft photo", "00000000-0000-4000-8000-00000000005b");
	draftImageCreate.content = JSONFragment(toJson([ContentBlock("text", "draft photo"),
		ContentBlock(type: "draft_image", id: "00000000-0000-4000-8000-000000000201")]));
	fixture.socket.sent = null;
	fixture.app.taskCreation.createTask(fixture.socket, draftImageCreate);
	drainNextTicks();
	auto draftImageRejection = assertBrowserRejection(fixture.socket, draftImageCreate.correlation_id, -1,
		BrowserSubmissionRejectionKind.attachment_rejected);
	assert(draftImageRejection["attachment"].integer == 0);
	assert(draftImageRejection["reason"].str == "draft images can only be sent in a message");
	assert(latestTid() == beforeAttachmentTid && fixture.app.tasks.length == beforeAttachmentTaskCount
		&& fixture.session.sendCalls == beforeAttachmentSends);

	{
		auto ep = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
		auto tid = fixture.app.taskCreation.createEntryPointTask("create", projectPath, "claude", ep);
		auto task = &fixture.app.tasks[tid];
		auto path = worktreePathForTaskDir(fixture.app.taskPathResolver.taskDir(task));
		auto overrideRequest = WsMessage(type: "set_task_overrides", correlation_id: "settings-test", tid: tid,
			overrides: TaskOverrides(prompt_template: Nullable!string("Override {{ task_description }}")));
		*gate = SetInfo!bool(true);
		fixture.app.handleWsMessage(fixture.socket, toJson(overrideRequest));
		assert(task.overrides == overrideRequest.overrides);
		*gate = SetInfo!bool(false);

		auto sends = fixture.session.sendCalls;
		fixture.socket.sent = null;
		fixture.app.clientHub.subscribe(fixture.socket, tid, Nullable!HistoryOperations.init, fixture.app.tasks[tid].history.deliveryGeneration);
		fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(
			type: "seal_draft", tid: tid, base_rev: Nullable!long(task.draftRev),
			item_id: "10000000-0000-4000-8000-00000000020a", text: "first request")));
		drainNextTicks();
		assert(task.worktreeTid == 0 && !exists(path) && fixture.session.sendCalls == sends,
			"A refused stored first-prompt override must not create a worktree");
		assert(task.status == TaskStatus.pending && rowFor(tid).status == TaskStatus.pending);
		assert(task.draft == "first request" && rowFor(tid).draft == task.draft);
		assert(fixture.socket.sent.any!(frame => frame.canFind(gateKey)
			&& frame.canFind(`"op":"return"`)));
		assert(rowFor(tid).overrides == toJson(overrideRequest.overrides));

		overrideRequest.overrides = TaskOverrides.init;
		fixture.app.handleWsMessage(fixture.socket, toJson(overrideRequest));
		assert(task.overrides == TaskOverrides.init);
		fixture.app.handleWsMessage(fixture.socket, toJson(WsMessage(
			type: "seal_draft", tid: tid, base_rev: Nullable!long(task.draftRev),
			item_id: "10000000-0000-4000-8000-00000000020b", text: "first request")));
		drainNextTicks();
		assert(task.worktreeTid == tid && rowFor(tid).worktreeTid == tid && exists(path));
		assert(fixture.session.sendCalls == sends + 1);
		fixture.session.accept(sends, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		*gate = SetInfo!bool(true);
	}

	{
		auto ep = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
		auto tid = fixture.app.taskCreation.createEntryPointTask("create", projectPath, "claude", ep);
		auto task = &fixture.app.tasks[tid];
		auto overrideRequest = WsMessage(type: "set_task_overrides", correlation_id: "settings-test", tid: tid,
			overrides: TaskOverrides(prompt_template: Nullable!string("Image prompt")));
		*gate = SetInfo!bool(true);
		fixture.app.handleWsMessage(fixture.socket, toJson(overrideRequest));
		assert(task.overrides == overrideRequest.overrides);

		auto sends = fixture.session.sendCalls;
		fixture.session.acceptsImages = true;
		auto imageOnly = testBrowserSubmission(tid, "", "10000000-0000-4000-8000-00000000020c");
		auto image = fixture.uploadTestDraftPng(tid, imageOnly.correlation_id);
		imageOnly.content = JSONFragment(toJson([ContentBlock(type: "draft_image", id: image.id)]));
		fixture.app.clientHub.subscribe(fixture.socket, tid, Nullable!HistoryOperations.init, fixture.app.tasks[tid].history.deliveryGeneration);
		fixture.app.handleUserMessage(fixture.socket, imageOnly);
		drainNextTicks();
		assert(fixture.session.sendCalls == sends + 1);
		assert(!task.firstSubmissionAccepted && !rowFor(tid).firstSubmissionAccepted);
		fixture.session.accept(sends, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(task.firstSubmissionAccepted && rowFor(tid).firstSubmissionAccepted);
		assert(task.description.length == 0 && rowFor(tid).description.length == 0);

		*gate = SetInfo!bool(false);
		fixture.socket.sent = null;
		fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "text follow-up", "10000000-0000-4000-8000-00000000020d"));
		drainNextTicks();
		assert(fixture.session.sendCalls == sends + 2);
		assert(fixture.session.contents[sends + 1] == [ContentBlock("text", "text follow-up")]);
		fixture.session.accept(sends + 1, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(submissionRejectionCount(fixture.socket.sent) == 0);
		assert(rowFor(tid).description == "text follow-up" && rowFor(tid).overrides == toJson(overrideRequest.overrides));
		*gate = SetInfo!bool(true);
	}

	{
		auto sends = fixture.session.sendCalls;
		auto ep = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
		auto tid = fixture.app.taskCreation.createEntryPointTask("create", projectPath, "claude", ep);
		fixture.app.clientHub.subscribe(fixture.socket, tid, Nullable!HistoryOperations.init, fixture.app.tasks[tid].history.deliveryGeneration);
		auto imageSend = testBrowserSubmission(tid, "", "10000000-0000-4000-8000-00000000020e");
		auto image = fixture.uploadTestDraftPng(tid, imageSend.correlation_id);
		imageSend.content = JSONFragment(toJson([ContentBlock(type: "draft_image", id: image.id)]));
		fixture.app.handleWsMessage(fixture.socket, toJson(imageSend));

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
		fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, firstText, "10000000-0000-4000-8000-00000000020f"));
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
		scope (exit) app.taskSessionRunner = runner;
		auto previousWorkflow = app.workflowTools;
		scope (exit) app.workflowTools = previousWorkflow;
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			canReceiveAsk: (int tid) => true,
			getTask: (int tid) => tid in app.tasks,
			shuttingDown: () => false,
		));
		auto previousSuggestions = app.config.suggestions;
		scope (exit) app.runtimeState.testConfig.suggestions = previousSuggestions;
		app.runtimeState.testConfig.suggestions = false;
		auto tid = app.createTask("create", projectPath, "claude");
		auto task = &app.tasks[tid];
		task.agentSessionId = "resumable-session";
		task.firstSubmissionAccepted = true;
		task.status = TaskStatus.completed;
		app.persistence.recordFirstSubmission(tid, task.description);
		app.persistence.setAgentSessionId(tid, task.agentSessionId);
		app.persistence.setStatus(tid, "completed");

		auto request = toJson(WsMessage(type: "resume", tid: tid));
		app.handleWsMessage(fixture.socket, request);
		app.handleWsMessage(fixture.socket, request);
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
		auto stoppedTid = app.createTask("create", projectPath, "claude");
		auto stopped = &app.tasks[stoppedTid];
		stopped.agentSessionId = "session-before-shutdown";
		stopped.firstSubmissionAccepted = true;
		stopped.status = TaskStatus.completed;
		app.persistence.recordFirstSubmission(stoppedTid, stopped.description);
		app.persistence.setAgentSessionId(stoppedTid, stopped.agentSessionId);
		app.persistence.setStatus(stoppedTid, "completed");

		auto shutdownResume = WsMessage(type: "resume", tid: stoppedTid, correlation_id: "resume-shutdown");
		app.handleWsMessage(fixture.socket, toJson(shutdownResume));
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
			publishTaskSnapshot: (int tid) {},
			taskTypeCatalog: app.taskTypeCatalog,
			persistResultText: &app.persistence.setResultText,
			transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange notification) {
				app.taskLifecycle.transitionTask(tid, from, to, notification);
			},
			appendTaskDiagnostic: &app.historyPipeline.appendTaskDiagnostic,

			recordChildTerminal: (int tid) => false,
		));
		app.taskSessionRunner = blockedLaunchRunner;
		scope (exit) app.taskSessionRunner = runner;

		enum LaunchPath { draftSend, createWithContent, resume }
		foreach (field, stored; [
			"system_prompt_template": `{"system_prompt_template":"Saved Claude role"}`,
			"isolate_environment": `{"isolate_environment":false}`,
		])
		foreach (launchPath; [LaunchPath.draftSend, LaunchPath.createWithContent, LaunchPath.resume])
		{
			*gate = SetInfo!bool(true);
			auto overrides = jsonParse!TaskOverrides(stored);
			auto socket = new TestWebSocket((string payload) {
				if (launchPath == LaunchPath.createWithContent && payload.canFind(`"type":"task_created"`))
					*gate = SetInfo!bool(false);
			});
			scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
			registerTestWebSocket(app, socket);
			int tid;
			WsMessage resume;
			if (launchPath == LaunchPath.createWithContent)
			{
				auto request = createMessage("first request", "10000000-0000-4000-8000-000000000206");
				request.overrides = overrides;
				app.handleWsMessage(socket, toJson(request));
				tid = latestTid();
				assert(!gate.value, "The gate must turn off after create-time validation");
			}
			else
			{
				auto ep = app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
				tid = app.taskCreation.createEntryPointTask("create", projectPath, "claude", ep);
				auto task = &app.tasks[tid];
				app.handleWsMessage(socket, toJson(WsMessage(
					type: "set_task_overrides", correlation_id: "settings-test", tid: tid, overrides: overrides)));
				assert(task.overrides == overrides);
				if (launchPath == LaunchPath.resume)
				{
					// The override was already stored when the task first launched.
					task.agentSessionId = "resumable-session";
					task.firstSubmissionAccepted = true;
					task.status = TaskStatus.completed;
					app.persistence.setStatus(tid, cast(string) task.status);
				}
				*gate = SetInfo!bool(false);
				if (launchPath == LaunchPath.resume)
				{
					resume = WsMessage(type: "resume", tid: tid, correlation_id: "resume-preflight");
					app.handleWsMessage(socket, toJson(resume));
				}
				else
				{
					app.clientHub.subscribe(socket, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);
					app.handleWsMessage(socket, toJson(testBrowserSubmission(tid, "first request", "10000000-0000-4000-8000-000000000210")));
				}
			}

			drainNextTicks();
			auto task = &app.tasks[tid];
			auto expectedStatus = launchPath == LaunchPath.resume ? TaskStatus.completed : TaskStatus.pending;
			assert(task.status == expectedStatus && rowFor(tid).status == expectedStatus);
			assert(task.worktreeTid == 0 && rowFor(tid).worktreeTid == 0
				&& blockedLaunchRunner.launchAttempts == 0);
			assert(!task.processQueue.alivePending && !task.processQueue.deadPending && rowFor(tid).overrides == toJson(overrides));
			if (launchPath == LaunchPath.resume)
			{
				auto result = jsonParse!TaskWriteResultMessage(socket.sent[$ - 1]);
				assert(result.error.canFind(taskOverrideLabel(field)) && result.error.canFind(gateKey));
				assertTaskWriteResult(socket.sent[$ - 1], resume, result.error);
				assert(task.history.lastEventContents().canFind(taskOverrideLabel(field)) && task.history.lastEventContents().canFind(gateKey));
			}
			else
			{
				assert(submissionRejectionCount(socket.sent) == 1);
				assert(socket.sent[$ - 1].canFind(taskOverrideLabel(field)) && socket.sent[$ - 1].canFind(gateKey));
			}
		}
		*gate = SetInfo!bool(true);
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
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars, string bodyVar) => "",
			systemKeyword: () => "SYSTEM",
			broadcastTaskCreated: (TaskCreatedMessage message) {},
			broadcastTaskUpdate: &app.taskList.broadcastTaskUpdate,
			broadcastFocusHint: (int fromTid, int toTid) {},
			wakeSession: &app.wakeWorkflowTask,
			sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
				const(ContentBlock)[] echo, string meta, string nonce, void delegate(TaskData*) commit) =>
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
			scope (exit) app.runtimeState.testConfig.workspaces = configured;
			app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "create", root: home)];
			auto previousTid = latestTid();
			auto reason = taskCreationRefusal(app.config, "create", projectPath);
			assert(reason.length > 0);
			auto refused = workflow.handleCreateTask(parentTid.to!string, enricher, 0,
				"Child title", "direct_test", assignment);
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
			"Child title", "direct_test", assignment);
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

		app.clientHub.subscribe(fixture.socket, childTid, Nullable!HistoryOperations.init, app.tasks[childTid].history.deliveryGeneration);
		enum recovery = "Continue from the browser";
		app.handleWsMessage(fixture.socket, toJson(testBrowserSubmission(childTid, recovery, "10000000-0000-4000-8000-000000000211")));
		drainNextTicks();
		assert(fixture.session.sendCalls == sends + 2);
		assert(fixture.session.contents[sends + 1] == [ContentBlock("text", recovery)]);
		fixture.session.accept(sends + 1, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(app.tasks[childTid].description == assignment && rowFor(childTid).description == assignment);
		assert(rowFor(childTid).firstSubmissionAccepted);

		{
			auto batchChild = workflow.handleCreateTask(parentTid.to!string, enricher, 0,
				"Batch child", "direct_test", "Run the batch assignment");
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
		auto synchronous = collectException(fixture.app.taskCreation.createTask(fixture.socket,
			createMessage("cannot insert text task", "00000000-0000-4000-8000-00000000005c")));
		assert(synchronous !is null && synchronous.msg.canFind(insertFailure));
		assert(fixture.socket.sent.length == 0 && latestTid() == previousTid
			&& fixture.app.tasks.length == taskCount && fixture.session.sendCalls == sends);
	}

	// An unborn repository cannot supply the HEAD required by git worktree add.
	auto unbornProject = buildPath(root, "unborn");
	mkdirRecurse(unbornProject);
	initTestRepo(gitEnv, unbornProject);

	auto caller = &fixture.app.tasks[fixture.tid];
	caller.workspace = "create";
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
	assert(failedRow.resultText.canFind("Failed to create required worktree"));
	assert(toolResults.length == 1 && toolResults[0].isError
		&& toolResults[0].text == format!"Task %d was created but could not start: %s"(
			failedTid, failedRow.resultText));
	auto failedTask = &fixture.app.tasks[failedTid];
	assert(failedTask.history.length == 1);
	auto diagnostic = failedTask.history.lastEventContents();
	assert(diagnostic.canFind(`"subject":"Failed to submit initial message"`)
		&& diagnostic.canFind("Failed to create required worktree"));
	assert(fixture.session.sendCalls == sendsBeforePreparationFailure
		&& !fixture.app.taskAlive(failedTid));
}

unittest // Request creates a steward singleton and renders its name and domain via prompts/steward.md.
{
	import std.algorithm : canFind;
	import std.file : mkdirRecurse, write;
	import std.path : buildPath, dirName;
	import cydo.domain.task_types.definition : packagedTaskTypesPath;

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
}
