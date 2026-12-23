module cydo.server.app_yield_gates_turn_completion_test;

version (unittest) import cydo.workflow.history.pipeline : taskDetailsFrameForTest;

version (unittest):

import cydo.protocol : TasksListMessage, TaskUpdatedMessage, TaskCatalogRow;

import cydo.foundation.testing.websocket : TestWebSocket;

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
import cydo.workflow.history.native_history : ConfiguredNativeHistoryContext, PreparedNativeHistoryEnv, ResolvedNativeHistoryContext, prepareHistoryIndexForTest, resolveNativeHistoryContext, unavailableHistoryBody;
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
import cydo.workflow.sessions.yield_gates : GateFinding, missingOutputsFinding, evaluateWorktreeBranchGate;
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
import cydo.protocol : TaskStateMessage;
import cydo.protocol : TaskHistoryStartMessage, AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, CompactOperation, CompactionMechanism, ErrorMessage, HistoryOperations, TaskCreatedMessage, TaskStatus, TaskUpdatedMessage, TasksListMessage, WsMessage, WsRequestType;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskActionRefusals, TaskDiagnosticEvent, TaskResourceKind,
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
import cydo.server.task_resources : ResourceDiscoveryOrigin;
import cydo.server.config_resolution : loadRuntimeConfig;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
import cydo.runtime.image.converter : HeicConverter, createHeicConverter;
import cydo.runtime.launch.sandbox_resolver : globalUsesBwrap, renderResolvedEnv, resolveIsolationFlags;
version (unittest) import cydo.workflow.tools.backend : RecordingEnricher, awaitTestMailboxEvent, makeTestWorkflowToolsBackend;
import cydo.server.draft_images : DraftImageService, draftImageSubmissionBlock;
import cydo.server.environment : consumeServerEnvironment;
import cydo.runtime.launch.sandbox : resolveExecutablePath, sharedTmpBaseDir, selectRuntimeDirBase;
import cydo.runtime.launch.types : RuntimeDirBase, AgentScopeHost, NativeHistoryProfile, NativeHistoryRule, ResolvedSandbox, TaskIsolationOverrides;
import cydo.domain.task_types.definition : copyTaskTypeDefinition, DjinjaTemplate, PromptTemplate, parsePromptTemplateText, TaskOverrideCarry, TaskOverrideDrop, TaskTemplateSource, TaskTypeDef, UserEntryPointDef, OutputType, WorktreeMode, byName, loadTaskTypes,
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
import cydo.server.task_prompts : isKnownPromptParityAgent;

@("Claude mirror catch-up diagnoses malformed rows at their physical file lines")
unittest
{
	import std.file : mkdir;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-claude-mirror-diagnostics");
	mkdir(root);
	scope(exit) rmdirRecurse(root);
	auto path = buildPath(root, "transcript.jsonl");

	enum member = "00000000-0000-4000-8000-000000000001";
	enum canonical = "00000000-0000-4000-8000-000000000002";
	enum attachment = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":88}}`;
	enum invalidUuidAttachment = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"invalid"}}`;
	write(path, "\n" ~ attachment ~ "\n" ~ invalidUuidAttachment ~ "\n");

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto td = &app.tasks[tid];
	td.agentName = "claude";
	td.reserveNativeSubmission(member, true, td.history.generation);
	td.reserveNativeSubmission(canonical, true, td.history.generation);
	auto firstBroadcast = fixture.socket.sent.length;

	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	scope(exit) app.jsonlTracker.stopJsonlWatch(tid);

	@JSONPartial static struct DiagnosticProbe { string type, subject, body; }
	auto payloads = fixture.socket.sent[firstBroadcast .. $];
	assert(payloads.length == 1);
	auto envelope = jsonParse!TaskEventSeqEnvelope(payloads[0]);
	auto diagnostic = jsonParse!DiagnosticProbe(envelope.event.json);
	assert(envelope.tid == tid && diagnostic.type == "cydo/task_diagnostic");
	assert(diagnostic.subject == "Failed to load session history");
	assert(diagnostic.body.canFind("[line 2, field attachment.source_uuid]"), diagnostic.body);
}

unittest
{
	import std.exception : collectException;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto defs = buildPath(root, "defs");
	auto project = buildPath(root, "project");
	auto overrideDefs = buildPath(project, ".cydo", "defs");
	mkdirRecurse(buildPath(defs, "prompts"));
	mkdirRecurse(buildPath(overrideDefs, "prompts"));
	auto startupPrompt = "prompts/singleton_started_by_request.md";
	write(buildPath(defs, startupPrompt), "Start singleton");
	write(buildPath(overrideDefs, startupPrompt), `{{ read_file("relative.md") }}`);
	write(buildPath(defs, "prompts", "singleton_request.md"), "{{message}}");
	write(buildPath(defs, "prompts", "blank.md"), "Blank prompt\n");
	mkdirRecurse(buildPath(defs, "system_prompts"));
	write(buildPath(defs, "system_prompts", "master.md"), "{{ role_prompt }}");
	auto configPath = buildPath(defs, "task-types.yaml");
	write(configPath,
		"task_types:\n"
		~ "  caller:\n"
		~ "    model_class: large\n"
		~ "  worker:\n"
		~ "    model_class: large\n"
		~ "singletons:\n"
		~ "  integrator:\n"
		~ "    task_type: worker\n"
		~ "    title: Integrator\n"
		~ "    description: Integrator\n"
		~ "    prompt_template: prompts/blank.md\n"
		~ "    offered_to: all\n");

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	app.runtimeState.testConfig.default_agent = "claude";
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, configPath, &isKnownPromptParityAgent);
	auto caller = fixture.tid;
	app.projectRepos.admitBeforeLoop([project]);
	app.tasks[caller] = TaskData(caller, "local", project);
	app.tasks[caller].agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	app.tasks[caller].status = TaskStatus.active;
	(cast(GatedSubmissionRunner) app.taskSessionRunner).onLaunch = (int tid) {
		app.tasks[tid].status = TaskStatus.active;
	};
	app.tasks[caller].taskType = "caller";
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

	auto templateError = collectException(app.taskPrompts.readPromptFile(startupPrompt, project, null));
	assert(templateError !is null && templateError.msg.canFind("relative.md"));
	Exception rejection;
	auto thrown = collectException(app.taskCreation.singletonForTask(caller, "integrator").then(
		(int) { assert(false, "Singleton startup should reject"); },
		(Exception e) { rejection = e; },
	).ignoreResult());
	drainNextTicks();
	auto rows = app.persistence.loadTasks();
	assert(rows.length == 1 && rows[0].tid == caller, "A broken startup prompt must not create a singleton row");
	assert(thrown is null, thrown is null ? "" : thrown.msg);
	assert(rejection !is null && rejection.msg == templateError.msg);

	McpResult[] results;
	app.workflowTools.dispatchTool("Request", caller.to!string, "singleton-request",
		JSONFragment(`{"to":"integrator","message":"land this"}`), new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(results.length == 1 && results[0].isError);
	assert(results[0].text == templateError.msg);
	rows = app.persistence.loadTasks();
	assert(rows.length == 1 && rows[0].tid == caller, "A broken startup prompt must not create a singleton row");
	{
		import configy.attributes : SetInfo;
		auto worker = copyTaskTypeDefinition(*app.taskTypeCatalog.getTaskTypesForProject(project).byName("worker"));
		worker.allowed_agents = SetInfo!(string[])(["test"], true);
		app.taskTypeCatalog.installTaskTypeForTest(project, worker);
		results = null;
		app.workflowTools.dispatchTool("Request", caller.to!string, "disallowed-singleton",
			JSONFragment(`{"to":"integrator","message":"land this"}`), new ToolCallCancellation)
			.then((McpResult result) { results ~= result; }).ignoreResult();
		drainNextTicks();
		assert(results.length == 1 && results[0].isError);
		assert(results[0].text.canFind("resolved to 'claude'") && results[0].text.canFind("[test]"));
		assert(app.persistence.loadTasks().length == 1);
		worker.allowed_agents = typeof(worker.allowed_agents).init;
		app.taskTypeCatalog.installTaskTypeForTest(project, worker);
	}
	remove(buildPath(overrideDefs, startupPrompt));
	results = null;
	app.workflowTools.dispatchTool("Request", caller.to!string, "singleton-request",
		JSONFragment(`{"to":"integrator","message":"land this"}`), new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && results.length == 0);
	fixture.session.reject(0, "native singleton refusal");
	drainNextTicks();
	assert(results.length == 1 && results[0].isError);
	assert(results[0].text.canFind("Could not start singleton integrator")
		&& results[0].text.canFind("native singleton refusal"));
	auto refusedTid = caller + 1;
	assert(app.tasks[refusedTid].status == TaskStatus.failed);
	app.tasks[refusedTid].archived = true;

	results = null;
	app.workflowTools.dispatchTool("Request", caller.to!string, "singleton-request",
		JSONFragment(`{"to":"integrator","message":"land this"}`), new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(fixture.session.sendCalls == 2 && results.length == 0);
	auto publicationFailure = new Exception("could not publish singleton startup");
	fixture.submissionPublicationFailure = publicationFailure;
	fixture.session.accept(1, AgentSubmissionReceipt.localEnqueued);
	assert(collectException(drainNextTicks()) is publicationFailure);
	assert(results.length == 0);
}

@("Submission producer resolves native refusal and rejects publication failure")
unittest
{
	foreach (accepted; [false, true])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto td = &fixture.app.tasks[fixture.tid];
		td.agentName = "claude";
		(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
			fixture.app.runtimeState.registeredAgent("claude");
		auto error = new Exception("injected submission failure");
		SubmissionOutcome[] outcomes;
		Exception[] failures;
		fixture.app.sendPreparedTaskMessage(fixture.tid, fixture.session, fixture.app.tasks[fixture.tid].claimTurn(TurnPurpose.mainWork), [ContentBlock("text", "prompt")])
			.then((SubmissionOutcome outcome) { outcomes ~= outcome; },
				(Exception e) { failures ~= e; }).ignoreResult();
		assert(td.nativeSubmissionCount == 1);
		if (accepted)
		{
			fixture.submissionPublicationFailure = error;
			fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
		}
		else
			fixture.session.gates[0].reject(error);
		drainNextTicks();
		assert(td.nativeSubmissionCount == 0);
		if (accepted)
			assert(outcomes.length == 0 && failures == [error]);
		else
			assert(failures.length == 0 && outcomes.length == 1 && outcomes[0].rejection is error);
	}
}

@("Browser submission surfaces unexpected publication failure without returning the message")
unittest
{
	import std.exception : collectException;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto error = new Exception("could not publish accepted browser submission");
	fixture.submissionPublicationFailure = error;
	fixture.app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(fixture.app, fixture.tid, "browser message", "00000000-0000-4000-8000-0000000000f2")));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1);
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	assert(collectException(drainNextTicks()) is error);
	assert(testOutboxReturns(fixture.socket.sent).length == 0);
	assert(!fixture.app.tasks[fixture.tid].history.lastEventContents().canFind("Message returned to the composer"));
}

@("Initial submission and missing-output retry handle only native refusal")
unittest
{
	import std.algorithm : any;
	import std.exception : collectException;
	import std.range : iota;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	mkdirRecurse(buildPath(root, "gates"));
	mkdirRecurse(buildPath(root, "prompts"));
	mkdirRecurse(buildPath(root, "system_prompts"));
	write(buildPath(root, "system_prompts", "master.md"), "{{ role_prompt }}");
	write(buildPath(root, "gates", "missing_outputs.md"), "{{missing_outputs}}");
	write(buildPath(root, "prompts", "start.md"), "{{task_description}}");
	write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
	auto configPath = buildPath(root, "task-types.yaml");
	write(configPath,
		"user_entry_points:\n"
		~ "  direct:\n"
		~ "    task_type: test\n"
		~ "    description: Direct\n"
		~ "    prompt_template: prompts/start.md\n"
		~ "task_types:\n"
		~ "  test:\n"
		~ "    model_class: large\n");
	foreach (initial; [false, true])
		foreach (accepted; [false, true])
		{
			auto projectScratch = TestDir("a");
			auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
			scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
			fixture.configureInitialSubmission(root);
			auto app = fixture.app;
			auto td = &app.tasks[fixture.tid];
			app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, configPath, (string name) => [name]);
			td.entryPoint = "direct";
			app.projectRepos.admitBeforeLoop([root]);
			td.projectPath = root;
			if (initial)
			{
				td.firstSubmissionAccepted = false;
				td.description = "";
				app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(app, fixture.tid,
					"first message", "00000000-0000-4000-8000-0000000000f4")));
			}
			else
			{
				auto child = fixture.tid;
				auto parent = app.persistence.createTask();
				app.tasks[parent] = TaskData(parent, "local", root);
				app.tasks[parent].status = TaskStatus.active;
				app.tasks[parent].observeTurn();
				td.parentTid = parent;
				td.relationType = "subtask";
				td.resultText = "main report";
				td.yieldTurn();
				app.persistence.setYieldedOutcome(child, td.resultText);
				app.workflowTools.markYieldGateNagged(child, outputsGate);
				app.persistence.addTaskDep(parent, child, cast(ulong) child, 0);
				app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
					taskSessionRunner: () => app.taskSessionRunner,
					sessionForTask: &app.sessionForTask,
					readPromptFile: &app.taskPrompts.readPromptFile,
					systemKeyword: () => app.config.system_keyword,
					buildKnownSystemMessageMeta: (kind, subject, vars, bodyVar, sourceTid) =>
						app.systemMessageNormalizer.buildKnownSystemMessageMeta(kind, subject, vars, bodyVar, sourceTid),
					sendTaskMessage: (tid, target, claim, blocks, broadcast, meta, nonce, commit) =>
						app.sendTaskMessage(tid, target, claim, blocks, broadcast, meta, nonce, acceptedSubmissionMutation: commit),
					appendTaskDiagnostic: (tid, subject, body) =>
						app.historyPipeline.appendTaskDiagnostic(tid, subject, body),
					onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
					canReceiveAsk: (int tid) => true,
					getTask: (int tid) => withTestProcessQueue(tid in app.tasks),
					persistTaskDepResult: &app.persistence.setTaskDepResult,
					loadTaskDeps: &app.persistence.loadTaskDeps,
					loadQuestions: &app.persistence.loadQuestions,
					shuttingDown: () => false,
				));
				app.workflowTools.rebuildWaits();
				app.taskLifecycle.onTaskTerminal = (int tid) => app.workflowTools.onTaskTerminal(tid);
				app.taskSessionRunner = new GatedSubmissionRunner(app, fixture.session, false, TaskSessionRunnerHost(
					taskAgent: &fixture.app.taskAgent,
					getTask: (int tid) => tid in app.tasks,
					hasLiveBatchOwner: &app.workflowTools.hasLiveBatchOwner,
					persistFailureText: &app.persistence.setFailureText,
					persistResultText: &app.persistence.setResultText,
					persistYieldedOutcome: &app.persistence.setYieldedOutcome,
					transitionTaskFrom: &app.transitionTask,
					recordChildTerminal: &app.workflowTools.recordChildTerminal,
				));
				app.workflowTools.requestYieldGateRetry(child, missingOutputsFinding("missing report"));
			}
			drainNextTicks();
			assert(fixture.session.sendCalls == 1);
			auto error = new Exception("injected sender failure");
			enum retryFailure = "Failed to request missing outputs";
			enum returned = "Message returned to the composer";
			if (accepted)
			{
				fixture.submissionPublicationFailure = error;
				fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
				assert(collectException(drainNextTicks()) is error);
				assert(td.status == TaskStatus.active);
				assert(!td.history.lastEventContents().canFind(initial ? returned : retryFailure));
				assert(testOutboxReturns(fixture.socket.sent).length == 0);
			}
			else
			{
				fixture.session.gates[0].reject(error);
				drainNextTicks();
				if (initial)
				{
					auto returns = testOutboxReturns(fixture.socket.sent);
					assert(returns.length == 1 && returns[0].reason == error.msg);
					assert(td.draft == "first message" && td.status == TaskStatus.active
						&& !td.firstSubmissionAccepted && td.resultText.length == 0);
					assert(td.history.lastEventContents().canFind(returned));
				}
				else
				{
					import cydo.mcp.payloads : TaskResult;

					assert(td.status == TaskStatus.failed && td.resultText == "main report" && td.failureText == error.msg);
					assert(td.history.lastEventContents().canFind(retryFailure));
					auto row = app.persistence.loadTasks()[0];
					assert(row.tid == fixture.tid && row.status == "failed"
						&& row.resultText == "main report" && row.failureText == error.msg);
					auto result = app.persistence.loadTaskDeps()[0].results[0].jsonParse!TaskResult;
					assert(result.summary == "main report" && result.error == error.msg);
				}
			}
			if (!initial)
				assert(app.persistence.loadTasks()[0].yielded);
		}
}

@("System message senders surface unexpected publication failures")
unittest
{
	import std.algorithm : all, filter;
	import std.array : array;
	import std.exception : collectException;
	import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

	final class WarningLogger : Logger
	{
		string[] warnings;

		this()
		{
			super(LogLevel.warning);
		}

		override protected void writeLogMsg(ref LogEntry entry) @safe
		{
			warnings ~= entry.msg;
		}
	}

	auto scratch = TestDir("a");
	auto root = scratch.path;
	mkdirRecurse(buildPath(root, "prompts"));
	mkdirRecurse(buildPath(root, "system_prompts"));
	write(buildPath(root, "prompts", "approve_and_retry.md"), "Retry {{tool_name}}");
	write(buildPath(root, "prompts", "background_work_reminder.md"), "{{background_work}}");
	write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(root, "system_prompts", "role.md"), "Task role");
	write(buildPath(root, "system_prompts", "master.md"), "{{role_prompt}}");
	auto configPath = buildPath(root, "task-types.yaml");
	write(configPath,
		"task_types:\n"
		~ "  test:\n"
		~ "    model_class: large\n"
		~ "    system_prompt_template: system_prompts/role.md\n");

	enum Sender { approveRetry, compaction, background }
	enum Result { refused, cancelled, accepted }
	foreach (sender; [Sender.approveRetry, Sender.compaction, Sender.background])
		foreach (result; [Result.refused, Result.cancelled, Result.accepted])
		{
			if (result == Result.cancelled && sender != Sender.approveRetry)
				continue;
			auto projectScratch = TestDir("a");
			auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
			scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
			fixture.configureInitialSubmission(root);
			auto app = fixture.app;
			app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, configPath, (string name) => [name]);
			auto td = &app.tasks[fixture.tid];
			app.projectRepos.admitBeforeLoop([root]);
			td.projectPath = root;
			td.agentName = "test";

			final switch (sender)
			{
			case Sender.approveRetry:
				import std.exception : assertThrown;
				assertThrown(app.sessionSteering.approveRetry(fixture.socket.client, WsMessage(
					type: WsRequestType.approve_retry, tid: fixture.tid,
					content: JSONFragment(`{"tool_name":"Bash","input":{"command":[]}}`))));
				app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.approve_retry, tid: fixture.tid,
					content: JSONFragment(`{"tool_name":"Bash","input":{"command":"pwd"},"extra":true}`))));
				break;
			case Sender.compaction:
				assert(app.sessionSteering.maybeSendCompactionReminderSteering(fixture.tid));
				assert(td.compactionReminder.outstanding.length != 0);
				break;
			case Sender.background:
				app.workflowTools.sendBackgroundWorkReminder(fixture.tid, fixture.session, [BackgroundWork("test", "build")]);
				break;
			}
			assert(fixture.session.sendCalls == 1);
			auto error = new Exception("injected system message failure");
			enum compactionDiagnostic = "Failed to deliver post-compaction reminder";
			if (result == Result.accepted)
			{
				fixture.submissionPublicationFailure = error;
				fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
				assert(collectException(drainNextTicks()) is error);
				assert(fixture.socket.sent.all!(frame => jsonParse!TestPublicationProbe(frame).isCatalogUpdate));
				assert(!td.history.lastEventContents().canFind(compactionDiagnostic));
				assert((td.compactionReminder.outstanding.length != 0) == (sender == Sender.compaction));
			}
			else if (result == Result.cancelled)
			{
				fixture.session.closed_ = true;
				fixture.session.gates[0].reject(error);
				drainNextTicks();
				assert(fixture.socket.sent.all!(frame => jsonParse!TestPublicationProbe(frame).isCatalogUpdate));
				assert(td.status == TaskStatus.active && td.history.length == 0);
				assert(td.compactionReminder.sendable == (sender == Sender.compaction)
					&& td.compactionReminder.outstanding is null);
			}
			else
			{
				auto previous = stdThreadLocalLog;
				scope (exit) stdThreadLocalLog = previous;
				auto logger = new WarningLogger;
				stdThreadLocalLog = logger;
				fixture.session.gates[0].reject(error);
				drainNextTicks();
				assert(td.status == TaskStatus.active);
				assert(!td.compactionReminder.owed && td.compactionReminder.outstanding is null);
				final switch (sender)
				{
				case Sender.approveRetry:
					auto replies = fixture.socket.sent.filter!(frame =>
						jsonParse!TestPublicationProbe(frame).type == "error").array;
					assert(replies.length == 1 && replies[0].canFind(error.msg));
					break;
				case Sender.compaction:
					auto diagnostic = jsonParse!TaskDiagnosticEvent(
						parseRawTaskEnvelope(td.history.lastEventContents()).event);
					assert(diagnostic.subject == compactionDiagnostic && diagnostic.body == error.msg);
					assert(diagnostic.severity == TaskDiagnosticSeverity.warning);
					break;
				case Sender.background:
					assert(fixture.socket.sent.all!(frame => jsonParse!TestPublicationProbe(frame).isCatalogUpdate) && td.history.length == 0);
					assert(logger.warnings.length == 1);
					assert(logger.warnings[0].canFind(format(
						"Could not send background work reminder to tid=%d: %s", fixture.tid, error.msg)));
					break;
				}
			}
		}
}

@("A failed scope Kill leaves paused and running tasks unchanged")
unittest
{
	class FailedScopeKillSession : GatedSubmissionSession
	{
		bool held;
		override @property bool frozen() const { return held; }
		override void signalScopeKill()
		{
			throw new Exception("Scope kill write failed");
		}
	}

	foreach (paused; [false, true])
	{
		auto scratch = TestDir("scope-kill-refused");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = tid in app.tasks;
		task.paused = paused;
		auto session = new FailedScopeKillSession;
		session.held = paused;
		int pauseWrites;
		app.taskSessionRunner = new GatedSubmissionRunner(app, session, false, TaskSessionRunnerHost(
			persistTaskPaused: (int, bool) { ++pauseWrites; },
		));
		app.taskList.publisher.flush();
		auto before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.kill, tid: tid, scope_: Nullable!KillScope(KillScope.task))));
		drainNextTicks();

		assert(task.paused == paused && session.frozen == paused && pauseWrites == 0);
		assert(!task.exitRequested, "Failed scope Kill admitted Dead");
		assert(!task.wasKilledByUser && !task.sessionKilled && !task.processQueue.deadPending);
		assert(session.stops == 0 && session.closes == 0);
		assert(fixture.socket.sent.length == before + 1);
		auto error = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
		assert(error.type == "error" && error.tid == tid && error.message == "Scope kill write failed");
	}
}

@("A disk retry holds Pause through its submission receipt")
unittest
{
	assertRejectedYieldGateReminder(RejectedYieldRetry.heldReceiptAccepted);
	assertRejectedYieldGateReminder(RejectedYieldRetry.heldReceiptRejected);
}

@("a late successful turn preserves the refused gate retry outcome through exit")
unittest { assertRejectedYieldGateReminder(RejectedYieldRetry.lateSuccess); }

@("a late failed turn preserves the refused gate retry outcome through exit")
unittest { assertRejectedYieldGateReminder(RejectedYieldRetry.lateError); }

@("a turn result waits for the pending gate refusal before closing the session")
unittest { assertRejectedYieldGateReminder(RejectedYieldRetry.resultBeforeRefusal); }

@("a refused gate retry records the failure and closes the idle session")
unittest { assertRejectedYieldGateReminder(RejectedYieldRetry.missingTemplate); }

@("stopping after a rejected gate reminder preserves the recorded failure")
unittest { assertRejectedYieldGateReminder(RejectedYieldRetry.stopped); }

@("a blank gate reminder rejection uses the diagnostic subject")
unittest { assertRejectedYieldGateReminder(RejectedYieldRetry.blankRejection); }

@("a failed gate reminder launch records the saved outcome with one error note")
unittest { assertRejectedYieldGateReminder(RejectedYieldRetry.launchFailure); }

@("a blank gate reminder launch failure uses the launch diagnostic subject")
unittest { assertRejectedYieldGateReminder(RejectedYieldRetry.blankLaunchFailure); }

@("End now completes a yielded child while its gate retry launches")
unittest { assertRejectedYieldGateReminder(RejectedYieldRetry.endDuringLaunch); }

@("Plain End holds through a yielded child's gate retry turn")
unittest { assertRejectedYieldGateReminder(RejectedYieldRetry.holdDuringLaunch); }

@("a local browser receipt commits while its mapped session is ending")
unittest { assertLateBrowserReceipt(false, AgentSubmissionReceipt.localEnqueued); }

@("a local browser receipt is rejected after synchronous detachment")
unittest { assertLateBrowserReceipt(true, AgentSubmissionReceipt.localEnqueued); }

@("an app-server receipt commits and correlates its echo while its mapped session is ending")
unittest { assertLateBrowserReceipt(false, AgentSubmissionReceipt.appServerAccepted); }

@("an app-server receipt is rejected after synchronous detachment")
unittest { assertLateBrowserReceipt(true, AgentSubmissionReceipt.appServerAccepted); }

@("a refused browser message pumps idle work without reporting a completed turn")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	fixture.configureInitialSubmission(projectScratch.path);
	int pumps, completions;
	app.taskSessionRunner = new GatedSubmissionRunner(app, fixture.session, false,
		TaskSessionRunnerHost(
			pump: (int tid) { assert(tid == fixture.tid); ++pumps; return false; },
			onTaskTurnCompletedAlive: (int tid) { ++completions; },
		));
	app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(app, fixture.tid,
		"browser message refused", "00000000-0000-4000-8000-00000000005a")));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && pumps == 0);

	fixture.session.reject(0, "native refusal");
	drainNextTicks();

	assert(pumps == 1 && completions == 0);
	assert(app.tasks[fixture.tid].turns.quiescent);
	assert(testOutboxReturns(fixture.socket.sent).length == 1);
}

@("Message system prompts validate Claude templates and use the requested Codex type")
unittest
{
	import std.exception : collectException;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto prompts = buildPath(root, "system_prompts");
	mkdirRecurse(prompts);
	mkdirRecurse(buildPath(root, "prompts"));
	write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
	auto rolePath = buildPath(prompts, "role.md");
	write(rolePath, "Role marker");
	write(buildPath(prompts, "master.md"), "{{role_prompt}}\n{{generated_guidance}}");
	auto configPath = buildPath(root, "task-types.yaml");
	write(configPath,
		"task_types:\n"
		~ "  caller:\n"
		~ "    model_class: large\n"
		~ "    system_prompt_template: system_prompts/role.md\n"
		~ "  worker:\n"
		~ "    model_class: large\n"
		~ "    system_prompt_template: system_prompts/role.md\n"
		~ "singletons:\n"
		~ "  integrator:\n"
		~ "    task_type: worker\n"
		~ "    title: Integrator\n"
		~ "    prompt_template: prompts/blank.md\n"
		~ "    description: Singleton guidance marker\n"
		~ "    offered_to: all\n");

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.projectRepos.admitBeforeLoop([root]);
	app.tasks[tid].projectPath = root;
	app.tasks[tid].taskType = "caller";
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, configPath, &isKnownPromptParityAgent);
	auto types = app.taskTypeCatalog.getTaskTypesForProject(root);
	auto caller = types.byName("caller");
	auto worker = types.byName("worker");
	assert(caller !is null && worker !is null);

	app.tasks[tid].agentName = "claude";
	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	runner.binding.agent = app.runtimeState.registeredAgent("claude");
	assert(app.taskPrompts.taskSystemPromptForMessage(&app.tasks[tid], caller, app.tasks[tid].overrides.system_prompt_template) is null);
	write(rolePath, `{{ read_file("relative.md") }}`);
	auto error = collectException(app.taskPrompts.taskSystemPromptForMessage(&app.tasks[tid], caller, app.tasks[tid].overrides.system_prompt_template));
	assert(error !is null && error.msg.canFind("relative.md"));

	write(rolePath, "Role marker");
	app.tasks[tid].agentName = "test";
	runner.binding.agent = app.runtimeState.registeredAgent("test");
	auto callerPrompt = app.taskPrompts.taskSystemPromptForMessage(&app.tasks[tid], caller, app.tasks[tid].overrides.system_prompt_template);
	assert(callerPrompt.canFind("Role marker"));
	assert(callerPrompt.canFind("Singleton guidance marker"));
	auto workerPrompt = app.taskPrompts.taskSystemPromptForMessage(&app.tasks[tid], worker, app.tasks[tid].overrides.system_prompt_template);
	assert(workerPrompt.canFind("Role marker"));
	assert(!workerPrompt.canFind("Singleton guidance marker"));
	assert(app.tasks[tid].taskType == "caller");
}

@("Browser submissions and compaction reject broken templates before sending, rows 7, 12 and 15")
unittest
{
	import std.algorithm : any, find;
	import std.array : replicate;
	import std.exception : collectException;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import cydo.agent.process : DiagnosticTestLogger;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	mkdirRecurse(buildPath(root, "prompts"));
	mkdirRecurse(buildPath(root, "system_prompts"));
	write(buildPath(root, "prompts", "start.md"), "{{ task_description }}");
	write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
	auto roleFile = buildPath(root, "system_prompts", "role.md");
	auto invalidFile = buildPath(root, "invalid-utf8.md");
	write(invalidFile, "\xff");
	write(buildPath(root, "system_prompts", "master.md"), "{{ role_prompt }}");
	auto configPath = buildPath(root, "task-types.yaml");
	write(configPath,
		"user_entry_points:\n"
		~ "  direct:\n"
		~ "    task_type: test\n"
		~ "    description: Direct\n"
		~ "    worktree: fork\n"
		~ "    prompt_template: prompts/start.md\n"
		~ "task_types:\n"
		~ "  test:\n"
		~ "    model_class: large\n"
		~ "    system_prompt_template: system_prompts/role.md\n");

	auto project = buildPath(root, "project");
	mkdirRecurse(project);
	auto gitEnv = testGitEnvironment();
	initTestRepo(gitEnv, project);
	checkedTestGit(["-C", project, "commit", "--allow-empty", "-qm", "init"]);

	enum Sender { seal, compaction }
	void checkSender(string agentName, Sender sender, string role, string reason,
		string taskDirTemplate = null, bool renameWorkspace = false, bool unexpected = false)
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(root);
		auto app = fixture.app;
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, configPath, (string name) => [name]);
		write(roleFile, "Valid role");
		app.projectRepos.admitBeforeLoop([project]);
		assert(app.taskTypeCatalog.getTaskTypesForProject(project).byName("test") !is null);
		write(roleFile, role);
		if (unexpected)
			app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
				projectRepo: path => app.projectRepos.lookup(path),
				workspaces: () => app.runtimeState.testConfig.workspaces,
				dataDir: () => app.dataDir,
				taskDirTemplate: delegate PromptTemplate() { throw new Exception(reason); },
				entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
			));
		app.worktreeAllocator = new WorktreeAllocator(WorktreeAllocatorHost(
			getTask: (int tid) => tid in app.tasks,
			taskDirFor: &app.taskPathResolver.resolveTaskDirForTask,
			persistWorktreeTid: &app.persistence.setWorktreeTid,
		), new TreeTurns);
		auto tid = fixture.tid;
		int launches;
		// A live task validates the prompt at drain time.
		auto runner = new GatedSubmissionRunner(fixture.app, fixture.session);
		runner.onLaunch = (int launchedTid) { launches++; };
		app.taskSessionRunner = runner;
		auto td = &app.tasks[tid];
		td.agentName = agentName;
		td.projectPath = project;
		if (taskDirTemplate.length || renameWorkspace)
			td.worktreeTid = tid;
		if (taskDirTemplate.length)
			app.taskDirTemplate = parsePromptTemplateText(taskDirTemplate);
		if (renameWorkspace)
			app.runtimeState.testConfig.workspaces[0].name = "renamed";
		size_t stops;
		if (unexpected)
		{
			td.status = TaskStatus.completed;
			app.persistence.setStatus(tid, "completed");
			td.installProcessQueue(new TaskProcessQueue((ProcessState state) {
				if (state == ProcessState.Dead)
					stops++;
				return resolve(state);
			}, ProcessState.Alive));
			assert(td.turns.quiescent && app.taskAlive(tid));
		}

		auto previousLog = stdThreadLocalLog;
		scope (exit) stdThreadLocalLog = previousLog;
		auto log = new DiagnosticTestLogger(LogLevel.error);
		stdThreadLocalLog = log;

		string subject;
		onNextTick(socketManager, {
			final switch (sender)
			{
			case Sender.seal:
				td.description = "";
				td.firstSubmissionAccepted = false;
				td.entryPoint = "direct";
				app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(app, tid, "browser message", "00000000-0000-4000-8000-0000000000f3")));
				subject = "Message returned to the composer";
				break;
			case Sender.compaction:
				assert(!app.sessionSteering.maybeSendCompactionReminderSteering(tid));
				subject = "Failed to deliver post-compaction reminder";
				break;
			}
		});
		auto escaped = collectException(drainNextTicks());
		assert(escaped is null, escaped is null ? "" : escaped.msg);
		auto usedUnexpectedFallback = log.messages.any!(
			message => message.canFind("Failed to prepare prompt for task"));
		assert(usedUnexpectedFallback == unexpected, reason);
		assert(launches == 0 && fixture.session.sendCalls == 0);
		auto task = &app.tasks[tid];
		auto diagnostic = jsonParse!TaskDiagnosticEvent(
			parseRawTaskEnvelope(task.history.lastEventContents()).event);
		assert(diagnostic.subject == subject && diagnostic.body.canFind(reason), diagnostic.body);
		assert(diagnostic.severity == TaskDiagnosticSeverity.warning);
		assert(!task.compactionReminder.owed);
		auto row = app.persistence.loadTasks().find!(row => row.tid == tid)[0];
		if (unexpected)
		{
			assert(task.status == TaskStatus.completed && row.status == "completed");
			assert(task.turns.quiescent && stops == 0 && !task.processQueue.deadPending);
			assert(app.taskAlive(tid) && app.sessionForTask(tid) is fixture.session);
		}
		else
			assert(task.status == TaskStatus.active);
		if (sender == Sender.seal)
			assert(task.description.length == 0 && row.description.length == 0);
		if (sender == Sender.compaction)
			assert(testOutboxReturns(fixture.socket.sent).length == 0);
		else
		{
			assert(testOutboxReturns(fixture.socket.sent).length == 1);
			assert(testOutboxReturns(fixture.socket.sent)[0].reason.canFind(reason));
			assert(task.draft == "browser message");
		}
	}

	auto brokenRoles = [
		`{{ read_file("relative.md") }}`: "relative.md",
		"\xff": "role.md: invalid: ",
		"{{ missing_var }}": "Unknown template variable: missing_var",
		"{{ range(1.5) }}": "Trying to convert long",
		`{{ read_file("` ~ invalidFile ~ `") }}`: "Invalid UTF-8 in prompt file '" ~ invalidFile ~ "'",
		"{{ 9223372036854775808 }}": "Invalid numeric literal",
		"{{ " ~ "9".replicate(500) ~ ".0 }}": "Invalid numeric literal",
	];
	foreach (role, reason; brokenRoles)
		foreach (agentName; ["claude", "test"])
			foreach (sender; [Sender.seal, Sender.compaction])
				checkSender(agentName, sender, role, reason);
	checkSender("claude", Sender.compaction, "Valid role",
		"Unexpected task directory failure during compaction", null, false, true);
	checkSender("claude", Sender.seal, "Valid role", "Trying to convert long", "/x/{{ range(tid) }}");
	checkSender("claude", Sender.seal, "Valid role", "must render an absolute path", "tasks/{{ tid }}");
	checkSender("claude", Sender.seal, "Valid role", "unknown workspace 'local'", null, true);
}

@("Unexpected first prompt preparation failure leaves a saved draft retryable")
unittest { testUnexpectedFirstPromptFailure(); }

@("A Claude pre-undo task refuses draft image and prompt draft mutations")
unittest
{
	import ae.net.http.common : HttpStatusCode;
	import cydo.web.transport : DraftImageUploadResult;
	import cydo.protocol : DraftImage;
	import cydo.workflow.sessions.task_runner : YieldGateTestSession;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto claude = new ClaudeCodeAgent;
	auto owner = createResourceTestOwner(app);
	auto tid = app.taskResources.allocate(owner, [
		ResourceDiscovery(TaskResource(TaskResourceKind.claude_pre_undo, "cut"), title: "Pre-undo"),
	])[0];
	AgentConfig claudeConfig;
	claudeConfig.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	app.runtimeState.testConfig.agents["claude"] = claudeConfig;
	app.runtimeState.testAgentsByName["claude"] = claude;
	auto runner = new GatedSubmissionRunner(app, new YieldGateTestSession);
	runner.binding.agent = claude;
	app.taskSessionRunner = runner;
	auto task = &app.tasks[tid];
	auto caps = app.currentTaskRefusals(*task);
	assert(caps.manage.isNull && caps.fork.isNull && !caps.draft.isNull && !caps.respond.isNull);

	enum existing = "00000000-0000-4000-8000-000000000201";
	enum uploaded = "00000000-0000-4000-8000-000000000202";
	enum png = cast(immutable(ubyte)[]) "\x89PNG\r\n\x1a\n";
	app.persistence.addDraftImage(tid, existing, "existing.png", "image/png", png);
	task.draftImages = [DraftImage(existing, "existing.png", "image/png")];

	auto socket = new TestWebSocket;
	scope(exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	auto remove = WsMessage(type: WsRequestType.remove_draft_images, tid: tid, ids: [existing],
		correlation_id: "remove-image");
	app.handleWsMessage(socket.client, toJson(remove));
	assert(socket.sent.length == 1);
	assertTaskWriteResult(socket.sent[0], remove, "This kind of task does not support drafts");

	foreach (command; ["set_ask_user_draft", "set_permission_draft", "set_agent_dialog_draft"])
	{
		app.handleWsMessage(socket.client, toJson(WsMessage(type: to!WsRequestType(command), tid: tid)));
		assert(jsonParse!ErrorMessage(socket.sent[$ - 1]).message == "This kind of task does not support answering prompts");
	}
	assert(socket.sent.length == 4);

	bool replied;
	app.uploadDraftImage(tid, uploaded, "new.png", "image/png", png, (DraftImageUploadResult result) {
		assert(result.status == HttpStatusCode.Forbidden);
		replied = true;
	});
	assert(replied && socket.sent.length == 4);
	assert(task.draftImages == [DraftImage(existing, "existing.png", "image/png")]);
	assert(!app.persistence.loadDraftImage(tid, existing).isNull);
	assert(app.persistence.loadDraftImage(tid, uploaded).isNull);

	app.runtimeState.testConfig.agents.remove("claude");
	assert(!app.currentTaskRefusals(*task).fork.isNull);
	app.runtimeState.testConfig.agents.pools["claude"] = AgentPoolConfig(null, PoolSpec(["other"], PoolStrategy.round_robin));
	assert(!app.currentTaskRefusals(*task).fork.isNull);
}

@("Resource allocation resolves a parent listed after its child")
unittest
{
	import std.algorithm : find;

	auto configScratch = TestDir("a");
	auto app = makeResourceTestApp(configScratch.path);
	auto owner = createResourceTestOwner(app, "local", "/repo");
	auto child = claudeResourceDiscovery("child",
		"parent", "Child");
	auto parent = claudeResourceDiscovery("parent",
		title: "Parent");
	auto tids = app.taskResources.allocate(owner, [child, parent]);
	assert(tids.length == 2 && tids[0] != tids[1]);
	auto rows = app.persistence.loadTasks();
	assert(rows.length == 3);
	auto childRow = rows.find!(row => row.tid == tids[0])[0];
	auto parentRow = rows.find!(row => row.tid == tids[1])[0];
	assert(childRow.resourceId == "child" && childRow.parentTid == parentRow.tid);
	assert(parentRow.resourceId == "parent" && parentRow.parentTid == owner);
	assert(childRow.resourceToolUseId == "tool-child" && parentRow.resourceToolUseId == "tool-parent");
	assert(app.tasks[tids[0]].parentTid == tids[1] && app.tasks[tids[1]].parentTid == owner);
	assert(buildCatalogRow(app.tasks[tids[0]], 0, false, app.tasks[tids[0]].projectPath, false)
		.tool_use_id == childRow.resourceToolUseId);

	import std.exception : collectException;
	child.toolUseId = "another-call";
	auto error = collectException(app.taskResources.allocate(owner, [child]));
	assert(error !is null && error.msg == "Virtual task launch tool-use ID changed");
	child.toolUseId = null;
	error = collectException(app.taskResources.allocate(owner, [child]));
	assert(error !is null && error.msg == "Claude subagent requires its launch tool-use ID");
}

@("Resource allocation stores discovered timestamps in memory and SQLite")
unittest
{
	import std.algorithm : find;

	auto configScratch = TestDir("a");
	auto app = makeResourceTestApp(configScratch.path);
	auto owner = createResourceTestOwner(app, "local", "/repo");

	auto dated = claudeResourceDiscovery("dated", title: "Dated");
	dated.createdAt = 100;
	dated.lastActive = 200;
	auto unknown = claudeResourceDiscovery("unknown", title: "Unknown");

	auto tids = app.taskResources.allocate(owner, [dated, unknown]);
	assert(tids.length == 2);
	auto rows = app.persistence.loadTasks();
	auto datedRow = rows.find!(row => row.tid == tids[0])[0];
	auto unknownRow = rows.find!(row => row.tid == tids[1])[0];

	assert(app.tasks[tids[0]].createdAt == 100 && app.tasks[tids[0]].lastActive == 200);
	assert(datedRow.createdAt == 100 && datedRow.lastActive == 200);
	assert(app.tasks[tids[1]].createdAt == 0 && app.tasks[tids[1]].lastActive == 0);
	assert(unknownRow.createdAt == 0 && unknownRow.lastActive == 0);
}

@("Rediscovery fills unknown timestamps and keeps known ones")
unittest
{
	import std.algorithm : find;

	auto configScratch = TestDir("a");
	auto app = makeResourceTestApp(configScratch.path);
	auto owner = createResourceTestOwner(app, "local", "/repo");

	auto both = claudeResourceDiscovery("both", title: "Both");
	both.createdAt = 10;
	both.lastActive = 20;
	auto partial = claudeResourceDiscovery("partial", title: "Partial");
	partial.createdAt = 77;
	partial.lastActive = 0;

	auto tids = app.taskResources.allocate(owner, [both, partial]);
	const bothTid = tids[0];
	const partialTid = tids[1];

	app.persistence.setCreatedAt(bothTid, 0);
	app.persistence.setLastActive(bothTid, 0);
	app.tasks[bothTid].createdAt = 0;
	app.tasks[bothTid].lastActive = 0;

	both.createdAt = 300;
	both.lastActive = 400;
	partial.createdAt = 88;
	partial.lastActive = 99;
	app.taskResources.allocate(owner, [both, partial]);

	auto rows = app.persistence.loadTasks();
	auto bothRow = rows.find!(row => row.tid == bothTid)[0];
	auto partialRow = rows.find!(row => row.tid == partialTid)[0];
	assert(app.tasks[bothTid].createdAt == 300 && app.tasks[bothTid].lastActive == 400);
	assert(bothRow.createdAt == 300 && bothRow.lastActive == 400);
	assert(app.tasks[partialTid].createdAt == 77 && app.tasks[partialTid].lastActive == 99);
	assert(partialRow.createdAt == 77 && partialRow.lastActive == 99);

	both.createdAt = 500;
	both.lastActive = 600;
	app.taskResources.allocate(owner, [both]);
	rows = app.persistence.loadTasks();
	bothRow = rows.find!(row => row.tid == bothTid)[0];
	assert(app.tasks[bothTid].createdAt == 300 && app.tasks[bothTid].lastActive == 400);
	assert(bothRow.createdAt == 300 && bothRow.lastActive == 400);
}

@("Resource allocation rejects a parent absent from storage and the batch")
unittest
{
	import std.exception : collectException;

	auto configScratch = TestDir("a");
	auto app = makeResourceTestApp(configScratch.path);
	auto owner = createResourceTestOwner(app);
	auto child = claudeResourceDiscovery("child",
		"missing", "Child");
	auto error = collectException(app.taskResources.allocate(owner, [child]));
	assert(error !is null && error.msg == "Missing parent resource discovery");
	assert(app.persistence.loadTasks().length == 1);
}

@("Invalid discovery batches leave rows, indexes and snapshots intact")
unittest
{
	import std.algorithm : canFind, find;
	import std.exception : collectException;

	auto configScratch = TestDir("a");
	auto app = makeResourceTestApp(configScratch.path);
	auto owner = createResourceTestOwner(app);
	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	ResourceDiscovery discovery(string id, string title = null, string parent = null,
		ResourceRunState state = ResourceRunState.unknown)
	{
		return claudeResourceDiscovery(id, parent, title, state);
	}
	auto existing = app.taskResources.allocate(owner, [discovery("parent", "Parent"), discovery("existing", "Existing")])[1];
	auto before = socket.sent.length;
	auto index = app.taskResources.testIndex[owner].dup;
	auto valid = discovery("valid", "Valid");
	auto bad = discovery("bad", "Bad", "absent");
	auto moved = discovery("existing", "Existing", "parent", ResourceRunState.failed);
	auto updated = discovery("existing", "Existing", null, ResourceRunState.failed);
	auto untitled = discovery("untitled");
	void reject(ResourceDiscovery[] batch, string message)
	{
		auto error = collectException(app.taskResources.allocate(owner, batch));
		assert(error !is null && error.msg.canFind(message));
		auto rows = app.persistence.loadTasks();
		assert(rows.length == 3 && rows.find!(row => row.tid == existing)[0].status == "completed");
		assert(app.tasks.length == 3 && app.tasks[existing].status == TaskStatus.completed);
		assert(app.taskResources.testIndex[owner] == index && socket.sent.length == before);
	}
	reject([valid, bad], "Missing parent resource discovery");
	reject([bad, valid], "Missing parent resource discovery");
	reject([moved, valid], "Virtual task parent changed");
	reject([updated, valid, untitled], "Resource discovery requires a title");
	reject([untitled, valid, updated], "Resource discovery requires a title");

	app.persistence.db.db.exec("CREATE TRIGGER reject_resource BEFORE INSERT ON tasks "
		~ "WHEN NEW.resource_id = 'blocked' BEGIN SELECT RAISE(ABORT, 'blocked resource'); END;");
	reject([updated, valid, discovery("blocked", "Blocked")], "blocked resource");
	assert(app.taskResources.allocate(owner, [updated, valid]).length == 2);
}

@("Resource reallocation rejects a changed parent")
unittest
{
	import std.exception : collectException;

	auto configScratch = TestDir("a");
	auto app = makeResourceTestApp(configScratch.path);
	auto owner = createResourceTestOwner(app);
	auto parent = claudeResourceDiscovery("parent",
		title: "Parent");
	auto child = claudeResourceDiscovery("child",
		title: "Child");
	auto tids = app.taskResources.allocate(owner, [parent, child]);
	child.parentId = parent.resource.id;
	auto error = collectException(app.taskResources.allocate(owner, [child]));
	assert(error !is null && error.msg == "Virtual task parent changed");
	assert(app.tasks[tids[1]].parentTid == owner);
	assert(app.persistence.loadTasks().length == 3);
}

@("Deleting a pending owner with persisted virtual children preserves its subtree")
unittest
{
	import std.exception : collectException;

	auto configScratch = TestDir("a");
	auto app = makeResourceTestApp(configScratch.path);
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: &app.lookupTask,
		shuttingDown: () => false,
	));
	auto owner = app.createTask("local", "/repo");
	auto discovery = claudeResourceDiscovery("child", title: "Child");
	auto error = collectException(app.taskResources.allocate(owner, [discovery]));
	assert(error !is null && error.msg == "Resource owner must have a native session ID");
	assert(app.persistence.loadTasks().length == 1);

	// Simulate rows persisted before the allocator required a native session.
	foreach (kind; [TaskResourceKind.claude_subagent, TaskResourceKind.claude_pre_undo])
	{
		auto tid = app.persistence.allocateResourceTask(owner, owner, kind, "child",
			"native-subagent", "Child", "completed", 0, 0,
			kind == TaskResourceKind.claude_subagent ? "tool-child" : null);
		auto task = loadedResource(tid, owner, "child");
		task.resource = typeof(task.resource)(kind, task.resource.id);
		app.tasks[tid] = move(task);
	}
	app.taskResources.indexLoaded();

	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	auto frames = socket.sent.length;
	error = collectException(app.handleDeleteTaskMsg(WsMessage(type: WsRequestType.delete_task, tid: owner)));
	assert(error !is null && error.msg == "Task has virtual children");
	assert(socket.sent.length == frames && app.tasks.length == 3 && owner in app.tasks);
	error = collectException(app.persistence.deleteTask(owner));
	assert(error !is null && error.msg == "Task has virtual children");
	assert(app.persistence.loadTasks().length == 3);
	app.taskResources.testIndex = null;
	app.taskResources.indexLoaded();
	assert(app.taskResources.testIndex[owner].length == 2);
}

@("Loaded virtual resources require a valid chain to a whole-session owner")
unittest
{
	import std.exception : collectException;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[1] = TaskData(1, "local", "/repo");
	app.tasks[2] = loadedResource(2, 0, "child");
	auto error = collectException(app.taskResources.indexLoaded());
	assert(error !is null && error.msg == "Virtual task requires a parent");

	app.tasks[2].parentTid = 3;
	error = collectException(app.taskResources.indexLoaded());
	assert(error !is null && error.msg == "Virtual task parent does not exist");

	app.tasks[3] = loadedResource(3, 2, "parent");
	error = collectException(app.taskResources.indexLoaded());
	assert(error !is null && error.msg == "Cycle in virtual task parent chain");

	app.tasks[3].parentTid = 1;
	app.taskResources.indexLoaded();
}

@("Loaded resource identities must be unique across branches of an owner")
unittest
{
	import std.exception : collectException;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[1] = TaskData(1, "local", "/repo");
	app.tasks[2] = loadedResource(2, 1, "parent");
	app.tasks[3] = loadedResource(3, 1, "repeated");
	app.tasks[4] = loadedResource(4, 2, "repeated");
	auto error = collectException(app.taskResources.indexLoaded());
	assert(error !is null && error.msg == "Duplicate virtual task resource");
}

@("Loaded virtual resources cannot own sessions or use worktrees")
unittest
{
	import std.exception : collectException;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[1] = TaskData(1, "local", "/repo");
	app.tasks[2] = loadedResource(2, 1, "child");

	app.tasks[2].agentSessionId = "native-session";
	auto error = collectException(app.taskResources.indexLoaded());
	assert(error !is null && error.msg == "Virtual task must not own a session or use a worktree");

	app.tasks[2].agentSessionId = "";
	app.tasks[2].worktreeTid = 1;
	error = collectException(app.taskResources.indexLoaded());
	assert(error !is null && error.msg == "Virtual task must not own a session or use a worktree");
}

@("Running virtual resources appear active without becoming restart candidates")
unittest
{
	import std.algorithm : find;

	auto configScratch = TestDir("a");
	auto app = makeResourceTestApp(configScratch.path);
	auto owner = createResourceTestOwner(app);
	auto discovery = claudeResourceDiscovery("child",
		title: "Child", runState: ResourceRunState.running);
	discovery.runId = "child-run";
	auto tid = app.taskResources.allocate(owner, [discovery])[0];
	auto task = &app.tasks[tid];
	auto entry = buildCatalogRow(*task, 0, false, task.projectPath, false);
	assert(entry.status == "active" && entry.isProcessing);
	assert(!entry.alive && !entry.resumable);
	assert(entry.resource_kind == discovery.resource.kind && entry.resource_id == discovery.resource.id);
	auto row = app.persistence.loadTasks().find!(row => row.tid == tid)[0];
	assert(row.status == "completed" && task.status == TaskStatus.completed);
	assert(row.agentSessionId.length == 0 && row.worktreeTid == 0);

	app.taskSessionRunner.resumeInFlightTasks();
	assert(!task.processQueue.alivePending);
	drainNextTicks();
	assert(app.taskSessionRunner.sessionForTask(tid) is null);
}

@("Running Claude and hosted Codex rows block archive; pooled discovery stays idle")
unittest
{
	import cydo.agent.drivers.codex : CodexChildRouteFixture;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.workflow.workspace.archive_manager : ArchiveExecutionPlan;
	import std.typecons : Tuple, tuple;

	auto configScratch = TestDir("a");
	auto app = makeResourceTestApp(configScratch.path);
	Tuple!(int, string)[] errors;
	Tuple!(int, bool)[] writes;
	ArchiveExecutionPlan[] plans;
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: &app.tryGetArchiveTask,
		snapshotTasks: &app.snapshotArchiveTasks,
		tryTaskDir: (int tid, string workspace, string projectPath) => "",
		updateTaskState: &app.updateArchiveTaskState,
		persistArchived: (int tid, bool archived) { writes ~= tuple(tid, archived); },
		sendAsyncError: (Client, int tid, string message) { errors ~= tuple(tid, message); },
		markArchiveQueued: &app.markArchiveQueued,
		pendingBatchParent: (int) => 0,
	), new TreeTurns, (ArchiveExecutionPlan plan) {
		plans ~= plan;
		return resolve(plan.goal);
	});

	auto resource = TaskResource(TaskResourceKind.codex_thread, "child");
	auto discovery = ResourceDiscovery(resource, title: "Child");
	auto pooledOwner = createResourceTestOwner(app);
	auto reader = new CodexChildRouteFixture("reader");
	reader.status(resource.id, "active");
	auto pooledTid = app.taskResources.allocate(pooledOwner, [discovery])[0];
	assert(!app.tasks[pooledTid].isRunning(false));
	app.archiveManager.handleSetArchived(null, pooledTid, true);
	drainNextTicks();
	assert(app.tasks[pooledTid].archived && errors.length == 0);
	writes = null;
	plans = null;

	auto claudeOwner = createResourceTestOwner(app);
	auto claudeTid = app.taskResources.allocate(claudeOwner, [
		ResourceDiscovery(TaskResource(TaskResourceKind.claude_subagent, "claude-child"),
			title: "Claude Child", runState: ResourceRunState.running, toolUseId: "tool", runId: "run")
	])[0];
	auto owner = createResourceTestOwner(app);
	auto f = new CodexChildRouteFixture(app.tasks[owner].agentSessionId);
	app.taskSessionRunner.bindResourceTestOwner(owner, f.owner, f.agent,
		NativeHistoryProfile(AgentDriver.codex));
	f.status(resource.id, "active");
	auto tid = app.taskResources.allocate(owner, [discovery])[0];
	auto entry = buildCatalogRow(app.tasks[tid], 0, false, app.tasks[tid].projectPath, false, Nullable!TaskActionRefusals(app.currentTaskRefusals(app.tasks[tid])));
	assert(entry.status == "active" && entry.isProcessing && !entry.action_refusals.get.fork.isNull);
	foreach (target; [claudeTid, claudeOwner, tid, owner])
	{
		app.archiveManager.handleSetArchived(null, target, true);
		drainNextTicks();
	}
	assert(errors == [
		tuple(claudeTid, format!"Cannot archive: task %d is still running"(claudeTid)),
		tuple(claudeOwner, format!"Cannot archive: task %d is still running"(claudeTid)),
		tuple(tid, format!"Cannot archive: task %d is still running"(tid)),
		tuple(owner, format!"Cannot archive: task %d is still running"(owner))
	], format!"Unexpected archive refusals: %s"(errors));
	assert(writes.length == 0 && plans.length == 0);

	reader.status(resource.id, "idle");
	assert(app.taskResources.allocate(owner, [discovery]) == [tid]);
	assert(app.tasks[tid].isRunning(false));
	f.status(resource.id, "systemError");
	assert(!app.tasks[tid].isRunning(false) && app.tasks[tid].status == TaskStatus.failed);
	foreach (nativeStatus, expected; ["failed": TaskStatus.failed, "interrupted": TaskStatus.completed])
	{
		f.status(resource.id, "active");
		f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"`
			~ nativeStatus ~ `","rootTurnId":"` ~ nativeStatus ~ `"}}}`);
		f.status(resource.id, "idle");
		f.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"`
			~ nativeStatus ~ `","status":"` ~ nativeStatus ~ `"}}}`);
		assert(app.tasks[tid].status == expected);
	}
	f.status(resource.id, "active");
	f.exitAppServer();
	drainNextTicksAndDueTimers();
	assert(!app.tasks[tid].isRunning(false) && app.tasks[tid].resourceNativeRun.hostGone);
	assert(app.tasks[tid].status == TaskStatus.failed);
	import std.algorithm : find;
	assert(app.persistence.loadTasks().find!(row => row.tid == tid)[0].status == "failed");
}

@("Codex bindings survive same-host resume and move existing rows to a new host")
unittest
{
	import cydo.agent.drivers.codex : CodexChildRouteFixture;

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto owner = createResourceTestOwner(app);
	auto resource = TaskResource(TaskResourceKind.codex_thread, "child");
	auto tid = app.taskResources.allocate(owner, [ResourceDiscovery(resource, null, "Child")])[0];
	auto first = new CodexChildRouteFixture(app.tasks[owner].agentSessionId);
	auto second = new CodexChildRouteFixture(app.tasks[owner].agentSessionId);
	auto profile = NativeHistoryProfile(AgentDriver.codex);
	assert(!app.tasks[tid].isRunning(false));
	first.status("child", "active");
	app.taskSessionRunner.bindResourceTestOwner(owner, first.owner, first.agent, profile);
	assert(app.tasks[tid].isRunning(false));
	app.taskSessionRunner.bindResourceTestOwner(owner, first.owner, first.agent, profile);
	first.status("child", "idle");
	assert(!app.tasks[tid].isRunning(false));
	first.status("child", "active");
	assert(app.tasks[tid].isRunning(false));

	app.taskSessionRunner.bindResourceTestOwner(owner, second.owner, second.agent, profile);
	assert(!app.tasks[tid].isRunning(false));
	first.status("child", "systemError");
	assert(app.tasks[tid].status == TaskStatus.completed);
	second.status("child", "active");
	assert(app.tasks[tid].isRunning(false));
	app.taskSessionRunner.taskDeleted(app.tasks[owner]);
	app.tasks.remove(tid);
	second.status("child", "idle");
}

@("A queued session start blocks archiving the task and its ancestor")
unittest
{
	import cydo.workflow.sessions.task_runner : MemoryExitFixture;
	import cydo.workflow.workspace.archive_manager : ArchiveExecutionPlan;
	import std.typecons : Tuple, tuple;

	auto scratch = TestDir("archive-pending-start");
	auto app = makeResourceTestApp(scratch.path);
	auto parent = app.createTask("local", "", "claude");
	auto tid = app.createTask("local", "", "claude");
	app.tasks[tid].parentTid = parent;
	app.persistence.setParentTid(tid, parent);

	auto lifecycle = new MemoryExitFixture(scratch.path, TaskStatus.completed, "", false);
	lifecycle.addTask(tid, TaskStatus.active, "", false);
	app.taskSessionRunner = lifecycle.runner;
	auto queue = lifecycle.tasks[tid].processQueue;
	app.tasks[tid].installProcessQueue(queue);

	Tuple!(int, string)[] errors;
	int[] plans;
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: &app.tryGetArchiveTask,
		snapshotTasks: &app.snapshotArchiveTasks,
		tryTaskDir: (int id, string workspace, string projectPath) => "",
		updateTaskState: &app.updateArchiveTaskState,
		persistArchived: &app.persistence.setArchived,
		sendAsyncError: (Client, int id, string message) { errors ~= tuple(id, message); },
		markArchiveQueued: &app.markArchiveQueued,
		pendingBatchParent: (int) => 0,
	), new TreeTurns, (ArchiveExecutionPlan plan) {
		plans ~= plan.transitionTid;
		return resolve(plan.goal);
	});

	void delegate() release;
	queue.holdLockForTest(ProcessState.Dead)
		.then((void delegate() unlock) { release = unlock; }).ignoreResult();
	drainNextTicks();
	assert(release !is null);
	lifecycle.runner.resumeTask(tid).ignoreResult();
	assert(queue.alivePending && lifecycle.runner.sessionForTask(tid) is null);

	ArchiveTaskSnapshot child;
	assert(app.tryGetArchiveTask(tid, child) && child.running);
	foreach (target; [tid, parent])
	{
		app.archiveManager.handleSetArchived(null, target, true);
		drainNextTicks();
		assert(errors[$ - 1] == tuple(target, format!"Cannot archive: task %d is still running"(tid)));
		assert(!app.tasks[target].archived && !app.tasks[target].archiving);
	}
	assert(errors.length == 2 && plans.length == 0);

	release();
	drainNextTicks();
	assert(lifecycle.agent.sessions.length == 1 && !queue.alivePending);
	lifecycle.agent.sessions[0].exit(0);
	drainNextTicks();
	assert(lifecycle.runner.sessionForTask(tid) is null && !queue.deadPending);

	app.archiveManager.handleSetArchived(null, parent, true);
	drainNextTicks();
	assert(errors.length == 2 && plans == [parent]);
	assert(app.tasks[parent].archived);
}

@("Archiving a virtual resource changes only its archive bit")
unittest
{
	import cydo.workflow.workspace.archive_manager : ArchiveExecutionPlan;
	import std.algorithm : find;
	import std.typecons : Tuple, tuple;

	auto archiveScratch = TestDir("a");
	auto root = archiveScratch.path;
	mkdirRecurse(worktreePathForTaskDir(root));

	auto configScratch = TestDir("a");
	auto app = makeResourceTestApp(configScratch.path);
	ArchiveExecutionPlan[] plans;
	Tuple!(int, string)[] errors;
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: &app.tryGetArchiveTask,
		snapshotTasks: &app.snapshotArchiveTasks,
		tryTaskDir: (int id, string workspace, string projectPath) => root,
		updateTaskState: &app.updateArchiveTaskState,
		persistArchived: &app.persistence.setArchived,
		sendAsyncError: (Client, int tid, string message) { errors ~= tuple(tid, message); },
		markArchiveQueued: &app.markArchiveQueued,
		pendingBatchParent: (int) => 0,
	), new TreeTurns, (ArchiveExecutionPlan plan) {
		plans ~= plan;
		return resolve(plan.goal);
	});

	auto owner = createResourceTestOwner(app, "local", "/repo");
	auto session = new GatedSubmissionSession;
	class ArchiveTestRunner : TaskSessionRunner
	{
		SessionBinding binding;
		this()
		{
			super(withTestAdmissionDefaults(TaskSessionRunnerHost(getTask: &app.lookupTask,
				taskAgent: &app.taskAgent)));
			binding = SessionBinding(session, new ClaudeCodeAgent);
		}
		override SessionBinding* sessionBinding(int tid)
		{
			return tid == owner ? &binding : null;
		}
	}
	app.taskSessionRunner = new ArchiveTestRunner;
	enum sessionId = "running-owner";
	app.tasks[owner].agentSessionId = sessionId;
	app.persistence.setAgentSessionId(owner, sessionId);
	app.tasks[owner].worktreeTid = owner;
	app.persistence.setWorktreeTid(owner, owner);
	auto processQueue = new TaskProcessQueue(
		delegate Promise!ProcessState(ProcessState) { assert(0, "Resource archive changed the owner's process goal"); },
		ProcessState.Alive);
	app.tasks[owner].installProcessQueue(processQueue);
	app.archiveManager.handleSetArchived(null, owner, true);
	drainNextTicks();
	assert(errors == [tuple(owner, format!"Cannot archive: task %d is still running"(owner))]);
	errors = null;
	assert(!app.tasks[owner].archived && !app.tasks[owner].archiving);
	assert(plans.length == 0);
	auto discovery = claudeResourceDiscovery("child",
		title: "Child", runState: ResourceRunState.missing);
	auto tid = app.taskResources.allocate(owner, [discovery])[0];
	auto task = &app.tasks[tid];
	assert(task.agentSessionId.length == 0 && task.worktreeTid == 0);

	foreach (ownerArchived; [false, true])
	{
		app.tasks[owner].archived = ownerArchived;
		app.persistence.setArchived(owner, ownerArchived);
		foreach (archived; [true, false])
		{
			app.archiveManager.handleSetArchived(null, tid, archived);
			drainNextTicks();
			assert(task.archived == archived && !task.archiving);
			assert(app.tasks[owner].archived == ownerArchived && !app.tasks[owner].archiving);
			auto rows = app.persistence.loadTasks();
			auto row = rows.find!(row => row.tid == tid)[0];
			assert(row.archived == archived && row.agentSessionId.length == 0 && row.worktreeTid == 0);
			auto ownerRow = rows.find!(row => row.tid == owner)[0];
			assert(ownerRow.archived == ownerArchived && ownerRow.agentSessionId == sessionId);
			assert(ownerRow.worktreeTid == owner && app.tasks[owner].worktreeTid == owner);
			assert(exists(worktreePathForTaskDir(root)));
			assert(app.tasks[owner].agentSessionId == sessionId);
			assert(app.tasks[owner].processQueue is processQueue && !processQueue.deadPending && !processQueue.alivePending);
			assert(app.taskSessionRunner.sessionForTask(tid) is null);
			assert(app.taskSessionRunner.sessionForTask(owner) is session && session.alive);
		}
	}

	assert(errors.length == 0);
	assert(plans.length == 4);
	foreach (plan; plans)
	{
		assert(plan.transitionTid == tid && plan.rootTid == owner);
		assert(plan.ops.length == 0 && plan.cleanupTmpPath.length == 0);
	}
}

@("First observed nested revival discovers its ancestors before any owner history load")
unittest
{
	import cydo.foundation.text.jsonl : jsonlRows;
	import std.array : array;
	import std.uuid : randomUUID;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	fixture.configureInitialSubmission(root);
	enum sessionId = "a2da1062-38b2-432a-8b54-f39ce9259971";
	enum parentId = "a1d9b13e52d65fce9";
	enum childId = "a3663792fbd53334f";
	app.projectRepos.admitBeforeLoop([root]);
	app.tasks[owner].projectPath = root;
	app.tasks[owner].agentName = "claude";
	app.tasks[owner].agentSessionId = sessionId;
	auto agent = new ResourceSnapshotPathTestAgent;
	app.runtimeState.testAgentsByName["claude"] = agent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
	));
	auto session = new ClaudeCodeSession(SessionConfig.init, sessionId);
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent,
		NativeHistoryProfile(AgentDriver.claude, root));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		subscribers: (int) => cast(Client[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		sendToSubscribed: &app.clientHub.sendToSubscribed,
	));
	bool discover(ref ResourceDiscovery discovery) { return app.taskResources.discoverLive(owner, discovery); }
	session.onResourceDiscovered = &discover;

	auto ownerPath = buildPath(root, sessionId ~ "-.jsonl");
	write(ownerPath, "");
	auto sidecarPath = buildPath(root, sessionId ~ "-", "subagents");
	mkdirRecurse(sidecarPath);
	write(buildPath(sidecarPath, "agent-" ~ childId ~ ".meta.json"),
		`{"parentAgentId":"a1d9b13e52d65fce9","description":"test subtask","agentType":"general-purpose","toolUseId":"toolu_mock_00002","finished":true}`);
	enum capture = import("claude-virtual/nested-revival-lifecycle.jsonl");
	auto frames = capture.jsonlRows.array;
	auto originalLength = app.tasks[owner].history.length;
	assert(owner !in app.taskResources.testIndex);
	session.translateTestLine(frames[3]);
	session.translateTestLine(frames[$ - 1]);
	assert(owner !in app.taskResources.testIndex);
	assert(app.tasks[owner].history.length == originalLength + 1);
	@JSONPartial static struct MirrorProbe { JSONFragment[] entries; }
	assert(app.tasks[owner].history.rawAt(originalLength)
		== jsonParse!MirrorProbe(frames[$ - 1]).entries[0].json);

	write(buildPath(sidecarPath, "agent-" ~ parentId ~ ".meta.json"),
		`{"description":"Parent","agentType":"general-purpose","toolUseId":"parent-launch","finished":true}`);
	session = new ClaudeCodeSession(SessionConfig.init, sessionId);
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent,
		NativeHistoryProfile(AgentDriver.claude, root));
	session.onResourceDiscovered = &discover;
	foreach (line; frames[3 .. $])
		session.translateTestLine(line);
	auto resources = app.taskResources.testIndex[owner];
	assert(resources.length == 2);
	auto parent = resources[TaskResource(TaskResourceKind.claude_subagent, parentId)];
	auto child = resources[TaskResource(TaskResourceKind.claude_subagent, childId)];
	assert(app.tasks[parent].parentTid == owner && app.tasks[child].parentTid == parent);
	assert(app.tasks[child].resourceRunState == ResourceRunState.finished);

	enum orphan = `{"parentAgentId":"missing","description":"Orphan","agentType":"general-purpose","toolUseId":"orphan-launch"}`;
	write(buildPath(sidecarPath, "agent-orphan.meta.json"), orphan);
	write(buildPath(sidecarPath, "agent-sibling.meta.json"),
		`{"description":"Sibling","agentType":"general-purpose","toolUseId":"sibling-launch"}`);
	auto access = app.resolveTaskHistory(owner).requireAccess();
	app.taskResources.discover(owner, access.agent.discoverResources(access, null),
		ResourceDiscoveryOrigin.historyReplay);
	resources = app.taskResources.testIndex[owner];
	assert(resources.length == 3);
	auto sibling = resources[TaskResource(TaskResourceKind.claude_subagent, "sibling")];
	assert(app.tasks[sibling].parentTid == owner);
	assert(app.tasks[owner].history.length == originalLength + 2);
	assert(app.tasks[owner].history.rawAt(originalLength + 1) == orphan);
}

@("Live resource discovery stamps new rows and leaves ancestors and existing rows untouched")
unittest
{
	import std.algorithm : find;
	import std.datetime : Clock, SysTime;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	fixture.configureInitialSubmission(root);
	enum sessionId = "a2da1062-38b2-432a-8b54-f39ce9259971";
	enum parentId = "a1d9b13e52d65fce9";
	enum childId = "a3663792fbd53334f";
	enum unknownId = "a0000000000000000";
	app.projectRepos.admitBeforeLoop([root]);
	app.tasks[owner].projectPath = root;
	app.tasks[owner].agentName = "claude";
	app.tasks[owner].agentSessionId = sessionId;
	auto agent = new ResourceSnapshotPathTestAgent;
	app.runtimeState.testAgentsByName["claude"] = agent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent,
		NativeHistoryProfile(AgentDriver.claude, root));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		subscribers: (int) => cast(Client[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		sendToSubscribed: &app.clientHub.sendToSubscribed,
	));

	auto ownerPath = buildPath(root, sessionId ~ "-.jsonl");
	write(ownerPath, "");
	auto sidecarPath = buildPath(root, sessionId ~ "-", "subagents");
	mkdirRecurse(sidecarPath);
	enum parentStart = "2026-11-29T10:00:00.000Z";
	enum parentEnd = "2026-11-29T10:02:00.000Z";
	write(buildPath(sidecarPath, "agent-" ~ parentId ~ ".meta.json"),
		`{"description":"Parent","agentType":"general-purpose","toolUseId":"parent-launch","finished":true}`);
	write(buildPath(sidecarPath, "agent-" ~ parentId ~ ".jsonl"),
		`{"type":"user","timestamp":"` ~ parentStart ~ `","message":{"role":"user","content":"parent"}}` ~ "\n"
		~ `{"type":"assistant","timestamp":"` ~ parentEnd ~ `","message":{"role":"assistant","content":"done"}}` ~ "\n");
	write(buildPath(sidecarPath, "agent-" ~ childId ~ ".meta.json"),
		`{"parentAgentId":"` ~ parentId ~ `","description":"Child","agentType":"general-purpose","toolUseId":"child-launch"}`);
	write(buildPath(sidecarPath, "agent-" ~ unknownId ~ ".meta.json"),
		`{"description":"Unknown","agentType":"general-purpose","toolUseId":"unknown-launch","finished":true}`);

	auto liveChild = ResourceDiscovery(
		resource: TaskResource(TaskResourceKind.claude_subagent, childId),
		title: "Child",
		runState: ResourceRunState.running,
		runId: "run-1",
	);
	const before = Clock.currStdTime;
	assert(app.taskResources.discoverLive(owner, liveChild));
	const after = Clock.currStdTime;

	auto resources = app.taskResources.testIndex[owner];
	const parentTid = resources[TaskResource(TaskResourceKind.claude_subagent, parentId)];
	const childTid = resources[TaskResource(TaskResourceKind.claude_subagent, childId)];
	auto rows = app.persistence.loadTasks();
	auto parentRow = rows.find!(row => row.tid == parentTid)[0];
	auto childRow = rows.find!(row => row.tid == childTid)[0];

	const expectedParentStart = SysTime.fromISOExtString(parentStart).stdTime;
	const expectedParentEnd = SysTime.fromISOExtString(parentEnd).stdTime;
	assert(app.tasks[childTid].createdAt == app.tasks[childTid].lastActive);
	assert(app.tasks[childTid].createdAt >= before && app.tasks[childTid].createdAt <= after);
	assert(childRow.createdAt == app.tasks[childTid].createdAt && childRow.lastActive == app.tasks[childTid].lastActive);
	assert(app.tasks[parentTid].createdAt == expectedParentStart && app.tasks[parentTid].lastActive == expectedParentEnd);
	assert(parentRow.createdAt == expectedParentStart && parentRow.lastActive == expectedParentEnd);

	// Live revival of an existing row with unknown timestamps leaves it at 0/0.
	const unknownTid = app.taskResources.allocate(owner, [
		ResourceDiscovery(
			resource: TaskResource(TaskResourceKind.claude_subagent, unknownId),
			title: "Unknown",
			toolUseId: "unknown-launch",
		),
	])[0];
	auto reviveUnknown = ResourceDiscovery(
		resource: TaskResource(TaskResourceKind.claude_subagent, unknownId),
		title: "Unknown",
		runState: ResourceRunState.running,
		toolUseId: "unknown-launch",
		runId: "run-2",
	);
	assert(app.taskResources.discoverLive(owner, reviveUnknown));
	rows = app.persistence.loadTasks();
	auto unknownRow = rows.find!(row => row.tid == unknownTid)[0];
	assert(app.tasks[unknownTid].createdAt == 0 && app.tasks[unknownTid].lastActive == 0);
	assert(unknownRow.createdAt == 0 && unknownRow.lastActive == 0);
}

@("Live child sidecar scan refills a migrated 0/0 parent from its transcript")
unittest
{
	import std.algorithm : find;
	import std.datetime : Clock, SysTime;

	auto scratch = TestDir("sidecar-refill");
	auto root = scratch.path;
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	fixture.configureInitialSubmission(root);
	enum sessionId = "b2da1062-38b2-432a-8b54-f39ce9259971";
	enum parentId = "b1d9b13e52d65fce9";
	enum childId = "b3663792fbd53334f";
	app.projectRepos.admitBeforeLoop([root]);
	app.tasks[owner].projectPath = root;
	app.tasks[owner].agentName = "claude";
	app.tasks[owner].agentSessionId = sessionId;
	auto agent = new ResourceSnapshotPathTestAgent;
	app.runtimeState.testAgentsByName["claude"] = agent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent,
		NativeHistoryProfile(AgentDriver.claude, root));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		subscribers: (int) => cast(Client[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		sendToSubscribed: &app.clientHub.sendToSubscribed,
	));

	// Pre-existing failed parent with 0/0 timestamps (as after Migration 44 and a restart).
	const parentTid = app.taskResources.allocate(owner, [
		ResourceDiscovery(
			resource: TaskResource(TaskResourceKind.claude_subagent, parentId),
			title: "Parent",
			toolUseId: "parent-launch",
		),
	])[0];
	app.persistence.setStatus(parentTid, TaskStatus.failed);
	app.tasks[parentTid].status = TaskStatus.failed;
	assert(app.tasks[parentTid].createdAt == 0 && app.tasks[parentTid].lastActive == 0);

	auto ownerPath = buildPath(root, sessionId ~ "-.jsonl");
	write(ownerPath, "");
	auto sidecarPath = buildPath(root, sessionId ~ "-", "subagents");
	mkdirRecurse(sidecarPath);
	enum parentStart = "2026-11-29T10:00:00.000Z";
	enum parentEnd = "2026-11-29T10:02:00.000Z";
	write(buildPath(sidecarPath, "agent-" ~ parentId ~ ".meta.json"),
		`{"description":"Parent","agentType":"general-purpose","toolUseId":"parent-launch","finished":true}`);
	write(buildPath(sidecarPath, "agent-" ~ parentId ~ ".jsonl"),
		`{"type":"user","timestamp":"` ~ parentStart ~ `","message":{"role":"user","content":"parent"}}` ~ "\n"
		~ `{"type":"assistant","timestamp":"` ~ parentEnd ~ `","message":{"role":"assistant","content":"done"}}` ~ "\n");
	write(buildPath(sidecarPath, "agent-" ~ childId ~ ".meta.json"),
		`{"parentAgentId":"` ~ parentId ~ `","description":"Child","agentType":"general-purpose","toolUseId":"child-launch"}`);

	auto liveChild = ResourceDiscovery(
		resource: TaskResource(TaskResourceKind.claude_subagent, childId),
		title: "Child",
		runState: ResourceRunState.running,
		runId: "run-1",
	);
	const before = Clock.currStdTime;
	assert(app.taskResources.discoverLive(owner, liveChild));
	const after = Clock.currStdTime;

	const childTid = app.taskResources.testIndex[owner][TaskResource(TaskResourceKind.claude_subagent, childId)];
	const expectedParentStart = SysTime.fromISOExtString(parentStart).stdTime;
	const expectedParentEnd = SysTime.fromISOExtString(parentEnd).stdTime;
	auto rows = app.persistence.loadTasks();
	auto parentRow = rows.find!(r => r.tid == parentTid)[0];
	auto childRow = rows.find!(r => r.tid == childTid)[0];

	assert(app.tasks[parentTid].parentTid == owner);
	assert(app.tasks[parentTid].status == TaskStatus.failed && parentRow.status == TaskStatus.failed);
	assert(app.tasks[parentTid].createdAt == expectedParentStart && app.tasks[parentTid].lastActive == expectedParentEnd);
	assert(parentRow.createdAt == expectedParentStart && parentRow.lastActive == expectedParentEnd);
	assert(app.tasks[childTid].parentTid == parentTid);
	assert(app.tasks[childTid].createdAt == app.tasks[childTid].lastActive);
	assert(app.tasks[childTid].createdAt >= before && app.tasks[childTid].createdAt <= after);
	assert(childRow.createdAt == app.tasks[childTid].createdAt && childRow.lastActive == app.tasks[childTid].lastActive);
}

@("Live child discovery refills an indexed grandparent from its own sidecar")
unittest
{
	import std.algorithm : find;
	import std.datetime : SysTime;

	auto scratch = TestDir("grandparent-sidecar-refill");
	auto root = scratch.path;
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	fixture.configureInitialSubmission(root);
	enum sessionId = "b2da1062-38b2-432a-8b54-f39ce9259971";
	enum grandparentId = "ac71a97331973ae4";
	enum parentId = "b1d9b13e52d65fce9";
	enum childId = "b3663792fbd53334f";
	app.projectRepos.admitBeforeLoop([root]);
	app.tasks[owner].projectPath = root;
	app.tasks[owner].agentName = "claude";
	app.tasks[owner].agentSessionId = sessionId;
	auto agent = new ResourceSnapshotPathTestAgent;
	app.runtimeState.testAgentsByName["claude"] = agent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent,
		NativeHistoryProfile(AgentDriver.claude, root));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		clientConnected: &app.clientHub.isConnected,
		subscribers: (int) => cast(Client[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,

		sendToSubscribed: &app.clientHub.sendToSubscribed,
	));

	auto grandparent = claudeResourceDiscovery(grandparentId, title: "Grandparent");
	auto parent = claudeResourceDiscovery(parentId, title: "Parent");
	parent.parentId = grandparentId;
	parent.createdAt = 100;
	parent.lastActive = 200;
	auto indexed = app.taskResources.allocate(owner, [grandparent, parent]);
	const grandparentTid = indexed[0], parentTid = indexed[1];
	assert(app.tasks[grandparentTid].createdAt == 0 && app.tasks[grandparentTid].lastActive == 0);
	assert(app.tasks[parentTid].parentTid == grandparentTid);

	write(buildPath(root, sessionId ~ "-.jsonl"), "");
	auto sidecars = buildPath(root, sessionId ~ "-", "subagents");
	mkdirRecurse(sidecars);
	enum started = "2026-11-29T10:00:00.000Z";
	enum ended = "2026-11-29T10:02:00.000Z";
	auto stem = buildPath(sidecars, "agent-" ~ grandparentId);
	write(stem ~ ".meta.json",
		`{"description":"Grandparent","agentType":"general-purpose","toolUseId":"` ~ grandparent.toolUseId ~ `"}`);
	write(stem ~ ".jsonl",
		`{"type":"user","timestamp":"` ~ started ~ `","message":{"role":"user","content":"grandparent"}}` ~ "\n"
		~ `{"type":"assistant","timestamp":"` ~ ended ~ `","message":{"role":"assistant","content":"done"}}` ~ "\n");
	write(buildPath(sidecars, "agent-" ~ childId ~ ".meta.json"),
		`{"parentAgentId":"` ~ parentId ~ `","description":"Child","toolUseId":"child-launch"}`);

	auto live = ResourceDiscovery(
		resource: TaskResource(TaskResourceKind.claude_subagent, childId),
		runState: ResourceRunState.running,
		runId: "child-run",
	);
	assert(app.taskResources.discoverLive(owner, live));
	const childTid = app.taskResources.testIndex[owner][live.resource];
	assert(app.tasks[childTid].parentTid == parentTid);
	assert(app.tasks[parentTid].parentTid == grandparentTid);
	assert(app.tasks[parentTid].createdAt == 100 && app.tasks[parentTid].lastActive == 200);
	const expectedStart = SysTime.fromISOExtString(started).stdTime;
	const expectedEnd = SysTime.fromISOExtString(ended).stdTime;
	assert(app.tasks[grandparentTid].createdAt == expectedStart && app.tasks[grandparentTid].lastActive == expectedEnd);
	auto row = app.persistence.loadTasks().find!(row => row.tid == grandparentTid)[0];
	assert(row.createdAt == expectedStart && row.lastActive == expectedEnd);
}

@("Live sidecar scan refills a migrated 0/0 triggering subagent from its transcript")
unittest
{
	import std.algorithm : find;
	import std.datetime : SysTime;

	auto scratch = TestDir("sidecar-trigger-refill");
	auto root = scratch.path;
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	fixture.configureInitialSubmission(root);
	enum sessionId = "c2da1062-38b2-432a-8b54-f39ce9259971";
	enum subId = "c1d9b13e52d65fce9";
	app.projectRepos.admitBeforeLoop([root]);
	app.tasks[owner].projectPath = root;
	app.tasks[owner].agentName = "claude";
	app.tasks[owner].agentSessionId = sessionId;
	auto agent = new ResourceSnapshotPathTestAgent;
	app.runtimeState.testAgentsByName["claude"] = agent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent,
		NativeHistoryProfile(AgentDriver.claude, root));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		subscribers: (int) => cast(Client[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		sendToSubscribed: &app.clientHub.sendToSubscribed,
	));

	// Pre-existing subagent with 0/0 timestamps (as after Migration 44).
	const subTid = app.taskResources.allocate(owner, [
		ResourceDiscovery(
			resource: TaskResource(TaskResourceKind.claude_subagent, subId),
			title: "Parent",
			toolUseId: "parent-launch",
		),
	])[0];
	assert(app.tasks[subTid].createdAt == 0 && app.tasks[subTid].lastActive == 0);

	auto ownerPath = buildPath(root, sessionId ~ "-.jsonl");
	write(ownerPath, "");
	auto sidecarPath = buildPath(root, sessionId ~ "-", "subagents");
	mkdirRecurse(sidecarPath);
	enum subStart = "2026-11-29T10:00:00.000Z";
	enum subEnd = "2026-11-29T10:02:00.000Z";
	write(buildPath(sidecarPath, "agent-" ~ subId ~ ".meta.json"),
		`{"description":"Parent","agentType":"general-purpose","toolUseId":"parent-launch","finished":true}`);
	write(buildPath(sidecarPath, "agent-" ~ subId ~ ".jsonl"),
		`{"type":"user","timestamp":"` ~ subStart ~ `","message":{"role":"user","content":"parent"}}` ~ "\n"
		~ `{"type":"assistant","timestamp":"` ~ subEnd ~ `","message":{"role":"assistant","content":"done"}}` ~ "\n");

	// Live notification without toolUseId triggers a sidecar scan on the existing subagent itself.
	auto revival = ResourceDiscovery(
		resource: TaskResource(TaskResourceKind.claude_subagent, subId),
		title: "Parent",
		runState: ResourceRunState.running,
		runId: "parent-revival",
	);
	assert(app.taskResources.discoverLive(owner, revival));
	assert(revival.toolUseId == "parent-launch");
	assert(revival.createdAt == 0 && revival.lastActive == 0);

	const expectedStart = SysTime.fromISOExtString(subStart).stdTime;
	const expectedEnd = SysTime.fromISOExtString(subEnd).stdTime;
	auto row = app.persistence.loadTasks().find!(r => r.tid == subTid)[0];
	assert(app.tasks[subTid].parentTid == owner);
	assert(app.tasks[subTid].createdAt == expectedStart && app.tasks[subTid].lastActive == expectedEnd);
	assert(row.createdAt == expectedStart && row.lastActive == expectedEnd);
}

@("Live Claude discovery skips unrelated sibling transcripts")
unittest
{
	auto scratch = TestDir("live-sidecar-lookup");
	auto root = scratch.path;
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	fixture.configureInitialSubmission(root);
	enum sessionId = "c2da1062-38b2-432a-8b54-f39ce9259971";
	app.projectRepos.admitBeforeLoop([root]);
	app.tasks[owner].projectPath = root;
	app.tasks[owner].agentName = "claude";
	app.tasks[owner].agentSessionId = sessionId;
	auto profile = NativeHistoryProfile(AgentDriver.claude, root);
	static final class SidecarScanProbe : ClaudeCodeAgent
	{
		size_t scans;

		override ResourceDiscovery[] discoverResources(const ref HistoryAccess owner, string content)
		{
			++scans;
			return super.discoverResources(owner, content);
		}
	}
	auto agent = new SidecarScanProbe;
	app.runtimeState.testAgentsByName["claude"] = agent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent, profile);

	auto projectDir = buildPath(root, "projects", "test-project");
	auto ownerPath = buildPath(projectDir, sessionId ~ ".jsonl");
	auto sidecarDir = buildPath(projectDir, sessionId, "subagents");
	mkdirRecurse(sidecarDir);
	write(ownerPath, "");
	prepareHistoryIndexForTest(agent, profile);
	agent.registerHistoryPath(sessionId, ownerPath, profile);
	foreach (i; 0 .. 64)
	{
		auto stem = buildPath(sidecarDir, format!"agent-b%02x"(i));
		write(stem ~ ".meta.json", format!`{"agentType":"Explore","toolUseId":"sibling-%d"}`(i));
	}
	// A full sidecar scan would open this transcript and fail.
	mkdirRecurse(buildPath(sidecarDir, "agent-b00.jsonl"));

	enum target = TaskResource(TaskResourceKind.claude_subagent, "a1");
	write(buildPath(sidecarDir, "agent-a1.meta.json"),
		`{"description":"Target","agentType":"Explore","toolUseId":"target-launch"}`);
	auto live = ResourceDiscovery(resource: target, runState: ResourceRunState.running, runId: "target-run");
	auto discovered = app.taskResources.discoverLive(owner, live);
	assert(agent.scans == 0, "Live discovery must not start a full sidecar scan");
	assert(discovered);
	assert(live.title == "Target" && live.toolUseId == "target-launch");
	auto indexed = app.taskResources.testIndex[owner];
	assert(indexed.length == 1);
	auto created = &app.tasks[indexed[target]];
	assert(created.parentTid == owner && created.resourceToolUseId == "target-launch");
}

@("Nested Claude transcript rows wait for allocation and preserve native order")
unittest
{
	import cydo.foundation.text.jsonl : jsonlRows;
	import std.algorithm : map;
	import std.array : array;
	import std.json : JSONValue, parseJSON;

	enum capture = import("claude-virtual/nested-premetadata-capture.jsonl");
	auto frames = capture.jsonlRows.array;
	@JSONPartial static struct StartProbe
	{
		string session_id;
		string parent_task_id;
		string task_id;
		string run_id;
	}
	@JSONPartial static struct MirrorProbe { JSONFragment[] entries; }
	auto start = jsonParse!StartProbe(frames[0]);
	auto beforeMetadata = jsonParse!MirrorProbe(frames[1]).entries.map!(row => parseJSON(row.json)).array;
	auto metadata = jsonParse!MirrorProbe(frames[2]).entries[0].json;
	auto resource = TaskResource(TaskResourceKind.claude_subagent, start.task_id);
	auto ancestor = TaskResource(TaskResourceKind.claude_subagent, start.parent_task_id);
	auto terminal = `{"type":"system","subtype":"task_notification","status":"completed","task_id":`
		~ toJson(start.task_id) ~ `,"run_id":` ~ toJson(start.run_id) ~ "}";

	foreach (mode; ["metadata", "sidecar", "owner exit", "missing sidecar"])
	{
		auto scratch = TestDir("a");
		auto root = scratch.path;
		auto fixture = new GatedSubmissionFixture(":memory:", root);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto owner = fixture.tid;
		auto sidecars = buildPath(root, start.session_id ~ "-", "subagents");
		mkdirRecurse(sidecars);
		fixture.configureInitialSubmission(root);
		app.projectRepos.admitBeforeLoop([root]);
		app.tasks[owner].projectPath = root;
		app.tasks[owner].agentName = "claude";
		app.tasks[owner].agentSessionId = start.session_id;
		auto agent = new ResourceSnapshotPathTestAgent;
		app.runtimeState.testAgentsByName["claude"] = agent;
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: &app.lookupTask,
			taskAgent: &app.taskAgent,
			currentConfig: () => &app.runtimeState.testConfig(),
			taskTypeCatalog: app.taskTypeCatalog,
		));
		app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent,
			NativeHistoryProfile(AgentDriver.claude, root));
		app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			sendTo: &app.clientHub.sendTo,
			sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
			clientConnected: &app.clientHub.isConnected,
			subscribers: (int) => cast(Client[]) null,
			getTask: &app.lookupTask,
			resolveTaskHistory: &app.resolveTaskHistory,
			sendToSubscribed: &app.clientHub.sendToSubscribed,
		));
		write(buildPath(root, start.session_id ~ "-.jsonl"), "");
		write(buildPath(sidecars, "agent-" ~ start.parent_task_id ~ ".meta.json"),
			`{"description":"Parent","agentType":"general-purpose","toolUseId":"parent-launch"}`);
		if (mode == "sidecar" || mode == "owner exit")
			write(buildPath(sidecars, "agent-" ~ start.task_id ~ ".meta.json"), metadata);

		auto session = new ClaudeCodeSession(SessionConfig.init, start.session_id);
		session.onResourceDiscovered = (ref ResourceDiscovery discovery) =>
			app.taskResources.discoverLive(owner, discovery);
		JSONValue[] routed;
		session.onResourceRows = (TaskResource target, string[] rows) {
			assert(target == resource && owner in app.taskResources.testIndex);
			auto resources = app.taskResources.testIndex[owner];
			auto child = resources[resource];
			assert(app.tasks[child].parentTid == resources[ancestor]);
			assert(app.tasks[child].resourceToolUseId == "toolu_mock_00002");
			assert(app.tasks[child].resourceRunState == ResourceRunState.running);
			routed ~= rows.map!(row => parseJSON(row)).array;
		};

		auto originalLength = app.tasks[owner].history.length;
		session.translateTestLine(frames[0]);
		session.translateTestLine(frames[1]);
		assert(owner !in app.taskResources.testIndex && !routed.length);
		if (mode == "metadata")
		{
			session.translateTestLine(frames[2]);
			assert(routed == beforeMetadata ~ parseJSON(metadata));
		}
		else if (mode == "owner exit")
		{
			session.finishTestResourceRows();
			assert(routed == beforeMetadata);
		}
		else
		{
			session.translateTestLine(terminal);
			if (mode == "sidecar")
			{
				assert(routed == beforeMetadata);
				assert(app.tasks[app.taskResources.testIndex[owner][resource]].resourceRunState == ResourceRunState.finished);
			}
			else
			{
				assert(!routed.length && owner !in app.taskResources.testIndex);
				assert(app.tasks[owner].history.length == originalLength + 1);
				assert(parseJSON(app.tasks[owner].history.rawAt(originalLength)) == beforeMetadata[0]);
			}
		}
	}
}

@("Resource snapshots publish missing history across owner agent changes")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	scope (success) app.taskList.publisher.flush();
	auto owner = fixture.tid;
	app.clientHub.unsubscribeAll(owner);
	fixture.configureInitialSubmission(root);
	app.projectRepos.admitBeforeLoop([root]);
	app.tasks[owner].projectPath = root;
	app.tasks[owner].agentName = "claude";
	app.tasks[owner].taskType = "blank";
	app.tasks[owner].taskType = "blank";
	app.tasks[owner].agentSessionId = "owner-session";
	app.runtimeState.testAgentsByName["claude"] = new ResourceSnapshotAgentChangeTestAgent;
	app.runtimeState.testConfig.sandbox = SandboxConfig(
		isolate_filesystem: SetInfo!bool(false),
		isolate_processes: SetInfo!bool(false),
		isolate_environment: SetInfo!bool(false),
	);
	app.runtimeState.testConfig.sandbox.env["HOME"] = root;
	app.runtimeState.testConfig.agents["claude"].sandbox.env["CLAUDE_CONFIG_DIR"] = root;
	app.runtimeState.testConfig.agents["alternate"] = app.runtimeState.testConfig.agents["claude"];
	auto alternate = new ResourceSnapshotAgentChangeTestAgent;
	alternate.omitResourceHistory = true;
	app.runtimeState.testAgentsByName["alternate"] = alternate;
	mkdirRecurse(buildPath(root, "projects"));
	write(buildPath(root, "projects", "owner-session.jsonl"), "");
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentAgentScopeHost: () => app.runtimeState.agentScopeHost,
		taskTypeCatalog: app.taskTypeCatalog,
	));
	auto tid = app.persistence.createTask();
	auto task = loadedResource(tid, owner, "before-undo");
	task.resource = typeof(task.resource)(TaskResourceKind.claude_subagent, task.resource.id);
	task.agentName = "claude";
	app.taskResources.testIndex[owner] = [task.resource: tid];
	app.tasks[tid] = move(task);

	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		subscribers: (int) => cast(Client[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
	));

	auto writer = new TestWebSocket;
	scope (exit) writer.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, writer);

	// A missing Claude resource publishes the typed flag even before a switch.
	assert(app.historyPipeline.resolveResource(tid).kind == TaskHistoryResolutionKind.missingResource);
	TestCatalogPublication resourceUpdate()
	{
		app.taskList.publisher.flush();
		foreach_reverse (frame; fixture.socket.sent)
			if (jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
			{
				auto update = jsonParse!TestCatalogPublication(frame);
				if (update.task.tid == tid)
					return update;
			}
		assert(0, "Expected a resource catalog update");
	}
	auto update = resourceUpdate();
	assert(update.task.tid == tid && update.task.resource_missing);

	auto path = buildPath(root, "owner-session-before-undo.jsonl");
	write(path, "");
	assert(app.historyPipeline.resolveResource(tid).requireAccess().path == path);
	update = resourceUpdate();
	assert(update.task.tid == tid && !update.task.resource_missing);
	assert(update.task.action_refusals.get.manage.isNull
		&& !update.task.action_refusals.get.fork.isNull && !update.task.action_refusals.get.send.isNull);

	app.taskSettings.setAgentName(writer.client, WsMessage(tid: owner, agent_name: "alternate",
		correlation_id: "agent-change"));
	assert(app.tasks[owner].agentName == "alternate", toJson(writer.sent));
	assert(app.historyPipeline.resolveResource(tid).kind == TaskHistoryResolutionKind.missingResource);
	update = resourceUpdate();
	assert(update.task.tid == tid && update.task.resource_missing);
	assert(update.task.action_refusals.get.manage.isNull
		&& !update.task.action_refusals.get.fork.isNull && !update.task.action_refusals.get.send.isNull);

	app.taskSettings.setAgentName(writer.client, WsMessage(tid: owner, agent_name: "claude",
		correlation_id: "agent-change"));
	assert(app.tasks[owner].agentName == "claude", toJson(writer.sent));
	assert(app.historyPipeline.resolveResource(tid).requireAccess().path == path);
	update = resourceUpdate();
	assert(update.task.tid == tid && !update.task.resource_missing);
	assert(update.task.action_refusals.get.manage.isNull
		&& !update.task.action_refusals.get.fork.isNull && !update.task.action_refusals.get.send.isNull);
}

@("Resource history requests replace missing and displaced owner lineages")
unittest
{
	import cydo.workflow.history.jsonl_tracker : ClaudeLaunchBaseline;
	import cydo.agent.contract : HistoryReplay, PersistedHistoryBoundary, ResourceLiveState;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.algorithm : any;
	import std.file : remove, setAttributes;
	import std.uuid : randomUUID;

	class ResourceReplayAgent : ResourceSnapshotAgentChangeTestAgent
	{
		void delegate() duringRead;
		void delegate() duringPath;
		void delegate(string) duringRow;
		void delegate() duringFlush;
		bool throwInTail;
		bool emitStopOnFlush;

		override string historyPath(string sessionId, const ref NativeHistoryProfile profile,
			HistoryTarget target = HistoryTarget.init)
		{
			if (duringPath !is null)
				duringPath();
			return super.historyPath(sessionId, profile, target);
		}

		override bool isHistoryPrompt(string line) { return false; }

		override bool[int] inactiveHistoryLines(string content, string path = null, HistoryTarget target = HistoryTarget.init)
		{
			assert(!target.isSession);
			return null;
		}

		override PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string content, int lineOffset = 0)
		{
			if (throwInTail)
				throw new Exception("Boundary extraction failed");
			return super.extractPersistedHistoryBoundaries(content, lineOffset);
		}
		override HistoryReplay createHistoryReplay(HistoryTarget target = HistoryTarget.init)
		{
			assert(!target.isSession);
			bool sawRow;
			return HistoryReplay(
				(string row, int line) {
					sawRow = true;
					if (duringRead !is null)
						duringRead();
					if (duringRow !is null)
						duringRow(row);
					return [TranslatedEvent(row, row)];
				},
				() => cast(TranslatedEvent[]) null,
				throwInTail ? null : {
					if (duringFlush !is null)
						duringFlush();
					if (emitStopOnFlush && sawRow)
					{
						sawRow = false;
						return [TranslatedEvent(`{"type":"turn/stop"}`, null)];
					}
					return cast(TranslatedEvent[]) null;
				});
		}
	}

	foreach (scenario; ["rediscovery", "exit", "unavailable", "explicit-missing", "in-flight exit", "queued exit",
		"vanishing", "recreated", "read error", "translation error", "unopened", "native-start", "config reload",
		"resolver failure", "waiter failure", "buffer failure", "flush failure", "tail failure",
		"run-state recovery", "unreadable", "owner fanout", "cold live owner", "mirror diagnostics",
		"run state authority", "diagnostic unavailable", "diagnostic reset"])
	{
		bool changedProfile = scenario == "in-flight exit" || scenario == "queued exit";
		bool liveOwner = scenario == "exit" || changedProfile || scenario == "owner fanout"
			|| scenario == "cold live owner" || scenario == "mirror diagnostics"
			|| scenario == "run state authority" || scenario == "diagnostic unavailable" || scenario == "diagnostic reset";
		auto scratch = TestDir("a");
		auto root = scratch.path;
		auto fixture = new GatedSubmissionFixture(":memory:", root);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		scope (success) app.taskList.publisher.flush();
		auto writer = new TestWebSocket;
		scope (exit) writer.disconnectIfConnected("test complete", DisconnectType.requested);
		registerTestWebSocket(app, writer);
		auto owner = fixture.tid;
		app.clientHub.unsubscribeAll(owner);
		fixture.configureInitialSubmission(root);
		auto agent = new ResourceReplayAgent;
		app.projectRepos.admitBeforeLoop([root]);
		app.tasks[owner].projectPath = root;
		app.tasks[owner].agentName = scenario == "exit" ? "test" : "claude";
		app.tasks[owner].taskType = "blank";
		auto workspace = app.tasks[owner].workspace;
		if (scenario == "unavailable")
			app.tasks[owner].workspace = "workspace-removed";
		app.tasks[owner].agentSessionId = "owner-session";
		app.runtimeState.testAgentsByName["claude"] = agent;
		app.runtimeState.testConfig.sandbox = SandboxConfig(
			isolate_filesystem: SetInfo!bool(false),
			isolate_processes: SetInfo!bool(false),
			isolate_environment: SetInfo!bool(false),
		);
		app.runtimeState.testConfig.sandbox.env["HOME"] = root;
		auto configuredProfile = changedProfile ? buildPath(root, "configured") : root;
		mkdirRecurse(configuredProfile);
		app.runtimeState.testConfig.agents["claude"].sandbox.env["CLAUDE_CONFIG_DIR"] = configuredProfile;
		if (scenario == "unavailable" || scenario == "unopened")
		{
			app.runtimeState.testConfig.agents["alternate"] = app.runtimeState.testConfig.agents["claude"];
			auto alternate = new ResourceSnapshotAgentChangeTestAgent;
			alternate.omitResourceHistory = true;
			app.runtimeState.testAgentsByName["alternate"] = alternate;
			mkdirRecurse(buildPath(root, "projects"));
			write(buildPath(root, "projects", "owner-session.jsonl"), "");
		}
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: &app.lookupTask,
			openToolCalls: (int) {},
			startClaudeFeed: (int, ClaudeLaunchBaseline) {},
			startJsonlWatch: (int) {},
			setAgentSessionId: &app.persistence.setAgentSessionId,
			taskAgent: &app.taskAgent,
			currentConfig: () => &app.runtimeState.testConfig(),
			currentAgentScopeHost: () => app.runtimeState.agentScopeHost,
			taskTypeCatalog: app.taskTypeCatalog,
			closeToolCalls: (int) {},
			shuttingDown: () => false,
			resourceOwnerBindingChanged: &app.taskResources.refreshOwnerHistory,
			releaseResourceRuns: &app.taskResources.releaseRuns,
			catalogChanged: &app.taskList.catalogChanged,
			broadcastHistoryOperations: (int) {},
		));
		if (liveOwner)
			app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent,
				NativeHistoryProfile(AgentDriver.claude, root));
		void delegate(ref TaskHistoryResolution) afterProbe;
		app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			sendTo: &app.clientHub.sendTo,
			sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
			clientConnected: &app.clientHub.isConnected,
			subscribers: &app.clientHub.subscribers,
			recordHistoryDelivery: &app.clientHub.recordHistoryDelivery,
			getTask: &app.lookupTask,
			resolveTaskHistory: (int id) {
				auto resolution = app.resolveTaskHistory(id);
				if (afterProbe !is null)
					afterProbe(resolution);
				return resolution;
			},
			resourceHistoryInvalidated: &app.publishResourceHistoryReset,
			reportUnavailableHistory: &app.historyLineage.reportUnavailableHistory,
			normalizeKnownSystemMessageMeta: (string event, int) => event,
			sendToSubscribed: &app.clientHub.sendToSubscribed,
			subscribe: (Client ws, int tid, Nullable!HistoryOperations ops, ulong generation) =>
				app.clientHub.subscribe(ws, tid, ops, generation),
			historyOperations: (int, Agent) => HistoryOperations.init,
			taskState: (int tid) => TaskStateMessage(tid: tid),
			broadcastHistoryOperations: (int) {
				assert(0, "Continuing resource requests skip the whole-session replay tail");
			},
			resourceFeedActivity: &app.recordResourceFeedActivity,
		));
		auto discovery = claudeResourceDiscovery("child",
			title: "Child");
		auto path = buildPath(root, "owner-session-child.jsonl");
		enum prefix = `{"type":"turn/stop","uuid":"disk"}`;
		enum live = `{"type":"turn/stop","uuid":"live"}`;
		if (scenario == "explicit-missing")
		{
			discovery.runState = ResourceRunState.missing;
			write(path, prefix ~ "\n");
		}
		if (scenario == "unopened")
			discovery.runState = ResourceRunState.finished;
		if (scenario == "exit")
		{
			discovery.runState = ResourceRunState.running;
			discovery.runId = "exit-run";
		}
		auto tid = app.taskResources.allocate(owner, [discovery])[0];
		app.taskList.publisher.flush();
		assert(jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.resource_missing
			== app.tasks[tid].resourceMissing);
		import std.algorithm : count;
		void request(int total)
		{
			auto start = fixture.socket.sent.length;
			app.historyPipeline.handleRequestHistory(fixture.socket.client, tid);
			auto frames = fixture.socket.sent[start .. $];
			assert(frames.count!(frame => jsonParse!TestPublicationProbe(frame).type == "task_history_start") == 1);
			assert(frames.count!(frame => jsonParse!TestPublicationProbe(frame).type == "task_history_start"
				&& jsonParse!TaskHistoryStartMessage(frame).total == total) == 1, scenario);
			assert(frames.count!(frame => jsonParse!TestPublicationProbe(frame).type == "task_history_end") == 1);
			assert(app.tasks[tid].history.length == total);
		}
		void assertDiagnostic(string expectedDetail = null)
		{
			auto payload = extractEventFromEnvelope(cast(string) app.tasks[tid].history[0].toGC());
			@JSONPartial static struct DiagnosticProbe { string type; string subject; string body; }
			auto diagnostic = jsonParse!DiagnosticProbe(payload);
			assert(diagnostic.type == "cydo/task_diagnostic" &&
				diagnostic.subject == "Failed to load session history");
			if (expectedDetail !is null)
				assert(diagnostic.body == expectedDetail, diagnostic.body);
		}
		if (scenario == "unavailable")
		{
			request(1);
			assertDiagnostic();
			auto first = fixture.socket.sent.length;
			request(1);
			assertDiagnostic();
			assert(!fixture.socket.sent[first .. $].any!(frame =>
				jsonParse!TestPublicationProbe(frame).type == "task_reload"));
			auto start = fixture.socket.sent.length;
			app.tasks[owner].workspace = workspace;
			app.taskSettings.setAgentName(writer.client, WsMessage(tid: owner, agent_name: "alternate", correlation_id: "agent-change"));
			assert(app.tasks[owner].agentName == "alternate", toJson(writer.sent));
			assert(fixture.socket.sent[start .. $].any!(frame =>
				jsonParse!TestPublicationProbe(frame).type == "task_reload"));
			request(0);
			assert(app.tasks[tid].resourceMissing);
		}
		else if (scenario == "explicit-missing")
		{
			assert(app.tasks[tid].resourceMissing);
			request(0);
			assert(app.tasks[tid].resourceMissing);
			discovery.runState = ResourceRunState.finished;
			app.taskResources.allocate(owner, [discovery]);
			request(1);
			discovery.runState = ResourceRunState.missing;
			app.taskResources.allocate(owner, [discovery]);
			assert(app.tasks[tid].resourceMissing && !app.tasks[tid].history.isLoaded);
			request(0);
			discovery.runState = ResourceRunState.running;
			discovery.runId = "child-run";
			app.taskResources.allocate(owner, [discovery]);
			request(1);
			assert(!app.tasks[tid].resourceMissing);
		}
		else if (scenario == "vanishing" || scenario == "recreated" || scenario == "read error")
		{
			write(path, prefix ~ "\n");
			afterProbe = (ref TaskHistoryResolution result) {
				assert(result.kind == TaskHistoryResolutionKind.access);
				afterProbe = null;
				remove(path);
				if (scenario == "read error")
					mkdirRecurse(path);
			};
			if (scenario != "read error")
			{
				request(0);
				assert(app.tasks[tid].resourceMissing);
				if (scenario == "vanishing")
				{
					auto generation = app.tasks[tid].history.generation;
					auto first = fixture.socket.sent.length;
					request(0);
					assert(app.tasks[tid].history.generation == generation);
					assert(!fixture.socket.sent[first .. $].any!(
						frame => jsonParse!TestPublicationProbe(frame).type == "task_reload"));
				}
				auto next = scenario == "recreated" ? live : prefix;
				write(path, next ~ "\n");
				request(1);
				assert(app.tasks[tid].history.rawAt(0) == next);
				assert(!app.tasks[tid].resourceMissing);
			}
			else
			{
				request(1);
				assertDiagnostic();
				request(1);
				assertDiagnostic();
			}
		}
		else if (scenario == "translation error")
		{
			write(path, prefix ~ "\n");
			agent.duringRead = { throw new Exception("Translation failed"); };
			request(1);
			assertDiagnostic();
		}
		else if (scenario == "resolver failure" || scenario == "waiter failure")
		{
			write(path, prefix ~ "\n");
			int probes;
			auto failAt = scenario == "resolver failure" ? 1 : 2;
			agent.duringPath = { if (++probes == failAt) throw new Exception("Target lookup failed"); };
			if (failAt == 2)
			{
				request(1);
				assert(app.tasks[tid].history.rawAt(0) == prefix);
			}
			request(1);
			assertDiagnostic("Resource history lookup failed: Target lookup failed");
			request(1);
			assert(app.tasks[tid].history.rawAt(0) == prefix);
		}
		else if (scenario == "buffer failure" || scenario == "flush failure" || scenario == "tail failure")
		{
			write(path, prefix ~ "\n");
			agent.throwInTail = scenario == "tail failure";
			if (scenario == "buffer failure")
			{
				app.historyPipeline.observeResourceRun(tid, "synthetic-feed", ResourceRunState.running);
				agent.duringRead = {
					agent.duringRead = null;
					assert(app.historyPipeline.appendResourceRows(tid, [live]));
				};
				agent.duringRow = (string row) {
					if (row == live)
						throw new Exception("Buffered row failed");
				};
			}
			if (scenario == "flush failure")
				agent.duringFlush = { throw new Exception("Replay flush failed"); };
			auto expectedDetail = scenario == "buffer failure" ? "Buffered row failed"
				: scenario == "flush failure" ? "Replay flush failed" : "Boundary extraction failed";
			request(1);
			assertDiagnostic(expectedDetail);
			assert(app.tasks[tid].history.resourceReplay is null);
			request(1);
			assertDiagnostic(expectedDetail);
		}
		else if (scenario == "run-state recovery")
		{
			write(path, prefix ~ "\n");
			agent.duringRead = { throw new Exception("Transcript is damaged"); };
			request(1);
			assertDiagnostic();
			auto generation = app.tasks[tid].history.generation;
			write(path, live ~ "\n");
			agent.duringRead = null;
			request(1);
			assertDiagnostic();
			assert(app.tasks[tid].history.generation == generation);
			discovery.runState = ResourceRunState.finished;
			assert(app.taskResources.allocate(owner, [discovery])[0] == tid);
			request(1);
			assert(app.tasks[tid].history.rawAt(0) == live);
			assert(app.tasks[tid].history.generation != generation);
		}
		else if (scenario == "unreadable")
		{
			import core.sys.posix.unistd : geteuid;
			if (geteuid() == 0)
				continue;
			write(path, prefix ~ "\n");
			setAttributes(path, 0);
			assert(app.historyPipeline.resolveResource(tid).kind == TaskHistoryResolutionKind.access);
			request(1);
			assertDiagnostic();
		}
		else if (scenario == "unopened")
		{
			assert(app.tasks[tid].resourceMissing && !app.tasks[tid].history.isLoaded);
			app.taskSettings.setAgentName(writer.client, WsMessage(tid: owner, agent_name: "alternate", correlation_id: "agent-change"));
			assert(app.tasks[owner].agentName == "alternate", toJson(writer.sent));
			assert(jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.resource_missing);
			write(path, prefix ~ "\n");
			app.taskSettings.setAgentName(writer.client, WsMessage(tid: owner, agent_name: "claude", correlation_id: "agent-change"));
			assert(app.tasks[owner].agentName == "claude", toJson(writer.sent));
			assert(!jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.resource_missing);
			assert(!app.tasks[tid].history.isLoaded);

			remove(path);
			auto row = app.persistence.loadTasks()[1];
			assert(row.tid == tid && row.resourceId == discovery.resource.id);
			auto restored = loadedResource(tid, row.parentTid, row.resourceId);
			app.tasks[tid] = move(restored);
			app.taskResources.testIndex = null;
			app.taskResources.initializeLoaded();
			import cydo.web.snapshots : buildTasksList;
			auto packet = buildTasksList(app.taskList.buildCurrentTaskListRows(app.tasks.keys, fixture.socket.client), true, 0);
			assert(app.tasks[tid].resourceMissing);
			assert(jsonParse!TasksListMessage(packet).tasks.any!(entry =>
				entry.tid == tid && entry.resource_missing));
		}
		else if (scenario == "config reload")
		{
			write(path, prefix ~ "\n");
			request(1);
			mkdirRecurse(app.configDir);
			write(configPath(app.configDir), "workspaces: {}\ndefault_agent: claude\n"
				~ "agents:\n  claude:\n    driver: codex\n"
				~ "sandbox:\n  isolate_filesystem: false\n  isolate_processes: false\n"
				~ "  isolate_environment: false\n");
			app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost.init);
			auto first = fixture.socket.sent.length;
			import cydo.runtime.image.converter : UnavailableHeicConverter;
			import cydo.workflow.discovery.service : WorkspaceDiscoveryJob, WorkspaceDiscoveryOutcome;
			import std.algorithm : map;
			import std.array : array;

			app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
			app.discoveryService = new DiscoveryService(DiscoveryServiceHost(
				admitProjects: (const(string)[] paths) { app.projectRepos.admitBeforeLoop(paths); return resolve(); },
				snapshotTasks: &app.snapshotDiscoveryTasks,
				snapshotNativeSessionOwners: &app.snapshotNativeSessionOwners,
				broadcastScanStatus: (bool) {},
				broadcastWorkspaces: (WorkspaceInfo[]) {},
				workspacesDiscovered: () {},
				reportDiscoveryFailures: (string[string]) {},
				reportImportFailures: (ImportFailure[]) {},
			), null, (WorkspaceDiscoveryJob[] jobs) =>
				resolve(jobs.map!(job => WorkspaceDiscoveryOutcome(job.workspace, true)).array));
			reloadConfigAndWaitForCommit(app);
			drainNextTicks();
			size_t[] childUpdates;
			bool[] resourceMissing;
			Nullable!size_t noticesIndex, reloadIndex;
			foreach (index, frame; fixture.socket.sent[first .. $])
			{
				switch (jsonParse!TestPublicationProbe(frame).type)
				{
				case "task_updated":
				case "task_catalog_updated":
					auto row = jsonParse!TestCatalogPublication(frame).task;
					if (row.tid == tid)
					{
						assert(row.driver == "codex");
						childUpdates ~= index;
						resourceMissing ~= row.resource_missing;
					}
					break;
				case "notices_list":
					if (noticesIndex.isNull)
						noticesIndex = index;
					break;
				case "task_reload":
					if (jsonParse!TaskReloadMessage(frame).tid == tid)
						reloadIndex = index;
					break;
				default:
					break;
				}
			}
			assert(resourceMissing == [false, true]);
			assert(!noticesIndex.isNull && childUpdates[0] < noticesIndex.get());
			assert(!reloadIndex.isNull && childUpdates[1] < reloadIndex.get());
			request(0);
			assert(app.tasks[tid].resourceMissing);
		}
		else if (scenario == "native-start")
		{
			write(path, prefix ~ "\n");
			request(1);
			auto ownerGeneration = app.tasks[owner].history.generation;
			app.tasks[owner].agentSessionId = null;
			auto profileB = buildPath(root, "profile-b");
			mkdirRecurse(profileB);
			write(buildPath(profileB, "owner-session-child.jsonl"), live ~ "\n");
			app.taskSessionRunner.installResourceTestOwner(owner, fixture.session, agent,
				NativeHistoryProfile(AgentDriver.claude, profileB));
			request(0);
			auto first = fixture.socket.sent.length;
			fixture.session.emitNativeSessionStarted("owner-session");
			assert(fixture.socket.sent[first .. $].any!(frame =>
				jsonParse!TestPublicationProbe(frame).type == "task_reload"));
			request(1);
			assert(app.tasks[tid].history.rawAt(0) == live);
			assert(app.tasks[owner].history.generation == ownerGeneration);
		}
		else if (changedProfile)
		{
			write(path, prefix ~ "\n");
			write(buildPath(configuredProfile, "owner-session-child.jsonl"), live ~ "\n");
			auto start = fixture.socket.sent.length;
			if (scenario == "queued exit")
			{
				app.historyPipeline.appendLive(tid, TranslatedEvent(prefix, prefix));
				fixture.session.deliverServerExit(0);
				drainNextTicks();
			}
			else
			{
				agent.duringRead = {
					agent.duringRead = null;
					app.historyPipeline.releaseResourceRun(tid);
					fixture.session.deliverServerExit(0);
					drainNextTicks();
				};
				app.historyPipeline.handleRequestHistory(fixture.socket.client, tid);
			}
			auto frames = fixture.socket.sent[start .. $];
			assert(!frames.any!(frame => jsonParse!TestPublicationProbe(frame).type == "task_reload"));
			auto replies = frames.count!(frame => jsonParse!TestPublicationProbe(frame).type == "task_history_end");
			assert(replies == (scenario == "queued exit" ? 0 : 1));
			if (scenario == "in-flight exit")
			{
				assert(frames.count!(frame =>
					jsonParse!TestPublicationProbe(frame).type == "task_history_start") == 1);
				@JSONPartial static struct RowProbe { string uuid; }
				foreach (frame; frames)
				{
					auto event = jsonParse!TestPublicationProbe(frame).event;
					if (event.json.length)
						assert(jsonParse!RowProbe(event.json).uuid == "live");
				}
				assert(app.tasks[tid].history.length == 1 && app.tasks[tid].history.rawAt(0) == live);
			}
			else
				assert(!app.tasks[tid].history.isLoaded && app.tasks[tid].history.resourceReplay is null);
			request(1);
			assert(app.tasks[tid].history.rawAt(0) == live);
		}
		else if (scenario == "cold live owner")
		{
			assert(app.taskAlive(owner));
			write(path, prefix ~ "\n");
			agent.emitStopOnFlush = true;
			request(2);
			assert(extractEventFromEnvelope(cast(string) app.tasks[tid].history[1].toGC()) == `{"type":"turn/stop"}`);
		}
		else if (scenario == "owner fanout")
		{
			agent.emitStopOnFlush = true;
			write(path, prefix ~ "\n");
			write(buildPath(root, "owner-session-grandchild.jsonl"), live ~ "\n");
			auto nested = claudeResourceDiscovery("grandchild", "child", "Grandchild", ResourceRunState.running);
			nested.runId = "nested-run";
			discovery.runState = ResourceRunState.running;
			discovery.runId = "child-run";
			auto ids = app.taskResources.allocate(owner, [discovery, nested]);
			auto grandchild = ids[1];
			assert(ids[0] == tid && app.tasks[grandchild].parentTid == tid);
			app.historyPipeline.ensureHistoryLoaded(tid);
			app.historyPipeline.ensureHistoryLoaded(grandchild);
			discovery.runState = ResourceRunState.finished;
			app.taskResources.allocate(owner, [discovery]);
			app.historyPipeline.ensureHistoryLoaded(tid);
			assert(app.tasks[tid].history.length == 1 && app.tasks[grandchild].history.length == 1);
			app.taskResources.deliverRuns(owner);
			assert(app.tasks[tid].history.length == 2 && app.tasks[grandchild].history.length == 1);
			app.taskResources.releaseRuns(owner);
			assert(app.tasks[tid].history.length == 2 && app.tasks[grandchild].history.length == 2);
		}
		else if (scenario == "run state authority")
		{
			write(path, prefix ~ "\n");
			auto supportsInterrupt = agent.capabilities(discovery.resource.kind,
				ResourceLiveState(ownerAlive: true, resourceRunning: true)).interrupt;
			void submitRun(ResourceRunState state, string runId, ResourceRunState expected)
			{
				discovery.runState = state;
				discovery.runId = runId;
				assert(app.taskResources.allocate(owner, [discovery])[0] == tid);
				assert(app.tasks[tid].resourceRunState == expected);
				app.taskList.publisher.flush();
				auto entry = jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task;
				assert(entry.tid == tid && entry.isProcessing == (expected == ResourceRunState.running));
				assert(entry.action_refusals.get.interrupt.isNull == (supportsInterrupt && entry.isProcessing));
			}
			with (ResourceRunState)
			{
				submitRun(running, "first", running);
				submitRun(finished, "first", finished);
				submitRun(running, "first", finished);
				app.taskResources.deliverRuns(owner);
				submitRun(running, "first", finished);
				submitRun(running, "revival", running);
				submitRun(running, "first", running);
				submitRun(failed, "first", running);
				submitRun(finished, null, running);
				submitRun(failed, null, running);
				submitRun(finished, "revival", finished);
				app.taskResources.deliverRuns(owner);
				submitRun(running, "first", finished);
			}

			import cydo.foundation.text.jsonl : jsonlRows;
			import std.array : array;
			enum capture = import("claude-virtual/nested-revival-lifecycle.jsonl");
			enum nativeAgentId = "a3663792fbd53334f";
			enum nativeParentId = "a1d9b13e52d65fce9";
			app.taskResources.allocate(owner, [claudeResourceDiscovery(nativeParentId, title: "Parent")]);
			auto session = new ClaudeCodeSession(SessionConfig.init, "a2da1062-38b2-432a-8b54-f39ce9259971");
			int[] observedTasks;
			session.onResourceDiscovered = (ref ResourceDiscovery discovery) {
				if (!discovery.toolUseId.length)
					return false;
				observedTasks ~= app.taskResources.allocate(owner, [discovery]);
				return true;
			};
			auto frames = capture.jsonlRows.array;
			foreach (line; frames[0 .. 3])
				session.translateTestLine(line);
			assert(observedTasks.length == 2);
			auto nativeTid = observedTasks[0];
			app.taskResources.deliverRuns(owner);
			assert(!app.currentTaskRefusals(app.tasks[nativeTid]).interrupt.isNull);
			session.translateTestLine(frames[3]);
			assert(observedTasks.length == 3);
			assert(app.tasks[nativeTid].resourceRunState == ResourceRunState.running);
			session.translateTestLine(frames[0]);
			assert(observedTasks.length == 3);
			foreach (line; frames[4 .. $])
				session.translateTestLine(line);
			assert(observedTasks.length == 4);
			assert(observedTasks == [nativeTid, nativeTid, nativeTid, nativeTid]);
			assert(app.tasks[nativeTid].resource.id == nativeAgentId);
			assert(app.tasks[nativeTid].resourceRunState == ResourceRunState.finished);
			assert(!app.currentTaskRefusals(app.tasks[nativeTid]).interrupt.isNull);
			app.taskResources.deliverRuns(owner);
			assert(!app.tasks[nativeTid].history.resourceTail.holds);
		}
		else if (scenario == "diagnostic unavailable" || scenario == "diagnostic reset")
		{
			write(path, prefix ~ "\n");
			if (scenario == "diagnostic unavailable")
				agent.duringPath = { throw new Exception("Resource history is temporarily unavailable"); };
			auto resolution = app.historyPipeline.resolveResource(tid);
			assert(resolution.kind == (scenario == "diagnostic unavailable"
				? TaskHistoryResolutionKind.unavailable : TaskHistoryResolutionKind.access));
			app.taskResources.routeMirrorRows(owner, discovery.resource, [live]);
			assert(!app.tasks[tid].history.isLoaded);
			if (scenario == "diagnostic unavailable")
			{
				request(2);
				assertDiagnostic("Resource history lookup failed: Resource history is temporarily unavailable");
				agent.duringPath = null;
			}
			app.historyPipeline.resolveResource(tid, invalidate: true);
			app.taskResources.routeMirrorRows(owner, discovery.resource, [prefix]);
			request(2);
			auto history = &app.tasks[tid].history();
			@JSONPartial static struct DiagnosticProbe { string type; string subject; }
			auto diagnostic = jsonParse!DiagnosticProbe(extractEventFromEnvelope(cast(string) (*history)[1].toGC()));
			assert(diagnostic.type == "cydo/task_diagnostic");
			assert(diagnostic.subject == "Claude subagent mirror rows dropped");
			assert(history.rawAt(1) == live);
		}
		else if (scenario == "mirror diagnostics")
		{
			assert(fixture.session.alive);
			write(path, prefix ~ "\n");
			request(1);
			auto ownerHistory = app.tasks[owner].history.length;
			auto missing = TaskResource(TaskResourceKind.claude_subagent, "unmapped");
			auto taskCount = app.tasks.length;
			foreach (_; 0 .. 2)
			{
				app.taskResources.routeMirrorRows(owner, missing, [live, prefix]);
				app.taskResources.routeMirrorRows(owner, discovery.resource, [live, prefix]);
			}
			assert(app.tasks.length == taskCount && fixture.session.alive);
			assert(app.tasks[owner].history.length == ownerHistory + 1);
			assert(app.tasks[tid].history.length == 2);
			foreach (target, index; [owner: ownerHistory, tid: cast(size_t) 1])
			{
				auto history = &app.tasks[target].history();
				@JSONPartial static struct DiagnosticProbe { string type; string subject; string body; }
				auto diagnostic = jsonParse!DiagnosticProbe(extractEventFromEnvelope(cast(string) (*history)[index].toGC()));
				assert(diagnostic.type == "cydo/task_diagnostic");
				assert(diagnostic.subject == "Claude subagent mirror rows dropped");
				auto id = target == owner ? missing.id : discovery.resource.id;
				assert(diagnostic.body == "Subagent " ~ id ~ " sent transcript rows outside a live run.");
				assert(history.rawAt(index) == live);
			}
		}
		else if (scenario == "exit")
		{
			write(path, prefix ~ "\n");
			request(1);
			auto start = fixture.socket.sent.length;
			assert(app.tasks[tid].resourceRunState == ResourceRunState.running);
			assert(app.currentTaskRefusals(app.tasks[tid]).interrupt.isNull);
			fixture.session.deliverServerExit(0);
			drainNextTicks();
			assert(app.tasks[tid].resourceRunState == ResourceRunState.unknown);
			assert(fixture.socket.sent[start .. $].any!((frame) {
				if (!jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
					return false;
				auto entry = jsonParse!TestCatalogPublication(frame).task;
				return entry.tid == tid && !entry.isProcessing && !entry.action_refusals.get.interrupt.isNull;
			}));
			assert(fixture.socket.sent[start .. $].any!(frame =>
				jsonParse!TestPublicationProbe(frame).type == "task_reload"));
			assert(app.tasks[tid].resourceMissing && !app.tasks[tid].history.isLoaded);
			assert(app.tasks[tid].history.resourceReplay is null);
			request(0);
		}
		else
		{
			request(0);
			assert(app.tasks[tid].resourceMissing);
			write(path, prefix ~ "\n");
			discovery.runState = ResourceRunState.finished;
			auto start = fixture.socket.sent.length;
			assert(app.taskResources.allocate(owner, [discovery])[0] == tid);
			assert(fixture.socket.sent[start .. $].any!(frame =>
				jsonParse!TestPublicationProbe(frame).type == "task_reload"));
			assert(!app.tasks[tid].resourceMissing && !app.tasks[tid].history.isLoaded);
			app.historyPipeline.observeResourceRun(tid, "synthetic-feed", ResourceRunState.running);
			request(1);
			assert(app.historyPipeline.appendResourceRows(tid, [prefix, live]));
			assert(app.tasks[tid].history.length == 2 && app.tasks[tid].history.rawAt(1) == live);
			remove(path);
			request(0);
			assert(app.tasks[tid].resourceMissing && app.tasks[tid].history.resourceReplay is null);
		}
	}
}

@("Claude rewind capture allocates one stable view per cut and replays its physical prefix")
unittest
{
	import cydo.protocol : TaskHistoryEndMessage, TaskHistoryStartMessage;
	import cydo.agent.drivers.claude_branches : claudeRewindMarkers;
	import std.uuid : randomUUID;

	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	enum cuts = ["dbe1a8b4-f5de-4c24-ad08-78364db5cf3b", "41e69a34-8dd9-498e-9765-e6a4c4910f8c"];
	enum titles = [`Before undo: reply with "second"`, `Before undo: reply with "third"`];
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = rewindCaptureFixture(root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;

	auto ownerAccess = app.resolveTaskHistory(owner).requireAccess();
	auto markers = claudeRewindMarkers(capture);
	assert(markers.length == cuts.length);
	app.tasks[owner].history.reset(Watermark.atBytes(capture.length));
	app.historyPipeline.ensureHistoryLoaded(owner);
	auto resources = app.taskResources.testIndex[owner];
	assert(resources.length == cuts.length);
	int[] views;
	foreach (cut; cuts)
		views ~= resources[TaskResource(TaskResourceKind.claude_pre_undo, cut)];
	assert(views[0] != views[1]);
	app.tasks[owner].history.reset(Watermark.atBytes(capture.length));
	app.historyPipeline.ensureHistoryLoaded(owner);
	foreach (i, cut; cuts)
		assert(app.taskResources.testIndex[owner][TaskResource(TaskResourceKind.claude_pre_undo, cut)] == views[i]);

	auto loadedRows = app.persistence.loadTasks();
	foreach (i, tid; views)
	{
		import std.algorithm : find;
		auto view = &app.tasks[tid];
		assert(view.parentTid == owner);
		assert(view.resource == TaskResource(TaskResourceKind.claude_pre_undo, cuts[i]));
		assert(view.title == titles[i]);
		assert(view.createdAt == markers[i].firstWorkAt && view.lastActive == markers[i].lastWorkAt);
		auto persistedView = loadedRows.find!(row => row.tid == tid)[0];
		assert(persistedView.createdAt == markers[i].firstWorkAt && persistedView.lastActive == markers[i].lastWorkAt);
		auto access = app.resolveTaskHistory(tid).requireAccess();
		assert(access.path == ownerAccess.path && access.byteLimit.get == markers[i].offset);
		app.taskList.publisher.flush();
		fixture.socket.sent.length = 0;
		app.handleWsMessage(fixture.socket.client, format!`{"type":"request_history","tid":%d,"max_events":1}`(tid));
		auto header = jsonParse!TaskHistoryStartMessage(fixture.socket.sent[1]);
		assert(header.type == "task_history_start" && header.tid == tid);
		assert(header.window_start > 0 && header.total < header.history_length);
		assert(fixture.socket.sent.length == header.total + 4); // Details, start, state, end.
		assert(fixture.socket.sent[$ - 1] == toJson(TaskHistoryEndMessage("task_history_end", tid)));

		assert(rewindSourceHost(view.history, markers[i].source) == size_t.max);
		if (i == 1)
		{
			assert(markers[0].line == 28);
			auto host = rewindSourceHost(view.history, markers[0].source);
			assert(host != size_t.max);
			auto source = jsonParse!RawHistorySource(view.history.rawAt(host));
			assert(source.cydo_primary.json.length && source.cydo_attached.length == 1);
			auto event = jsonParse!HistoryBoundaryEvent(
				extractEventFromEnvelope(cast(string) view.history[host].toGC()));
			assert(event.isConversationUser || event.type == "turn/stop");
		}

		// Byte offsets of the two physical marker rows in the pinned capture.
		enum offsets = [147067, 150713];
		auto prefix = capture[0 .. offsets[i]];
		auto prefixPath = buildPath(root, "prefix.jsonl");
		write(prefixPath, prefix);
		auto reference = TaskData(tid, "local", root);
		reference.agentName = view.agentName;
		reference.history.reset(Watermark.atBytes(prefix.length));
		auto referenceAccess = HistoryAccess(ownerAccess.agent, ownerAccess.profile, ownerAccess.sessionId, prefixPath);
		// Replay independently from a file containing exactly the prefix.
		auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: (int) => &reference,
			resolveTaskHistory: (int) => TaskHistoryResolution.access(referenceAccess),
			normalizeKnownSystemMessageMeta: (string event, int) => event,
			broadcastHistoryOperations: (int) {},
		));
		pipeline.ensureHistoryLoaded(tid);
		assert(reference.history.length > 0 && view.history.length == reference.history.length);
		assert(header.history_length == reference.history.length);
		size_t next = header.window_start;
		foreach (payload; fixture.socket.sent[2 .. 2 + header.total])
		{
			auto frame = jsonParse!TaskEventSeqEnvelope(payload);
			assert(frame.tid == tid && frame.seq >= 0 && frame.seq < reference.history.length);
			auto event = extractEventFromEnvelope(cast(string) reference.history[frame.seq].toGC());
			assert(frame.event.json == event);
			if (frame.seq >= header.window_start)
			{
				assert(frame.seq == next);
				++next;
			}
			else
			{
				auto context = jsonParse!HistoryBoundaryEvent(frame.event.json);
				assert(context.type == "session/init" || context.type == "session/metadata");
			}
		}
		assert(next == reference.history.length);
		foreach (n; 0 .. reference.history.length)
		{
			assert(view.history.rawAt(n) == reference.history.rawAt(n));
			assert(extractEventFromEnvelope(cast(string) view.history[n].toGC())
				== extractEventFromEnvelope(cast(string) reference.history[n].toGC()));
		}
	}
}

@("Importable Claude preview retains rewind sources without discovering resource tasks")
unittest
{
	import cydo.agent.drivers.claude_branches : claudeRewindMarkers;
	import std.uuid : randomUUID;

	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = rewindCaptureFixture(root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	auto access = app.resolveTaskHistory(tid).requireAccess();
	task.status = TaskStatus.importable;
	task.history.reset(watermarkFromPath(access.path));
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		getTask: &app.lookupTask,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		discoverResources: (int, ResourceDiscovery[]) {
			assert(false, "Importable previews must not discover resources");
		},
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		broadcastHistoryOperations: (int) {},
		historyOperations: (int, Agent) => HistoryOperations.init,
		taskState: (int tid) => TaskStateMessage(tid: tid),
		subscribe: (Client, int, Nullable!HistoryOperations, ulong generation) {},
	));
	pipeline.handleRequestHistory(fixture.socket.client, tid,
		resolvePreview: (ref TaskData) => Nullable!HistoryAccess(access));
	auto markers = claudeRewindMarkers(capture);
	assert(markers.length == 2);
	foreach (marker; markers)
		assert(rewindSourceHost(task.history, marker.source) != size_t.max);
	assert(tid !in app.taskResources.testIndex && app.persistence.loadTasks().length == 1);
}

@("A persisted Claude pre-undo view loads directly before its owner is opened")
unittest
{
	import cydo.agent.drivers.claude_branches : claudeRewindMarkers;

	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	enum boundarylessRow = `{"type":"last-prompt","lastPrompt":"second"}` ~ "\n";
	enum partialTail = `{"type":"last-prompt","lastPrompt":`;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = rewindCaptureFixture(root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto access = app.resolveTaskHistory(owner).requireAccess();
	auto marker = claudeRewindMarkers(capture)[0];
	auto frozenPrefix = capture[0 .. marker.offset] ~ boundarylessRow;
	write(access.path, frozenPrefix ~ capture[marker.offset .. $] ~ partialTail);
	app.tasks[owner].history.reset(watermarkFromPath(access.path));
	auto resource = TaskResource(TaskResourceKind.claude_pre_undo, marker.cutUuid);
	auto tid = app.persistence.allocateResourceTask(owner, owner, resource.kind, resource.id,
		"undo-backup", "Before undo", "completed", 0, 0);
	auto task = TaskData(tid, "local", root);
	task.parentTid = owner;
	task.resource = resource;
	task.status = TaskStatus.completed;
	app.tasks[tid] = move(task);
	app.taskResources.initializeLoaded();
	assert(app.tasks[tid].needsRewindDiscovery() && !app.tasks[tid].resourceMissing);
	assert(!app.tasks[owner].history.isLoaded);
	app.historyPipeline.ensureHistoryLoaded(tid);
	auto viewAccess = app.resolveTaskHistory(tid).requireAccess();
	assert(app.historyPipeline.readHistorySnapshot(tid, viewAccess).content == frozenPrefix);
	assert(app.tasks[tid].history.length > 0 && !app.tasks[tid].resourceMissing);
}

@("Claude pre-undo task without a discoverable marker resolves as missing")
unittest
{
	import std.uuid : randomUUID;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = rewindCaptureFixture(root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;

	// A previously allocated view can exist before discovery provides its offset.
	auto access = app.resolveTaskHistory(owner).requireAccess();
	app.tasks[owner].history.reset(watermarkFromPath(access.path));
	auto tids = app.taskResources.allocate(owner, [
		ResourceDiscovery(TaskResource(TaskResourceKind.claude_pre_undo,
			"7994d3bf-4ede-40ad-8a8f-af9f62ffa330"), title: "Before undo",
			runState: ResourceRunState.finished),
	]);
	app.historyPipeline.ensureHistoryLoaded(tids[0]);
	assert(app.resolveTaskHistory(tids[0]).kind == TaskHistoryResolutionKind.missingResource);
}

@("Claude rewind marker raw source belongs to a retained message or an empty-history notice")
unittest
{
	import cydo.agent.drivers.claude_branches : claudeRewindMarkers;
	import std.algorithm : canFind;
	import std.uuid : randomUUID;
	import cydo.protocol : RawHistorySource;

	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = rewindCaptureFixture(root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto access = app.resolveTaskHistory(owner).requireAccess();
	auto retained = claudeRewindMarkers(capture)[0];
	enum emptyMarker = `{"type":"last-prompt","lastPrompt":"first","leafUuid":null,"explicit":true,"rewound":true,"cutUuid":"d4431ee6-6265-4f3b-9c76-29cb8fadba57"}`;
	foreach (empty; [false, true])
	{
		auto marker = empty ? emptyMarker : retained.source;
		write(access.path, capture[0 .. retained.offset] ~ marker ~ "\n");
		auto task = &app.tasks[owner];
		task.history.reset(watermarkFromPath(access.path));
		app.historyPipeline.ensureHistoryLoaded(owner);
		bool found;
		foreach (i, ref const(Data) event; task.history)
		{
			auto raw = task.history.rawAt(i);
			if (!raw.length)
				continue;
			auto source = jsonParse!RawHistorySource(raw);
			if (!source.cydo_attached.canFind!(row => row.json == marker))
				continue;
			auto probe = jsonParse!HistoryBoundaryEvent(extractEventFromEnvelope(cast(string) event.toGC()));
			if (empty)
				assert(!source.cydo_primary.json.length && probe.type == "cydo/task_diagnostic");
			else
				assert(source.cydo_primary.json.length && (probe.isConversationUser || probe.type == "turn/stop"));
			found = true;
		}
		assert(found);
	}
}

@("Claude pre-undo forks inherit the owner's launch metadata")
unittest
{
	import std.conv : to;
	import std.uuid : randomUUID;

	enum cut = "dbe1a8b4-f5de-4c24-ad08-78364db5cf3b";
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = rewindCaptureFixture(root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	auto owner = &app.tasks[fixture.tid];
	owner.workspace = "local";
	owner.description = "Owner description";
	owner.taskType = "owner-task-type";
	owner.agentName = "owner-agent";
	owner.worktreeTid = owner.tid;
	app.runtimeState.testAgentsByName[owner.agentName] = app.runtimeState.registeredAgent("claude");
	app.runtimeState.testConfig.sandbox = SandboxConfig(
		isolate_filesystem: SetInfo!bool(false),
		isolate_processes: SetInfo!bool(false),
		isolate_environment: SetInfo!bool(false),
	);
	app.runtimeState.testConfig.sandbox.env["HOME"] = root;
	app.runtimeState.testConfig.agents[owner.agentName] = app.runtimeState.testConfig.agents["claude"];
	app.runtimeState.testConfig.agents[owner.agentName].sandbox.env["CLAUDE_CONFIG_DIR"] = root;
	{
		TaskOverrides updatedOverrides = owner.overrides;
		updatedOverrides.effort = "high";
		owner.overrides = updatedOverrides;
	}
	app.persistence.setOverrides(owner.tid, toJson(owner.overrides));
	auto access = app.resolveTaskHistory(owner.tid).requireAccess();
	owner.history.reset(watermarkFromPath(access.path));
	app.historyPipeline.ensureHistoryLoaded(owner.tid);
	auto view = app.taskResources.testIndex[owner.tid][TaskResource(TaskResourceKind.claude_pre_undo, cut)];
	assert(app.tasks[view].worktreeTid == 0);

	// A later UPDATE must not be needed to make the new row usable.
	app.persistence.db.db.exec("CREATE TEMP TRIGGER require_pre_undo_fork_overrides BEFORE INSERT ON tasks "
		~ "WHEN NEW.parent_tid = " ~ to!string(view) ~ " AND NEW.relation_type = 'fork' "
		~ "AND NEW.overrides IS NOT (SELECT overrides FROM tasks WHERE tid = " ~ to!string(owner.tid) ~ ") "
		~ "BEGIN SELECT RAISE(ABORT, 'pre-undo fork inserted without owner overrides'); END;");

	int child;
	bool rejectDestination = true;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		taskCreationRefusal: (const TaskData*) => cast(string) null,
		getTask: &app.lookupTask,
		putTask: (int tid, TaskData task) {
			child = tid;
			app.tasks[tid] = move(task);
		},
		makeProcessQueueSF: &app.makeProcessQueueSF,
		persistence: () => &app.persistence,
		resolveTaskHistory: &app.resolveTaskHistory,
		nativeSessionState: (int) => NativeSessionState.dead,
		readHistorySnapshot: &app.historyPipeline.readHistorySnapshot,
		historySourceAgent: (const TaskData* task) => app.taskAgent(task, true),

		admitTaskAction: (int tid, TaskAction action, OwnHistoryLease own) {
			auto decision = app.admitTaskAction(tid, action, own);
			assert(decision.admitted && decision.launchTid == owner.tid);
			if (rejectDestination)
				decision.refusal = TaskRefusal(TaskRefusal.Kind.destination, "Fork failed: Test destination rejection");
			return decision;
		},
		prepareHistoryForkDestination: &app.prepareHistoryForkDestination,
		broadcastTaskCreated: (TaskCreatedMessage) {},
		broadcastFocusHint: (int, int) {},
	));
	app.taskList.publisher.flush();
	auto before = fixture.socket.sent.length;
	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket.client, data), WsMessage(tid: view, anchor: cut));
	drainNextTicks();
	assert(child == 0 && fixture.socket.sent.length == before + 1);
	auto error = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(error.tid == view && error.message == "Fork failed: Test destination rejection");
	rejectDestination = false;
	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket.client, data), WsMessage(tid: view, anchor: cut));
	drainNextTicks();

	assert(child != 0, toJson(fixture.socket.sent));
	auto fork = &app.tasks[child];
	assert(fork.parentTid == view && fork.relationType == "fork");
	assert(fork.workspace == owner.workspace && fork.projectPath == owner.projectPath);
	assert(fork.description == owner.description && fork.taskType == owner.taskType);
	assert(fork.agentName == owner.agentName && fork.worktreeTid == owner.worktreeTid);
	assert(toJson(fork.overrides) == toJson(owner.overrides));
	foreach (row; app.persistence.loadTasks())
		if (row.tid == child)
		{
			assert(row.parentTid == view && row.relationType == "fork");
			assert(row.workspace == owner.workspace && row.projectPath == owner.projectPath);
			assert(row.description == owner.description && row.taskType == owner.taskType);
			assert(row.agentName == owner.agentName && row.worktreeTid == owner.worktreeTid);
			assert(row.overrides == toJson(owner.overrides));
			return;
		}
	assert(false, "Expected a persisted fork");
}

@("An already-open Claude pre-undo view reflects a same-length edit in its physical prefix")
unittest
{
	import std.algorithm : canFind;
	import std.string : replace;
	import std.uuid : randomUUID;
	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	enum cut = "dbe1a8b4-f5de-4c24-ad08-78364db5cf3b";
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = rewindCaptureFixture(root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto access = app.resolveTaskHistory(owner).requireAccess();
	app.tasks[owner].history.reset(watermarkFromPath(access.path));
	app.historyPipeline.ensureHistoryLoaded(owner);
	auto view = app.taskResources.testIndex[owner][TaskResource(TaskResourceKind.claude_pre_undo, cut)];
	app.historyPipeline.ensureHistoryLoaded(view);
	bool contains(int tid, string text)
	{
		foreach (ref const(Data) event; app.tasks[tid].history)
			if ((cast(string) event.toGC()).canFind(text))
				return true;
		return false;
	}
	assert(contains(view, "first"));
	auto changed = capture.replace(`"text":"first"`, `"text":"FRESH"`);
	assert(changed != capture && changed.length == capture.length);
	app.clientHub.subscribe(fixture.socket.client, view, Nullable!HistoryOperations.init, app.tasks[view].history.deliveryGeneration);
	assert(app.clientHub.hasSubscribers(view));
	auto first = fixture.socket.sent.length;
	write(access.path, changed);
	app.tasks[owner].history.reset(watermarkFromPath(access.path));
	app.emitTaskReload(owner, TaskReloadReason.edit);
	assert(!app.clientHub.hasSubscribers(view));
	assert(fixture.socket.sent[first .. $].canFind!((frame) {
		auto notice = jsonParse!TestPublicationProbe(frame);
		return notice.type == "task_reload" && jsonParse!TaskReloadMessage(frame).tid == view;
	}));
	app.historyPipeline.ensureHistoryLoaded(owner);
	assert(contains(owner, "FRESH"), "Owner control must see the edit");
	app.historyPipeline.ensureHistoryLoaded(view);
	assert(contains(view, "FRESH"), "Pre-undo view replay stayed stale after a same-length owner edit");

	write(access.path, capture);
	app.tasks[owner].history.reset(watermarkFromPath(access.path));
	app.historyPipeline.ensureHistoryLoaded(view);
	assert(!contains(view, "FRESH"), "A direct owner reset must also invalidate the view replay");

	first = fixture.socket.sent.length;
	app.emitTaskReload(owner, TaskReloadReason.undo, "u2");
	TaskReloadMessage[int] reloads;
	foreach (frame; fixture.socket.sent[first .. $])
		if (jsonParse!TestPublicationProbe(frame).type == "task_reload")
		{
			auto reload = jsonParse!TaskReloadMessage(frame);
			reloads[reload.tid] = reload;
		}
	assert(reloads[owner].reason == TaskReloadReason.undo && reloads[owner].undo_anchor == "u2");
	assert(reloads[view].reason == TaskReloadReason.history_lineage && reloads[view].undo_anchor is null);
}

@("A released Claude owner reload keeps an open pre-undo view")
unittest
{
	import std.algorithm : canFind;

	enum cut = "dbe1a8b4-f5de-4c24-ad08-78364db5cf3b";
	auto scratch = TestDir("a");
	auto fixture = rewindCaptureFixture(scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto watermark = watermarkFromPath(app.resolveTaskHistory(owner).requireAccess().path);
	app.tasks[owner].history.reset(watermark);
	app.historyPipeline.ensureHistoryLoaded(owner);
	auto view = app.taskResources.testIndex[owner][TaskResource(TaskResourceKind.claude_pre_undo, cut)];
	app.historyPipeline.ensureHistoryLoaded(view);
	app.clientHub.subscribe(fixture.socket.client, view, Nullable!HistoryOperations.init, app.tasks[view].history.deliveryGeneration);
	assert(app.tasks[view].history.isLoaded && app.clientHub.hasSubscribers(view));
	auto generation = app.tasks[view].history.generation;
	auto first = fixture.socket.sent.length;

	app.tasks[owner].history.reload(watermark);
	assert(!app.tasks[owner].history.isLoaded);
	app.historyPipeline.ensureHistoryLoaded(owner);
	app.historyPipeline.prepareRewindView(view);
	app.historyPipeline.ensureHistoryLoaded(view);

	assert(app.clientHub.hasSubscribers(view));
	assert(app.tasks[view].history.isLoaded && app.tasks[view].history.generation == generation);
	assert(!fixture.socket.sent[first .. $].canFind!((frame) {
		auto notice = jsonParse!TestPublicationProbe(frame);
		return notice.type == "task_reload" && jsonParse!TaskReloadMessage(frame).tid == view;
	}));
}

@("Claude truncating undo tombstones the owner view and rediscovers it in the EOF backup")
unittest
{
	import cydo.agent.drivers.claude_branches : claudeRewindMarkers;
	import cydo.workflow.history.jsonl_store : HistorySnapshotBoundary, forkTask, truncateJsonl;
	import std.uuid : randomUUID;

	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	enum backupSession = "10000000-0000-4000-8000-000000000001";
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = rewindCaptureFixture(root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto access = app.resolveTaskHistory(owner).requireAccess();
	auto marker = claudeRewindMarkers(capture)[0];
	auto resource = TaskResource(TaskResourceKind.claude_pre_undo, marker.cutUuid);

	// End the file at the marker itself, with no later boundary to include it in a backup.
	write(access.path, capture[0 .. marker.offset + marker.source.length] ~ "\n");
	app.tasks[owner].history.reset(watermarkFromPath(access.path));
	app.historyPipeline.ensureHistoryLoaded(owner);
	auto ownerView = app.taskResources.testIndex[owner][resource];
	app.historyPipeline.ensureHistoryLoaded(ownerView);
	assert(!app.tasks[ownerView].resourceMissing);

	auto agent = access.agent;
	auto backupPath = buildPath(root, "projects", backupSession ~ ".jsonl");
	auto destination = HistoryForkDestination(backupSession, backupPath);
	auto snapshot = app.historyPipeline.readHistorySnapshot(owner, access);
	auto backup = forkTask(app.persistence, owner, access, snapshot.content, int.max, root, "local",
		"Undo backup", destination, &agent.rewriteSessionId, &agent.historyLinesDependentOn);
	assert(backup.tid > 0);
	HistorySnapshotBoundary entry;
	assert(snapshot.find("msg_mock_00007", entry));
	assert(truncateJsonl(access.path, snapshot.content, entry.firstLine,
		&agent.historyLinesDependentOn) > 0);
	app.tasks[owner].history.reset(watermarkFromPath(access.path));
	app.historyPipeline.ensureHistoryLoaded(ownerView);
	assert(app.tasks[owner].history.isLoaded && app.tasks[ownerView].resourceMissing);
	assert(app.resolveTaskHistory(ownerView).kind == TaskHistoryResolutionKind.missingResource);

	app.tasks[backup.tid] = TaskData(backup.tid, "local", root);
	app.tasks[backup.tid].agentName = "claude";
	app.tasks[backup.tid].agentSessionId = backupSession;
	app.tasks[backup.tid].history.reset(watermarkFromPath(backupPath));
	(cast(ClaudeCodeAgent) agent).registerHistoryPath(backupSession, backupPath, access.profile);
	app.taskSessionRunner.bindResourceTestOwner(backup.tid, new GatedSubmissionSession, agent, access.profile);
	app.historyPipeline.ensureHistoryLoaded(backup.tid);
	auto backupView = app.taskResources.testIndex[backup.tid][resource];
	assert(backupView != ownerView && app.tasks[backupView].parentTid == backup.tid);
	auto backupViewAccess = app.resolveTaskHistory(backupView).requireAccess();
	assert(backupViewAccess.path == backupPath && backupViewAccess.byteLimit.get == marker.offset);
}

@("Cold Codex discovery allocates nested tasks without scanning Claude sidecars")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	app.tasks[owner].agentName = "test";
	app.tasks[owner].agentSessionId = "owner-thread";
	auto agent = new ColdCodexDiscoveryTestAgent;
	app.runtimeState.testAgentsByName["test"] = agent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
	));
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent, profile);
	assert(app.resolveTaskHistory(owner).requireAccess().agent is agent);
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
	));

	auto child = TaskResource(TaskResourceKind.codex_thread, "child-thread");
	auto grandchild = TaskResource(TaskResourceKind.codex_thread, "grandchild-thread");
	auto discoveries = [
		ResourceDiscovery(grandchild, child.id, "Grandchild"),
		ResourceDiscovery(child, null, "Child"),
	];
	auto historyLength = app.tasks[owner].history.length;
	import std.algorithm : find;
	import std.datetime : Clock;
	app.taskList.publisher.flush();
	const firstFrame = fixture.socket.sent.length;
	const before = Clock.currStdTime;
	assert(app.taskResources.discover(owner, discoveries, ResourceDiscoveryOrigin.live).length == 2);
	const after = Clock.currStdTime;
	auto childTid = app.taskResources.testIndex[owner][child];
	auto grandchildTid = app.taskResources.testIndex[owner][grandchild];
	app.taskList.publisher.flush();
	@JSONPartial static struct FrameHeader
	{
		@JSONOptional string type;
		@JSONOptional int tid;
	}
	bool[int] introduced;
	foreach (frame; fixture.socket.sent[firstFrame .. $])
	{
		auto head = jsonParse!FrameHeader(frame);
		if (head.type == "task_updated")
			introduced[jsonParse!TaskUpdatedMessage(frame).task.tid] = true;
		else if (head.tid == childTid || head.tid == grandchildTid)
			assert(head.tid in introduced, "A virtual resource frame preceded its catalog row");
	}
	assert(childTid in introduced && grandchildTid in introduced);
	assert(app.tasks[childTid].parentTid == owner);
	assert(app.tasks[grandchildTid].parentTid == childTid);
	auto persistedRows = app.persistence.loadTasks();
	foreach (tid; [childTid, grandchildTid])
	{
		auto row = persistedRows.find!(r => r.tid == tid)[0];
		assert(app.tasks[tid].createdAt == app.tasks[tid].lastActive);
		assert(app.tasks[tid].createdAt >= before && app.tasks[tid].createdAt <= after);
		assert(row.createdAt == app.tasks[tid].createdAt && row.lastActive == app.tasks[tid].lastActive);
	}

	assert(app.taskResources.discover(owner, discoveries, ResourceDiscoveryOrigin.live).length == 2);
	assert(app.taskResources.testIndex[owner].length == 2 && app.persistence.loadTasks().length == 3);
	assert(app.taskResources.testIndex[owner][child] == childTid && app.taskResources.testIndex[owner][grandchild] == grandchildTid);
	assert(agent.scans == 0);
	assert(app.tasks[owner].history.length == historyLength, "Discovery emitted an unexpected diagnostic");

	import std.algorithm : find;
	import std.datetime.systime : unixTimeToStdTime;
	auto historical = TaskResource(TaskResourceKind.codex_thread, "historical-thread");
	const createdAt = unixTimeToStdTime(1795947027);
	const updatedAt = unixTimeToStdTime(1795947028);
	assert(app.taskResources.discover(owner, [
		ResourceDiscovery(historical, null, "Historical", createdAt: createdAt, lastActive: updatedAt),
	], ResourceDiscoveryOrigin.historyReplay).length == 1);
	const historicalTid = app.taskResources.testIndex[owner][historical];
	auto historicalRow = app.persistence.loadTasks().find!(row => row.tid == historicalTid)[0];
	assert(app.tasks[historicalTid].createdAt == createdAt && app.tasks[historicalTid].lastActive == updatedAt);
	assert(historicalRow.createdAt == createdAt && historicalRow.lastActive == updatedAt);
}

@("Migration-zeroed Claude virtual rows survive startup recovery and refill on owner history load")
unittest
{
	import std.algorithm : find;
	import std.datetime : SysTime;
	import std.path : dirName;
	import cydo.agent.drivers.claude_branches : claudeRewindMarkers;
	import cydo.workflow.history.last_work : recoverLastActive;

	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	enum sessionId = "c52ee7be-ca44-4591-927e-25814c861168";
	enum subId = "sub1";
	enum subStart = "2026-11-29T10:11:00.000Z";
	enum subEnd = "2026-11-29T10:12:30.000Z";
	enum ownerLastActive = 123_456_789L;

	auto markers = claudeRewindMarkers(capture);
	assert(markers.length >= 1 && markers[0].firstWorkAt > 0 && markers[0].lastWorkAt >= markers[0].firstWorkAt);

	auto scratch = TestDir("refill");
	auto root = scratch.path;
	auto dbPath = buildPath(root, "cydo.db");
	auto ownerPath = buildPath(root, "projects", sessionId ~ ".jsonl");
	auto subagentsDir = buildPath(root, "projects", sessionId, "subagents");
	mkdirRecurse(subagentsDir);
	write(ownerPath, capture);
	write(buildPath(subagentsDir, "agent-" ~ subId ~ ".meta.json"),
		`{"description":"Sub","agentType":"general-purpose","toolUseId":"tool-sub1","finished":true}`);
	write(buildPath(subagentsDir, "agent-" ~ subId ~ ".jsonl"),
		`{"type":"user","timestamp":"` ~ subStart ~ `","message":{"role":"user","content":"go"}}` ~ "\n"
		~ `{"type":"assistant","timestamp":"` ~ subEnd ~ `","message":{"role":"assistant","content":"done"}}` ~ "\n");

	int owner, subTid, preUndoTid;
	{
		auto seed = Persistence(dbPath, Durability.fast);
		owner = seed.createTask("local", root, "claude");
		seed.setAgentSessionId(owner, sessionId);
		seed.setLastActive(owner, ownerLastActive);
		subTid = seed.allocateResourceTask(owner, owner, TaskResourceKind.claude_subagent, subId,
			"native-subagent", "Sub", "completed", 0, 0, "tool-sub1");
		preUndoTid = seed.allocateResourceTask(owner, owner, TaskResourceKind.claude_pre_undo, markers[0].cutUuid,
			"undo-backup", markers[0].title, "completed", 0, 0);
	}

	auto app = makeResourceTestApp(root);
	app.persistence = Persistence(dbPath, Durability.fast);
	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(AgentDriver.claude, root);
	agent.registerHistoryPath(sessionId, ownerPath, profile);
	app.runtimeState.testAgentsByName["claude"] = agent;
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		subscribers: (int) => cast(Client[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		discoverResources: &app.taskResources.discoverFromHistory,
		resourceHistoryInvalidated: &app.publishResourceHistoryReset,
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		historyOperations: (int, Agent) => HistoryOperations.init,
		broadcastHistoryOperations: (int) {},
		sendToSubscribed: &app.clientHub.sendToSubscribed,
	));
	foreach (row; app.persistence.loadTasks())
	{
		auto td = TaskData(row.tid, row.workspace, row.projectPath);
		td.agentName = row.agentName;
		td.agentSessionId = row.agentSessionId;
		td.parentTid = row.parentTid;
		td.relationType = row.relationType;
		td.title = row.title;
		td.status = cast(TaskStatus) row.status;
		td.createdAt = row.createdAt;
		td.lastActive = row.lastActive;
		if (row.resourceKind.length)
			td.resource = TaskResource(cast(TaskResourceKind) row.resourceKind, row.resourceId);
		td.resourceToolUseId = row.resourceToolUseId;
		app.tasks[row.tid] = move(td);
	}
	app.taskResources.initializeLoaded();
	prepareHistoryIndexForTest(agent, profile);
	app.taskSessionRunner.bindResourceTestOwner(owner, new GatedSubmissionSession, agent, profile);

	// Startup recovery must leave zeroed virtual rows at 0.
	recoverLastActive(
		(scope void delegate(ref TaskData) visit) {
			foreach (ref td; app.tasks)
				visit(td);
		},
		&app.resolveTaskHistory,
		(int tid, long lastActive) { app.persistence.setLastActive(tid, lastActive); },
	);
	assert(app.tasks[subTid].createdAt == 0 && app.tasks[subTid].lastActive == 0);
	assert(app.tasks[preUndoTid].createdAt == 0 && app.tasks[preUndoTid].lastActive == 0);

	// Loading the owner's history refills both virtual rows from transcripts without touching the owner.
	app.tasks[owner].history.reset(watermarkFromPath(ownerPath));
	app.historyPipeline.ensureHistoryLoaded(owner);

	const expectedSubStart = SysTime.fromISOExtString(subStart).stdTime;
	const expectedSubEnd = SysTime.fromISOExtString(subEnd).stdTime;
	auto rows = app.persistence.loadTasks();
	auto ownerRow = rows.find!(r => r.tid == owner)[0];
	auto subRow = rows.find!(r => r.tid == subTid)[0];
	auto preUndoRow = rows.find!(r => r.tid == preUndoTid)[0];

	assert(app.tasks[subTid].createdAt == expectedSubStart && app.tasks[subTid].lastActive == expectedSubEnd);
	assert(subRow.createdAt == expectedSubStart && subRow.lastActive == expectedSubEnd);
	assert(app.tasks[preUndoTid].createdAt == markers[0].firstWorkAt
		&& app.tasks[preUndoTid].lastActive == markers[0].lastWorkAt);
	assert(preUndoRow.createdAt == markers[0].firstWorkAt && preUndoRow.lastActive == markers[0].lastWorkAt);
	assert(app.tasks[owner].lastActive == ownerLastActive && ownerRow.lastActive == ownerLastActive);
}

@("An orphaned Codex discovery reports a Codex diagnostic")
unittest
{
	import std.algorithm : startsWith;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto agent = new ColdCodexDiscoveryTestAgent;
	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	runner.resolveTaskHistoryOverride = (int tid) =>
		TaskHistoryResolution.access(HistoryAccess.driverServed(agent, profile, "owner-thread"));
	auto resource = TaskResource(TaskResourceKind.codex_thread, "orphan");
	auto discovery = ResourceDiscovery(resource, "missing-parent", "Orphan");
	auto history = &app.tasks[owner].history();
	auto initialLength = history.length;
	assert(app.taskResources.discover(owner, [discovery], ResourceDiscoveryOrigin.live).length == 0);
	assert(agent.scans == 0);
	assert(owner !in app.taskResources.testIndex);
	assert(history.length == initialLength + 1);
	@JSONPartial static struct DiagnosticSubject { string subject; }
	auto diagnostic = jsonParse!DiagnosticSubject(
		extractEventFromEnvelope(cast(string) (*history)[initialLength].toGC()));
	assert(diagnostic.subject.startsWith("Codex"), diagnostic.subject);
}

@("Reloading a stopped Claude owner regenerates one discovery diagnostic and retains its mirror diagnostic")
unittest
{
	import cydo.foundation.text.jsonl : jsonlRows;
	import std.range : drop, front;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto task = &app.tasks[owner];
	task.agentName = "claude";
	task.agentSessionId = "owner";
	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	runner.binding = typeof(runner.binding).init;
	auto agent = app.runtimeState.registeredAgent("claude");
	auto profile = NativeHistoryProfile(AgentDriver.claude, scratch.path);
	auto path = buildPath(scratch.path, "owner.jsonl");
	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	write(path, capture.jsonlRows.drop(2).front ~ "\n");
	auto subagents = buildPath(scratch.path, "owner", "subagents");
	mkdirRecurse(subagents);
	write(buildPath(subagents, "agent-orphan.meta.json"),
		`{"parentAgentId":"missing-parent","agentType":"Explore","toolUseId":"launch-orphan"}`);
	fixture.resolveHistoryWith((int) =>
		TaskHistoryResolution.access(HistoryAccess(agent, profile, task.agentSessionId, path)));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		discoverResources: &app.taskResources.discoverFromHistory,
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		sendToSubscribed: &app.clientHub.sendToSubscribed,
		broadcastHistoryOperations: (int) {},
	));

	size_t countDiagnostic(string subject)
	{
		@JSONPartial static struct DiagnosticProbe { string type, subject; }
		size_t count;
		foreach (ref frame; task.history)
		{
			auto diagnostic = jsonParse!DiagnosticProbe(extractEventFromEnvelope(cast(string) frame.toGC()));
			if (diagnostic.type == "cydo/task_diagnostic" && diagnostic.subject == subject)
				count++;
		}
		return count;
	}

	auto watermark = watermarkFromPath(path);
	app.clientHub.unsubscribeAll(owner);
	task.history.reset(watermark);
	app.historyPipeline.ensureHistoryLoaded(owner);
	assert(task.history.isLoaded && runner.sessionForTask(owner) is null);
	assert(countDiagnostic("Claude subagent discovery failed") == 1);
	app.taskResources.routeMirrorRows(owner,
		TaskResource(TaskResourceKind.claude_subagent, "unmapped"), ["mirror row"]);
	assert(countDiagnostic("Claude subagent mirror rows dropped") == 1);

	foreach (_; 0 .. 2)
	{
		task.history.reload(watermark);
		app.historyPipeline.ensureHistoryLoaded(owner);
		assert(task.history.isLoaded);
		assert(countDiagnostic("Claude subagent discovery failed") == 1);
		assert(countDiagnostic("Claude subagent mirror rows dropped") == 1);
	}
	assert(app.historyLineage.pendingTimer(owner) is null);
}

@("Owner history discovery preserves a Claude subagent created while its read is in flight")
unittest
{
	import std.algorithm : canFind, filter;
	import std.array : array;
	import cydo.workflow.history.file_load : FileHistoryRead;
	import cydo.workflow.history.pipeline : FileHistoryDone;

	auto scratch = TestDir("owner-live-discovery");
	auto root = scratch.path;
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	enum sessionId = "a2da1062-38b2-432a-8b54-f39ce9259971";
	enum parentId = "a1d9b13e52d65fce9";
	enum childId = "a3663792fbd53334f";
	const child = TaskResource(TaskResourceKind.claude_subagent, childId);
	app.tasks[owner].agentName = "claude";
	app.tasks[owner].agentSessionId = sessionId;
	auto agent = new ResourceSnapshotPathTestAgent;
	app.runtimeState.testAgentsByName["claude"] = agent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
	));
	auto profile = NativeHistoryProfile(AgentDriver.claude, root);
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent, profile);

	auto ownerPath = buildPath(root, sessionId ~ "-.jsonl");
	write(ownerPath,
		`{"type":"user","uuid":"prompt","parentUuid":null,"message":{"role":"user","content":"Start the subagent"}}` ~ "\n");
	auto sidecars = buildPath(root, sessionId ~ "-", "subagents");
	mkdirRecurse(sidecars);
	write(buildPath(sidecars, "agent-" ~ childId ~ ".meta.json"),
		`{"parentAgentId":"` ~ parentId ~ `","description":"Child","agentType":"general-purpose","toolUseId":"child-launch"}`);
	write(buildPath(root, sessionId ~ "-" ~ childId ~ ".jsonl"), "");

	void delegate() releaseRead;
	bool replayedChild;
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		subscribers: &app.clientHub.subscribers,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		discoverResources: (int tid, ResourceDiscovery[] discoveries) {
			app.taskResources.discoverFromHistory(tid, discoveries);
			replayedChild = discoveries.canFind!(entry => entry.resource == child);
		},
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		sendToSubscribed: &app.clientHub.sendToSubscribed,

		broadcastHistoryOperations: (int) {},
		runFileHistoryJob: (FileHistoryRead delegate() job, FileHistoryDone done) {
			assert(releaseRead is null);
			auto result = job();
			releaseRead = () => done(result, null);
		},
	));
	auto parent = ResourceDiscovery(
		resource: TaskResource(TaskResourceKind.claude_subagent, parentId),
		title: "Parent", toolUseId: "parent-launch",
	);
	assert(app.taskResources.discoverLive(owner, parent));
	const parentTid = app.taskResources.testIndex[owner][parent.resource];

	app.clientHub.unsubscribeAll(owner);
	app.tasks[owner].history.reset(watermarkFromPath(ownerPath));
	bool completed;
	app.historyPipeline.whenHistoryLoaded(owner, () { completed = true; });
	assert(releaseRead !is null && !completed);
	assert(child !in app.taskResources.testIndex[owner]);

	auto liveChild = ResourceDiscovery(resource: child, parentId: parentId, title: "Child",
		runState: ResourceRunState.running, toolUseId: "child-launch", runId: "run-1");
	assert(app.taskResources.discoverLive(owner, liveChild));
	const childTid = app.taskResources.testIndex[owner][child];
	assert(app.tasks[childTid].parentTid == parentTid);
	assert(app.tasks[childTid].resourceToolUseId == "child-launch");
	assert(!completed);

	releaseRead();
	assert(completed && replayedChild);
	assert(app.tasks[owner].history.isLoaded);
	assert(app.taskResources.testIndex[owner][child] == childTid);
	assert(app.tasks[childTid].parentTid == parentTid);
	assert(app.tasks[childTid].resourceToolUseId == "child-launch");
	auto rows = app.persistence.loadTasks().filter!(row => row.resourceId == childId).array;
	assert(rows.length == 1 && rows[0].tid == childTid);
	assert(rows[0].parentTid == parentTid && rows[0].resourceToolUseId == "child-launch");

	// Discovery failures for indexed resources are retained on the child.
	app.historyPipeline.ensureHistoryLoaded(childTid);
	foreach (tid; [owner, childTid])
	{
		@JSONPartial static struct DiagnosticProbe { string type, subject, body; }
		assert(app.tasks[tid].history.isLoaded);
		foreach (ref frame; app.tasks[tid].history)
		{
			auto diagnostic = jsonParse!DiagnosticProbe(extractEventFromEnvelope(cast(string) frame.toGC()));
			assert(diagnostic.type != "cydo/task_diagnostic"
				|| diagnostic.subject != "Claude subagent discovery failed", diagnostic.body);
		}
	}
}

@("A live Claude discovery with missing sidecars retains one diagnostic and its native row across reloads")
unittest
{
	import cydo.foundation.text.jsonl : jsonlRows;
	import std.range : drop, front;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto task = &app.tasks[owner];
	task.agentName = "claude";
	task.agentSessionId = "owner";
	auto agent = app.runtimeState.registeredAgent("claude");
	auto profile = NativeHistoryProfile(AgentDriver.claude, scratch.path);
	auto path = buildPath(scratch.path, "owner.jsonl");
	write(path, "");
	fixture.resolveHistoryWith((int) =>
		TaskHistoryResolution.access(HistoryAccess(agent, profile, task.agentSessionId, path)));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		discoverResources: &app.taskResources.discoverFromHistory,
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		sendToSubscribed: &app.clientHub.sendToSubscribed,
		broadcastHistoryOperations: (int) {},
	));

	enum capture = import("claude-virtual/nested-premetadata-capture.jsonl");
	@JSONPartial static struct StartProbe { string task_id, parent_task_id, run_id; }
	@JSONPartial static struct MirrorProbe { JSONFragment[] entries; }
	auto start = jsonParse!StartProbe(capture.jsonlRows.front);
	auto source = jsonParse!MirrorProbe(capture.jsonlRows.drop(1).front).entries[0].json;
	auto discovery = ResourceDiscovery(
		TaskResource(TaskResourceKind.claude_subagent, start.task_id),
		start.parent_task_id, "Subagent", ResourceRunState.running,
		runId: start.run_id, discoverySource: source.idup);
	auto watermark = watermarkFromPath(path);
	app.clientHub.unsubscribeAll(owner);
	task.history.reset(watermark);
	app.historyPipeline.ensureHistoryLoaded(owner);
	assert(!app.taskResources.discoverLive(owner, discovery));
	assert(owner !in app.taskResources.testIndex);

	void assertDiagnostic()
	{
		@JSONPartial static struct DiagnosticProbe { string type, subject, body; }
		size_t count;
		foreach (index, ref frame; task.history)
		{
			auto diagnostic = jsonParse!DiagnosticProbe(extractEventFromEnvelope(cast(string) frame.toGC()));
			if (diagnostic.type != "cydo/task_diagnostic" || diagnostic.subject != "Claude subagent discovery failed")
				continue;
			assert(diagnostic.body == start.task_id ~ ": Could not resolve launch metadata.", diagnostic.body);
			assert(task.history.rawAt(index) == source);
			count++;
		}
		assert(count == 1);
	}

	assertDiagnostic();
	foreach (_; 0 .. 2)
	{
		task.history.reload(watermark);
		app.historyPipeline.ensureHistoryLoaded(owner);
		assert(task.history.isLoaded);
		assertDiagnostic();
	}
}

@("App reports one diagnostic for each rejected driver history load across reloads")
unittest
{
	import std.algorithm : startsWith;

	Promise!DriverHistory read;
	size_t reads;
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path,
		(int, HistoryAccess) {
			reads++;
			return read = new Promise!DriverHistory;
		});
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	auto agent = new CodexAgent;
	task.agentName = "test";
	task.agentSessionId = "driver-session";
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	auto access = HistoryAccess.driverServed(agent, profile, task.agentSessionId);
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(access));
	auto watermark = Watermark.driverServed();
	task.history.reset(watermark);

	foreach (attempt; 1 .. 4)
	{
		bool completed;
		app.historyPipeline.whenHistoryLoaded(tid, () { completed = true; });
		assert(reads == attempt && !completed);
		auto detail = format!"driver read %d failed"(attempt);
		read.reject(new Exception(detail));
		drainNextTicks();
		assert(completed && task.history.isLoaded && task.history.length == 1);
		@JSONPartial static struct DiagnosticProbe { string type, subject, body; }
		auto diagnostic = jsonParse!DiagnosticProbe(
			extractEventFromEnvelope(cast(string) task.history[0].toGC()));
		assert(diagnostic.type == "cydo/task_diagnostic");
		assert(diagnostic.subject == "Failed to load session history");
		assert(diagnostic.body.startsWith(detail ~ "\n\n"), diagnostic.body);
		task.history.reload(watermark);
	}
}

@("WebSocket subtree Kill reports a scope failure and still stops the child")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	class FailedScopeKillSession : GatedSubmissionSession
	{
		bool held;
		override @property bool frozen() const { return held; }
		override void signalScopeKill() { throw new Exception("Scope kill write failed"); }
	}

	foreach (frozen; [false, true])
	{
		auto scratch = TestDir("ws-partial-subtree-kill");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto root = fixture.tid;
		auto child = app.persistence.createTask();
		app.tasks[child] = TaskData(child, "local", app.tasks[root].projectPath);
		app.tasks[child].parentTid = root;
		app.tasks[child].relationType = "subtask";
		foreach (tid; [root, child])
		{
			app.tasks[tid].status = TaskStatus.active;
			app.tasks[tid].agentName = "test";
			app.persistence.setLifecycleStatus(tid, TaskStatus.active, "", null);
		}
		auto session = new FailedScopeKillSession;
		auto agent = app.taskAgent(&app.tasks[root]).require();
		auto host = TaskSessionRunnerHost(
			getTask: (int tid) => tid in app.tasks,
			snapshotTaskIds: () => [root, child],
			currentConfig: () => &app.runtimeState.testConfig(),
			currentNativeHistoryEnv: () => &app.runtimeState.nativeHistoryEnv,
			taskTypeCatalog: app.taskTypeCatalog,
			taskAgent: &app.taskAgent,
			catalogChanged: &app.taskList.catalogChanged,
			transitionTaskFrom: &app.taskLifecycle.transitionTask,
			recordChildTerminal: (int) => false,
		);
		configureControllableSessionHost(host, agent);
		auto runner = makeTestTaskSessionRunner(host);
		app.taskSessionRunner = runner;
		app.tasks[root].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(root), ProcessState.Alive));
		app.tasks[child].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(child)));
		runner.installControllableSession(root, session, agent, NativeHistoryProfile(agent.driver, scratch.path), "");
		app.tasks[root].paused = session.held = frozen;

		bool staleWrite;
		if (!frozen)
			runner.wakeSession(root, (AgentSession target) {
				staleWrite = true;
				return resolve();
			}).ignoreResult();
		auto before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.kill, tid: root,
			scope_: Nullable!KillScope(KillScope.subtree))));
		drainNextTicks();

		assert(app.tasks[root].paused == frozen && app.tasks[root].status == TaskStatus.active && session.stops == 0);
		assert(app.tasks[root].treeKilled && !staleWrite);
		assert(app.tasks[child].status == TaskStatus.failed);
		ErrorMessage[] errors;
		foreach (frame; fixture.socket.sent[before .. $])
			if (jsonParse!TestPublicationProbe(frame).type == "error")
				errors ~= jsonParse!ErrorMessage(frame);
		assert(errors.length == 1 && errors[0].tid == root);
		import std.algorithm : canFind;
		assert(errors[0].message.canFind("Scope kill write failed"));

		if (!frozen)
		{
			app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(app, root, "Send after scope failure",
				"00000000-0000-4000-8000-0000000000f4")));
			drainNextTicks();
			assert(session.sendCalls == 1 && session.sources == [MessageSource.user]);
			assert(runner.sessionForTask(root) is session && !app.tasks[root].treeKilled);
			session.accept(0, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
		}
	}
}

@("Subtree Kill refuses buffered MCP dispatch until a user reopens the member")
unittest
{
	import cydo.domain.task_types.definition : CreatableEntryPointDef, SingletonAudience, SingletonDef;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;
	import std.conv : to;

	class DispatchSession : GatedSubmissionSession
	{
		bool refuseKill;
		override void signalScopeKill()
		{
			if (refuseKill)
				throw new Exception("Scope kill write failed");
		}
	}

	enum Scenario { single, buffered, suspended }
	foreach (scenario; [Scenario.single, Scenario.buffered, Scenario.suspended])
	{
		const subtree = scenario != Scenario.single;
		auto scratch = TestDir("subtree-mcp-dispatch");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto member = &app.tasks[tid];
		member.agentName = "test";
		member.taskType = "caller";
		member.status = TaskStatus.alive;
		app.persistence.setLifecycleStatus(tid, member.status, "", null);

		auto agent = app.taskAgent(member).require();
		auto host = TaskSessionRunnerHost(
			getTask: (int id) => id in app.tasks,
			snapshotTaskIds: () => [tid],
			currentConfig: () => &app.runtimeState.testConfig(),
			currentNativeHistoryEnv: () => &app.runtimeState.nativeHistoryEnv,
			taskTypeCatalog: app.taskTypeCatalog,
		);
		configureControllableSessionHost(host, agent);
		host.closeToolCalls = &app.closeToolCalls;
		host.openToolCalls = &app.openToolCalls;
		auto runner = makeTestTaskSessionRunner(host);
		app.taskSessionRunner = runner;
		member.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
		auto session = new DispatchSession;
		session.refuseKill = subtree;
		runner.installControllableSession(tid, session, agent, NativeHistoryProfile(agent.driver, ""), "");
		TaskTypeDef caller;
		caller.name = "caller";
		caller.creatable_entry_points = [CreatableEntryPointDef("review", default_: true)];
		TaskTypeDef worker;
		worker.name = "worker";
		int[] started;
		int singletonAttempts;
		int discoveryCalls;
		auto discovered = new Promise!void;
		app.workflowTools = makeAppDispatchTestBackend(app, WorkflowToolsHost(
			getTask: (int id) => id in app.tasks,
			afterWorkspacesSettled: (Promise!McpResult delegate() lookup) {
				++discoveryCalls;
				return discovered.then(lookup);
			},
			workspacesWithProject: (string path) => ["local"],
			taskTypesForProject: (string path) => [caller, worker],
			entryPointsForProject: (string path) => [UserEntryPointDef("review", "caller", "Review")],
			singletonsForProject: (string path) => [SingletonDef(name: "worker", task_type: "worker",
				offered_to: SingletonAudience.all)],
			readPromptFile: (string path, string project, string[string] vars) =>
				vars[path == "prompts/created_by_task.md" ? "prompt" : "message"],
			workDirectory: (const TaskData* task) => task.projectPath,
			createUserTask: (UserTaskSpec spec) {
				auto id = app.persistence.createTask(spec.workspace, spec.projectPath, "test");
				app.tasks[id] = TaskData(id, spec.workspace, spec.projectPath);
				return id;
			},
			startUserTask: (int id, string prompt) {
				assert(prompt == "Start a review");
				started ~= id;
				app.tasks[id].status = TaskStatus.active;
				app.persistence.setLifecycleStatus(id, TaskStatus.active, "", null);
				return resolve(SubmissionOutcome());
			},
			singletonForTask: (int id, string name, Exception delegate() beforeWrite) {
				assert(id == tid && name == "worker");
				++singletonAttempts;
				return reject!(int, Exception)(new Exception("Singleton startup refused by fixture"));
			},
		));

		McpResult dispatch(string tool, string args, string item)
		{
			McpResult[] replies;
			app.workflowTools.dispatchTool(tool, tid.to!string, item, JSONFragment(args), new ToolCallCancellation)
				.then((McpResult reply) { replies ~= reply; }).ignoreResult();
			drainNextTicks();
			assert(replies.length == 1);
			return replies[0];
		}
		enum create = `{"prompt":"Start a review","start":true}`;
		auto createInProject = `{"prompt":"Start a review","start":true,"project":`
			~ toJson(scratch.path) ~ "}";
		enum request = `{"to":"worker","message":"Review this"}`;
		if (scenario == Scenario.suspended)
		{
			auto cancellation = new ToolCallCancellation;
			McpResult[] replies;
			app.workflowTools.dispatchTool("CreateTask", tid.to!string, "suspended-create", JSONFragment(createInProject), cancellation)
				.then((McpResult reply) { replies ~= reply; }).ignoreResult();
			drainNextTicks();
			assert(discoveryCalls == 1 && replies.length == 0 && !cancellation.cancelled);
			assert(runner.killTaskTree(tid, (int) => true) == ["Scope kill write failed"]);
			assert(runner.sessionForTask(tid) is session && session.stops == 0);
			assert(cancellation.cancelled && member.treeKilled);
			discovered.fulfill();
			drainNextTicks();
			assert(replies.length == 1 && replies[0].isError && replies[0].text == "Cancelled by the agent");
			assert(app.tasks.length == 1 && app.persistence.loadTasks().length == 1 && started.length == 0);
			continue;
		}
		if (subtree)
		{
			assert(runner.killTaskTree(tid, (int) => true) == ["Scope kill write failed"]);
			foreach (tool, args; ["CreateTask": create, "Request": request])
			{
				auto result = dispatch(tool, args, "fenced-" ~ tool);
				assert(result.isError && result.text == "Task was killed");
				assert(member.status == TaskStatus.alive && member.turns.quiescent);
				assert(app.tasks.length == 1 && app.persistence.loadTasks().length == 1);
				assert(started.length == 0 && singletonAttempts == 0);
			}
			runner.wakeSession(tid, (AgentSession target) {
				assert(target is session);
				return resolve();
			}, userReopen: true).ignoreResult();
			drainNextTicks();
			assert(!member.treeKilled);
		}
		else
			assert(runner.killTask(tid, true) is null && session.stops == 1);

		discovered.fulfill();
		assert(!dispatch("CreateTask", subtree ? createInProject : create, "admitted-create").isError);
		assert(started == [tid + 1] && app.tasks.length == 2 && app.persistence.loadTasks().length == 2);
		auto requested = dispatch("Request", request, "admitted-request");
		assert(requested.isError && requested.text == "Singleton startup refused by fixture", requested.text);
		assert(singletonAttempts == 1);
	}
}

@("Unopened Claude subagent records live activity on mirror rows and run settle across revival")
unittest
{
	import cydo.agent.drivers.claude : killAndAwaitExit;
	import cydo.domain.tasks.model : stdTimeToUnixMillis;
	import cydo.foundation.text.jsonl : jsonlRows;
	import std.algorithm : any, find;
	import std.array : array;
	import std.datetime : Clock;
	import std.file : append;

	auto scratch = TestDir("unopened-subagent-activity");
	auto root = scratch.path;
	enum sessionId = "bf744ec4-a162-47c2-9674-9af17b75f05e";
	enum childId = "aed2b82bd39699839";
	auto session = new ClaudeCodeSession("true", sessionId);
	scope (exit) killAndAwaitExit(session);
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	fixture.configureInitialSubmission(root);
	app.projectRepos.admitBeforeLoop([root]);
	app.tasks[owner].projectPath = root;
	app.tasks[owner].agentName = "claude";
	app.tasks[owner].agentSessionId = sessionId;
	auto agent = new ResourceSnapshotPathTestAgent;
	app.runtimeState.testAgentsByName["claude"] = agent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentAgentScopeHost: () => app.runtimeState.agentScopeHost,
		taskTypeCatalog: app.taskTypeCatalog,
		closeToolCalls: (int) {},
		shuttingDown: () => false,
		resourceOwnerBindingChanged: &app.taskResources.refreshOwnerHistory,
		releaseResourceRuns: &app.taskResources.releaseRuns,
		catalogChanged: &app.taskList.catalogChanged,
		broadcastHistoryOperations: (int) {},
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent,
		NativeHistoryProfile(AgentDriver.claude, root));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		subscribers: &app.clientHub.subscribers,
		isSubscribed: &app.clientHub.isSubscribed,
		lastHistoryDelivery: &app.clientHub.lastHistoryDelivery,
		recordHistoryDelivery: &app.clientHub.recordHistoryDelivery,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		resourceHistoryInvalidated: &app.publishResourceHistoryReset,
		reloadResourceSubscriber: &app.clientHub.reloadResourceSubscriber,
		reportUnavailableHistory: &app.historyLineage.reportUnavailableHistory,
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		sendToSubscribed: &app.clientHub.sendToSubscribed,
		subscribe: (Client ws, int tid, Nullable!HistoryOperations ops, ulong generation) =>
			app.clientHub.subscribe(ws, tid, ops, generation),
		historyOperations: (int, Agent) => HistoryOperations.init,
		taskState: (int tid) => TaskStateMessage(tid: tid),
		broadcastHistoryOperations: (int) {},
		resourceFeedActivity: &app.recordResourceFeedActivity,
	));
	auto childPath = buildPath(root, sessionId ~ "-" ~ childId ~ ".jsonl");
	write(buildPath(root, sessionId ~ "-.jsonl"), "");
	write(childPath, "");
	enum long sentinel = 1;
	int child = 0;
	bool firstBatchHooked;
	size_t sentBeforeFirstBatch;
	long beforeFirstBatch;
	bool discover(ref ResourceDiscovery discovery) { return app.taskResources.discoverLive(owner, discovery); }
	void routeRows(TaskResource resource, string[] rows)
	{
		if (!firstBatchHooked)
		{
			// Reset after discovery/allocation and before routing so the first-batch
			// assertion exercises appendResourceRows rather than discovery stamping.
			firstBatchHooked = true;
			child = app.taskResources.testIndex[owner][TaskResource(TaskResourceKind.claude_subagent, childId)];
			app.tasks[child].lastActive = sentinel;
			app.persistence.setLastActive(child, sentinel);
			sentBeforeFirstBatch = fixture.socket.sent.length;
			beforeFirstBatch = Clock.currStdTime;
		}
		foreach (row; rows)
			append(childPath, row ~ "\n");
		app.taskResources.routeMirrorRows(owner, resource, rows);
	}
	session.onResourceDiscovered = &discover;
	session.onResourceRows = &routeRows;

	enum capture = import("claude-virtual/revived-live-routing.jsonl");
	auto frames = capture.jsonlRows.array;
	assert(frames.length == 18);

	// Frames 0..1: initial task_started buffers until the first agent_metadata mirror frame
	// allocates the child subagent and records activity for that mirror batch.
	session.translateTestLine(frames[0]);
	assert(owner !in app.taskResources.testIndex);
	session.translateTestLine(frames[1]);
	assert(firstBatchHooked && child != 0);
	assert(!app.tasks[child].history.isLoaded && app.tasks[child].history.resourceReplay is null);

	void resetSentinel()
	{
		app.tasks[child].lastActive = sentinel;
		app.persistence.setLastActive(child, sentinel);
		app.taskList.publisher.flush();
	}
	long persistedLastActive()
	{
		return app.persistence.loadTasks().find!(row => row.tid == child)[0].lastActive;
	}
	void assertUnopened()
	{
		assert(!app.tasks[child].history.isLoaded && app.tasks[child].history.resourceReplay is null);
	}
	void assertBroadcast(size_t sentBefore, long expected)
	{
		app.taskList.publisher.flush();
		const expectedMs = stdTimeToUnixMillis(expected);
		assert(fixture.socket.sent[sentBefore .. $].any!((frame) {
			if (!jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
				return false;
			auto updated = jsonParse!TestCatalogPublication(frame);
			return updated.task.tid == child && updated.task.last_active == expectedMs;
		}), toJson(fixture.socket.sent[sentBefore .. $]));
	}
	const initActual = app.tasks[child].lastActive;
	assert(initActual >= beforeFirstBatch);
	assert(persistedLastActive() == initActual);
	assertBroadcast(sentBeforeFirstBatch, initActual);

	void assertBumped(scope void delegate() action)
	{
		resetSentinel();
		const sentBefore = fixture.socket.sent.length;
		const before = Clock.currStdTime;
		action();
		const actual = app.tasks[child].lastActive;
		assert(actual >= before);
		assert(persistedLastActive() == actual);
		assertBroadcast(sentBefore, actual);
		assertUnopened();
	}
	void assertUnchanged(scope void delegate() action, bool expectUnopened = true)
	{
		resetSentinel();
		action();
		assert(app.tasks[child].lastActive == sentinel);
		assert(persistedLastActive() == sentinel);
		if (expectUnopened)
			assertUnopened();
	}

	// Remaining run 1 rows (user/attachments, assistant).
	foreach (i; [2, 3])
		assertBumped(() { session.translateTestLine(frames[i]); });
	// Run 1 task_notification (completed) does not stamp on its own; trailing rows still bump.
	assertUnchanged(() { session.translateTestLine(frames[4]); });
	foreach (i; [5, 6, 7])
		assertBumped(() { session.translateTestLine(frames[i]); });
	// Run 1 settle on owner result bumps once; a second result is a no-op.
	assertBumped(() {
		session.translateTestLine(frames[8]);
		app.taskResources.deliverRuns(owner);
	});
	assertUnchanged(() {
		session.translateTestLine(frames[9]);
		app.taskResources.deliverRuns(owner);
	});

	// Revival task_started (run 2) leaves the sentinel untouched.
	assertUnchanged(() { session.translateTestLine(frames[10]); });
	// Next agent_metadata mirror frame bumps.
	assertBumped(() { session.translateTestLine(frames[11]); });
	// Run 2 task_notification (completed) does not stamp; trailing rows after it still bump.
	assertUnchanged(() { session.translateTestLine(frames[12]); });
	foreach (i; [13, 14, 15])
		assertBumped(() { session.translateTestLine(frames[i]); });
	// Run 2 settle bumps once; second result does not.
	assertBumped(() {
		session.translateTestLine(frames[16]);
		app.taskResources.deliverRuns(owner);
	});
	assertUnchanged(() {
		session.translateTestLine(frames[17]);
		app.taskResources.deliverRuns(owner);
	});

	// After settle, a re-sent mirror frame leaves the sentinel unchanged and records a dropped-rows diagnostic.
	assertUnchanged(() { session.translateTestLine(frames[15]); });

	// Cold open after settle leaves the sentinel unchanged and surfaces the retained dropped-rows diagnostic.
	assertUnchanged(() {
		app.historyPipeline.handleRequestHistory(fixture.socket.client, child);
	}, expectUnopened: false);
	assert(app.tasks[child].history.isLoaded);
	size_t countDroppedDiagnostic(int tid)
	{
		@JSONPartial static struct DiagnosticProbe { string type, subject; }
		size_t count;
		foreach (ref frame; app.tasks[tid].history)
		{
			auto diagnostic = jsonParse!DiagnosticProbe(extractEventFromEnvelope(cast(string) frame.toGC()));
			if (diagnostic.type == "cydo/task_diagnostic" && diagnostic.subject == "Claude subagent mirror rows dropped")
				count++;
		}
		return count;
	}
	assert(countDroppedDiagnostic(child) == 1);
}
