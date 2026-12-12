module cydo.server.app_task_settings_test;

version (unittest):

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
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, AgentAvailability, CompactOperation, CompactionMechanism, ErrorMessage, HistoryOperations, TaskStatus, TaskUpdatedMessage, WsMessage;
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

	unittest
	{
		import std.array : replicate;
		import std.conv : to;

		string trimmed;
		assert(App.validateUserTitle("  ", true, trimmed) is null && trimmed.length == 0);
		assert(App.validateUserTitle("  ", false, trimmed) == "Title cannot be empty after a task has started");
		foreach (c; 0 .. 0xA0)
			if (c <= 0x1F || c >= 0x7F)
			{
				auto control = (cast(dchar) c).to!string;
				assert(App.validateUserTitle(control ~ "title", true, trimmed)
					== "Title must be a single line without control characters");
				assert(App.validateUserTitle("first" ~ control ~ "second", false, trimmed)
					== "Title must be a single line without control characters");
			}
		foreach (separator; ["\u2028", "\u2029"])
			assert(App.validateUserTitle("first" ~ separator ~ "second", false, trimmed)
				== "Title must be a single line without control characters");
		auto valid = "é".replicate(199);
		assert(App.validateUserTitle(" " ~ valid ~ " ", false, trimmed) is null && trimmed == valid);
		foreach (length; [200, 201])
			assert(App.validateUserTitle("é".replicate(length), false, trimmed) == "Title must be under 200 characters");
	}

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
		auto request = WsMessage(type: "set_task_title", tid: fixture.tid,
			title: " Provisional title ", correlation_id: "same-title");
		fixture.socket.sent = null;
		fixture.app.handleSetTaskTitleMsg(fixture.socket, request);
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
		validateStoredTemplateOverrides: &app.validateStoredTemplateOverrides,
		validateContinuationLaunch: &app.validateContinuationLaunch,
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
	app.clientHub.subscribe(observer, tid);

	auto request = WsMessage(type: "set_task_type", tid: tid,
		correlation_id: "type-change", task_type: "conversation");
	auto sendCalls = fixture.session.sendCalls;
	auto historyTail = task.history.lastEventContents().idup;
	void unchanged(WsMessage write, string error = null, string field = "task_type")
	{
		auto before = app.persistence.loadTasks()[0];
		auto type = task.taskType;
		auto agentName = task.agentName;
		auto overrides = task.overrides;
		fixture.socket.sent = null;
		app.handleWsMessage(fixture.socket, toJson(write));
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
	app.handleWsMessage(fixture.socket, toJson(invalid));
	assert(fixture.socket.sent.length == 1);
	assert(jsonParse!ErrorMessage(fixture.socket.sent[0]).message == "set_task_type requires correlation_id");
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
		fixture.socket.sent = null;
		app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "request_task_settings", tid: tid)));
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
	task.overrides.isolate_environment = false;
	app.persistence.setOverrides(tid, toJson(task.overrides));
	app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
	auto refusal = privilegedTaskOverrideError(task.overrides, task.agentName, task.workspace, false,
		usesPromptTemplate: false);
	assert(refusal.length > 0);
	unchanged(request, refusal);
	app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	task.overrides = saved;
	app.persistence.setOverrides(tid, toJson(saved));

	unchanged(WsMessage(type: "set_entry_point", tid: tid, correlation_id: "entry-change", entry_point: "agentic"),
		"The entry point is fixed once the task has started; change its type instead", null);

	auto destinationType = app.taskTypeCatalog.getTaskTypesForProject(task.projectPath)
		.byName(request.task_type);
	auto workspaceConfig = &app.runtimeState.testConfig.workspaces[0];
	destinationType.allowed_agents = SetInfo!(string[])(["test"], true);
	workspaceConfig.allowed_agents = SetInfo!(string[])(["claude"], true);
	unchanged(request,
		"task type 'conversation' cannot use agent 'claude' in workspace 'local'; allowed agents: []");

	destinationType.allowed_agents = SetInfo!(string[])(["claude", "test"], true);
	workspaceConfig.allowed_agents = SetInfo!(string[])(["test"], true);
	unchanged(request,
		"task type 'conversation' cannot use agent 'claude' in workspace 'local'; allowed agents: [test]");
	workspaceConfig.allowed_agents = SetInfo!(string[])(["claude"], true);

	fixture.socket.sent = null;
	app.handleWsMessage(fixture.socket, toJson(request));
	drainNextTicks();
	auto row = app.persistence.loadTasks()[0];
	assert(task.agentName == "claude" && row.agentName == "claude");
	assert(row.tid == tid && row.taskType == "conversation" && row.entryPoint == "blank");
	auto expectedOverrides = TaskOverrides.init;
	expectedOverrides.model_class = "small";
	assert(jsonParse!TaskOverrides(row.overrides) == expectedOverrides);
	assert(observer.sent.length == 1);
	auto update = jsonParse!TaskUpdatedMessage(observer.sent[0]);
	assert(update.type == "task_updated" && update.task.tid == tid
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
	parent.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Dead);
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
		broadcastTaskUpdate: &app.taskList.broadcastTaskUpdate,
		broadcastFocusHint: (int, int) {},
		systemKeyword: () => "SYSTEM",
		buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars, string bodyVar) => "{}",
		sendPreparedKnownSystemMessage: (int id, AgentSession target, TurnClaim claim,
			const(ContentBlock)[] blocks, string meta, string nonce, void delegate(TaskData*) commit) {
			assert(id == tid && target is fixture.session);
			return target.sendMessage(blocks, nonce).then((AgentSubmissionReceipt) {
				commit(parent);
				parent.turns.accept(claim);
				return SubmissionOutcome();
			});
		},
	));
	app.workflowTools.rebuildWaits();
	assert(app.workflowTools.pendingBatchParent(child) == tid);
	auto request = WsMessage(type: "set_task_type", tid: tid,
		correlation_id: "change-with-child", task_type: "blank");
	fixture.socket.sent = null;
	app.handleWsMessage(fixture.socket, toJson(request));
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
		workspaces: () => app.config.workspaces,
		taskDirTemplate: () => parsePromptTemplateText("{{ workspace_root }}/cydo-prompt-override/{{ tid }}"),
	));
	app.systemMessageNormalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);

	import std.exception : assertThrown;
	ContentBlock[] rendered;
	string metadata;
	auto blocks = [ContentBlock("text", "first request")];
	task.overrides.prompt_template = "{{ default }}";
	assertThrown!ConfigFileException(app.renderSessionStartMessage(task, blocks,
		"first request", null, rendered, metadata));
	task.overrides.prompt_template.nullify();
	app.renderSessionStartMessage(task, blocks, "first request", null, rendered, metadata);
	assert(rendered is blocks && metadata is null);
	task.overrides.prompt_template = "{{ default }}";
	app.handleWsMessage(fixture.socket,
		toJson(testBrowserSubmission(fixture.tid, "first request", "10000000-0000-4000-8000-000000000212")));
	drainNextTicks();
	assert(fixture.session.sendCalls == 0 && task.description.length == 0);
	assert("10000000-0000-4000-8000-000000000212" !in task.inFlightUiNonceLineage);
	auto receipt = fixture.socket.sent[$ - 1];
	assert(receipt.canFind(`"type":"cydo/submission_rejected"`)
		&& receipt.canFind("10000000-0000-4000-8000-000000000212")
		&& receipt.canFind("nothing further down the prompt search path"));

	task.overrides.prompt_template = "Override instruction for {{ task_description }}";

	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(fixture.tid, "first request", "10000000-0000-4000-8000-000000000213"));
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
	auto finding = app.checkWorktreeBranchGate(tid);
	assert(finding.gate == YieldGate.worktreeBranch && !finding.found);
}

unittest // The sandbox gate rejects each loosening field and accepts tightening.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	auto inherited = TaskTypeDef(name: "worker", read_only: true,
		unsandboxed_command_execution: "ask");

	foreach (field, changes; [
		"read_only": `{"read_only":false}`,
		"unsandboxed_command_execution": `{"unsandboxed_command_execution":"yes"}`,
		"isolate_filesystem": `{"isolate_filesystem":false}`,
		"isolate_processes": `{"isolate_processes":true}`,
		"isolate_environment": `{"isolate_environment":false}`,
	])
	{
		auto replacement = jsonParse!TaskOverrides(changes);
		config.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
		auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
			false, AgentDriver.claude, null);
		assert(error.canFind(taskOverrideLabel(field)) && error.canFind("sandbox.allow_privileged_task_overrides"), error);

		config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
			false, AgentDriver.claude, null) is null, field);
	}

	config.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
	inherited.read_only = false;
	auto tightening = jsonParse!TaskOverrides(`{"read_only":true,"unsandboxed_command_execution":"no"}`);
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, tightening,
		false, AgentDriver.claude, null) is null);
}

unittest // Opting into loosening cannot make a shared worktree writable.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	td.worktreeTid = 2;
	auto inherited = TaskTypeDef(name: "worker", read_only: true);
	auto replacement = jsonParse!TaskOverrides(`{"read_only":false}`);
	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null);
	assert(error.canFind("Read-only") && error.canFind("sandbox.allow_privileged_task_overrides"), error);

	config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	string errorField;
	error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null, &errorField);
	assert(errorField == "read_only" && error == "A shared worktree cannot be made writable. "
		~ "Reset the override or use a task with its own worktree.", error);
	replacement.model_class = "large";
	string compoundErrorField;
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null, &compoundErrorField) == error);
	assert(compoundErrorField == "read_only");

	td.worktreeTid = td.tid;
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null) is null);
}

unittest // A first message freezes its template. A stopped task can change its role template.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	td.description = "Already submitted";
	td.firstSubmissionAccepted = true;
	td.status = TaskStatus.completed;
	auto inherited = TaskTypeDef(name: "worker");
	td.overrides.prompt_template = "First message";
	td.overrides.system_prompt_template = "Role";

	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, TaskOverrides.init,
		false, AgentDriver.claude, null);
	assert(error == "The first message template cannot change after the first message", error);

	auto replacement = td.overrides;
	replacement.system_prompt_template.nullify();
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null) is null);


	config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	replacement.system_prompt_template = "Updated role";
	bool validated;
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, (string field) {
			assert(field == "system_prompt_template");
			validated = true;
		}) is null && validated);
}

unittest // A launched, stopped task can change or reset isolation settings.
{
	import configy.attributes : SetInfo;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	td.agentSessionId = "previous-session";
	td.status = TaskStatus.completed;
	auto inherited = TaskTypeDef(name: "worker");

	static foreach (field; ["isolate_filesystem", "isolate_processes", "isolate_environment"])
	{{
		td.overrides = TaskOverrides.init;
		__traits(getMember, td.overrides, field) = true;
		auto replacement = td.overrides;
		__traits(getMember, replacement, field) = false;

		config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
			false, AgentDriver.claude, null) is null);

		config.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
		assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, TaskOverrides.init,
			false, AgentDriver.claude, null) is null);
	}}
}

unittest // A disabled gate permits clearing a stored sandbox-loosening override.
{
	import configy.attributes : SetInfo;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	td.agentName = "claude";
	td.overrides.read_only = false;
	auto inherited = TaskTypeDef(name: "worker", read_only: true);
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, TaskOverrides.init,
		false, AgentDriver.claude, null) is null);
}

unittest // A template validation error names both the field and the unknown variable.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	auto td = TaskData(1, "", "");
	auto inherited = TaskTypeDef(name: "worker");
	auto replacement = jsonParse!TaskOverrides(
		`{"prompt_template":"{{ read_only }}"}`);
	string errorField;
	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, (string field) {
			assert(field == "prompt_template");
			throw new Exception("Unknown variable read_only");
		}, &errorField);
	assert(errorField == "prompt_template" && error == "Unknown variable read_only", error);
}

unittest // Native subagents conflict with a type that can create CyDo tasks.
{
	import configy.attributes : SetInfo;
	import cydo.domain.task_types.definition : CreatableTaskDef;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	auto inherited = TaskTypeDef(name: "worker");
	inherited.creatable_tasks = [
		CreatableTaskDef("execute", "implement", WorktreeMode.inherit, "", "",
			"Implement the requested change."),
	];
	auto replacement = jsonParse!TaskOverrides(`{"allow_native_subagents":true}`);
	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null);
	assert(error.canFind("Native subagents"), error);

	replacement.allow_native_subagents = false;
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null) is null);
}

unittest // Copilot rejects an effort override that a driver with effort support accepts.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = [
		"claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude)),
		"copilot": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.copilot)),
	];
	auto td = TaskData(1, "", "");
	auto inherited = TaskTypeDef(name: "worker");
	auto replacement = jsonParse!TaskOverrides(`{"effort":"high"}`);
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null) is null);

	td.agentName = "copilot";
	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.copilot, null);
	assert(error.canFind("effort"), error);
}

unittest // The sandbox verdict override accepts literal verdicts only.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	auto inherited = TaskTypeDef(name: "worker");
	auto replacement = jsonParse!TaskOverrides(
		`{"unsandboxed_command_execution":"{{ default }}"}`);
	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null);
	assert(error.canFind("unsandboxed commands"), error);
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
	task.launch.nativeHistoryProfile.root = buildPath(fixture.root, "profile");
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
		task.launch.sandboxPrefix = ["/bin/sh", "-c",
			`export PATH="$2"; cli="$1"; shift 3; exec "$cli" "$@"`, "cydo", cli, path];
	}

	SandboxReadResult lookup()
	{
		Nullable!SandboxReadResult result;
		app.lookupGitCommitSubjects(tid, GitCommitSubjectsRequest([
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
	fixture.app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(canReceiveAsk: (int tid) => true, getTask: (int tid) => withTestProcessQueue(tid in fixture.app.tasks)));
	fixture.app.taskLifecycle = TaskLifecycle(
		getTask: (int tid) => tid in fixture.app.tasks,
		persistStatus: &fixture.app.persistence.setLifecycleStatus,
		publishSnapshot: (int tid) {},
	);
	auto launch = new Promise!ProcessState;
	task.processQueue = new TaskProcessQueue(
		(ProcessState goal) => goal == ProcessState.Alive ? launch : resolve(goal),
		ProcessState.Dead);
	fixture.app.requestYieldGateRetry(fixture.tid, YieldGateFinding(YieldGate.outputs, "missing"));
	drainNextTicksAndDueTimers();
	assert(task.processQueue.alivePending);

	task.processQueue.requestDead().ignoreResult();
	launch.fulfill(ProcessState.Alive);
	drainNextTicksAndDueTimers();

	assert(task.status == TaskStatus.active && task.error.length == 0);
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
		fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, null);
		fixture.app.taskLifecycle = TaskLifecycle(
			getTask: (int tid) => tid in fixture.app.tasks,
			persistStatus: &fixture.app.persistence.setLifecycleStatus,
			persistNeedsAttention: &fixture.app.persistence.setNeedsAttention,
			publishSnapshot: (int tid) {},
		);
		task.processQueue = new TaskProcessQueue(
			(ProcessState goal) => resolve(goal), ProcessState.Dead);
		if (manualRecovery)
			fixture.app.handleResumeMsg(fixture.socket, WsMessage(tid: fixture.tid));
		else
			fixture.app.handleUserMessage(fixture.socket,
				testBrowserSubmission(fixture.tid, "superseded message", "00000000-0000-4000-8000-000000000113"));
		auto status = task.status;
		task.processQueue.requestDead().ignoreResult();
		drainNextTicks();
		assert(task.status == status && task.history.length == 0 && fixture.session.sendCalls == 0);
		assert(task.inFlightUiNonceLineage.length == 0);
		assert(submissionRejectionCount(fixture.socket.sent) == (manualRecovery ? 0 : 1));
	}
}

@("An unavailable Pi executable is disabled in the picker")
unittest
{
	import cydo.foundation.testing : ScopedEnv;
	import cydo.server.config_resolution : resolveConfig;
	import std.algorithm : find;

	auto scratch = TestDir("pi-picker");
	auto app = new App(scratch.path);
	resolveConfig(app.runtimeState.testConfig);
	foreach (overridePath; [null, buildPath(scratch.path, "missing-pi")])
	{
		auto missing = ScopedEnv(["CYDO_PI_BIN": overridePath, "PATH": scratch.path]);
		auto pi = app.snapshotAgentEntries().find!(agent => agent.name == "pi");
		assert(pi.length > 0);
		assert(pi[0].driver == "pi" && pi[0].availability == AgentAvailability.not_installed);
		assert(app.config.default_agent == "claude");
	}
}

@("Copilot prompts save the live task's native ID through the history watch")
unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;
	import std.algorithm : find;
	import std.file : mkdirRecurse, write;
	import std.range : empty, front;
	import std.path : dirName;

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
		enum nativeId = "live-copilot-session";
		auto path = agent.historyPath(nativeId, profile);
		mkdirRecurse(dirName(path));
		write(path, "");
		string[] persistedIds;
		TaskSessionRunnerHost host = TaskSessionRunnerHost(
			getTask: (int id) => id in app.tasks,
			setAgentSessionId: (int id, string sessionId) {
				assert(id == tid);
				app.persistence.setAgentSessionId(id, sessionId);
				persistedIds ~= sessionId;
			});
		configureControllableSessionHost(host, agent);
		host.startJsonlWatch = &app.jsonlTracker.startJsonlWatch;
		auto runner = makeTestTaskSessionRunner(host);
		app.taskSessionRunner = runner;
		app.bindJsonlTrackerToTasks();
		scope (exit) app.jsonlTracker.stopAllWatches();
		task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive);
		runner.installControllableSession(tid, fixture.session, agent, profile, "");
		fixture.session.emitNativeSessionStarted(nativeId);

		runner.confirmNativeSessionFromHistory(tid, "unrelated-session");
		File(path, "a").write(`{"type":"session.info","id":"info"}` ~ "\n");
		app.jsonlTracker.processNewJsonlContent(tid, path);
		assert(task.agentSessionId.length == 0 && persistedIds.length == 0);

		auto content = scenario == "plain" ? "hello" : "[SYSTEM: Task prompt]\nhello";
		File(path, "a").write(`{"type":"user.message","id":"first","data":{"content":`
			~ toJson(content) ~ "}}\n");
		app.jsonlTracker.processNewJsonlContent(tid, path);
		assert(task.agentSessionId == nativeId && persistedIds == [nativeId]);
		auto rows = app.persistence.loadTasks().find!(row => row.tid == tid);
		assert(!rows.empty && rows.front.agentSessionId == nativeId);

		File(path, "a").write(`{"type":"user.message","id":"second","data":{"content":"again"}}` ~ "\n");
		app.jsonlTracker.processNewJsonlContent(tid, path);
		runner.confirmNativeSessionFromHistory(tid, nativeId);
		runner.confirmNativeSessionFromHistory(tid, "unrelated-session");
		assert(task.agentSessionId == nativeId && persistedIds == [nativeId]);
	}
}

@("Agent snapshots report rendered driver reasons and pools report their first unavailable member")
unittest
{
	import cydo.foundation.testing : ScopedEnv;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;
	import cydo.server.config_resolution : resolveConfig;
	import cydo.workflow.sessions.task_runner : AvailabilityTestAgent;
	import std.algorithm : find;
	import std.range : front;

	enum reason = "This agent is disabled by configuration";
	auto scratch = TestDir("agent-availability");
	auto app = new App(scratch.path);
	resolveConfig(app.runtimeState.testConfig);
	app.runtimeState.testConfig.agents["blocked"] = app.runtimeState.testConfig.agents["claude"];
	app.runtimeState.testConfig.agents["blocked"].sandbox.env = [
		"CYDO_TEST_AGENT_UNAVAILABLE_REASON": "{{ env.CYDO_TEST_AVAILABILITY_MESSAGE }}",
	];
	app.runtimeState.testAgentsByName["blocked"] = new AvailabilityTestAgent;
	app.runtimeState.testConfig.agents.pools["rotation"] = AgentPoolConfig(null,
		PoolSpec(["blocked", "claude"], PoolStrategy.round_robin));
	auto env = ScopedEnv([
		"CYDO_TEST_AVAILABILITY_MESSAGE": reason,
		"CYDO_CLAUDE_BIN": buildPath(scratch.path, "missing-claude"),
	]);

	auto entries = app.snapshotAgentEntries();
	auto blocked = entries.find!(entry => entry.name == "blocked").front;
	assert(blocked.availability == AgentAvailability.unavailable);
	assert(blocked.unavailable_reason == reason);
	auto missing = entries.find!(entry => entry.name == "claude").front;
	assert(missing.availability == AgentAvailability.not_installed);
	auto pool = entries.find!(entry => entry.name == "rotation").front;
	assert(pool.availability == AgentAvailability.unavailable);
	assert(pool.unavailable_reason == "blocked: " ~ reason);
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
			persistResultText: &app.persistence.setResultText,
			transitionTaskFrom: &app.transitionTask,
			resetHistoryWatermarkOnly: (int) => false,
			unsubscribeTaskHistorySubscribers: (int) {},
			appendTaskDiagnostic: (int id, string subject, string body) {},
			setAgentSessionId: (int id, string nativeId) {
				assert(id == tid);
				persistedIds ~= nativeId;
			});
		configureControllableSessionHost(host, agent);
		host.broadcastTask = (int id, TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "session/init")
				++initialized;
		};
		auto runner = makeTestTaskSessionRunner(host);
		app.taskSessionRunner = runner;

		FakePi launch(string journal, string model = null)
		{
			auto peer = new FakePi(SessionConfig(model: model), journal, task.agentSessionId.length > 0);
			task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive);
			runner.installControllableSession(tid, peer.session, agent, profile, task.agentSessionId);
			return peer;
		}

		auto prospective = buildPath(scratch.path, "first.jsonl");
		auto first = launch(prospective, rejectModel ? "missing" : null);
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
			assert(initialized == 1);
		}
		assert(first.closed && !exists(prospective) && initialized == (rejectModel ? 0 : 1));
		first.exit(0);
		assert(runner.sessionForTask(tid) is null && task.agentSessionId.length == 0 && persistedIds.length == 0);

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
		second.verifyHistory();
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
				if (type == "agent/unrecognized")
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
				app.tasks[tid].processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive);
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
			entryPointsForProject: (string path) => cast(UserEntryPointDef[]) null,
			persistTaskType: (int taskId, string type) {},
			emitTaskReload: (int taskId, TaskReloadReason reason) {},
			promptSearchPath: (string path) => cast(string[]) null,
			taskDir: (int tid, string workspace, string projectPath) => "",
			taskSystemPromptForMessage: (const TaskData* task, TaskTypeDef* type, Nullable!string source) => "",
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
				string[string] vars, string bodyVar) => "",
			broadcastTaskUpdate: (int taskId) {},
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
				const(ContentBlock)[] broadcastContent, string meta, string nonce, void delegate(TaskData*) commit) {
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
			pi.reply("get_entries", `{"entries":[` ~ row ~ `],"leafId":"60a84e66"}`);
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

@("Live model override validation enforces the idle supporting task boundary")
unittest
{
	import std.algorithm : canFind;

	string field;
	assert(validateLiveOverrideChange(["model_class", "effort"], true, false,
		"Claude", &field).length == 0);
	assert(validateLiveOverrideChange(["model_class", "read_only"], true, false,
		"Claude", &field).canFind("End the task to change"));
	assert(field == "read_only");
	field = null;
	assert(validateLiveOverrideChange(["model_class"], false, false,
		"Copilot", &field).canFind("Copilot can't switch models"));
	assert(field == "model_class");
	field = null;
	assert(validateLiveOverrideChange(["effort"], true, true,
		"Claude", &field).canFind("Model can be switched between turns"));
	assert(field == "effort");
}

@("App sends reach the driver during a switch and overrides persist only on acceptance")
unittest
{
	import std.algorithm : canFind;

	foreach (outcome; ["fulfilled", "rejected", "unsupported"])
	{
		auto supported = outcome != "unsupported";
		auto success = outcome == "fulfilled";
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(projectScratch.path);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.agentName = supported ? "claude" : "copilot";
		if (!supported)
			app.runtimeState.testConfig.agents["copilot"] = AgentConfig(
				driver: SetInfo!AgentDriver(AgentDriver.copilot, true));

		auto session = new GatedModelChangeSession;
		auto runner = new GatedSubmissionRunner(app, session, false,
			TaskSessionRunnerHost(taskAgent: &app.taskAgent,
				taskTypeCatalog: app.taskTypeCatalog));
		runner.binding.agent = app.taskAgent(tid).agent;
		app.taskSessionRunner = runner;
		auto request = WsMessage(type: "set_task_overrides", tid: tid,
			correlation_id: "live-model", overrides: TaskOverrides(
				model_class: Nullable!string("claude-opus-4-8")));
		auto oldRow = app.persistence.loadTasks()[0].overrides;
		app.handleWsMessage(fixture.socket, toJson(request));
		assert(task.overrides == TaskOverrides.init);
		assert(app.persistence.loadTasks()[0].overrides == oldRow);

		if (!supported)
		{
			assert(session.requests.length == 0);
			assert(fixture.socket.sent.length == 1);
			auto result = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
			assert(result.error.canFind("Copilot can't switch models"));
			assert(result.error_field == "model_class");
			assertTaskWriteResult(fixture.socket.sent[0], request, result.error);
			continue;
		}
		assert(fixture.socket.sent.length == 0);
		assert(session.requests.length == 1 && session.requests[0].model.get == "claude-opus-4-8");

		auto concurrent = request;
		concurrent.correlation_id = "concurrent-model";
		concurrent.overrides.model_class = "claude-sonnet-4-6";
		app.handleWsMessage(fixture.socket, toJson(concurrent));
		assert(session.requests.length == 1);
		assert(fixture.socket.sent.length == 1);
		auto rejected = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
		assert(rejected.error.canFind("already in progress"));
		assertTaskWriteResult(fixture.socket.sent[0], concurrent, rejected.error);
		fixture.socket.sent = null;

		foreach (prompt; ["first", "second"])
			app.sendPreparedTaskMessage(tid, session, task.turns.claim(TurnPurpose.mainWork), [ContentBlock("text", prompt)],
				nonce: prompt).ignoreResult();
		assert(session.sendCalls == 2 && session.correlations == ["first", "second"]);

		if (success)
			session.gate.fulfill();
		else
			session.gate.reject(new Exception("model denied by CLI"));
		drainNextTicks();

		assert(tid !in app.liveModelWrites);

		if (success)
		{
			assert(task.overrides == request.overrides);
			assert(jsonParse!TaskOverrides(app.persistence.loadTasks()[0].overrides)
				== request.overrides);
			assert(fixture.socket.sent.length == 2);
			auto update = jsonParse!TaskUpdatedMessage(fixture.socket.sent[0]);
			assert(update.type == "task_updated" && update.task.tid == tid
				&& update.task.overrides == request.overrides);
			assertTaskWriteResult(fixture.socket.sent[1], request);
		}
		else
		{
			assert(task.overrides == TaskOverrides.init);
			assert(app.persistence.loadTasks()[0].overrides == oldRow);
			assert(fixture.socket.sent.length == 1);
			auto result = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
			assert(result.error_field == "model_class");
			assertTaskWriteResult(fixture.socket.sent[0], request, "model denied by CLI");
		}
		session.accept(0, AgentSubmissionReceipt.localEnqueued);
		session.accept(1, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
	}
}

@("An effort-only live write after a keep-context mode switch keeps the running model")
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
	write(definitions, "task_types:\n  source-mode:\n    model_class: model-a\n"
		~ "  destination-mode:\n    model_class: model-b\n");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string name) => [name]);
	app.taskTypeCatalog.reloadGlobal();
	auto session = new GatedModelChangeSession;
	auto runner = new GatedSubmissionRunner(app, session, false,
		TaskSessionRunnerHost(taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog));
	app.taskSessionRunner = runner;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	task.taskType = "source-mode";
	assert(runner.resolveTaskModel(task).model == "model-a");

	// Keep-context commits the new task type while keeping the running session.
	task.taskType = "destination-mode";
	app.persistence.setTaskType(tid, task.taskType);
	assert(runner.resolveTaskModel(task).model == "model-b");
	auto request = WsMessage(type: "set_task_overrides", tid: tid,
		correlation_id: "effort-after-mode-switch",
		overrides: TaskOverrides(effort: Nullable!string("low")));
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 1);
	assert(session.requests[0].model.isNull && session.requests[0].effort.get == "low");
	session.gate.fulfill();
	drainNextTicks();
	assert(task.overrides == request.overrides);
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
}

@("Live model writes reach the driver even when the new override matches a reloaded default")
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
	enum prefix = "task_types:\n  current-mode:\n    model_class: ";
	write(definitions, prefix ~ "model-a\n");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string name) => [name]);
	app.taskTypeCatalog.reloadGlobal();
	auto session = new GatedModelChangeSession;
	auto runner = new GatedSubmissionRunner(app, session, false,
		TaskSessionRunnerHost(taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog));
	app.taskSessionRunner = runner;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	task.taskType = "current-mode";
	assert(runner.resolveTaskModel(task).model == "model-a");

	write(definitions, prefix ~ "model-b\n");
	app.taskTypeCatalog.reloadGlobal();
	app.taskTypeCatalog.reloadProjects();
	assert(runner.resolveTaskModel(task).model == "model-b");
	auto request = WsMessage(type: "set_task_overrides", tid: tid,
		correlation_id: "explicit-reloaded-default",
		overrides: TaskOverrides(model_class: Nullable!string("model-b")));
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 1 && session.requests[0].model.get == "model-b");
	assert(!session.requests[0].effort.isNull && session.requests[0].effort.get == "");
	assert(task.overrides == TaskOverrides.init);
	session.gate.fulfill();
	drainNextTicks();
	assert(app.persistence.loadTasks()[0].overrides == toJson(request.overrides));

	write(definitions, prefix ~ "model-c\n");
	app.taskTypeCatalog.reloadGlobal();
	app.taskTypeCatalog.reloadProjects();
	request.correlation_id = "reset-to-current-default";
	request.overrides = TaskOverrides.init;
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 2 && session.requests[1].model.get == "model-c");
	assert(!session.requests[1].effort.isNull && session.requests[1].effort.get == "");
	session.gate.fulfill();
	drainNextTicks();
	assert(task.overrides == TaskOverrides.init);
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
}

@("Explicit effort matching the current mode default reaches the driver before a later reset")
unittest
{
	import cydo.runtime.config : ModelSpecFields;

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
	write(definitions, "task_types:\n  source-mode:\n    model_class: model-a\n"
		~ "  destination-mode:\n    model_class: alias-high\n");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string name) => [name]);
	app.taskTypeCatalog.reloadGlobal();
	app.runtimeState.registeredAgent("claude").setModelAliases(["alias-high": ModelSpec(ModelSpecFields("model-a", "high"))]);
	auto session = new GatedModelChangeSession;
	auto runner = new GatedSubmissionRunner(app, session, false,
		TaskSessionRunnerHost(taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog));
	app.taskSessionRunner = runner;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	task.taskType = "destination-mode";
	assert(runner.resolveTaskModel(task).effort == "high");

	auto request = WsMessage(type: "set_task_overrides", tid: tid,
		correlation_id: "explicit-mode-effort",
		overrides: TaskOverrides(effort: Nullable!string("high")));
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 1 && session.requests[0].model.isNull);
	assert(session.requests[0].effort.get == "high");
	session.gate.fulfill();
	drainNextTicks();
	auto accepted = task.overrides;

	task.taskType = "source-mode";
	app.persistence.setTaskType(tid, task.taskType);
	request.correlation_id = "reset-effort";
	request.overrides = TaskOverrides.init;
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 2 && session.requests[1].model.isNull);
	assert(!session.requests[1].effort.isNull && session.requests[1].effort.get == "");
	enum error = "Effort can't be cleared on a running task. End the task to clear it.";
	session.gate.reject(new Exception(error));
	drainNextTicks();
	auto reply = fixture.socket.sent[$ - 1];
	assertTaskWriteResult(reply, request, error);
	assert(jsonParse!TaskWriteResultMessage(reply).error_field == "effort");
	assert(task.overrides == accepted && app.persistence.loadTasks()[0].overrides == toJson(accepted));
}

@("Live override writes supply the model and effort selected by their changed keys")
unittest
{
	import cydo.runtime.config : ModelSpecFields;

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

	void apply(string id, TaskOverrides overrides, ModelChange expected)
	{
		auto count = session.requests.length;
		auto request = WsMessage(type: "set_task_overrides", tid: tid, correlation_id: id,
			overrides: overrides);
		app.handleWsMessage(fixture.socket, toJson(request));
		assert(session.requests.length == count + 1);
		assert(session.requests[$ - 1] == expected);
		if (!expected.model.isNull && expected.model.get is null)
			assert(session.requests[$ - 1].model.get is null);
		session.gate.fulfill();
		drainNextTicks();
		assert(app.persistence.loadTasks()[0].overrides == toJson(overrides));
		assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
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
	auto identical = WsMessage(type: "set_task_overrides", tid: tid, correlation_id: "identical-live");
	app.handleWsMessage(fixture.socket, toJson(identical));
	assert(session.requests.length == count);
	assertTaskWriteResult(fixture.socket.sent[$ - 1], identical);
}

@("Override validation rejects invalid Claude effort before live and dead writes")
unittest
{
	import cydo.runtime.config : ModelSpecFields;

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
			auto request = WsMessage(type: "set_task_overrides", tid: tid,
				correlation_id: field, overrides: overrides);
			app.handleWsMessage(fixture.socket, toJson(request));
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
	import cydo.runtime.config : ModelSpecFields;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(projectScratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	app.runtimeState.registeredAgent("claude").setModelAliases([
		"padded-effort": ModelSpec(ModelSpecFields("some-model", " low ")),
	]);
	auto session = new GatedModelChangeSession;
	app.taskSessionRunner = new GatedSubmissionRunner(app, session, false,
		TaskSessionRunnerHost(taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog));
	auto request = WsMessage(type: "set_task_overrides", tid: tid, correlation_id: "effort-spelling");
	foreach (raw; ["LOW", " low ", "\ufeffMED\u2028", " UltraCode "])
	{
		auto before = session.requests.length;
		request.overrides.effort = raw;
		app.handleWsMessage(fixture.socket, toJson(request));
		assert(session.requests.length == before + 1 && session.requests[$ - 1].effort.get == raw);
		session.gate.fulfill();
		drainNextTicks();
		assert(app.persistence.loadTasks()[0].overrides == toJson(request.overrides));
		assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	}

	request.overrides = TaskOverrides(model_class: Nullable!string("padded-effort"));
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 5 && session.requests[$ - 1].effort.get == " low ");
	session.gate.fulfill();
	drainNextTicks();
	assert(app.persistence.loadTasks()[0].overrides == toJson(request.overrides));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
}

@("Codex override validation accepts model-defined effort")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(projectScratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].agentName = "test";
	auto session = new GatedModelChangeSession;
	app.taskSessionRunner = new GatedSubmissionRunner(app, session, false,
		TaskSessionRunnerHost(taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog));
	auto request = WsMessage(type: "set_task_overrides", tid: tid, correlation_id: "custom-effort",
		overrides: TaskOverrides(effort: Nullable!string("model-defined-effort")));
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 1 && session.requests[0].model.isNull);
	assert(session.requests[0].effort.get == "model-defined-effort");
	session.gate.fulfill();
	drainNextTicks();
	assert(app.persistence.loadTasks()[0].overrides == toJson(request.overrides));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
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
	auto request = WsMessage(type: "set_task_overrides", tid: tid,
		correlation_id: "live-model", overrides: TaskOverrides(
			model_class: Nullable!string("live-model")));

	app.tasks[tid].agentName = "test";
	enum nonce = "00000000-0000-4000-8000-000000000020";
	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "message", tid: tid,
		correlation_id: nonce, content: JSONFragment(toJson([ContentBlock("text", "prompt")])))));
	assert(session.sendCalls == 0 && app.tasks[tid].browserSubmissionInFlight);
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 0 && fixture.socket.sent.length == 1);
	assertTaskWriteResult(fixture.socket.sent[0], request, betweenTurnsRejection);
	assert(jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]).error_field == "model_class");

	drainNextTicks();
	assert(session.sendCalls == 1 && app.tasks[tid].overrides == TaskOverrides.init);
	session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(!app.tasks[tid].browserSubmissionInFlight);
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 1);
	session.gate.fulfill();
	drainNextTicks();
	assert(app.tasks[tid].overrides == request.overrides);
}

@("An unchanged override write cannot bypass a pending switch")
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
	auto request = WsMessage(type: "set_task_overrides", tid: tid,
		correlation_id: "live-model", overrides: TaskOverrides(
			model_class: Nullable!string("live-model")));

	TaskOverrides original;
	original.model_class = "original-model";
	app.tasks[tid].overrides = original;
	app.persistence.setOverrides(tid, toJson(original));
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 1 && fixture.socket.sent.length == 0);
	auto unchanged = request;
	unchanged.correlation_id = "same-as-persisted";
	unchanged.overrides = original;
	app.handleWsMessage(fixture.socket, toJson(unchanged));
	assert(session.requests.length == 1 && fixture.socket.sent.length == 1);
	assertTaskWriteResult(fixture.socket.sent[0], unchanged, "A model change is already in progress");
	assert(jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]).error_field is null);
	assert(app.persistence.loadTasks()[0].overrides == toJson(original));
	fixture.socket.sent = null;

	session.gate.fulfill();
	drainNextTicks();
	assert(app.persistence.loadTasks()[0].overrides == toJson(request.overrides));
	assert(fixture.socket.sent.length == 2);
	assertTaskWriteResult(fixture.socket.sent[1], request);
}

@("A dead session releases its rejected model write before the next edit")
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
	auto request = WsMessage(type: "set_task_overrides", tid: tid,
		correlation_id: "live-model", overrides: TaskOverrides(
			model_class: Nullable!string("live-model")));

	app.handleWsMessage(fixture.socket, toJson(request));
	assert(tid in app.liveModelWrites);
	session.deliverServerExit(1);
	session.gate.reject(new Exception("Claude exited before answering"));
	drainNextTicks();
	assert(tid !in app.liveModelWrites && fixture.socket.sent.length == 1);
	assertTaskWriteResult(fixture.socket.sent[0], request, "Claude exited before answering");
	assert(app.tasks[tid].overrides == TaskOverrides.init);
	request.correlation_id = "dead-model";
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 1);
	assert(app.persistence.loadTasks()[0].overrides == toJson(request.overrides));
	request.correlation_id = "dead-effort";
	request.overrides.effort = "low";
	app.handleWsMessage(fixture.socket, toJson(request));
	assert(session.requests.length == 1);
	assert(app.persistence.loadTasks()[0].overrides == toJson(request.overrides));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
}
