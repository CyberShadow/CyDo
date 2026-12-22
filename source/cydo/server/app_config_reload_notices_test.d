module cydo.server.app_config_reload_notices_test;

import cydo.workflow.workspace.project_repos : ProjectRepoResolution;

version (unittest) import cydo.workflow.history.pipeline : taskDetailsFrameForTest;

import cydo.domain.tasks.model : TaskTable;

version (unittest):

import cydo.protocol : TasksListMessage, TaskCatalogUpdatedMessage, TaskUpdatedMessage, TaskCatalogRow;

import cydo.foundation.testing.websocket : TestWebSocket;

version (unittest) import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner, withTestAdmissionDefaults;
import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
version (unittest) import cydo.foundation.testing : ScopedEnv, initTestRepo, repositoryTestPath, testGitEnvironment, checkedTestGit, TestDir;
import core.lifetime : move;
import core.time : MonoTime, seconds;
import std.algorithm : any, canFind, sort, uniq;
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
	ToolDescriptionViolation, checkRenderedCydoToolDescriptionViolations;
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
import cydo.workflow.sessions.yield_gates : YieldGateFinding, evaluateWorktreeBranchGate;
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
import cydo.protocol : CydoMeta, AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, AgentAvailability, CompactOperation, CompactionMechanism, HistoryOperations, NoticeLevel, TaskCatalogRow, TaskStatus, TaskUpdatedMessage, TasksListMessage, WsMessage, WsRequestType;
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
import cydo.server.notices : encodeNoticeKey;
import cydo.server.task_prompts : isKnownPromptParityAgent;

unittest // Launch eligibility and task snapshots agree on the stored workspace.
{
	import std.typecons : tuple;

	auto root = TestDir("browse-only");
	auto app = new App(buildPath(root.path, "config"));
	auto local = buildPath(root.path, "local");
	auto sharedRoot = buildPath(root.path, "shared");
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: local),
		WorkspaceConfig(name: "shared", root: sharedRoot)];
	auto project = buildPath(local, "project");
	auto otherProject = buildPath(sharedRoot, "project");
	auto outside = buildPath(root.path, "elsewhere");

	foreach (entry; [
		tuple("", "", TaskStatus.pending, true),
		tuple("", project, TaskStatus.pending, true),
		tuple("local", outside, TaskStatus.pending, true),
		tuple("local", otherProject, TaskStatus.pending, true),
		tuple("removed", project, TaskStatus.pending, true),
		tuple("removed", "", TaskStatus.pending, true),
		tuple("local", "", TaskStatus.pending, false),
		tuple("local", project, TaskStatus.pending, false),
		tuple("", project, TaskStatus.importable, true),
		tuple("", outside, TaskStatus.importable, true),
	])
	{
		auto task = TaskData(1, entry[0], entry[1]);
		task.status = entry[2];
		auto browseOnly = app.taskLaunchRefusal(task) !is null;
		assert(browseOnly == entry[3]);
		auto availability = app.taskLaunchAvailability(task);
		import cydo.web.snapshots : buildTaskDetails;
		auto snapshot = buildCatalogRow(task, 0, false, task.projectPath, availability.browseOnly);
		auto details = buildTaskDetails(task, availability.importDestinations,
			availability.importUnavailableReason);
		assert(snapshot.browse_only == entry[3]);
		if (task.status == TaskStatus.importable)
		{
			assert(toJson(details).canFind(`"import_workspaces":[]`));
			assert(details.import_unavailable_reason == (entry[1] == outside ? "uncovered" : "other"));
		}
		else
			assert(!toJson(details).canFind(`"import_workspaces"`));
	}
}

unittest // Config reload publishes browse-only changes only for affected tasks.
{
	import cydo.runtime.config : configPath;
	import cydo.runtime.image.converter : UnavailableHeicConverter;
	import cydo.workflow.discovery.service : WorkspaceDiscoveryJob, WorkspaceDiscoveryOutcome;
	import std.algorithm : map;
	import std.array : array;

	auto root = TestDir("browse-only-reload");
	auto fixture = new GatedSubmissionFixture(":memory:", root.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	app.taskSessionRunner = new GatedSubmissionRunner(app, null);
	app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
	auto configFile = configPath(app.configDir);
	mkdirRecurse(app.configDir);
	auto a = buildPath(root.path, "a");
	auto b = buildPath(root.path, "b");
	mkdirRecurse(a);
	mkdirRecurse(b);
	auto workspaceA = "  a: {root: " ~ toJson(a) ~ "}\n";
	auto workspaceB = "  b: {root: " ~ toJson(b) ~ "}\n";
	enum configHeader = "default_agent: claude\nworkspaces:\n";
	auto fullConfig = configHeader ~ workspaceA ~ workspaceB;
	write(configFile, fullConfig);
	app.runtimeState.testConfig = loadRuntimeConfig(app.configDir);
	app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost.init);
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: (const(string)[] paths) { app.projectRepos.admitBeforeLoop(paths); return resolve(); },
		snapshotTasks: &app.snapshotDiscoveryTasks,
		snapshotNativeSessionOwners: &app.snapshotNativeSessionOwners,
		broadcastScanStatus: (bool active) {},
		broadcastWorkspaces: (WorkspaceInfo[] workspaces) {},
		workspacesDiscovered: () {},
		reportDiscoveryFailures: (string[string] errors) {},
		reportImportFailures: (ImportFailure[]) {},
	), null, (WorkspaceDiscoveryJob[] jobs) =>
		resolve(jobs.map!(job => WorkspaceDiscoveryOutcome(job.workspace, true)).array));
	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	foreach (tid; app.tasks.keys)
		app.tasks.remove(tid);
	app.tasks[1] = TaskData(1, "a", a);
	app.tasks[2] = TaskData(2, "b", b);
	app.tasks[1].status = TaskStatus.completed;
	app.tasks[2].status = TaskStatus.completed;

	void assertReload(string config, bool[] expected, bool accepted = true)
	{
		app.taskList.publisher.flush();
		socket.sent = null;
		write(configFile, config);
		if (accepted)
			reloadConfigAndWaitForCommit(app);
		else
			app.runtimeState.requestReload();
		drainNextTicks();
		bool[] updates;
		foreach (payload; socket.sent)
		{
			if (jsonParse!TestPublicationProbe(payload).type != "task_catalog_updated")
				continue;
			auto update = jsonParse!TaskCatalogUpdatedMessage(payload);
			assert(update.task.tid == 1);
			updates ~= update.task.browse_only;
		}
		assert(updates == expected);
		drainNextTicks();
	}

	assertReload(configHeader ~ workspaceB, [true]);
	assertReload(fullConfig, [false]);
	assertReload(configHeader ~ "  a: {root: ~}\n", [], false);

	auto runner = new GatedSubmissionRunner(app, fixture.session);
	runner.binding.agent = app.runtimeState.tryAgentByName("claude");
	app.taskSessionRunner = runner;
	foreach (ref task; app.tasks)
	{
		task.agentName = "claude";
		task.agentSessionId = "saved-session";
	}
	assert(app.currentTaskRefusals(app.tasks[1]).fork.isNull);
	assertReload(fullConfig ~ "ui: { sidebar: { sort: activity } }\n", []);
}

@("Config reload broadcasts the addition and removal of the config workspace")
unittest
{
	import cydo.protocol : ServerStatusMessage, WorkspacesListMessage;
	import cydo.workflow.discovery.service : WorkspaceDiscoveryJob, WorkspaceDiscoveryOutcome;
	import std.algorithm : find, map;
	import std.array : array;

	auto scratch = TestDir("config-editor-reload");
	auto home = ScopedEnv(["HOME": scratch.sub("home")]);
	auto configDir = scratch.sub("config");
	auto configFile = configPath(configDir);
	auto definitions = buildPath(scratch.path, "task-types.yaml");
	write(definitions, "task_types: {}\n");
	mkdirRecurse(buildPath(scratch.path, "prompts"));
	write(buildPath(scratch.path, "prompts", "blank.md"), "{{ task_description }}\n");
	enum baseConfig = "workspaces: {}\ndefault_agent: claude\n";
	write(configFile, baseConfig ~ "ui: {config_editor: false}\n");

	auto app = setupProjectConfigReloadTest(configDir, scratch.path, definitions);
	scope (exit) app.configWatcher.stop();
	// Complete scans in-process so the test observes the reload broadcast
	// without launching the discovery subprocess.
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: paths => resolve(),
		snapshotTasks: &app.snapshotDiscoveryTasks,
		snapshotNativeSessionOwners: &app.snapshotNativeSessionOwners,
		broadcastScanStatus: (bool) {},
		broadcastWorkspaces: (WorkspaceInfo[]) {},
		workspacesDiscovered: () {},
		reportDiscoveryFailures: (string[string]) {},
		reportImportFailures: (ImportFailure[]) {},
	), null, (WorkspaceDiscoveryJob[] jobs) =>
		resolve(jobs.map!(job => WorkspaceDiscoveryOutcome(job.workspace, true)).array));
	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);

	void checkReload(string flag, bool enabled)
	{
		socket.sent = null;
		write(configFile, baseConfig ~ "ui: {config_editor: " ~ flag ~ "}\n");
		reloadConfigAndWaitForCommit(app);

		auto workspaceFrames = socket.sent.find!(frame =>
			jsonParse!TestPublicationProbe(frame).type == "workspaces_list");
		assert(workspaceFrames.length, "Reload should broadcast workspaces");
		auto workspaces = jsonParse!WorkspacesListMessage(workspaceFrames[0]).workspaces;
		assert(workspaces.canFind!(workspace => workspace.name == "local"));
		assert(workspaces.canFind!(workspace => workspace.name == "cydo-config") == enabled);

		auto statusFrames = socket.sent.find!(frame =>
			jsonParse!TestPublicationProbe(frame).type == "server_status");
		assert(statusFrames.length, "Reload should broadcast server status");
		auto status = jsonParse!ServerStatusMessage(statusFrames[0]).ui.config_editor;
		assert(status.enabled == enabled);
		assert(status.config_path == configFile);
		drainNextTicks();
	}

	checkReload("true", true);
	checkReload("false", false);
}

unittest // Config reload publishes agent changes only after validation.
{
	import std.array : replace;
	import std.datetime : Clock;
	import std.logger : sharedLog;
	import cydo.auth.credential : PasswordCredential;
	import cydo.auth.sessions : SessionStore;
import cydo.protocol : AuthMethod;
	import cydo.runtime.config : configPath;
	import cydo.web.auth_http : AuthGate;

	enum original = "workspaces: {}\ndefault_agent: work-claude\n"
		~ "agents:\n  work-claude:\n    driver: claude\n"
		~ "    model_aliases:\n      large: before-reload\n"
		~ "  other:\n    driver: claude\n";

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-rejected-config-reload");
	scope (exit)
	{
		rmdirRecurse(root);
	}

	auto configDir = buildPath(root, "config");
	mkdirRecurse(configDir);
	auto configFile = configPath(configDir);
	write(configFile, original);

	mkdirRecurse(buildPath(root, "prompts"));
	write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions, "task_types:\n  worker:\n    agent: work-claude\n");
	auto app = new App(configDir);
	app.runtimeState.testConfig = loadRuntimeConfig(configDir);
	app.configWatcher = new ConfigWatcher(configDir, ConfigWatcherHost(onConfigChanged: () {}));
	app.configWatcher.start(app.config.ui.custom_css.path);
	scope (exit) app.configWatcher.stop();
	app.taskTypeCatalog = new TaskTypeCatalog(configDir, root, definitions,
		name => agentLeaves(app.config, name));
	app.taskTypeCatalog.reloadGlobal();
	app.runtimeState.createAgents();

	auto acceptedConfig = app.config;
	auto acceptedAgents = app.runtimeState.testAgentsByName.dup;
	auto acceptedDefault = app.runtimeState.registeredAgent(app.defaultAgentName(""));

	auto nullRoot = original.replace("workspaces: {}", "workspaces: {home: {root: ~}}");
	foreach (candidate; [
		original.replace("default_agent: work-claude", "default_agent: missing"),
		"workspaces: {}\ndefault_agent: other\nagents:\n  other:\n    driver: claude\n",
		nullRoot,
	])
	{
		write(configFile, candidate);
		app.runtimeState.requestReload();
		drainNextTicks();
		assert(app.config == acceptedConfig, candidate);
		assert(app.runtimeState.testAgentsByName.length == acceptedAgents.length, candidate);
		foreach (name, originalAgent; acceptedAgents)
			assert(app.runtimeState.testAgentsByName.get(name, null) is originalAgent, name);
		assert(app.runtimeState.registeredAgent(app.defaultAgentName("")) is acceptedDefault, candidate);
		auto notice = "config" in app.notices;
		assert(notice !is null, "A rejected config reload should raise a notice");
		assert(notice.level == NoticeLevel.alert);
		assert(notice.description == "config.yaml was not reloaded");
		assert(notice.impact == "Keeping the previously loaded version.");
		assert(notice.action.canFind(configFile));
		if (candidate == nullRoot)
			assert(notice.action.canFind("required value is null"), notice.action);
	}

	version (linux)
	{
		import cydo.runtime.launch.agent_scope : agentScopeProbeRequest, probeAgentScopeHost;

		write(configFile, original ~ "sandbox: {limits: {memory: {max: 1G}}}\n");
		auto candidate = loadRuntimeConfig(configDir);
		auto request = agentScopeProbeRequest(configDir, candidate, true);
		auto failure = collectException(probeAgentScopeHost(request));
		assert(failure !is null && failure.msg.canFind("systemd user service"));
		assert(!app.applyRuntimeConfig(app.runtimeState.testReload()));
		assert(app.config == acceptedConfig);
		assert(app.runtimeState.agentScopeHost.isNull);
		auto notice = "config" in app.notices;
		assert(notice !is null);
		assert(notice.description == "config.yaml was not reloaded");
		assert(notice.action == configFile ~ ": invalid: " ~ failure.msg, notice.action);
	}

	// Exercise the same config and agent publication as the watcher callback.
	auto oldLogLevel = (cast()sharedLog).logLevel;
	scope (exit) (cast()sharedLog).logLevel = oldLogLevel;
	assert(acceptedDefault.resolveModelSpec("large").model == "before-reload");
	write(configFile, original.replace("before-reload", "after-reload")
		.replace("other:\n    driver: claude", "other:\n    driver: codex")
		.replace("default_agent: work-claude", "default_agent: other"));
	version (linux)
	{
		import std.conv : octal;
		import std.file : setAttributes;

		auto bin = buildPath(root, "bin");
		mkdirRecurse(bin);
		auto marker = buildPath(root, "systemctl-invoked");
		auto systemctl = buildPath(bin, "systemctl");
		write(systemctl, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \""
			~ marker ~ "\"\n");
		setAttributes(systemctl, octal!700);
		auto pathEnv = ScopedEnv(["PATH": bin ~ ":" ~ environment.get("PATH", "")]);
		assert(app.applyRuntimeConfig(app.runtimeState.testReload()));
		assert(!exists(marker));
	}
	else
		assert(app.applyRuntimeConfig(app.runtimeState.testReload()));
	assert("config" !in app.notices, "An accepted config reload should clear the notice");
	assert(app.runtimeState.registeredAgent("work-claude") is acceptedDefault);
	assert(acceptedDefault.resolveModelSpec("large").model == "after-reload");
	assert(app.runtimeState.registeredAgent("other") !is acceptedAgents["other"]);
	assert(app.runtimeState.registeredAgent("other").driver == AgentDriver.codex);
	assert(app.defaultAgentName("") == "other");

	// Register a live socket before aging its session past the new lifetime.
	auto persistence = Persistence(":memory:", Durability.fast);
	auto auth = new AuthGate(true, &persistence, Nullable!PasswordCredential.init,
		lifetime: () => app.config.auth.lifetimeSeconds());
	app.transport = new TransportAdapter(null, WebSocketCallbacks.init,
		null, null, McpCallbacks.init, auth);
	auto sessions = SessionStore(&persistence, () => Clock.currTime());
	auto token = sessions.create(AuthMethod.password, "");
	auto socket = new TestWebSocket;
	scope (exit)
		socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auth.register(socket, sessions.validate(token, "").get.hash);
	persistence.db.db.exec("UPDATE auth_sessions SET last_seen_at = last_seen_at - 10800");
	assert(!sessions.validate(token, "").isNull);
	assert(socket.state == ConnectionState.connected);

	write(configFile, original ~ "auth: {session_lifetime: {hours: 2}}\n");
	assert(app.applyRuntimeConfig(app.runtimeState.testReload()));
	foreach (string hash; persistence.db.stmt!"SELECT token_hash FROM auth_sessions".iterate())
		assert(false, "Reload should delete the expired session: " ~ hash);
	assert(socket.state == ConnectionState.disconnected,
		"Reload should disconnect the expired session's WebSocket");
}

@("A missing agent credential does not interrupt WebSocket bootstrap or config reload")
unittest
{
	import std.algorithm : canFind, find;
	import std.logger : sharedLog;
	import std.range : empty, front;
	import cydo.protocol : AgentsListMessage;
	import cydo.runtime.config : configPath;

	auto root = TestDir("agent-catalog-credential");
	auto configDir = buildPath(root.path, "config");
	mkdirRecurse(configDir);
	mkdirRecurse(buildPath(root.path, "prompts"));
	write(buildPath(root.path, "prompts", "blank.md"), "Blank prompt\n");
	auto definitions = buildPath(root.path, "task-types.yaml");
	write(definitions, "task_types: {}\n");
	auto credential = buildPath(root.path, "missing-credential");
	auto configFile = configPath(configDir);
	void writeConfig(string displayName)
	{
		write(configFile, "workspaces: {}\ndefault_agent: working\nagents:\n"
			~ "  working:\n    driver: claude\n    display_name: " ~ displayName ~ "\n"
			~ "    sandbox:\n      env:\n        CYDO_CLAUDE_BIN: " ~ toJson(thisExePath) ~ "\n"
			~ "  optional:\n    driver: claude\n"
			~ "    sandbox:\n      env:\n        ANTHROPIC_API_KEY: "
			~ toJson(`{{ read_file("` ~ credential ~ `") | trim }}`) ~ "\n");
	}
	writeConfig("Before reload");
	auto app = setupProjectConfigReloadTest(configDir, root.path, definitions);
	app.persistence = Persistence(":memory:", Durability.fast);
	app.initializeDraftImageService();
	scope (exit) app.configWatcher.stop();
	auto oldLogLevel = (cast()sharedLog).logLevel;
	scope (exit) (cast()sharedLog).logLevel = oldLogLevel;

	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);

	void assertCatalog(string payload, string displayName)
	{
		auto catalog = jsonParse!AgentsListMessage(payload);
		assert(catalog.default_agent == "working");
		auto working = catalog.agents.find!(entry => entry.name == "working");
		assert(!working.empty && working.front.availability == AgentAvailability.available, payload);
		assert(working.front.display_name == displayName, payload);
		auto optional = catalog.agents.find!(entry => entry.name == "optional");
		assert(!optional.empty && optional.front.availability == AgentAvailability.unavailable, payload);
		assert(optional.front.unavailable_reason.canFind(credential), payload);
	}

	registerTestWebSocket(app, socket, "", true);
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	drainNextTicksAndDueTimers();
	auto bootstrap = socket.sent.find!(frame => jsonParse!TestPublicationProbe(frame).type == "agents_list");
	assert(!bootstrap.empty, "Bootstrap should send the agent catalog");
	assertCatalog(bootstrap.front, "Before reload");
	assert(bootstrap[1 .. $].canFind!(frame =>
		jsonParse!TestPublicationProbe(frame).type == "tasks_list"
		&& jsonParse!TasksListMessage(frame).complete),
		"Bootstrap should complete the task snapshot after the catalog");

	socket.sent = null;
	writeConfig("After reload");
	reloadConfigAndWaitForCommit(app);
	auto reload = socket.sent.find!(frame => jsonParse!TestPublicationProbe(frame).type == "agents_list");
	assert(!reload.empty, "Reload should broadcast the agent catalog");
	assertCatalog(reload.front, "After reload");
	assert(reload[1 .. $].canFind!(frame => jsonParse!TestPublicationProbe(frame).type == "task_types_list"),
		"Reload should broadcast task types after the catalog");
	assert(reload[1 .. $].canFind!(frame => jsonParse!TestPublicationProbe(frame).type == "server_status"),
		"Reload should broadcast server status after the catalog");
	drainNextTicks();
}

@("Removing a runnable agent without pools keeps the previous project task types")
unittest
{
	import cydo.runtime.config : configPath;

	enum remaining = "workspaces: {}\ndefault_agent: claude\nagents:\n  claude: {driver: claude}\n";
	auto scratch = TestDir("agent-removal-reload");
	auto configDir = buildPath(scratch.path, "config");
	mkdirRecurse(configDir);
	auto configFile = configPath(configDir);
	write(configFile, remaining ~ "  retired: {driver: claude}\n");

	mkdirRecurse(buildPath(scratch.path, "prompts"));
	write(buildPath(scratch.path, "prompts", "blank.md"), "Blank prompt\n");
	auto definitions = buildPath(scratch.path, "task-types.yaml");
	write(definitions, "task_types: {worker: {agent: claude}}\n");
	auto project = buildPath(scratch.path, "project");
	mkdirRecurse(buildPath(project, ".cydo"));
	project = canonicalProjectPath(project);
	auto overridePath = buildPath(project, ".cydo", "task-types.yaml");
	write(overridePath, "task_types: {worker: {allowed_agents: [claude, retired]}}\n");

	auto app = setupProjectConfigReloadTest(configDir, scratch.path, definitions);
	scope (exit) app.configWatcher.stop();

	auto catalog = app.taskTypeCatalog;
	enum allowed = ["claude", "retired"];
	assert(catalog.loadError(project) is null);
	assert(catalog.getTaskTypesForProject(project).byName("worker").allowed_agents.value == allowed);

	write(configFile, remaining);
	reloadConfigAndWaitForCommit(app);
	assert("retired" !in app.config.agents && "retired" !in app.runtimeState.testAgentsByName,
		"The global config reload should remove retired");
	assert("config" !in app.notices);
	auto error = catalog.loadError(project);
	assert(error.canFind(overridePath) && error.canFind("worker.allowed_agents: 'retired'"), error);
	auto notice = ("task-types:" ~ encodeNoticeKey(project)) in app.notices;
	assert(notice !is null && notice.impact == "Keeping the previously loaded version.");
	assert(catalog.getTaskTypesForProject(project).byName("worker").allowed_agents.value == allowed);
}

@("Config reload rejects shrinking a pool in a project keep-context cluster")
unittest
{
	import std.array : replace;

	alias Fixture = KeepContextConfigReloadFixture;
	auto scratch = TestDir("shrink-pool-reload");
	auto fixture = Fixture(scratch.path, Fixture.matchingPools, Fixture.cluster);
	auto app = fixture.app;
	scope (exit) app.configWatcher.stop();

	auto catalog = app.taskTypeCatalog;
	auto originalTypes = catalog.getTaskTypesForProject(fixture.project);
	assert(catalog.loadError(fixture.project) is null);
	assert(originalTypes.byName("successor") !is null);
	auto originalConfig = app.config;

	fixture.reload(Fixture.matchingPools.replace("p: {pool: {members: [b, c]",
		"p: {pool: {members: [b]"), false);

	auto notice = "config" in app.notices;
	assert(notice !is null && notice.level == NoticeLevel.alert);
	assert(notice.description == "config.yaml was not reloaded");
	assert(notice.action.canFind(fixture.project) && notice.action.canFind("keep_context cluster"), notice.action);
	assert(app.config == originalConfig);
	assert(catalog.loadError(fixture.project) is null);
	assert(catalog.getTaskTypesForProject(fixture.project) is originalTypes);
}

@("Config reload rejects shrinking an inner pool in a project keep-context cluster")
unittest
{
	import std.array : replace;

	alias Fixture = KeepContextConfigReloadFixture;
	auto scratch = TestDir("shrink-inner-pool-reload");
	enum inner = "  inner: {pool: {members: [b, c], strategy: least_recently_used}}\n";
	auto config = Fixture.matchingPools.replace("p: {pool: {members: [b, c]",
		"p: {pool: {members: [inner]") ~ inner;
	auto fixture = Fixture(scratch.path, config, Fixture.cluster);
	auto app = fixture.app;
	scope (exit) app.configWatcher.stop();

	auto catalog = app.taskTypeCatalog;
	auto originalTypes = catalog.getTaskTypesForProject(fixture.project);
	assert(catalog.loadError(fixture.project) is null);
	assert(originalTypes.byName("successor") !is null);
	auto originalConfig = app.config;

	fixture.reload(config.replace(inner, inner.replace("[b, c]", "[b]")), false);

	auto notice = "config" in app.notices;
	assert(notice !is null && notice.level == NoticeLevel.alert);
	assert(notice.description == "config.yaml was not reloaded");
	assert(notice.action.canFind(fixture.project) && notice.action.canFind("keep_context cluster"), notice.action);
	assert(app.config == originalConfig);
	assert(catalog.loadError(fixture.project) is null);
	assert(catalog.getTaskTypesForProject(fixture.project) is originalTypes);
}

@("Config reload accepts coordinated pool changes in a project keep-context cluster")
unittest
{
	import std.array : replace;

	alias Fixture = KeepContextConfigReloadFixture;
	enum poolAndAgent = q"YAML
workspaces: {}
default_agent: p
agents:
  p: {pool: {members: [a], strategy: least_recently_used}}
  a: {driver: claude}
YAML";
	auto candidate = Fixture.matchingPools.replace("members: [b, c]", "members: [b]");
	foreach (original; [poolAndAgent, Fixture.matchingPools])
	{
		auto scratch = TestDir("coordinated-pool-reload");
		auto fixture = Fixture(scratch.path, original, Fixture.cluster);
		auto app = fixture.app;
		scope (exit) app.configWatcher.stop();

		auto catalog = app.taskTypeCatalog;
		auto originalTypes = catalog.getTaskTypesForProject(fixture.project);
		assert(catalog.loadError(fixture.project) is null);
		assert(originalTypes.byName("successor") !is null);

		fixture.reload(candidate);
		assert(agentLeaves(app.config, "p") == ["b"] && agentLeaves(app.config, "a") == ["b"],
			"The global config reload should apply both pool definitions");
		assert("config" !in app.notices);
		auto error = catalog.loadError(fixture.project);
		assert(error is null, error);
		auto reloadedTypes = catalog.getTaskTypesForProject(fixture.project);
		assert(reloadedTypes.byName("successor") !is null);
	}
}

@("Config reload accepts removing one pool while shrinking another in a project keep-context cluster")
unittest
{
	import std.array : replace;

	alias Fixture = KeepContextConfigReloadFixture;
	enum removedPool = "  retired: {pool: {members: [b, c], strategy: least_recently_used}}\n";
	enum thirdType = q"YAML
  retiring:
    agent: retired
    continuations:
      continue: {task_type: worker, keep_context: true, prompt_template: prompts/blank.md}
YAML";
	auto scratch = TestDir("remove-and-shrink-pool-reload");
	auto fixture = Fixture(scratch.path, Fixture.matchingPools ~ removedPool, Fixture.cluster ~ thirdType);
	auto app = fixture.app;
	scope (exit) app.configWatcher.stop();

	auto catalog = app.taskTypeCatalog;
	auto originalTypes = catalog.getTaskTypesForProject(fixture.project);
	assert(catalog.loadError(fixture.project) is null);
	assert(originalTypes.byName("retiring") !is null);

	fixture.reload(Fixture.matchingPools.replace("p: {pool: {members: [b, c]",
		"p: {pool: {members: [b]"));

	assert("config" !in app.notices);
	assert(agentLeaves(app.config, "retired") is null);
	assert(agentLeaves(app.config, "p") == ["b"] && agentLeaves(app.config, "a") == ["b", "c"]);
	auto error = catalog.loadError(fixture.project);
	assert(error.canFind(fixture.overridePath) && error.canFind("retiring: agent 'retired' is not a configured agent"), error);
	assert(catalog.getTaskTypesForProject(fixture.project) is originalTypes);
}

@("Config reload keeps the previous project task types when a pool becomes runnable")
unittest
{
	import std.array : replace;

	enum original = q"YAML
workspaces: {}
default_agent: review-p
agents:
  review-p: {pool: {members: [review-member], strategy: least_recently_used}}
  review-q: {pool: {members: [review-member], strategy: least_recently_used}}
  review-member: {driver: claude}
YAML";
	enum candidate = q"YAML
workspaces: {}
default_agent: review-p
agents:
  review-p: {pool: {members: [review-member], strategy: least_recently_used}}
  review-q: {driver: claude}
  review-member: {driver: claude}
YAML";
	auto scratch = TestDir("pool-to-runnable-reload");
	auto fixture = KeepContextConfigReloadFixture(scratch.path, original,
		KeepContextConfigReloadFixture.cluster.replace("agent: p", "agent: review-p")
			.replace("agent: a", "agent: review-q"));
	auto app = fixture.app;
	scope (exit) app.configWatcher.stop();

	auto catalog = app.taskTypeCatalog;
	auto originalTypes = catalog.getTaskTypesForProject(fixture.project);
	auto error = catalog.loadError(fixture.project);
	assert(error is null, error);
	assert(originalTypes.byName("successor") !is null);
	assert(isPoolName(app.config, "review-q"));

	fixture.reload(candidate);
	assert("config" !in app.notices, "The global config reload should accept review-q as a runnable agent");
	assert(app.config.agents["review-q"].driver.value == AgentDriver.claude);
	assert(!isPoolName(app.config, "review-q"));
	assert("review-q" in app.runtimeState.testAgentsByName);
	assert(agentLeaves(app.config, "review-p") == ["review-member"]);

	error = catalog.loadError(fixture.project);
	assert(error.canFind(fixture.overridePath) && error.canFind("keep_context cluster")
		&& error.canFind("review-p") && error.canFind("review-q"), error);
	auto notice = ("task-types:" ~ encodeNoticeKey(fixture.project)) in app.notices;
	assert(notice !is null && notice.level == NoticeLevel.alert);
	assert(notice.action == error);
	assert(notice.impact == "Keeping the previously loaded version.");
	assert(catalog.getTaskTypesForProject(fixture.project) is originalTypes);

	fixture.reload(candidate.replace("default_agent: review-p", "default_agent: review-q"));
	assert("config" !in app.notices, "An existing project conflict should allow another global reload");
	assert(app.config.default_agent == "review-q");
	assert(catalog.loadError(fixture.project) == error);
	assert(catalog.getTaskTypesForProject(fixture.project) is originalTypes);
}

unittest // A cold project publishes its load error and clears it after repair.
{
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-task-type-cold");
	scope (exit) rmdirRecurse(root);
	TaskTypeLoadNoticeFixture fixture;
	fixture.setup(root);
	write(fixture.overridePath, fixture.invalidYaml);
	fixture.app.configWatcher.start();
	{
		auto socket = new TestWebSocket;
		scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
		registerTestWebSocket(fixture.app, socket);
		fixture.app.taskTypeSubscriptions.request(socket.client, WsMessage(project_path: fixture.project));
	}

	fixture.assertLoadNotice(fixture.projectNoticeId,
		"Task types for " ~ fixture.project ~ " failed to load",
		"Tasks in this project cannot be started until this is fixed.", fixture.overridePath);

	fixture.repairThroughWatcher();
	assert(fixture.app.taskTypeCatalog.getEntryPointsForProject(fixture.project).byName("start") !is null);
}

unittest // A failed warm reload reports that the previous project snapshot is kept.
{
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-task-type-warm");
	scope (exit) rmdirRecurse(root);
	TaskTypeLoadNoticeFixture fixture;
	fixture.setup(root);
	fixture.app.configWatcher.start();
	scope (exit) fixture.app.configWatcher.stop();
	assert(fixture.app.taskTypeCatalog.getEntryPointsForProject(fixture.project).byName("start") !is null);

	write(fixture.overridePath, fixture.invalidYaml);
	fixture.app.onProjectConfigChanged(fixture.project);
	fixture.assertLoadNotice(fixture.projectNoticeId,
		"Task types for " ~ fixture.project ~ " failed to load",
		"Keeping the previously loaded version.", fixture.overridePath);
	assert(fixture.app.taskTypeCatalog.getEntryPointsForProject(fixture.project).byName("start") !is null);
}

@("Project config reload publishes a changed launch cwd once")
unittest
{
	@JSONPartial static struct FrameHeader { string type; }

	auto scratch = TestDir("a");
	auto root = buildPath(scratch.path, "cydo-app-project-cwd");
	TaskTypeLoadNoticeFixture fixture;
	fixture.setup(root);
	auto app = fixture.app;
	app.configWatcher.start();
	scope (exit) app.configWatcher.stop();
	app.persistence = Persistence(":memory:", Durability.fast);
	app.initializeDraftImageService();
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		projectRepo: path => app.projectRepos.lookup(path),
		getTask: (int tid) => tid in app.tasks,
		workspaces: () => app.config.workspaces,
		dataDir: () => buildPath(root, "data"),
		taskDirTemplate: () => parsePromptTemplateText(defaultTaskDirTemplate),
		entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
	));

	void setWorktreeMode(string mode, string overlay = "")
	{
		write(fixture.overridePath, "user_entry_points:\n  start:\n    task_type: worker\n"
			~ "    description: Start work\n    prompt_template: prompts/blank.md\n"
			~ "    worktree: " ~ mode ~ "\n" ~ overlay);
	}
	setWorktreeMode("require");
	enum tid = 1;
	app.tasks[tid] = TaskData(tid, "local", fixture.project);
	auto task = tid in app.tasks;
	task.taskType = "worker";
	task.agentName = "claude";
	task.entryPoint = "start";
	task.worktreeTid = tid;
	auto checkout = buildPath(root, "data", "tasks", "local", "1", "worktree");
	assert(app.taskPathResolver.effectiveCwd(task) == checkout);
	app.seedCatalog();

	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	TaskCatalogRow[] reloadUpdates()
	{
		auto start = socket.sent.length;
		app.onProjectConfigChanged(fixture.project);
		app.taskList.publisher.flush();
		TaskCatalogRow[] updates;
		foreach (frame; socket.sent[start .. $])
			if (jsonParse!TestPublicationProbe(frame).isCatalogUpdate)
				updates ~= jsonParse!TestCatalogPublication(frame).task;
		return updates;
	}

	void checkCwdUpdate(string cwd)
	{
		auto updates = reloadUpdates();
		assert(updates.length == 1 && updates[0].tid == task.tid);
		assert(decodedCatalogCwd(updates[0]) == cwd);
		assert(reloadUpdates().length == 0);
	}

	foreach (overlay; ["    enabled: false\n", "task_types:\n  worker:\n    enabled: false\n"])
	{
		setWorktreeMode("require", overlay);
		checkCwdUpdate(fixture.project);
		assert(app.taskTypeCatalog.getEntryPointsForProject(fixture.project).byName("start") is null);

		setWorktreeMode("require");
		checkCwdUpdate(checkout);
	}

	setWorktreeMode("inherit");
	checkCwdUpdate(fixture.project);
}

unittest // A rejected global edit raises a notice until the next accepted edit.
{
	import cydo.runtime.config.paths : userTaskTypesPath;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-task-type-global");
	scope (exit) rmdirRecurse(root);
	TaskTypeLoadNoticeFixture fixture;
	fixture.setup(root);
	auto path = userTaskTypesPath(fixture.app.configDir);
	write(path, fixture.invalidYaml);
	fixture.app.onUserTaskTypesChanged();
	fixture.assertLoadNotice("task-types", "Global task types were not reloaded",
		"Keeping the previously loaded version.", path);
	assert(fixture.app.taskTypeCatalog.getEntryPoints().byName("start") !is null);

	write(path, "task_types: {}\n");
	fixture.app.onUserTaskTypesChanged();
	assert("task-types" !in fixture.app.notices);
}

unittest // A create-first load rejects until the watcher observes a repair.
{
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-task-type-create-refusal");
	scope (exit) rmdirRecurse(root);
	TaskTypeLoadNoticeFixture fixture;
	fixture.setup(root);
	write(fixture.overridePath, fixture.invalidYaml);
	auto app = fixture.app;
	app.persistence = Persistence(":memory:", Durability.fast);
	app.initializeDraftImageService();
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(tryGetTask: &app.tryGetArchiveTask), new TreeTurns);

	app.configWatcher.start();
	auto message = WsMessage(type: WsRequestType.create_task, workspace: "local",
		project_path: fixture.project, agent_name: "claude", entry_point: "start",
		correlation_id: "create-with-broken-task-types");
	{
		auto socket = new TestWebSocket;
		scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
		registerTestWebSocket(app, socket);
		app.taskCreation.createTask(socket.client, message);
		drainNextTicks();
		fixture.assertSubmissionRefused(socket, "create-with-broken-task-types", -1);
	}
	assert(app.persistence.loadTasks().length == 0);
	assert(fixture.projectNoticeId in app.notices);

	fixture.repairThroughWatcher();
	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	message.correlation_id = "create-after-repair";
	app.taskCreation.createTask(socket.client, message);
	drainNextTicks();
	assert(socket.sent[0].canFind(`"type":"task_created"`)
		&& socket.sent[0].canFind(`"correlation_id":"create-after-repair"`));
	auto rows = app.persistence.loadTasks();
	assert(rows.length == 1 && rows[0].projectPath == fixture.project);
}

unittest // Sending the first message to a pending task requires a project snapshot.
{
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-task-type-pending-refusal");
	scope (exit) rmdirRecurse(root);
	TaskTypeLoadNoticeFixture fixture;
	fixture.setup(root);
	write(fixture.overridePath, fixture.invalidYaml);
	auto app = fixture.app;
	app.configWatcher.start();
	scope (exit) app.configWatcher.stop();
	app.persistence = Persistence(":memory:", Durability.fast);
	app.initializeDraftImageService();
	auto tid = app.persistence.createTask("local", fixture.project, "claude", "start");
	app.persistence.setTaskType(tid, "worker");
	app.persistence.writeDraft(tid, "Start work");
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: (int lookupTid, out ArchiveTaskSnapshot snapshot) {
			snapshot.tid = lookupTid;
			return lookupTid == tid;
		},
	), new TreeTurns);
	app.taskTypeCatalog.reloadProject(fixture.project);
	app.seedCatalog();
	app.tasks[tid] = TaskData(tid, "local", fixture.project);
	app.tasks[tid].history.reset(Watermark.none());
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		getTask: (int id) => id in app.tasks,
		sendToSubscribed: &app.clientHub.sendToSubscribed,
	));
	app.tasks[tid].taskType = "worker";
	app.tasks[tid].entryPoint = "start";
	app.tasks[tid].draft = "Start work";
	app.runtimeState.testAgentsByName["claude"] = new ClaudeCodeAgent;
	app.tasks[tid].installProcessQueue(new TaskProcessQueue(
		delegate Promise!ProcessState(ProcessState state) {
			assert(false, "A refused draft must not start the task");
		},
		ProcessState.Dead,
	));
	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	app.clientHub.subscribe(socket.client, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);

	enum nonce = "00000000-0000-4000-8000-00000000003c";
	app.taskList.catalogChanged(tid);
	app.taskList.publisher.flush();
	auto blocked = jsonParse!TestCatalogPublication(socket.sent[$ - 1]).task.action_refusals.get.send.get;
	assert(blocked.canFind("Task types for this project failed to load"));
	auto seal = testSealDraft(app, tid, "Start work", nonce);
	app.handleWsMessage(socket.client, toJson(seal));
	assertTaskWriteResult(socket.sent[$ - 1], seal, blocked);
	assert(app.tasks[tid].outbox.length == 0);
	write(fixture.overridePath, "task_types: {}\n");
	const before = socket.sent.length;
	app.onProjectConfigChanged(fixture.project);
	app.taskList.publisher.flush();
	assert(socket.sent[before .. $].any!(payload => jsonParse!TestPublicationProbe(payload).isCatalogUpdate
		&& jsonParse!TestCatalogPublication(payload).task.action_refusals.get.send.isNull));
	auto rows = app.persistence.loadTasks();
	assert(rows.length == 1 && rows[0].tid == tid);
	assert(rows[0].status == TaskStatus.pending && rows[0].description.length == 0);
	assert(rows[0].draft == "Start work");
}

unittest // Preparing an ask policy cannot authorize tools if session creation fails.
{
	import cydo.runtime.config : UnsandboxedCommandExecution;
	import std.exception : collectException;
	import std.file : write;

	enum tid = 41;
	auto gitEnv = testGitEnvironment();
	auto tmpScratch = TestDir("a");
	auto tmp = buildPath(tmpScratch.path, "cydo-failed-launch");
	mkdirRecurse(tmp);
	scope (exit) rmdirRecurse(tmp);
	writePromptParityFixture(tmp);
	auto projectPath = buildPath(tmp, "project");
	mkdirRecurse(projectPath);
	auto fakeBwrap = buildPath(tmp, "bwrap");
	write(fakeBwrap, "");

	auto env = ScopedEnv(["SHELL": "/bin/sh"]);

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	auto sandbox = SandboxConfig(
		isolate_filesystem: SetInfo!bool(false),
		isolate_processes: SetInfo!bool(true),
		isolate_environment: SetInfo!bool(false),
		unsandboxed_command_execution: SetInfo!string("ask"),
	);
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: tmp, sandbox: sandbox)];
	AgentConfig codexConfig;
	codexConfig.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
	codexConfig.sandbox.env["HOME"] = tmp;
	codexConfig.sandbox.env["CYDO_CODEX_BIN"] = buildPath(tmp, "codex");
	codexConfig.sandbox.env["CODEX_HOME"] = buildPath(tmp, "codex-profile");
	app.runtimeState.testConfig.agents["codex"] = codexConfig;
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, buildPath(tmp, "defs"),
		buildPath(tmp, "defs", "task-types.yaml"), &isKnownPromptParityAgent);

	app.tasks[tid] = TaskData(tid, "local", projectPath);
	app.tasks[tid].taskType = "parent";
	app.tasks[tid].agentName = "codex";
	auto agent = new FailingLaunchAgent;
	TaskData* getTask(int id) { return id in app.tasks ? &app.tasks[id] : null; }

	PermissionSettings permissionSettings(const TaskData* task)
	{
		return PermissionSettings.init;
	}

	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		runtimeBase: RuntimeDirBase(tmp, "cydo"),
		bwrapCandidates: Nullable!(string[])([fakeBwrap]),
		getTask: &getTask,
		taskDir: (const TaskData* td) => buildPath(tmp, "task"),
		outputPath: (const TaskData* td) => buildPath(tmp, "task", "output"),
		effectiveCwd: (const TaskData* td) => projectPath,
		worktreePath: (const TaskData* td) => "",
		currentConfig: () => &app.runtimeState.testConfig(),
		currentAgentScopeHost: () => Nullable!AgentScopeHost.init,
		permissionSettings: &permissionSettings,
		reportMcpToolDescriptionLimit: (string project, string taskType,
			ToolDescriptionViolation[] violations) {},
		resolveSharedTmpPath: (int id) => buildPath(tmp, "shared-tmp"),
		mcpSocketPath: () => "",
		agentForTask: (int id) => agent,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		openToolCalls: &app.openToolCalls,
		taskTypeCatalog: app.taskTypeCatalog,
	));
	app.workflowTools = makeAppDispatchTestBackend(app, WorkflowToolsHost(
		canReceiveAsk: (int tid) => true,
		validateContinuationLaunch: &app.taskSettings.validateContinuationLaunch,
		validateStoredTemplateOverrides: &app.taskSettings.validateStoredTemplateOverrides,
		getTask: &getTask,
		permissionSettings: &app.permissionSettings,
		sendPermissionPrompt: (int id, const PendingPermission pending) {
			assert(0, "A failed launch must not send a permission prompt");
		},
	));

	auto failure = collectException(app.taskSessionRunner.spawnTaskSession(tid));
	assert(failure && failure.msg == FailingLaunchAgent.failure,
		failure is null ? "Session creation did not fail" : failure.msg);
	assert(app.sessionForTask(tid) is null);
	assert(!app.tasks[tid].agentBound);
	assert(app.tasks[tid].unsandboxedCommandExecution == UnsandboxedCommandExecution.no);

	static struct CommandArgs
	{
		string command;
		string description;
		string cwd;
		int timeout;
	}
	auto args = JSONFragment(toJson(CommandArgs("printf ran > marker",
		"Write a marker on the host", projectPath, 5)));
	bool completed;
	app.workflowTools.dispatchTool("UnsandboxedCommand", "41", "host-command-call", args, new ToolCallCancellation)
		.then((McpResult result) {
			assert(result.isError && result.text == "UnsandboxedCommand: UnsandboxedCommand is not available to this task", result.text);
			completed = true;
		});
	socketManager.loop();
	assert(completed, "Tool call must settle without waiting for permission");
	assert(!exists(buildPath(projectPath, "marker")));
}

unittest
{
	auto gitEnv = testGitEnvironment();
	auto tmpScratch = TestDir("a");
	auto tmp = buildPath(tmpScratch.path, "cydo-app-task-prompt-parity");
	scope (exit)
	{
		if (exists(tmp))
			rmdirRecurse(tmp);
	}
	writePromptParityFixture(tmp);

	auto home = buildPath(tmp, "home");
	mkdirRecurse(home);
	mkdirRecurse(buildPath(home, ".claude"));
	mkdirRecurse(buildPath(home, ".local", "share", "claude"));
	mkdirRecurse(buildPath(home, ".copilot"));
	write(buildPath(home, ".claude.json"), "{}\n");
	auto env = ScopedEnv(["HOME": home]);

	auto workspaceRoot = buildPath(tmp, "workspace");
	auto projectPath = buildPath(workspaceRoot, "project");
	mkdirRecurse(projectPath);

	auto configScratch = TestDir("a");
	App app = new App(configScratch.path);
	app.runtimeState.testConfig.sandbox = SandboxConfig(
		isolate_filesystem: SetInfo!bool(false),
		isolate_processes: SetInfo!bool(false),
		isolate_environment: SetInfo!bool(false),
	);
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: workspaceRoot,
		sandbox: app.runtimeState.testConfig.sandbox)];
	AgentConfig codexConfig;
	codexConfig.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
	codexConfig.sandbox = app.runtimeState.testConfig.sandbox;
	codexConfig.sandbox.env["HOME"] = tmp;
	codexConfig.sandbox.env["CYDO_CODEX_BIN"] = buildPath(tmp, "codex");
	codexConfig.sandbox.env["CODEX_HOME"] = buildPath(tmp, "codex-profile");
	app.runtimeState.testConfig.agents["codex"] = codexConfig;
	AgentConfig claudeConfig;
	claudeConfig.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	claudeConfig.sandbox = app.runtimeState.testConfig.sandbox;
	claudeConfig.sandbox.env["HOME"] = tmp;
	claudeConfig.sandbox.env["CYDO_CLAUDE_BIN"] = buildPath(tmp, "claude");
	claudeConfig.sandbox.env["CLAUDE_CONFIG_DIR"] = buildPath(tmp, "claude-profile");
	app.runtimeState.testConfig.agents["claude"] = claudeConfig;
	AgentConfig copilotConfig;
	copilotConfig.driver = SetInfo!AgentDriver(AgentDriver.copilot, true);
	copilotConfig.sandbox = app.runtimeState.testConfig.sandbox;
	copilotConfig.sandbox.env["HOME"] = tmp;
	copilotConfig.sandbox.env["CYDO_COPILOT_BIN"] = buildPath(tmp, "copilot");
	copilotConfig.sandbox.env["COPILOT_HOME"] = buildPath(tmp, "copilot-profile");
	app.runtimeState.testConfig.agents["copilot"] = copilotConfig;
	app.taskDirTemplate = parsePromptTemplateText("{{ workspace_root }}/.cydo/tasks/{{ tid }}");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, buildPath(tmp, "defs"),
		buildPath(tmp, "defs", "task-types.yaml"),
		&isKnownPromptParityAgent);
	app.projectRepos.admitBeforeLoop([projectPath]);
	app.tasks[41] = TaskData(41, "local", projectPath);
	app.tasks[41].taskType = "parent";
	app.tasks[41].agentName = "codex";
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		projectRepo: path => app.projectRepos.lookup(path),
		getTask: (int tid) {
			auto td = tid in app.tasks;
			return td is null ? null : &app.tasks[tid];
		},
		workspaces: () => [WorkspaceConfig(name: "local", root: workspaceRoot)],
		dataDir: () => buildPath(tmp, "data"),
		taskDirTemplate: () => app.taskDirTemplate,
	));
	app.runtimeState.testAgentsByName["codex"] = new TestCodexPromptAgent();
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		taskAgent: &app.taskAgent,
	));

	const(TaskTypeDef)* currentTypeDef()
	{
		return app.taskTypeCatalog.getTaskTypesForProject(projectPath).byName("parent");
	}

	app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	auto codexPrompt = app.taskPrompts.taskSystemPromptForMessage(&app.tasks[41], currentTypeDef(), app.tasks[41].overrides.system_prompt_template);
	assert(codexPrompt.canFind("ROLE MARKER"), codexPrompt);
	assert(codexPrompt.canFind("GUIDANCE TASK MARKER"), codexPrompt);
	assert(codexPrompt.canFind("GUIDANCE SWITCH MARKER"), codexPrompt);
	assert(codexPrompt.canFind("GUIDANCE HANDOFF MARKER"), codexPrompt);

	{
		import std.exception : assertThrown;
		auto td = &app.tasks[41];
		td.taskType = "removed-type";
		scope (exit)
		{
			td.taskType = "parent";
			{
				TaskOverrides updatedOverrides = td.overrides;
				updatedOverrides.system_prompt_template.nullify();
				td.overrides = updatedOverrides;
			}
		}

		assert(app.taskPrompts.taskSystemPromptForMessage(td, null, td.overrides.system_prompt_template) is null);
		{
			TaskOverrides updatedOverrides = td.overrides;
			updatedOverrides.system_prompt_template = "{{default}}";
			td.overrides = updatedOverrides;
		}
		assertThrown!ConfigFileException(app.taskPrompts.taskSystemPromptForMessage(td, null, td.overrides.system_prompt_template));
		{
			TaskOverrides updatedOverrides = td.overrides;
			updatedOverrides.system_prompt_template = "REPLACEMENT ROLE";
			td.overrides = updatedOverrides;
		}
		auto role = app.taskPrompts.taskSystemPromptForMessage(td, null, td.overrides.system_prompt_template);
		assert(app.sessionSteering.buildPostCompactionReminder(td.taskType, role).canFind("REPLACEMENT ROLE"));

		app.systemMessageNormalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);
		ContentBlock[] firstMessage;
		CydoMeta[] metadata;
		app.taskPrompts.renderSessionStartMessage(td, [ContentBlock("text", "original first message")],
			"original first message", null, firstMessage, metadata);
		auto text = extractContentText(firstMessage);
		assert(text.canFind("REPLACEMENT ROLE") && text.canFind("original first message"));
	}

	// Claude receives the role as a developer prompt, but the continuation must validate it.
	{
		auto types = app.taskTypeCatalog.getTaskTypesForProject(projectPath);
		auto parent = types.byName("parent");
		auto destination = copyTaskTypeDefinition(*types.byName("review"));
		auto destDefs = app.taskTypeCatalog.promptSearchPath(projectPath)[0];
		mkdirRecurse(buildPath(destDefs, "system_prompts"));
		write(buildPath(destDefs, "system_prompts", "broken_dest.md"), "{{ missing_dest_var }}");
		destination.system_prompt_template = "system_prompts/broken_dest.md";
		app.taskTypeCatalog.installTaskTypeForTest(projectPath, destination);
		scope (exit)
		{
			destination.system_prompt_template = null;
			app.taskTypeCatalog.installTaskTypeForTest(projectPath, destination);
		}

		auto store = Persistence(":memory:", Durability.fast);
		auto tid = store.createTask();
		app.tasks[tid] = TaskData(tid, "local", projectPath);
		scope (exit) app.tasks.remove(tid);
		auto task = &app.tasks[tid];
		task.taskType = "parent";
		task.agentName = "claude";
		task.status = TaskStatus.active;
		{
			TaskOverrides updatedOverrides = task.overrides;
			updatedOverrides.system_prompt_template = "{{ default }} (source amendment)";
			task.overrides = updatedOverrides;
		}
		TaskOverrides original = task.overrides;
		store.setTaskType(tid, task.taskType);
		store.setOverrides(tid, toJson(original));
		app.runtimeState.testAgentsByName["claude"] = new TestClaudePromptAgent;
		assert(app.taskAgent(tid).agent.supportsDeveloperPrompt);
		assert(app.taskPrompts.renderTaskRolePrompt(task, parent, original.system_prompt_template).canFind("source amendment"));

		string diagnostic;
		auto workflow = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			canReceiveAsk: (int tid) => true,
			validateContinuationLaunch: &app.taskSettings.validateContinuationLaunch,
			validateStoredTemplateOverrides: &app.taskSettings.validateStoredTemplateOverrides,
			getTask: (int id) => id in app.tasks,
			persistTaskType: &store.setTaskType,
			persistTaskOverrides: (int id, TaskOverrides overrides) {
				store.setOverrides(id, toJson(overrides));
			},
			persistResultText: &store.setResultText,
			transitionTaskFrom: (int id, TaskStatus[] from, TaskStatus to, TaskNotificationChange) {
				assert(id == tid && from.canFind(task.status));
				task.status = to;
			},
			appendTaskDiagnostic: (int id, string subject, string body) {
				assert(id == tid && subject == "Continuation failed");
				diagnostic = body;
			},
			taskTypesForProject: &app.taskTypeCatalog.getTaskTypesForProject,
			entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
			promptSearchPath: &app.taskTypeCatalog.promptSearchPath,
			taskSystemPromptForMessage: &app.taskPrompts.taskSystemPromptForMessage,
			taskDir: &app.taskPathResolver.resolveTaskDirForTask,
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars, string bodyVar, int tid) => CydoMeta.init,
			emitTaskReload: (int id, TaskReloadReason reason) { assert(false, "Invalid continuation reached submission"); },
		));
		app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
		auto refusal = workflow.handleSwitchMode(tid.to!string, "review");
		assert(refusal.isError && refusal.text.canFind("System prompt template")
			&& refusal.text.canFind("sandbox.allow_privileged_task_overrides"));
		assert(task.pendingContinuation is null && task.status == TaskStatus.active
			&& task.taskType == "parent" && task.overrides == original && diagnostic is null);
		task.overrides = TaskOverrides(isolate_environment: Nullable!bool(false));
		refusal = workflow.handleSwitchMode(tid.to!string, "review");
		assert(refusal.isError && refusal.text.canFind("Environment isolation"));
		assert(task.pendingContinuation is null && task.status == TaskStatus.active && task.taskType == "parent");
		task.overrides = original;
		app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		assert(!workflow.handleSwitchMode(tid.to!string, "review").isError);
		workflow.spawnContinuation(tid);
		auto saved = store.loadTasks()[0];
		assert(task.status == TaskStatus.failed);
		assert(diagnostic.canFind("System prompt template") && diagnostic.canFind("missing_dest_var"), diagnostic);
		assert(task.taskType == "parent" && saved.taskType == "parent");
		assert(task.overrides == original && saved.overrides == toJson(original));
	}

	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		runtimeBase: RuntimeDirBase(tmp, "cydo"),
		taskAgent: &app.taskAgent,
		getTask: (int tid) {
			auto td = tid in app.tasks;
			return td is null ? null : &app.tasks[tid];
		},
		taskDir: (const TaskData* td) => app.taskPathResolver.taskDir(td),
		outputPath: (const TaskData* td) => app.taskPathResolver.outputPath(td),
		effectiveCwd: (const TaskData* td) => app.taskPathResolver.effectiveCwd(td),
		worktreePath: (const TaskData* td) => app.taskPathResolver.worktreePath(td),
		currentConfig: () => &app.runtimeState.testConfig(),
		currentAgentScopeHost: () => Nullable!AgentScopeHost.init,
		permissionSettings: (const TaskData*) => PermissionSettings.init,
		reportMcpToolDescriptionLimit: (string projectPath, string taskType,
			ToolDescriptionViolation[] violations) {},
		resolveSharedTmpPath: (int tid) => buildPath(tmp, "shared-tmp"),
		mcpSocketPath: () => "",
		taskTypeCatalog: app.taskTypeCatalog,
	));

	// projectPath is deliberately a plain directory. Launch preparation must
	// preserve non-Git projects rather than treating repoPath's fallback as a
	// checkout whose metadata needs mounting.
	assert(!app.projectRepos.lookup(app.tasks[41].projectPath).isGitCheckout);
	auto codexLaunch = runner.prepareTaskSessionLaunch(41, new TestCodexPromptAgent(),
		currentTypeDef());
	auto codexProjectMode = codexLaunch.processLaunch.sandbox.paths.exact(projectPath);
	assert(!codexProjectMode.isNull);
	final switch (codexProjectMode.get.effectiveMode)
	{
	case PathMode.ro:
	case PathMode.rw:
	case PathMode.always_rw:
	case PathMode.dev:
		break;
	case PathMode.tmpfs:
	case PathMode.empty_dir:
	case PathMode.empty_file:
		assert(0, "non-Git project is masked");
	}

	app.tasks[41].releaseLaunch();
	app.tasks[41].agentName = "claude";
	auto claudeLaunch = runner.prepareTaskSessionLaunch(41, new TestClaudePromptAgent(),
		currentTypeDef());
	auto claudeProjectMode = claudeLaunch.processLaunch.sandbox.paths.exact(projectPath);
	assert(!claudeProjectMode.isNull);
	final switch (claudeProjectMode.get.effectiveMode)
	{
	case PathMode.ro:
	case PathMode.rw:
	case PathMode.always_rw:
	case PathMode.dev:
		break;
	case PathMode.tmpfs:
	case PathMode.empty_dir:
	case PathMode.empty_file:
		assert(0, "non-Git project is masked");
	}
	assert(claudeLaunch.sessionConfig.appendSystemPrompt == codexPrompt);

	app.tasks[41].releaseLaunch();
	app.tasks[41].agentName = "copilot";
	auto copilotLaunch = runner.prepareTaskSessionLaunch(41, new TestCopilotPromptAgent(),
		currentTypeDef());
	scope (exit) app.tasks[41].releaseLaunch();
	auto copilotProjectMode = copilotLaunch.processLaunch.sandbox.paths.exact(projectPath);
	assert(!copilotProjectMode.isNull);
	final switch (copilotProjectMode.get.effectiveMode)
	{
	case PathMode.ro:
	case PathMode.rw:
	case PathMode.always_rw:
	case PathMode.dev:
		break;
	case PathMode.tmpfs:
	case PathMode.empty_dir:
	case PathMode.empty_file:
		assert(0, "non-Git project is masked");
	}
	assert(copilotLaunch.sessionConfig.appendSystemPrompt == codexPrompt);
}

unittest
{
	import std.algorithm : canFind;
	import std.conv : to;

	string buildTaskTypesYaml(size_t idLength)
	{
		string repeated(char ch)
		{
			string result;
			foreach (_; 0 .. idLength)
				result ~= ch;
			return result;
		}

		string yaml = "task_types:\n"
			~ "  parent:\n"
			~ "    model_class: large\n"
			~ "    creatable_tasks:\n";

		foreach (i; 0 .. 8)
		{
			auto createId = "create-" ~ to!string(i) ~ "-" ~ repeated('a');
			yaml ~= "      " ~ createId ~ ":\n"
				~ "        task_type: child\n"
				~ "        prompt_template: prompts/blank.md\n";
		}

		yaml ~= "    continuations:\n";
		foreach (i; 0 .. 8)
		{
			auto switchId = "switch-" ~ to!string(i) ~ "-" ~ repeated('b');
			yaml ~= "      " ~ switchId ~ ":\n"
				~ "        task_type: mode\n"
				~ "        keep_context: true\n"
				~ "        prompt_template: prompts/blank.md\n";
		}
		foreach (i; 0 .. 8)
		{
			auto handoffId = "handoff-" ~ to!string(i) ~ "-" ~ repeated('c');
			yaml ~= "      " ~ handoffId ~ ":\n"
				~ "        task_type: followup\n"
				~ "        keep_context: false\n"
				~ "        prompt_template: prompts/blank.md\n";
		}

		yaml ~= "  child:\n"
			~ "    model_class: large\n"
			~ "  mode:\n"
			~ "    model_class: large\n"
			~ "  followup:\n"
			~ "    model_class: large\n";
		return yaml;
	}

	auto gitEnv = testGitEnvironment();
	auto tmpScratch = TestDir("a");
	auto tmp = buildPath(tmpScratch.path, "cydo-app-mcp-tool-description-limit");
	scope (exit)
	{
		if (exists(tmp))
			rmdirRecurse(tmp);
	}
	writeToolDescriptionLimitFixture(tmp, buildTaskTypesYaml(220));

	auto home = buildPath(tmp, "home");
	mkdirRecurse(home);
	mkdirRecurse(buildPath(home, ".claude"));
	mkdirRecurse(buildPath(home, ".local", "share", "claude"));
	write(buildPath(home, ".claude.json"), "{}\n");
	auto env = ScopedEnv(["HOME": home]);

	auto workspaceRoot = buildPath(tmp, "workspace");
	auto projectPath = buildPath(workspaceRoot, "project");
	mkdirRecurse(projectPath);
	auto config = new CydoConfig;
	config.sandbox = SandboxConfig(
		isolate_filesystem: SetInfo!bool(false),
		isolate_processes: SetInfo!bool(false),
		isolate_environment: SetInfo!bool(false),
	);
	config.workspaces = [WorkspaceConfig(name: "local", root: workspaceRoot,
		sandbox: config.sandbox)];
	AgentConfig configuredClaude;
	configuredClaude.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	configuredClaude.sandbox = config.sandbox;
	configuredClaude.sandbox.env["CLAUDE_CONFIG_DIR"] = buildPath(tmp,
		"claude-profile");
	config.agents["claude"] = configuredClaude;

	TaskTypeCatalog catalog = new TaskTypeCatalog(buildPath(tmp, "config"), buildPath(tmp, "defs"),
		buildPath(tmp, "defs", "task-types.yaml"),
		&isKnownPromptParityAgent);

	TaskTable tasks;
	tasks[7] = TaskData(7, "local", projectPath);
	tasks[7].taskType = "parent";
	tasks[7].agentName = "claude";

	auto taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		getTask: (int tid) {
			auto td = tid in tasks;
			return td is null ? null : &tasks[tid];
		},
		workspaces: () => [WorkspaceConfig(name: "local", root: workspaceRoot)],
		dataDir: () => buildPath(tmp, "data"),
		taskDirTemplate: () => parsePromptTemplateText("{{ workspace_root }}/.cydo/tasks/{{ tid }}"),
	));

	ToolDescriptionViolation[][] reportedViolations;
	string[] reportedProjects;
	string[] reportedTaskTypes;

	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		runtimeBase: RuntimeDirBase(tmp, "cydo"),
		getTask: (int tid) {
			auto td = tid in tasks;
			return td is null ? null : &tasks[tid];
		},
		taskDir: (const TaskData* td) => taskPathResolver.taskDir(td),
		outputPath: (const TaskData* td) => taskPathResolver.outputPath(td),
		effectiveCwd: (const TaskData* td) => taskPathResolver.effectiveCwd(td),
		worktreePath: (const TaskData* td) => taskPathResolver.worktreePath(td),
		currentConfig: () => config,
		currentAgentScopeHost: () => Nullable!AgentScopeHost.init,
		permissionSettings: (const TaskData*) => PermissionSettings("allow all"),
		reportMcpToolDescriptionLimit: (string projectPathValue,
			string taskTypeValue, ToolDescriptionViolation[] violations) {
			reportedProjects ~= projectPathValue;
			reportedTaskTypes ~= taskTypeValue;
			reportedViolations ~= violations.dup;
		},
		resolveSharedTmpPath: (int tid) => buildPath(tmp, "shared-tmp"),
		mcpSocketPath: () => "",
		taskTypeCatalog: catalog,
	));

	auto agent = new TestClaudePromptAgent();
	auto typeDef = catalog.getTaskTypesForProject(projectPath).byName("parent");
	auto launch = runner.prepareTaskSessionLaunch(7, agent, typeDef);
	assert(launch.sessionConfig.permissions.policy == "allow all");
	assert(reportedViolations.length == 1);
	assert(reportedProjects == [projectPath]);
	assert(reportedTaskTypes == ["parent"]);

	RenderedCydoToolsOptions options;
	options.includeBash = agent.needsBash();
	auto types = catalog.getTaskTypesForProject(projectPath);
	auto entryPoints = catalog.getEntryPointsForProject(projectPath);
	auto singletons = singletonsOfferedTo(types, entryPoints,
		catalog.singletonsForProject(projectPath), "parent");
	auto expectedViolations = checkRenderedCydoToolDescriptionViolations(
		types, entryPoints, "parent", formatCompactSingletonToolSummary(singletons),
		options: options,
	);
	assert(reportedViolations[0] == expectedViolations);
	assert(expectedViolations.length > 0);

	writeToolDescriptionLimitFixture(tmp, buildTaskTypesYaml(8));
	catalog.reloadGlobal();
	catalog.reloadProject(projectPath);
	typeDef = catalog.getTaskTypesForProject(projectPath).byName("parent");
	tasks[7].releaseLaunch();
	runner.prepareTaskSessionLaunch(7, agent, typeDef);
	scope (exit) tasks[7].releaseLaunch();
	assert(reportedViolations.length == 2);
	assert(reportedViolations[1].length == 0);
}

// Regression for review 34528 Issue A: when the resolution is `unavailable`
// under both the live binding (B, from taskSessionRunner.resolveTaskHistory)
// and current config (C, re-resolved by resetHistoryWatermark) — the
// ordinary single-profile case where B == C — both post-exit reset entry
// points (resetHistoryWatermarkAfterExit and resetHistoryWatermarkOnly) must
// end with exactly one unavailable-history report/broadcast, regardless of
// whether history was already loaded live before exit; ensureHistoryLoadedForExit
// and finalReconcileJsonlIfPresent must both stay silent. Which of onExit's
// three branches selects which entry point is covered by e2e, not here.
unittest
{
	App buildFixture(string dbPath, out int tid, out int* reloadCount,
		out TestWebSocket socket)
	{
		if (exists(dbPath))
			remove(dbPath);
		scope (failure)
			if (socket !is null)
				socket.disconnectIfConnected("fixture setup failed", DisconnectType.requested);
		auto configScratch = TestDir("a");
		auto app = new App(configScratch.path);
		app.persistence = Persistence(dbPath, Durability.fast);
		app.initializeDraftImageService();
		tid = app.persistence.createTask();
		app.tasks[tid] = TaskData(tid, "local", "/tmp/cydo-app-exit-unavailable");
		app.tasks[tid].taskType = "test";
		app.tasks[tid].status = TaskStatus.active;
		app.tasks[tid].history.reset(Watermark.unreadable());

		auto unavailable = TaskHistoryResolution.unavailable(UnavailableHistory(
			UnavailableHistoryKind.context, "claude", "session-1",
			"The derived history file does not exist"));
		auto runner = new GatedSubmissionRunner(app, new GatedSubmissionSession);
		runner.resolveTaskHistoryOverride = (int) => unavailable;
		app.taskSessionRunner = runner;

		// App.start wires the history pipeline, tracker, and derived text jobs
		// in production. This fixture wires them by hand and binds
		// App.resolveTaskHistory and HistoryLineage.reportUnavailableHistory
		// so the exit path exercises the real reporting logic.
		app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			sendTo: &app.clientHub.sendTo,
			sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
			clientConnected: &app.clientHub.isConnected,
			getTask: (int lookupTid) {
				auto task = lookupTid in app.tasks;
				return task is null ? null : task;
			},
			resolveTaskHistory: &app.resolveTaskHistory,
			reportUnavailableHistory: &app.historyLineage.reportUnavailableHistory,
			sendToSubscribed: &app.clientHub.sendToSubscribed,
		));
		app.jsonlTracker.getTask = (int lookupTid) {
			auto task = lookupTid in app.tasks;
			return task is null ? null : task;
		};
		app.jsonlTracker.resolveTaskHistory = &app.resolveTaskHistory;
		app.derivedTextJobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int lookupTid) {
				auto task = lookupTid in app.tasks;
				return task is null ? null : task;
			},
		));

		reloadCount = new int;
		// Capture the pointer by value, not the `out` parameter itself: the
		// closure outlives this call frame, so closing over `reloadCount`
		// directly would leave it pointing at a dangling slot in the caller.
		auto reloadCountRef = reloadCount;
		socket = new TestWebSocket((string payload) {
			if (payload.canFind(`"type":"task_reload"`))
				(*reloadCountRef)++;
		});
		registerTestWebSocket(app, socket);
		return app;
	}

	// Sub-case A: history was never loaded live (the common case — nobody
	// was viewing the task). ensureHistoryLoadedForExit performs the
	// resolution itself and must not report it.
	void checkNeverLoaded(scope void delegate(App, int) reset, string dbSuffix)
	{
		auto dbPathScratch = TestDir("a");
		auto dbPath = buildPath(dbPathScratch.path, "cydo-app-exit-unavailable");
		scope(exit) if (exists(dbPath)) remove(dbPath);
		int tid;
		int* reloadCount;
		TestWebSocket socket;
		auto app = buildFixture(dbPath, tid, reloadCount, socket);
		scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);

		assert(!app.tasks[tid].history.isLoaded);
		auto historyResolution = app.historyPipeline.ensureHistoryLoadedForExit(tid);
		assert(app.tasks[tid].history.isLoaded);
		app.jsonlTracker.finalReconcileJsonlIfPresent(tid, historyResolution);
		assert(*reloadCount == 0, "pre-boundary exit-path load/reconcile must not report");

		reset(app, tid);
		assert(*reloadCount == 1, "post-exit reset must report exactly once: " ~ dbSuffix);
	}

	// Sub-case B: history was already loaded live before onExit ran (a
	// client was subscribed), so ensureHistoryLoadedForExit short-circuits.
	// finalReconcileJsonlIfPresent must self-resolve without reporting.
	void checkAlreadyLoaded(scope void delegate(App, int) reset, string dbSuffix)
	{
		auto dbPathScratch = TestDir("a");
		auto dbPath = buildPath(dbPathScratch.path, "cydo-app-exit-unavailable");
		scope(exit) if (exists(dbPath)) remove(dbPath);
		int tid;
		int* reloadCount;
		TestWebSocket socket;
		auto app = buildFixture(dbPath, tid, reloadCount, socket);
		scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
		app.tasks[tid].history.reset(Watermark.unreadable());
		app.tasks[tid].history.load((ulong) => LoadedHistory.init);
		assert(app.tasks[tid].history.isLoaded);
		app.clientHub.subscribe(socket.client, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);

		auto historyResolution = app.historyPipeline.ensureHistoryLoadedForExit(tid);
		assert(historyResolution.isNull, "already-loaded history must short-circuit");
		app.jsonlTracker.finalReconcileJsonlIfPresent(tid, historyResolution);
		assert(*reloadCount == 0, "pre-boundary exit-path load/reconcile must not report");

		reset(app, tid);
		assert(*reloadCount == 1, "post-exit reset must report exactly once: " ~ dbSuffix);
		assert(socket.sent.length == 1);
		@JSONPartial struct ReloadProbe { string type; int tid; string reason; }
		auto reload = jsonParse!ReloadProbe(socket.sent[0]);
		assert(reload.type == "task_reload" && reload.tid == tid && reload.reason == TaskReloadReason.history_unavailable);
		assert(app.tasks[tid].history.length == 1);
	}

	// resetHistoryWatermarkAfterExit — the default onExit branch.
	checkNeverLoaded((App app, int tid) => app.historyLineage.resetHistoryWatermarkAfterExit(tid), "after-exit");
	checkAlreadyLoaded((App app, int tid) => app.historyLineage.resetHistoryWatermarkAfterExit(tid), "after-exit");
	// resetHistoryWatermarkOnly — used on startup failure and during undo.
	checkNeverLoaded((App app, int tid) => app.historyLineage.resetHistoryWatermarkOnly(tid), "only");
	checkAlreadyLoaded((App app, int tid) => app.historyLineage.resetHistoryWatermarkOnly(tid), "only");
}

unittest
{
	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[1] = TaskData(1, "local", "/tmp/cydo-archive-pending-exit");
	auto runner = new ArchivePendingExitProbeRunner(app);
	app.taskSessionRunner = runner;
	assert(app.updateArchiveTaskState(1, true, true));
	assert(runner.deliveries == 1 && !runner.pending);
	assert(app.tasks[1].archived && app.tasks[1].archiving);
	assert(app.updateArchiveTaskState(1, false, false));
	assert(runner.deliveries == 1);
	assert(!app.tasks[1].archived && !app.tasks[1].archiving);
}

@("Import notices track current failed groups and leave other notices in place")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;

	enum unrelated = "discovery:local";
	app.notices.reportDiscoveryFailures(["local": "Discovery warning"]);
	auto first = ImportFailure(AgentDriver.agy, "/first", "First reason");
	auto second = ImportFailure(AgentDriver.claude, "/second", "Second reason");
	auto firstId = "import:" ~ encodeNoticeKey(DiscoveryService.groupKey(first.driver, first.profileRoot));
	auto secondId = "import:" ~ encodeNoticeKey(DiscoveryService.groupKey(second.driver, second.profileRoot));
	app.notices.reportImportFailures([first]);
	auto firstNotice = firstId in app.notices;
	assert(firstNotice !is null && firstNotice.action == first.reason);

	app.notices.reportImportFailures([second]);
	assert(firstId !in app.notices && unrelated in app.notices);
	auto notice = secondId in app.notices;
	assert(notice !is null && notice.level == NoticeLevel.warning && notice.action == second.reason);
	assert(notice.description == "Importable claude sessions in /second cannot be listed");

	app.notices.reportImportFailures([]);
	assert(secondId !in app.notices && unrelated in app.notices);
}

@("Config reload retries global task types rejected for a missing agent")
unittest
{
	import cydo.runtime.config : configPath;

	enum initialConfig = "workspaces: {}\ndefault_agent: claude\nagents:\n  claude: {driver: claude}\n";
	auto scratch = TestDir("global-task-types-reload");
	auto configDir = buildPath(scratch.path, "config");
	mkdirRecurse(configDir);
	auto configFile = configPath(configDir);
	write(configFile, initialConfig);

	mkdirRecurse(buildPath(scratch.path, "prompts"));
	write(buildPath(scratch.path, "prompts", "blank.md"), "Blank prompt\n");
	auto definitions = buildPath(scratch.path, "task-types.yaml");
	write(definitions, "task_types: {worker: {agent: claude}}\n");

	auto app = setupProjectConfigReloadTest(configDir, scratch.path, definitions);
	scope (exit) app.configWatcher.stop();
	auto catalog = app.taskTypeCatalog;
	assert(catalog.getTaskTypesForProject("").byName("worker") !is null);

	write(definitions, "task_types: {worker: {agent: claude}, reviewer: {agent: review-claude}}\n");
	app.onUserTaskTypesChanged();
	assert(catalog.getTaskTypesForProject("").byName("reviewer") is null);
	auto notice = "task-types" in app.notices;
	assert(notice !is null && notice.description == "Global task types were not reloaded");
	assert(notice.action.canFind("review-claude"));

	write(configFile, initialConfig ~ "  review-claude: {driver: claude}\n");
	reloadConfigAndWaitForCommit(app);
	assert(catalog.getTaskTypesForProject("").byName("reviewer") !is null);
	assert("task-types" !in app.notices);
}
