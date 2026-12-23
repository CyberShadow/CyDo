module cydo.server.app_agent_selection_test;

version (unittest) import cydo.workflow.history.pipeline : taskDetailsFrameForTest;

version (unittest):

version (unittest) import cydo.runtime.launch.types : testLaunch;
import cydo.server.task_resources : ResourceDiscoveryOrigin;
import cydo.server.task_creation : outsideWorkspaceReason;

import cydo.protocol : TasksListMessage, TaskCatalogUpdatedMessage, TaskUpdatedMessage, TaskCatalogRow;

import cydo.foundation.testing.websocket : TestWebSocket;

version (unittest) import cydo.workflow.sessions.task_runner : GitMetadataSource, makeTestTaskSessionRunner, withTestAdmissionDefaults;
import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
version (unittest) import cydo.foundation.testing : ScopedEnv, initTestRepo, repositoryTestPath, testGitEnvironment, checkedTestGit, TestDir;
import core.lifetime : move;
import core.time : MonoTime, seconds;
import std.conv : to;
import std.algorithm : filter, sort, uniq;
import std.array : appender, array, join;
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
import cydo.agent.contract : ActionState;
import cydo.server.session_steering : refusalText;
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
import cydo.protocol : ErrorOperation, AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, CompactOperation, CompactionMechanism, ErrorMessage, HistoryOperations, TaskCreatedMessage, TaskStatus, TaskTypesListMessage, TaskUpdatedMessage, PoolStrategy, WsMessage, WsRequestType;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskActionRefusals, TaskDiagnosticEvent, TaskResourceKind,
	TaskDiagnosticSeverity, TaskEventEnvelope, TaskEventSeqEnvelope, historyFrame,
	TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage, TaskSettingsDefaults, TaskSettingsMessage, TranslatedEvent, UnconfirmedUserEventEnvelope, UserMessageConsumedEvent,
	extractContentText, translatedEventAs;
import cydo.agent.process : ExecFailure;
import cydo.agent.session : InputState, ResourceSessionCallbacks, AbortedToolCallCorrection, AgentSession, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
	MessageSource, ModelChange, SessionSubmissionCancelled, SubmissionHistoryCancelled, SubmissionOutcome, TaskWakeFailed, betweenTurnsRejection;
import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, normalizeClaudeEffort;
import cydo.agent.drivers.codex : CodexSession;
import cydo.runtime.config : AgentConfig, AgentDriver, AgentPoolConfig, CydoConfig, ModelSpec, PoolSpec, PathMode, SandboxConfig, WorkspaceConfig, driverSupportsEffort, agentLimitsConfigured;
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
import cydo.domain.task_types.definition : copyTaskTypeDefinition, DjinjaTemplate, TaskOverrideCarry, TaskOverrideDrop, TaskTemplateSource, TaskTypeDef, UserEntryPointDef, OutputType, WorktreeMode, byName, loadTaskTypes,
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
version (unittest) import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

import cydo.server.app;
import cydo.server.app_test_support;
import cydo.server.notices : encodeNoticeKey;
import cydo.server.task_prompts : isKnownPromptParityAgent;

@("Changing Claude agents keeps history reachable after a stale target scan")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new AgentChangeFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto profile = NativeHistoryProfile(AgentDriver.claude, fixture.profileRoot);
	assert(fixture.target.historyPath(fixture.sessionId, profile) is null);
	fixture.writeTranscript();
	assert(fixture.target.historyPath(fixture.sessionId, profile) is null);
	assert(fixture.app.resolveTaskHistory(fixture.tid).requireAccess().path == fixture.transcript);

	auto request = fixture.changeAgent("target");
	fixture.send(request);
	assert(fixture.base.socket.sent.length == 2);
	auto update = jsonParse!TestCatalogPublication(fixture.base.socket.sent[0]);
	assert((update.type == "task_updated" || update.type == "task_catalog_updated") && update.task.tid == fixture.tid && update.task.agent_name == "target");
	assertTaskWriteResult(fixture.base.socket.sent[1], request);
	assert(fixture.app.persistence.loadTasks()[0].agentName == "target");
	auto access = fixture.app.resolveTaskHistory(fixture.tid).requireAccess();
	assert(access.agent is fixture.target && access.path == fixture.transcript
		&& access.profile.sameHistory(profile));
	drainNextTicks();
}

@("Publishing task configuration updates an open connection when the usage agent changes")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	app.taskSessionRunner.host_.agentForTask = &app.agentForTask;

	app.runtimeState.testAgentsByName["target"] = app.runtimeState.registeredAgent("claude");
	app.taskList.publisher.taskChangedAll();
	app.taskList.publisher.flush();
	fixture.base.socket.sent = null;
	auto rows = app.taskList.buildCurrentTaskListRows([fixture.tid], fixture.base.socket.client);
	assert(rows[0].usage_agent == "claude");
	auto beforeModel = rows[0].usage_model;
	fixture.task.agentName = "target";
	assert(app.taskSessionRunner.usageModelForTask(fixture.tid) == beforeModel);
	app.taskList.publisher.taskChangedAll();
	app.taskList.publisher.flush();

	assert(fixture.base.socket.sent.length == 1);
	auto update = jsonParse!TestCatalogPublication(fixture.base.socket.sent[0]);
	assert((update.type == "task_updated" || update.type == "task_catalog_updated") && update.task.tid == fixture.tid
		&& update.task.usage_agent == "target");
}

@("A started task refuses agent changes that cannot keep its native history")
unittest
{
	foreach (reason; ["profile", "driver", "orphan", "missing", "alive", "policy"])
	{
		auto scratch = TestDir("a");
		auto root = scratch.path;
		auto fixture = new AgentChangeFixture(root);
		scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		if (reason != "missing")
			fixture.writeTranscript();

		auto request = fixture.changeAgent("target");
		string[] details;
		string field = "agent";
		switch (reason)
		{
		case "profile":
			auto otherRoot = buildPath(root, "other-profile");
			fixture.app.runtimeState.testConfig.agents["target"].sandbox.env = ["HOME": root, "CLAUDE_CONFIG_DIR": otherRoot];
			details = ["Agent 'target' keeps native history in a different location."
				~ "\nProposed location: " ~ otherRoot ~ "\nSession location: " ~ fixture.profileRoot];
			break;
		case "driver":
			request.agent_name = "test";
			details = ["same driver", "claude", "codex"];
			break;
		case "policy":
			fixture.app.runtimeState.testConfig.workspaces[0].allowed_agents = SetInfo!(string[])(["claude"], true);
			details = ["cannot use agent 'target'", "allowed agents: [claude]"];
			break;
		case "orphan":
			fixture.app.runtimeState.testConfig.agents.remove("claude");
			details = ["'claude' is no longer configured"];
			break;
		case "missing":
			details = [fixture.app.resolveTaskHistory(fixture.tid).requireUnavailable().detail];
			break;
		case "alive":
			fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, fixture.base.session);
			details = ["End the task to change agent"];
			field = null;
			break;
		default:
			assert(false);
		}
		fixture.send(request);
		fixture.assertRejected(request, details, field);
	}
}

@("A never-launched draft can change to an agent with a different driver")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.task.status = TaskStatus.pending;
	fixture.task.agentSessionId = null;
	fixture.task.firstSubmissionAccepted = false;
	{
		TaskOverrides updatedOverrides = fixture.task.overrides;
		updatedOverrides.effort = "high";
		fixture.task.overrides = updatedOverrides;
	}
	fixture.app.persistence.setOverrides(fixture.tid, toJson(fixture.task.overrides));
	fixture.app.runtimeState.testConfig.agents["test"].driver = SetInfo!AgentDriver(AgentDriver.copilot, true);
	fixture.app.runtimeState.testAgentsByName["test"] = new TestCopilotPromptAgent;
	auto request = fixture.changeAgent("test");
	fixture.send(request);
	assert(fixture.base.socket.sent.length == 2);
	assertTaskWriteResult(fixture.base.socket.sent[1], request);
	auto stored = fixture.app.persistence.loadTasks()[0];
	assert(fixture.task.agentName == "test" && stored.agentName == "test");
	assert(fixture.task.overrides.effort.isNull && jsonParse!TaskOverrides(stored.overrides).effort.isNull);
	auto result = jsonParse!TaskWriteResultMessage(fixture.base.socket.sent[1]);
	import std.algorithm : canFind;
	assert(result.notice.canFind("Reset overrides: Effort"));
	drainNextTicks();
}

@("A stopped task refuses an isolation override that moves its native history")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new AgentChangeFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto profileEnv = ScopedEnv(["CLAUDE_CONFIG_DIR": fixture.profileRoot]);
	fixture.app.runtimeState.testConfig.agents["claude"].sandbox.env = ["HOME": root];
	fixture.app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	fixture.writeTranscript();
	assert(fixture.app.resolveTaskHistory(fixture.tid).requireAccess().path == fixture.transcript);

	auto persisted = fixture.app.persistence.loadTasks()[0].overrides;
	foreach (combined; [false, true])
	{
		fixture.base.socket.sent = null;
		auto overrides = TaskOverrides(isolate_environment: Nullable!bool(true));
		if (combined)
			overrides.isolate_filesystem = Nullable!bool(true);
		auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: fixture.tid,
			correlation_id: "isolation-change", overrides: overrides);
		fixture.send(request);
		auto names = combined ? "filesystem isolation and environment isolation" : "environment isolation";
		fixture.assertRejected(request, [
			"Changing " ~ names ~ " would make the agent look for native history in a different location."
				~ "\nProposed location: " ~ buildPath(root, ".claude")
				~ "\nSession location: " ~ fixture.profileRoot,
		], combined ? "isolate_filesystem" : "isolate_environment");
		assert(fixture.task.overrides == TaskOverrides.init);
		assert(fixture.app.persistence.loadTasks()[0].overrides == persisted);
	}
}

@("Claude fork consumes only the complete rows it validated")
unittest
{
	import cydo.domain.tasks.history_operations : NativeSessionState;
	import std.array : replace;
	import std.file : exists, mkdir, readText;
	import std.uuid : randomUUID;

	auto scratch = TestDir("a");
	auto dir = scratch.path;
	auto path = buildPath(dir, "source.jsonl");
	auto destination = HistoryForkDestination("child", buildPath(dir, "child.jsonl"));
	enum complete =
		`{"type":"user","uuid":"u","sessionId":"source","message":{"content":"prompt"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"a","sessionId":"source","message":{"id":"M","content":[{"type":"text","text":"reply"}]}}` ~ "\n";
	enum torn = `{"type":"user","uuid":"00000000-0000-4000-8000-000000000003","mergedSendUuids":["00000000-0000-4000-8000-000000000001","00000000-0000-4000-8000-000000000002"],"message":{"content":"merge"}}`;
	write(path, complete ~ torn);
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	task.agentSessionId = "source";
	auto agent = app.runtimeState.registeredAgent("claude");
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, dir), "source", path);
	auto resolveHistory = (int) => TaskHistoryResolution.access(access);
	fixture.resolveHistoryWith(resolveHistory);
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		admitTaskAction: (int id, TaskAction action, OwnHistoryLease own) {
			auto selected = app.taskAgent(&app.tasks[id], true);
			auto decision = TaskActionDecision(action, agent: agent, agentName: selected.name,
				launchTid: id, sourceProfile: access.profile);
			if (auto reason = app.taskLaunchRefusal(app.tasks[id]))
				decision.refusal = TaskRefusal(TaskRefusal.Kind.destination, "Fork failed: " ~ reason);
			return decision;
		},
		historySourceAgent: (const TaskData* task) => app.taskAgent(task, true),
		getTask: (int id) => id in app.tasks,
		putTask: (int id, TaskData task) { app.tasks[id] = move(task); },
		persistence: () => &app.persistence,
		resolveTaskHistory: resolveHistory,
		readHistorySnapshot: &app.historyPipeline.readHistorySnapshot,

		nativeSessionState: (int) => NativeSessionState.dead,
		prepareHistoryForkDestination: (int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) {
			write(path, complete.replace("reply", "reply changed after validation") ~ torn);
			return destination;
		},
		makeProcessQueueSF: delegate (int) { return delegate (ProcessState state) { return resolve(state); }; },
		broadcastTaskCreated: (TaskCreatedMessage) {},
		broadcastFocusHint: (int, int) {},
	));
	app.runtimeState.testConfig.workspaces = [];
	auto beforeFork = app.persistence.loadTasks().length;
	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket.client, data), WsMessage(type: WsRequestType.fork_task, tid: tid, anchor: "M"));
	auto refusal = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(refusal.tid == tid && refusal.message == "Fork failed: " ~ app.taskLaunchRefusal(*task));
	assert(!exists(destination.path) && app.persistence.loadTasks().length == beforeFork);
	task.agentSessionId = "";
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.fork_task, tid: tid, anchor: "M")));
	refusal = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(refusal.tid == tid && refusal.message == "Task has no agent session ID");
	assert(!exists(destination.path) && app.persistence.loadTasks().length == beforeFork);
	task.agentSessionId = "source";
	fixture.configureInitialSubmission(projectScratch.path);

	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket.client, data), WsMessage(type: WsRequestType.fork_task, tid: tid,
		anchor: "00000000-0000-4000-8000-000000000003"));
	assert(!exists(destination.path) && readText(path) == complete ~ torn);
	assert(jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]).message
		== "Fork failed: message UUID not found in task history");

	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket.client, data), WsMessage(type: WsRequestType.fork_task, tid: tid, anchor: "M"));
	assert(readText(destination.path) == complete.replace(`"sessionId":"source"`, `"sessionId":"child"`));
}

@("Correlated Resume publishes the started row before acknowledging the client")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);

	auto app = fixture.app;
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: &app.lookupTask,
		shuttingDown: () => false,
	));
	const tid = fixture.tid;
	auto runner = new GatedSubmissionRunner(app, fixture.session, true,
		TaskSessionRunnerHost(catalogChanged: &app.taskList.catalogChanged));
	app.taskSessionRunner = runner;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	task.agentSessionId = "resumable-session";
	task.status = TaskStatus.completed;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Dead));
	app.taskList.publisher.flush();
	fixture.socket.sent = null;

	auto request = WsMessage(type: WsRequestType.resume, tid: tid, correlation_id: "resume");
	app.handleWsMessage(fixture.socket.client, toJson(request));
	drainNextTicks();

	bool started;
	foreach (frame; fixture.socket.sent)
	{
		auto kind = jsonParse!TestPublicationProbe(frame).type;
		if (kind == "task_updated")
		{
			auto row = jsonParse!TaskUpdatedMessage(frame).task;
			started |= row.tid == tid && row.alive && row.status == TaskStatus.alive;
		}
		else if (kind == "task_write_result")
		{
			assert(started, "Resume acknowledgement preceded the started catalog row");
			assertTaskWriteResult(frame, request);
			return;
		}
	}
	assert(false, "Missing correlated Resume acknowledgement");
}

@("Resume refuses a stopped task outside configured workspace roots")
unittest
{
	auto project = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentSessionId = "stopped-session";
	task.status = TaskStatus.completed;
	task.needsAttention = true;
	app.persistence.setStatus(tid, "completed");
	app.persistence.setNeedsAttention(tid, true);
	app.runtimeState.testConfig.workspaces = [];
	app.taskSessionRunner = new GatedSubmissionRunner(app, null, false, TaskSessionRunnerHost(
		taskCreationRefusal: (const TaskData* task) => app.taskLaunchRefusal(*task),
	));
	size_t launches;
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
		launches++;
		return resolve(state);
	}, ProcessState.Dead));

	auto request = WsMessage(type: WsRequestType.resume, tid: tid, correlation_id: "resume");
	app.handleWsMessage(fixture.socket.client, toJson(request));
	drainNextTicks();

	assertTaskWriteResult(fixture.socket.sent[$ - 1], request, outsideWorkspaceReason);
	assert(task.status == TaskStatus.completed && task.needsAttention);
	assert(launches == 0 && !task.processQueue.alivePending && task.turns.quiescent);
	auto row = app.persistence.loadTasks()[0];
	assert(row.status == "completed" && row.needsAttention);
}

@("Resume replies with an error only for an unreported launch rejection")
unittest
{
	import cydo.agent.session : ReportedStartFailure;

	foreach (reported; [false, true])
	{
		auto scratch = TestDir("resume-launch-rejection");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		const tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.agentName = "claude";
		task.agentSessionId = "saved-session";
		task.status = TaskStatus.completed;
		app.taskSessionRunner = new GatedSubmissionRunner(app, null);

		auto failure = new Exception("boom");
		Exception rejection = reported ? new ReportedStartFailure(failure) : failure;
		task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
			assert(state == ProcessState.Alive);
			return reject!ProcessState(rejection);
		}, ProcessState.Dead));

		auto request = WsMessage(type: WsRequestType.resume, tid: tid, correlation_id: "resume");
		auto before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket.client, toJson(request));
		drainNextTicks();

		auto replies = resumeReplies(fixture.socket.sent[before .. $]);
		assert(replies.length == 1);
		assertTaskWriteResult(replies[0], request, reported ? null : "boom");
	}
}

@("a connected client sees readiness change on the mapped Pi session")
unittest
{
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.agent.drivers.pi.session : FakePi;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	auto scratch = TestDir("pi-input-snapshot");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "pi";
	auto agent = new PiAgent;
	auto host = TaskSessionRunnerHost(getTask: (int id) => id in app.tasks,
		taskTypeCatalog: app.taskTypeCatalog);
	configureControllableSessionHost(host, agent);
	host.catalogChanged = &app.taskList.catalogChanged;

	auto runner = makeTestTaskSessionRunner(host);
	app.taskSessionRunner = runner;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
	auto peer = new FakePi(SessionConfig.init, buildPath(scratch.path, "fresh.jsonl"));
	runner.installControllableSession(tid, peer.session, agent,
		NativeHistoryProfile(AgentDriver.pi, scratch.path), null);
	assert(app.taskList.publisher.detailsFor(tid).input_state == "starting");
	fixture.socket.sent = null;
	peer.finishStartup();
	app.taskList.publisher.flush();
	peer.session.interrupt();
	app.taskList.publisher.flush();
	peer.reply("abort");
	app.taskList.publisher.flush();

	string[] observed;
	foreach (frame; fixture.socket.sent)
		observed ~= jsonParse!TaskUpdatedMessage(frame).details.input_state;
	assert(observed == ["ready", "busy", "ready"], toJson(observed));
}

@("a connected client sees busy as soon as the runner queues Dead")
unittest
{
	foreach (waitOnly; [false, true])
	{
		auto scratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		auto runner = new GatedSubmissionRunner(app, fixture.session, false,
			TaskSessionRunnerHost(catalogChanged: &app.taskList.catalogChanged));
		app.taskSessionRunner = runner;
		auto stopped = new Promise!ProcessState;
		task.installProcessQueue(new TaskProcessQueue((ProcessState) => stopped, ProcessState.Alive));

		assert(app.taskList.publisher.detailsFor(tid).input_state == "ready");
		bool granted;
		void onGrant() { granted = true; }
		auto request = waitOnly ? runner.waitForTaskExit(tid, &onGrant) : runner.requestDead(tid, &onGrant);
		request.ignoreResult();
		assert(task.processQueue.deadPending && !task.ending && !granted);
		assert(fixture.session.inputState == InputState.ready);
		app.taskList.publisher.flush();
		assert(jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).details.input_state == "busy");

		app.taskSessionRunner = new GatedSubmissionRunner(app, null);
		stopped.fulfill(ProcessState.Dead);
		drainNextTicks();
		assert(granted && !task.processQueue.deadPending);
	}
}

@("a connected client sees a browser claim before the live session accepts it")
unittest
{
	import std.algorithm : any;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(projectScratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.taskSessionRunner = new GatedSubmissionRunner(app, fixture.session, false,
		TaskSessionRunnerHost(catalogChanged: &app.taskList.catalogChanged));
	auto row = app.taskList.buildCurrentTaskListRows([tid], fixture.socket.client)[0];
	assert(!row.isProcessing);
	app.taskList.publisher.flush();
	fixture.socket.sent = null;

	app.handleWsMessage(fixture.socket.client, toJson(testSealDraft(app, tid,
		"hold the receipt", "00000000-0000-4000-8000-000000000250")));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && app.tasks[tid].processing);
	assert(fixture.socket.sent.any!(frame =>
		jsonParse!TestPublicationProbe(frame).type == "task_catalog_updated"
			&& jsonParse!TaskCatalogUpdatedMessage(frame).task.isProcessing));

	fixture.socket.sent = null;
	fixture.session.reject(0, "test refusal");
	drainNextTicks();
	assert(!app.tasks[tid].processing);
	assert(fixture.socket.sent.any!(frame =>
		jsonParse!TestPublicationProbe(frame).isCatalogUpdate()
			&& !jsonParse!TestCatalogPublication(frame).task.isProcessing));
	assert(testOutboxReturns(fixture.socket.sent).length == 1);
}

@("Verifier: End preserves an accepted delivery during an observed turn")
unittest { testSubmissionThroughExit("accepted delivery during End"); }

@("a successful turn still completes when its pending successor is refused")
unittest { testSubmissionThroughExit("completed turn with refused successor"); }

@("a successful turn completes when its pending successor is refused before its result")
unittest { testSubmissionThroughExit("refused successor before the turn result"); }

@("an accepted successor supersedes an owed completion")
unittest { testSubmissionThroughExit("accepted successor supersedes the deferred result"); }

@("held End idle")
unittest { testSubmissionThroughExit("held End idle"); }

@("The memory recovery prompt renders attribution and retry wording and supports project overrides")
unittest
{
	import std.algorithm : canFind;
	import std.path : dirName;
	import cydo.runtime.config.limits : MemorySize;
	import cydo.runtime.launch.types : MemoryKill;

	auto scratch = TestDir("memory-prompt");
	auto project = buildPath(scratch.path, "project");
	auto app = new App(buildPath(scratch.path, "config"));
	auto bundled = repositoryTestPath("defs");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, bundled,
		buildPath(bundled, "task-types.yaml"), &isKnownPromptParityAgent);
	enum tid = 1;
	app.tasks[tid] = TaskData(tid, "local", project);
	auto session = new GatedSubmissionSession;
	string[] messages;
	string[] diagnostics;
	auto task = &app.tasks[tid];
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) => id == tid ? task : null,
		catalogChanged: (int id) { assert(id == tid); },
		shuttingDown: () => true,
	));
	app.workflowTools = new WorkflowToolsBackend(WorkflowToolsHost(
		resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) => agent,
		getTask: (int id) => id == tid ? task : null,
		transitionTask: (int id, TaskStatus from, TaskStatus to, TaskNotificationChange change) {
			assert(id == tid && task.status == from && to == TaskStatus.waiting);
			task.status = to;
		},
		appendAndBroadcastRecoveryDeliveryDiagnostic: (int id, string subject, string body) {
			assert(id == tid && subject == "Failed to deliver memory resume message");
			diagnostics ~= body;
		},
		canWrite: (int id, AgentSession target) => id == tid && target is session,
		taskAlive: (int id) => id == tid,
		onNextTick: (void delegate() fn) => onNextTick(socketManager, fn),
		sendKnownSystemMessage: (int id, AgentSession target, TurnClaim claim,
			KnownSystemMessageKind kind, string body) {
			assert(id == tid && target is session && kind == KnownSystemMessageKind.memoryKillResume);
			messages ~= body;
			return resolve(SubmissionOutcome());
		},
	));

	string render(MemoryKiller killer, string taskMax = "", int attempt = 1)
	{
		auto before = messages.length;
		app.sendMemoryKillResume(tid, session, null,
			MemoryKillNotice(MemoryKill(killer, killer == MemoryKiller.oomd ? 0 : 1), taskMax, attempt))
			.ignoreResult();
		drainNextTicks();
		assert(messages.length == before + 1);
		return messages[$ - 1];
	}

	foreach (i, remaining; ["2 more time(s)", "1 more time(s)", "This was the last automatic resume"])
	{
		auto body = render(MemoryKiller.oomd, attempt: cast(int) i + 1);
		assert(body.canFind("systemd-oomd killed every process") && body.canFind(remaining), body);
	}
	enum taskLimit = "this session reached its memory limit";
	enum sharedLimit = "memory shared by all agents";
	assert(render(MemoryKiller.kernelTaskLimit, "1G").canFind(taskLimit ~ " of 1G"));
	assert(render(MemoryKiller.kernelTaskLimit).canFind(taskLimit ~ "."));
	auto sharedBody = render(MemoryKiller.kernelSharedLimit);
	assert(sharedBody.canFind(sharedLimit ~ " or the machine's memory"));
	assert(sharedBody.canFind("killed for memory 1 time(s)"));
	auto total = &app.runtimeState.testConfig.total_agent_limits.memory.max;
	*total = typeof(*total)(MemorySize.fromString("2G"), true);
	auto base = render(MemoryKiller.kernelSharedLimit);
	assert(base.canFind(sharedLimit ~ " (2G)"));

	auto overridePath = buildPath(project, ".cydo", "defs", "prompts", "memory_kill_resume.md");
	mkdirRecurse(dirName(overridePath));
	write(overridePath, "Project guidance\n\n{{default}}");
	assert(render(MemoryKiller.kernelSharedLimit).canFind("Project guidance\n\n" ~ base));
	foreach (index, malformed; ["{% if %}", "{{unknown_memory_variable}}"])
	{
		write(overridePath, malformed);
		task.status = TaskStatus.active;
		auto claim = task.claimTurn(TurnPurpose.mainWork);
		auto before = messages.length;
		bool settled;
		app.sendMemoryKillResume(tid, session, claim, MemoryKillNotice(MemoryKill(MemoryKiller.oomd), "", 1))
			.then((SubmissionOutcome outcome) {
				assert(outcome.rejection !is null && !outcome.cancelled);
				runner.settleClaim(tid, claim, outcome);
				settled = true;
			}).except((Exception e) { assert(false, e.msg); }).ignoreResult();
		drainNextTicks();
		assert(settled && task.turns.quiescent && task.status == TaskStatus.waiting);
		assert(messages.length == before && diagnostics.length == index + 1);
		assert(diagnostics[$ - 1].length > 0);
	}

}

@("Only acceptance of a user submission resets the memory resume budget")
unittest
{
	auto scratch = TestDir("memory-budget");
	auto fixture = new GatedSubmissionFixture(buildPath(scratch.path, "fixture.sqlite"), scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.memoryKillResumes = 3;

	foreach (index, source; [MessageSource.harness, MessageSource.user, MessageSource.user])
	{
		auto claim = task.claimTurn(TurnPurpose.mainWork);
		app.sendTaskMessage(tid, fixture.session, claim, [ContentBlock("text", "follow-up")],
			null, null, null, source: source).then((SubmissionOutcome outcome) {
			app.taskSessionRunner.settleClaim(tid, claim, outcome);
		}).ignoreResult();
		assert(task.memoryKillResumes == 3);
		if (index == 1)
			fixture.session.reject(index, "submission rejected");
		else
			fixture.session.accept(index, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		assert(task.memoryKillResumes == (index == 2 ? 0 : 3));
		task.closeTurnForTest();
	}
}

@("Opening Claude history with a repeated user UUID")
unittest
{
	import std.exception : collectException;
	import cydo.domain.tasks.model : parseTaskEnvelope;
	import cydo.protocol : HistoryBoundaryKind;
	import cydo.workflow.history.jsonl_store : AmbiguousClaudePromptUuid, editClaudeJsonlMessage, HistorySnapshotBoundary;
	import cydo.workflow.history.operations : HistoryBoundaryEvent;

	enum repeatedUuid = "01d1f1a2-9785-409e-b4fb-32bf13cf435e";

	withDeferredBrowserTranscript(import("claude-repeated-user-uuid.ldjson"), "claude", (fixture) {
		fixture.app.historyPipeline.ensureHistoryLoaded(fixture.tid);
		auto td = &fixture.app.tasks[fixture.tid];
		assert(td.history.isLoaded);
		size_t prompts;
		bool firstReply, secondReply;
		foreach (ref const(Data) entry; td.history)
		{
			auto raw = cast(string) entry.toGC();
			auto view = parseTaskEnvelope!JSONFragment(raw);
			if (view.isUnconfirmed)
				continue;
			auto event = jsonParse!HistoryBoundaryEvent(view.event.json);
			assert(event.history_boundary.anchor != repeatedUuid, raw);
			if (event.type == "cydo/task_diagnostic")
			{
				auto diagnostic = jsonParse!TaskDiagnosticEvent(view.event.json);
				assert(diagnostic.subject != "Failed to load session history", diagnostic.body);
			}
			if (event.type != "item/started")
				continue;
			auto item = jsonParse!ItemStartedEvent(view.event.json);
			if (item.item_type == "text")
			{
				firstReply |= item.text == "First reply.";
				secondReply |= item.text == "Second reply.";
			}
			if (!event.isConversationUser)
				continue;
			assert(extractContentText(item.content) == "same prompt", raw);
			assert(item.history_boundary.anchor.length == 0 && item.native_uuid_ambiguous, raw);
			++prompts;
		}
		assert(prompts == 2, format("Expected two canonical Claude prompts, got %s", prompts));
		assert(firstReply && secondReply,
			format("Expected both Claude replies, got first=%s second=%s", firstReply, secondReply));

		auto access = fixture.app.resolveTaskHistory(fixture.tid).requireAccess();
		auto snapshot = fixture.app.historyPipeline.readHistorySnapshot(fixture.tid, access);
		assert(snapshot.lastUserAnchorAmbiguous);
		HistorySnapshotBoundary boundary;
		assert(!snapshot.find(repeatedUuid, boundary));
		foreach (anchor; ["msg_01FirstReply", "msg_02SecondReply"])
		{
			assert(snapshot.find(anchor, boundary), anchor);
			assert(boundary.boundary.kind == HistoryBoundaryKind.agent_turn, anchor);
		}
		auto editError = collectException!AmbiguousClaudePromptUuid(
			editClaudeJsonlMessage(access.path, access.agent, repeatedUuid, "edited"));
		assert(editError !is null && editError.msg == "Message UUID is ambiguous in history: " ~ repeatedUuid);
	});
}

@("Claude replay uses the full file's prompt verdict across its watermark")
unittest
{
	import cydo.domain.tasks.model : parseTaskEnvelope;
	import cydo.workflow.history.pipeline : assertHistoryScanCandidatesMatchParse;

	enum first = `{"type":"user","uuid":"shared","message":{"role":"user","content":"first"}}` ~ "\n";
	enum second = `{"type":"user","uuid":"shared","message":{"role":"user","content":"second"}}` ~ "\n";

	foreach (transcript; [first, first ~ second])
		withDeferredBrowserTranscript(transcript, "claude", (fixture) {
			auto td = &fixture.app.tasks[fixture.tid];
			td.history.reset(Watermark.atBytes(first.length));
			fixture.app.historyPipeline.ensureHistoryLoaded(fixture.tid);
			assert(td.history.length == 1);
			auto counts = assertHistoryScanCandidatesMatchParse(td.history);
			assert(counts.conversationUsers == 1);
			assert(counts.boundaries == (transcript == first ? 1 : 0));
			auto event = parseTaskEnvelope!ItemStartedEvent(cast(string) td.history[0].toGC()).event;
			assert(event.history_boundary.anchor == (transcript == first ? "shared" : null));
			assert(event.native_uuid_ambiguous == (transcript != first));
			fixture.app.historyPipeline.withholdAmbiguousClaudePrompts(fixture.tid, ["shared"]);
			event = parseTaskEnvelope!ItemStartedEvent(cast(string) td.history[0].toGC()).event;
			assert(event.history_boundary.anchor.length == 0 && event.native_uuid_ambiguous);
			assert(extractContentText(event.content) == "first");
		});
}

@("Project snapshots publish entry agent resolution errors and notices")
unittest
{
	import std.algorithm : canFind;
	import std.exception : assertThrown;
	import std.json : JSONType, parseJSON;

	auto scratch = TestDir("entry-agent-errors");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto project = buildPath(scratch.path, "project");
	auto definitions = buildPath(scratch.path, "task-types.yaml");
	mkdirRecurse(project);
	write(definitions, q"YAML
task_types:
  empty_intersection: {agent: test, allowed_agents: [test]}
  empty_default: {agent: "{{ '' }}"}
  unknown_default: {agent: "{{ 'unknown' }}"}
  disallowed_default: {agent: "{{ 'test' }}"}
  render_failure: {agent: "{{ undefined_agent_variable }}"}
  no_effort: {agent: copilot}
user_entry_points:
  empty_intersection: {task_type: empty_intersection, description: Empty intersection, prompt_template: prompts/blank.md}
  empty_default: {task_type: empty_default, description: Empty default, prompt_template: prompts/blank.md}
  unknown_default: {task_type: unknown_default, description: Unknown default, prompt_template: prompts/blank.md}
  disallowed_default: {task_type: disallowed_default, description: Disallowed default, prompt_template: prompts/blank.md}
  render_failure: {task_type: render_failure, description: Render failure, prompt_template: prompts/blank.md}
  no_effort: {task_type: no_effort, description: No effort, prompt_template: prompts/blank.md}
  different_prompt: {task_type: no_effort, description: Different prompt, prompt_template: prompts/isolated.md}
YAML");
	app.runtimeState.testConfig.default_agent = "claude";
	app.runtimeState.testConfig.agents["copilot"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.copilot, true));
	app.runtimeState.testAgentsByName["copilot"] = new TestCopilotPromptAgent;
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: scratch.path,
		allowed_agents: SetInfo!(string[])(["claude"], true))];
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"),
		definitions, name => agentLeaves(app.config, name));

	auto snapshot = parseJSON(app.taskTypeSubscriptions.snapshot("local", project));
	auto noticeId = "task-types:entry-agents:" ~ encodeNoticeKey("local")
		~ ":" ~ encodeNoticeKey(project);
	auto notice = noticeId in app.notices;
	assert(notice !is null);
	auto expected = [
		"empty_intersection": "task type allows [test], workspace allows [claude]",
		"empty_default": "resolved to ''",
		"unknown_default": "resolved to 'unknown'",
		"disallowed_default": "resolved to 'test'",
		"render_failure": "entry point 'render_failure' in workspace 'local': agent expression '{{ undefined_agent_variable }}' failed:",
	];
	foreach (entry; snapshot["entry_points"].array)
	{
		auto name = entry["name"].str;
		if (auto diagnostic = name in expected)
		{
			assert(entry["default_agent"].str == "");
			assert(entry["allowed_agents"].type == JSONType.array);
			assert(entry["allowed_agents"].array.length == (name == "empty_intersection" ? 0 : 1));
			auto error = entry["agent_error"].str;
			assert(error.canFind(*diagnostic), error);
			if (name == "render_failure")
				assert(error.canFind("allowed agents: [claude]"), error);
			assert(notice.action.canFind(error), notice.action);
			expected.remove(name);
		}
	}
	assert(expected.length == 0);
	foreach (entry; snapshot["type_info"].array)
		assert(entry["allowed_agents"].type == JSONType.array);

	auto task = fixture.tid in app.tasks;
	task.workspace = "local";
	task.projectPath = project;
	task.taskType = "blank";
	task.entryPoint = "blank";
	task.status = TaskStatus.pending;
	task.firstSubmissionAccepted = false;
	task.agentName = "claude";
	app.taskSessionRunner = new GatedSubmissionRunner(app, null);
	auto blank = copyTaskTypeDefinition(*app.taskTypeCatalog.getTaskTypesForProject(project).byName("blank"));
	blank.agent = "{{ missing_agent_variable }}";
	app.taskTypeCatalog.installTaskTypeForTest(project, blank);

	fixture.socket.sent = null;
	auto request = WsMessage(type: WsRequestType.set_entry_point, tid: task.tid,
		entry_point: "empty_default", correlation_id: "preserve-saved-agent");
	app.handleWsMessage(fixture.socket.client, toJson(request));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	assert(task.agentName == "claude" && task.entryPoint == "empty_default");

	app.runtimeState.testConfig.workspaces[0].allowed_agents = SetInfo!(string[])(["claude", "test"], true);
	request.entry_point = "empty_intersection";
	request.correlation_id = "redefault-disallowed-agent";
	app.handleWsMessage(fixture.socket.client, toJson(request));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	assert(task.agentName == "test" && task.entryPoint == "empty_intersection");

	app.runtimeState.testConfig.workspaces[0].allowed_agents = SetInfo!(string[])(["claude"], true);
	request = WsMessage(type: WsRequestType.set_agent_name, tid: task.tid, agent_name: "test",
		correlation_id: "reject-disallowed-noop");
	app.handleWsMessage(fixture.socket.client, toJson(request));
	auto rejected = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
	assert(rejected.error_field == "agent" && rejected.error.canFind("cannot use agent 'test'"));
	fixture.socket.sent = null;
	request = WsMessage(type: WsRequestType.set_draft_selection, tid: task.tid, entry_point: "disallowed_default",
		correlation_id: "reject-disallowed-draft-selection");
	app.handleWsMessage(fixture.socket.client, toJson(request));
	rejected = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
	assert(rejected.error.canFind("resolved to 'test'")
		&& rejected.error.canFind("allowed agents: [claude]"));
	assert(task.taskType == "empty_intersection" && task.entryPoint == "empty_intersection");
	assert(app.persistence.loadTasks()[0].taskType == "empty_intersection");

	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.effort = "high";
		task.overrides = updatedOverrides;
	}
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	app.runtimeState.testConfig.workspaces[0].allowed_agents = SetInfo!(string[])(["copilot"], true);
	request = WsMessage(type: WsRequestType.set_entry_point, tid: task.tid, entry_point: "no_effort",
		correlation_id: "redefault-and-drop-effort");
	app.runtimeState.testConfig.agents["test"].sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.prompt_template = "Stored prompt";
		task.overrides = updatedOverrides;
	}
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	app.handleWsMessage(fixture.socket.client, toJson(request));
	auto refused = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
	assert(refused.error.canFind("sandbox.allow_privileged_task_overrides")
		&& refused.error.canFind("copilot"));
	assert(task.agentName == "test" && task.entryPoint == "empty_intersection");
	assert(task.overrides.prompt_template.get == "Stored prompt");

	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.prompt_template.nullify();
		task.overrides = updatedOverrides;
	}
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	fixture.socket.sent = null;
	app.handleWsMessage(fixture.socket.client, toJson(request));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	auto result = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
	assert(result.notice.canFind("Agent switched to copilot") && result.notice.canFind("Reset overrides: Effort"));
	auto published = jsonParse!TestCatalogPublication(fixture.socket.sent[0]);
	assert(published.task.agent_name == "copilot" && published.task.overrides.effort.isNull);
	auto stored = app.persistence.loadTasks()[0];
	assert(stored.agentName == "copilot" && stored.entryPoint == "no_effort" && stored.taskType == "no_effort");
	assert(jsonParse!TaskOverrides(stored.overrides).effort.isNull && task.overrides.effort.isNull);
	auto destination = app.taskTypeCatalog.getTaskTypesForProject(project).byName("no_effort");
	assert(TaskSessionRunner.resolveTaskModel(task.workspace, task.agentName, app.runtimeState.registeredAgent("copilot"), *destination, task.overrides).effort.length == 0);
	fixture.socket.sent = null;
	auto draftDestination = copyTaskTypeDefinition(*app.taskTypeCatalog.getTaskTypesForProject(project).byName("empty_default"));
	auto previousDefault = draftDestination.agent;
	draftDestination.agent = "copilot";
	app.taskTypeCatalog.installTaskTypeForTest(project, draftDestination);
	request.type = WsRequestType.set_draft_selection;
	request.entry_point = "empty_default";
	request.correlation_id = "change-draft-type";
	app.handleWsMessage(fixture.socket.client, toJson(request));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	assert(task.taskType == "empty_default" && task.entryPoint == "empty_default" && task.agentName == "copilot");
	auto pendingUpdate = jsonParse!TestCatalogPublication(fixture.socket.sent[0]);
	assert(pendingUpdate.task.task_type == "empty_default" && pendingUpdate.task.agent_name == "copilot");
	stored = app.persistence.loadTasks()[0];
	assert(stored.taskType == "empty_default" && stored.entryPoint == "empty_default" && stored.agentName == "copilot");
	draftDestination.agent = previousDefault;
	app.taskTypeCatalog.installTaskTypeForTest(project, draftDestination);
	auto omitted = jsonParse!WsMessage(`{"type":"set_draft_selection"}`);
	auto reset = jsonParse!WsMessage(`{"type":"set_draft_selection","selection_overrides":{}}`);
	auto effort = jsonParse!WsMessage(`{"type":"set_draft_selection","selection_overrides":{"effort":"high"}}`);
	assert(omitted.selection_overrides.isNull && !reset.selection_overrides.isNull
		&& reset.selection_overrides.get == TaskOverrides.init
		&& effort.selection_overrides.get.effort.get == "high");
	app.runtimeState.testConfig.workspaces[0].allowed_agents = SetInfo!(string[])(["test", "copilot"], true);

	WsMessage select(string entry, string agent = null,
		Nullable!TaskOverrides overrides = Nullable!TaskOverrides.init)
	{
		return WsMessage(type: WsRequestType.set_draft_selection, tid: task.tid,
			entry_point: entry, agent_name: agent, correlation_id: "atomic-selection",
			selection_overrides: overrides);
	}

	void checkSelection(WsMessage msg, string expectedAgent, string expectedEffort,
		string errorPart = null, string errorField = null, string noticePart = null,
		bool publishes = true)
	{
		auto before = app.persistence.loadTasks()[0];
		app.taskList.publisher.detailsFor(task.tid);
		fixture.socket.sent = null;
		app.handleWsMessage(fixture.socket.client, toJson(msg));
		assert(fixture.socket.sent.length == (errorPart.length || !publishes ? 1 : 2),
			format("%s", fixture.socket.sent));
		auto receipt = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
		assert(receipt.correlation_id == msg.correlation_id);
		auto after = app.persistence.loadTasks()[0];
		if (errorPart.length)
		{
			assert(receipt.error.canFind(errorPart), receipt.error);
			assert(receipt.error_field == errorField, receipt.error_field);
			assert(after.taskType == before.taskType && after.entryPoint == before.entryPoint
				&& after.agentName == before.agentName && after.overrides == before.overrides);
			return;
		}
		assert(!receipt.error.length, receipt.error);
		assert(noticePart.length ? receipt.notice.canFind(noticePart) : !receipt.notice.length, receipt.notice);
		assert(after.entryPoint == (msg.entry_point is null ? before.entryPoint : msg.entry_point)
			&& after.agentName == expectedAgent);
		auto savedEffort = jsonParse!TaskOverrides(after.overrides).effort;
		assert(expectedEffort.length ? savedEffort.get == expectedEffort : savedEffort.isNull);
		if (publishes)
		{
			auto update = jsonParse!TestCatalogPublication(fixture.socket.sent[0]);
			assert((update.type == "task_updated" || update.type == "task_catalog_updated") && update.task.entry_point == after.entryPoint
				&& update.task.agent_name == expectedAgent);
		}
	}

	checkSelection(select("empty_intersection", "test", effort.selection_overrides), "test", "high");
	checkSelection(select("no_effort", "", reset.selection_overrides), null, null, "Unknown agent:", "agent");

	checkSelection(select("empty_intersection", "copilot"), null, null, "cannot use agent", "agent");
	checkSelection(select("empty_default"), null, null, "resolved to ''", "agent");
	checkSelection(select(""), null, null, "Unknown entry point", "entry_point");

	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.isolate_environment = false;
		task.overrides = updatedOverrides;
	}
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	checkSelection(select("empty_intersection", "test"), "test", "high", publishes: false);
	app.runtimeState.testConfig.workspaces[0].allowed_agents = SetInfo!(string[])(["copilot"], true);
	checkSelection(select("empty_intersection", "test"), null, null, "cannot use agent", "agent");

	checkSelection(select("no_effort"), null, null, "sandbox.allow_privileged_task_overrides", "isolate_environment");
	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.isolate_environment.nullify();
		task.overrides = updatedOverrides;
	}
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	checkSelection(select("empty_intersection", null, reset.selection_overrides), "test", null);
	checkSelection(select("no_effort"), "copilot", null, noticePart: "Agent switched to copilot");
	foreach (field; ["prompt_template", "system_prompt_template", "isolate_environment", "unsandboxed_command_execution"])
	{
		auto payload = format(`{"%s":%s}`, field,
			field == "isolate_environment" ? "false" : `"invalid"`);
		checkSelection(select(null, null, Nullable!TaskOverrides(jsonParse!TaskOverrides(payload))),
			null, null, field == "unsandboxed_command_execution" ? "Task override" : "sandbox.allow_privileged_task_overrides",
			field);
	}
	checkSelection(select("no_effort", null, effort.selection_overrides), "copilot", null,
		noticePart: "Reset overrides: Effort", publishes: false);
	task.status = TaskStatus.completed;
	checkSelection(select("no_effort"), null, null, "requires an unstarted draft");

	auto missingId = select("no_effort");
	missingId.correlation_id = null;
	fixture.socket.sent = null;
	assertThrown(app.handleWsMessage(fixture.socket.client, toJson(missingId)));
	assert(fixture.socket.sent.length == 0);

	task.status = TaskStatus.pending;
	app.commitTaskSelection(task, "no_effort", "no_effort", "", TaskOverrides.init);
	assertThrown!Exception(app.agentForTask(task.tid));
	checkSelection(select("no_effort", null, effort.selection_overrides), null, null, "Unknown configured agent");
	checkSelection(select("no_effort", "copilot"), "copilot", null);

	// The catalog can retarget the saved entry without changing its name.
	auto retargeted = UserEntryPointDef(name: "no_effort", task_type: "empty_intersection",
		description: "No effort", prompt_template: "prompts/blank.md");
	app.taskTypeCatalog.installEntryPointForTest(project, retargeted);
	app.runtimeState.testConfig.workspaces[0].allowed_agents = SetInfo!(string[])(["test", "copilot"], true);
	checkSelection(select(null, null, effort.selection_overrides), "copilot", null,
		noticePart: "Reset overrides: Effort", publishes: false);
	checkSelection(select(null, "copilot"), "copilot", null, publishes: false);
	assert(task.taskType == "no_effort" && task.entryPoint == "no_effort");
	assert(app.persistence.loadTasks()[0].taskType == "no_effort");
	checkSelection(select("no_effort"), "test", null, noticePart: "Agent switched to test");
	assert(task.taskType == "empty_intersection" && task.entryPoint == "no_effort");
	checkSelection(select(null, "copilot"), null, null, "cannot use agent", "agent");
	checkSelection(select(null), null, null, "requires a selection change");

	// Carry removes a full replacement for the source before validating the final agent.
	TaskOverrides replacement;
	replacement.prompt_template = "Replacement for the source prompt";
	checkSelection(select("different_prompt", "copilot", Nullable!TaskOverrides(replacement)),
		"copilot", null, noticePart: "Reset overrides: First message template");
	assert(task.overrides.prompt_template.isNull);
	assert(jsonParse!TaskOverrides(app.persistence.loadTasks()[0].overrides).prompt_template.isNull);

	app.commitTaskSelection(task, "empty_intersection", "empty_intersection", "unknown", replacement);
	checkSelection(select("different_prompt"), "copilot", null, noticePart: "Reset overrides: First message template");
	assert(task.overrides.prompt_template.isNull);
	assert(jsonParse!TaskOverrides(app.persistence.loadTasks()[0].overrides).prompt_template.isNull);
	checkSelection(select("empty_intersection", "test"), "test", null);

	// Distinct entry templates need carry even when the saved and destination types match.
	retargeted.task_type = "no_effort";
	app.taskTypeCatalog.installEntryPointForTest(project, retargeted);
	app.commitTaskSelection(task, "no_effort", "no_effort", "copilot", replacement);
	checkSelection(select("different_prompt"), "copilot", null, noticePart: "Reset overrides: First message template");
	assert(task.taskType == "no_effort" && task.overrides.prompt_template.isNull);
	assert(jsonParse!TaskOverrides(app.persistence.loadTasks()[0].overrides).prompt_template.isNull);
	checkSelection(select("empty_intersection", "test"), "test", null);

	// Same-driver stopped switches validate the candidate against the saved prompt.
	app.runtimeState.testConfig.agents["limited"] = app.runtimeState.testConfig.agents["test"];
	app.runtimeState.testConfig.agents["limited"].sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
	app.runtimeState.testConfig.workspaces[0].allowed_agents = SetInfo!(string[])(["test", "limited"], true);
	auto limitedType = copyTaskTypeDefinition(*app.taskTypeCatalog.getTaskTypesForProject(project).byName("empty_intersection"));
	limitedType.allowed_agents = SetInfo!(string[])(["test", "limited"], true);
	app.taskTypeCatalog.installTaskTypeForTest(project, limitedType);
	{
		TaskOverrides updatedOverrides = task.overrides;
		updatedOverrides.system_prompt_template = "Stored system prompt";
		task.overrides = updatedOverrides;
	}
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	checkSelection(select(null, "limited"), null, null, "sandbox.allow_privileged_task_overrides", "system_prompt_template");
	task.status = TaskStatus.completed;
	auto stoppedAgentChange = WsMessage(type: WsRequestType.set_agent_name, tid: task.tid,
		agent_name: "limited", correlation_id: "stopped-restricted-agent");
	app.taskList.publisher.flush();
	fixture.socket.sent = null;
	app.handleWsMessage(fixture.socket.client, toJson(stoppedAgentChange));
	assert(fixture.socket.sent.length == 1);
	auto stoppedError = jsonParse!TaskWriteResultMessage(fixture.socket.sent[0]);
	assert(stoppedError.error_field == "agent" && stoppedError.error.canFind("sandbox.allow_privileged_task_overrides")
		&& stoppedError.error.canFind("limited"), stoppedError.error);
	assert(task.agentName == "test" && app.persistence.loadTasks()[0].agentName == "test");
	drainNextTicks();
}

@("Import promotion checks workspace eligibility before stale offer metadata")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new CodexOfferFixture(scratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto socket = fixture.base.socket;
	app.importableScanGeneration_++;
	auto rows = app.persistence.loadTasks();

	app.handlePromoteTaskMsg(socket.client, WsMessage(type: WsRequestType.promote_task, tid: tid, workspace: "missing"));
	assert(socket.sent.length == 2, toJson(socket.sent));
	auto error = jsonParse!ErrorMessage(socket.sent[1]);
	auto update = jsonParse!TaskUpdatedMessage(socket.sent[0]);
	assert(update.task.tid == tid && update.details.import_workspaces.get.length == 0);
	assert(error.tid == tid && error.message == outsideWorkspaceReason);
	assert(app.tasks[tid].status == TaskStatus.importable && app.persistence.loadTasks() == rows);

	socket.sent = null;
	app.handlePromoteTaskMsg(socket.client, WsMessage(type: WsRequestType.promote_task, tid: tid, workspace: "local"));
	assert(socket.sent.length == 1, toJson(socket.sent));
	error = jsonParse!ErrorMessage(socket.sent[0]);
	assert(error.tid == tid && error.message == "This importable session offer is no longer current");
}

unittest // A native session cannot switch to a pool. A draft can, without selecting a member.
{
	import cydo.protocol : PoolStrategy;
	import std.exception : assertThrown;

	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configureTestPool(fixture, PoolStrategy.round_robin);
	auto request = fixture.changeAgent("pool");
	fixture.send(request);
	fixture.assertRejected(request, ["Pick a concrete agent", "first message"], "agent");

	// A reload can reinterpret the stored name of a task with native history.
	fixture.task.agentName = "pool";
	fixture.app.persistence.setAgentName(fixture.tid, "pool");
	fixture.app.taskList.publisher.flush();
	fixture.base.socket.sent = null;
	fixture.send(request);
	assert(fixture.base.socket.sent.length == 1);
	auto rejection = jsonParse!TaskWriteResultMessage(fixture.base.socket.sent[0]);
	assertTaskWriteResult(fixture.base.socket.sent[0], request,
		"Pick a concrete agent; a pool assigns an agent when a draft's first message is sent.");
	assert(rejection.error_field == "agent");
	fixture.task.agentName = "claude";
	fixture.app.persistence.setAgentName(fixture.tid, "claude");

	fixture.base.socket.sent = null;
	fixture.task.agentSessionId = null;
	fixture.task.status = TaskStatus.pending;
	fixture.task.firstSubmissionAccepted = false;
	TaskOverrides updatedOverrides = fixture.task.overrides;
	updatedOverrides.effort = "high";
	updatedOverrides.isolate_filesystem = true;
	fixture.task.overrides = updatedOverrides;
	fixture.app.persistence.setOverrides(fixture.tid, toJson(fixture.task.overrides));
	fixture.send(request);
	assert(fixture.base.socket.sent.length == 2);
	auto reply = jsonParse!TaskWriteResultMessage(fixture.base.socket.sent[1]);
	assertTaskWriteResult(fixture.base.socket.sent[1], request);
	enum reason = " (pool pool assigns an agent when the draft is sent)";
	assert(reply.notice.canFind("Effort" ~ reason) && reply.notice.canFind("Filesystem isolation" ~ reason),
		reply.notice);
	auto snapshot = jsonParse!TestCatalogPublication(fixture.base.socket.sent[0]).task;
	assert(snapshot.agent_name == "pool" && snapshot.driver is null);
	assert(snapshot.usage_agent is null && snapshot.usage_model is null);
	assert(snapshot.action_refusals.get.send.isNull && snapshot.action_refusals.get.draft.isNull && snapshot.action_refusals.get.configure.isNull);
	assert(fixture.task.overrides == TaskOverrides.init);
	auto row = fixture.app.persistence.loadTasks()[0];
	assert(row.agentName == "pool" && jsonParse!TaskOverrides(row.overrides) == TaskOverrides.init);
	drainNextTicks();
}

private string poolDraftDiagnostic(int tid)
{
	return format("Task %s names pool pool. CyDo assigns one of its agents when the first message is sent. Pick a concrete agent to use agent-specific settings.", tid);
}

@("Pool drafts reject override writes and settings requests")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configureTestPool(fixture, PoolStrategy.round_robin);
	auto app = fixture.app;
	auto tid = app.createTask("local", scratch.path, "pool");
	app.taskList.publisher.flush();
	auto before = app.persistence.loadTasks();
	auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: tid, correlation_id: "pool-override",
		overrides: TaskOverrides(effort: Nullable!string("high")));
	fixture.base.socket.sent = null;
	fixture.send(request);
	assert(fixture.base.socket.sent.length == 1);
	assertTaskWriteResult(fixture.base.socket.sent[0], request, poolDraftDiagnostic(tid));
	assert(app.tasks[tid].overrides == TaskOverrides.init && app.persistence.loadTasks() == before);

	fixture.base.socket.sent = null;
	fixture.send(WsMessage(type: WsRequestType.request_task_settings, tid: tid));
	assert(fixture.base.socket.sent.length == 1);
	assert(jsonParse!ErrorMessage(fixture.base.socket.sent[0]).message == poolDraftDiagnostic(tid));
}

@("Pool draft prompt requests return diagnostics for both previews")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configureTestPool(fixture, PoolStrategy.round_robin);
	auto tid = fixture.app.createTask("local", scratch.path, "pool");
	fixture.app.taskList.publisher.flush();
	fixture.base.socket.sent = null;
	fixture.send(WsMessage(type: WsRequestType.request_task_prompts, tid: tid, content: JSONFragment(toJson("hello"))));
	assert(fixture.base.socket.sent.length == 1);
	auto reply = jsonParse!TaskPromptsMessage(fixture.base.socket.sent[0]);
	assert(reply.tid == tid);
	foreach (preview; [reply.system_prompt, reply.first_message])
		assert(preview.outcome == TaskPromptOutcome.diagnostic && preview.message == poolDraftDiagnostic(tid));
}

@("Pool draft creation defers model resolution and rejects explicit overrides")
unittest
{
	import std.algorithm : find;

	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	configureTestPool(fixture, PoolStrategy.round_robin);
	auto defs = buildPath(scratch.path, "task-types.yaml");
	write(defs, q"EOS
task_types:
  worker:
    agent: pool
    model_class: "{{ missing_model() if agent == 'claude' else 'large' }}"
user_entry_points:
  start:
    task_type: worker
    description: Start a worker
    prompt_template: prompts/blank.md
EOS");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"), defs,
		name => agentLeaves(app.config, name));
	app.taskTypeCatalog.reloadGlobal();

	auto snapshot = jsonParse!TaskTypesListMessage(app.taskTypeSubscriptions.snapshot("local", null));
	auto entries = snapshot.entry_points.find!(ep => ep.name == "start");
	assert(entries.length);
	auto entry = entries[0];
	assert("pool" !in entry.settings_defaults && "pool" !in entry.model_classes);
	assert("target" in entry.settings_defaults && entry.model_classes["target"] == "large");

	auto before = app.persistence.loadTasks();
	auto request = WsMessage(type: WsRequestType.create_task, workspace: "local", project_path: scratch.path,
		entry_point: "start", agent_name: "pool", correlation_id: "pool-draft");
	app.projectRepos.admitBeforeLoop([canonicalProjectPath(scratch.path)]);
	request.overrides.effort = "high";
	fixture.base.socket.sent = null;
	fixture.send(request);
	drainNextTicks();
	assert(fixture.base.socket.sent.length == 1);
	auto rejection = jsonParse!TaskWriteResultMessage(fixture.base.socket.sent[0]);
	assert(rejection.type == "task_write_result" && rejection.tid == -1);
	assert(rejection.correlation_id == request.correlation_id);
	assert(rejection.error.canFind("names pool pool") && rejection.error.canFind("first message"), rejection.error);
	assert(app.persistence.loadTasks() == before);

	request.overrides = TaskOverrides.init;
	fixture.send(request);
	drainNextTicks();
	auto rows = app.persistence.loadTasks();
	assert(rows.length == before.length + 1 && rows[$ - 1].agentName == "pool");
	auto browserTid = rows[$ - 1].tid;
	auto toolTid = app.taskCreation.createUserTask(UserTaskSpec("local", scratch.path, "start", "Worker"));
	assert(app.persistence.loadTasks()[$ - 1].agentName == "pool" && app.tasks[toolTid].agentName == "pool");

	app.bindTaskAgent(browserTid);
	auto task = browserTid in app.tasks;
	assert(task.agentName == "claude");
	auto type = app.taskTypeCatalog.getTaskTypesForProject(scratch.path).byName("worker");
	auto failure = collectException(app.taskSessionRunner.prepareTaskSessionLaunch(browserTid,
		app.taskAgent(task).require(), type));
	assert(failure !is null && failure.msg.canFind("missing_model"));
	drainNextTicks();
}

unittest // Pool LRU uses the newest task touch per member, including directly selected agents.
{
	import std.datetime : SysTime;

	foreach (hasPriorUse; [false, true])
	{
		auto scratch = TestDir("a");
		auto fixture = new AgentChangeFixture(scratch.path);
		scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		configureTestPool(fixture, PoolStrategy.least_recently_used);
		if (hasPriorUse)
		{
			const second = SysTime.fromUnixTime(10).stdTime;
			fixture.task.lastActive = second;
			auto newest = app.createTask("local", scratch.path, "claude");
			app.tasks[newest].lastActive = second + 2;
			auto older = app.createTask("local", scratch.path, "target");
			app.tasks[older].lastActive = second + 1;
			app.persistence.setLastActive(older, second + 1);
			assert(app.persistence.loadTasks()[$ - 1].lastActive == second + 1);
		}
		else
		{
			fixture.task.agentName = "test";
			app.persistence.setAgentName(fixture.tid, "test");
		}
		auto first = app.createTask("local", scratch.path, "pool");
		auto second = app.createTask("local", scratch.path, "pool");
		app.tasks[first].lastActive = 0;
		app.bindTaskAgent(first);
		app.bindTaskAgent(second);
		auto rows = app.persistence.loadTasks();
		auto expected = hasPriorUse ? ["target", "claude"] : ["claude", "target"];
		assert(rows[$ - 2].tid == first && rows[$ - 2].agentName == expected[0]);
		assert(rows[$ - 2].lastActive == app.tasks[first].lastActive && rows[$ - 2].lastActive > 0);
		assert(rows[$ - 1].tid == second && rows[$ - 1].agentName == expected[1]);
	}
}

@("An outer round-robin persists the least recently used leaf of an inner pool")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto state = app.runtimeState;
	state.testConfig.agents.pools["inner"] = AgentPoolConfig(null,
		PoolSpec(["claude", "target"], PoolStrategy.least_recently_used));
	state.testConfig.agents.pools["pool"] = AgentPoolConfig(null, PoolSpec(["inner"], PoolStrategy.round_robin));
	auto prepared = state.preparePools(state.testConfig);
	state.poolAllocator.commit(prepared);

	// The older member is second in the inner list so a tie would pick the wrong agent.
	auto newer = app.createTask("local", scratch.path, "claude");
	auto older = app.createTask("local", scratch.path, "target");
	app.tasks[newer].lastActive = 20;
	app.tasks[older].lastActive = 10;
	auto draft = app.createTask("local", scratch.path, "pool");

	app.bindTaskAgent(draft);

	assert(app.tasks[draft].agentName == "target");
	auto row = app.persistence.loadTasks()[$ - 1];
	assert(row.tid == draft && row.agentName == "target");
}

private class DeveloperPromptTestAgent : CodexAgent
{
	override @property bool supportsDeveloperPrompt() { return true; }
	override string executableName(const string[string] env) { return "/bin/sh"; }
}

private void configurePoolSubmission(GatedSubmissionFixture fixture, string root, PoolSpec pool)
{
	configureUnavailableAgentTaskType(fixture, root);
	auto app = fixture.app;
	app.runtimeState.testConfig.agents["developer-prompt"] = app.runtimeState.testConfig.agents["test"];
	app.runtimeState.testAgentsByName["developer-prompt"] = new DeveloperPromptTestAgent;
	app.runtimeState.testConfig.agents.pools["pool"] = AgentPoolConfig(null, pool);
	auto prepared = app.runtimeState.preparePools(app.runtimeState.testConfig);
	app.runtimeState.poolAllocator.commit(prepared);
	auto task = fixture.tid in app.tasks;
	task.agentName = "pool";
	task.status = TaskStatus.pending;
	task.firstSubmissionAccepted = false;
	task.description = null;
	app.persistence.setAgentName(task.tid, task.agentName);
	app.persistence.setStatus(task.tid, cast(string) task.status);
	auto runner = new GatedSubmissionRunner(app, fixture.session, true, TaskSessionRunnerHost(
		agentForTask: &app.agentForTask,
		persistResultText: &app.persistence.setResultText,
		appendTaskDiagnostic: &app.historyPipeline.appendTaskDiagnostic,
		recordChildTerminal: &app.workflowTools.recordChildTerminal,
	));
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(task.tid), ProcessState.Dead));
	app.taskSessionRunner = runner;
}

@("Sealing a pool draft persists its leaf before preflight and publishes it before a refusal")
unittest
{
	import std.algorithm : countUntil;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configurePoolSubmission(fixture, scratch.path, PoolSpec(["developer-prompt", "test"], PoolStrategy.round_robin));
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	size_t preflights;
	runner.onPreflight = (int tid) {
		assert(tid == task.tid && task.agentName == "developer-prompt");
		assert(app.persistence.loadTasks()[0].agentName == "developer-prompt");
		if (preflights == 0)
			assert(app.taskList.publisher.hasPending);
		++preflights;
		throw new Exception("Controlled preflight refusal");
	};

	foreach (nonce; ["00000000-0000-4000-8000-000000000086", "00000000-0000-4000-8000-000000000087"])
	{
		fixture.socket.sent = null;
		auto request = testSealDraft(app, task.tid, "hello", nonce);
		app.handleWsMessage(fixture.socket.client, toJson(request));
		drainNextTicks();
		assert(task.status == TaskStatus.pending && task.outbox.length == 0);
		if (preflights == 1)
		{
			auto leaf = fixture.socket.sent.countUntil!((payload) {
				if (!jsonParse!TestPublicationProbe(payload).isCatalogUpdate)
					return false;
				auto row = jsonParse!TestCatalogPublication(payload).task;
				return row.tid == task.tid && row.agent_name == "developer-prompt" && !row.alive;
			});
			auto refusal = fixture.socket.sent.countUntil!(payload =>
				!jsonParse!TestPublicationProbe(payload).isCatalogUpdate
					&& payload.canFind("Controlled preflight refusal"));
			assert(leaf >= 0 && refusal > leaf, toJson(fixture.socket.sent));
		}
	}
	assert(preflights == 2 && fixture.session.sendCalls == 0);
	assert(app.runtimeState.poolAllocator.allocate("pool", null, 0) == "test");
}

@("Singleton creation reaches submission before resolving the selected member's model")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configurePoolSubmission(fixture, scratch.path, PoolSpec(["developer-prompt", "test"], PoolStrategy.round_robin));
	auto app = fixture.app;
	app.tasks[fixture.tid].projectPath = scratch.path;
	auto definitions = buildPath(scratch.path, "singleton-types.yaml");
	write(definitions, q"EOS
task_types:
  test:
    agent: pool
    model_class: "{{ missing_model() }}"
singletons:
  service:
    task_type: test
    prompt_template: prompts/blank.md
    title: Service
    description: Test service
    offered_to: interactive
EOS");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"), definitions,
		name => agentLeaves(app.config, name));
	app.taskTypeCatalog.reloadGlobal();
	auto runner = new GatedSubmissionRunner(app, fixture.session, true);
	app.taskSessionRunner = runner;

	int started;
	Exception failure;
	app.taskCreation.singletonForTask(fixture.tid, "service")
		.then((int tid) { started = tid; }, (Exception e) { failure = e; }).ignoreResult();
	drainNextTicks();
	assert(failure is null, failure is null ? "" : failure.msg);
	assert(fixture.session.sendCalls == 1);
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();

	assert(started > fixture.tid);
	auto row = app.persistence.loadTasks()[$ - 1];
	assert(row.tid == started && row.entryPoint == "service" && row.agentName == "developer-prompt");
}

@("A first-send pool draft keeps an image refusal after its session stops")
unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.agent.session : ImageInputCapability, ImageInputRefused, unsupportedImageInput;

	foreach (atWrite; [false, true])
	{
		auto scratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		configurePoolSubmission(fixture, scratch.path, PoolSpec(["developer-prompt", "test"], PoolStrategy.round_robin));
		auto app = fixture.app;
		auto task = fixture.tid in app.tasks;
		auto agent = new CopilotAgent;
		app.runtimeState.testAgentsByName["developer-prompt"] = agent;
		auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
		runner.binding.sessionConfig.agentName = "developer-prompt";
		runner.binding.sessionConfig.model = agent.resolveModelSpec("large").model;
		runner.onLaunch = (int tid) {
			runner.mapTestSession(tid, fixture.session, agent, sessionConfig: runner.binding.sessionConfig);
		};
		fixture.session.acceptsImages = atWrite;
		assert(runner.imageInputRefusal(*task, null) is null);

		enum prompt = "Look at this image";
		enum writeRefusal = "The selected model stopped accepting images";
		auto image = fixture.uploadTestDraftPng(task.tid, "00000000-0000-4000-8000-000000000201");
		auto seal = testSealDraft(app, task.tid, prompt,
			"00000000-0000-4000-8000-000000000089", [image.id]);
		app.handleWsMessage(fixture.socket.client, toJson(seal));
		drainNextTicks();

		assert(task.agentName == "developer-prompt");
		assert(fixture.session.sendCalls == (atWrite ? 1 : 0));
		if (atWrite)
		{
			assert(testOutboxReturns(fixture.socket.sent).length == 0);
			fixture.session.gates[0].reject(new ImageInputRefused(ImageInputCapability.refusedForModel(writeRefusal,
				runner.binding.sessionConfig.model)));
			drainNextTicks();
		}

		auto returns = testOutboxReturns(fixture.socket.sent);
		assert(returns.length == 1 && returns[0].reason is null);
		assert(task.draft == prompt && task.draftImages == [image] && task.outbox.length == 0);
		assert(app.persistence.loadTasks()[0].draft == prompt);
		assert(!app.persistence.loadDraftImage(task.tid, image.id).isNull);

		auto reason = atWrite ? writeRefusal : unsupportedImageInput;
		auto envelope = jsonParse!TaskEventEnvelope(task.history.lastEventContents());
		auto diagnostic = jsonParse!TaskDiagnosticEvent(envelope.event.json);
		assert(diagnostic.subject == "Message returned to the composer" && !diagnostic.body.length);
		// A dispatched write has already marked the session as used. Stop it explicitly.
		if (atWrite)
		{
			runner.requestDead(task.tid).ignoreResult();
			drainNextTicks();
		}
		assert(runner.sessionForTask(task.tid) is null);
		runner.unmapTestSession(task.tid);
		auto row = app.taskList.buildCurrentTaskListRows([task.tid], fixture.socket.client)[0];
		assert(!row.alive && row.image_input_unavailable == reason);
	}
}

@("A score formula failure returns the sealed message and keeps the pool draft")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto spec = PoolSpec(["developer-prompt", "test"], PoolStrategy.score);
	spec.score_formula.value = "{{ rows[0].utilization if model != '' else 0 }}";
	configurePoolSubmission(fixture, scratch.path, spec);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	enum prompt = "Return this message to the composer";
	foreach (nonce; ["00000000-0000-4000-8000-000000000088", "00000000-0000-4000-8000-000000000089"])
	{
		fixture.socket.sent = null;
		auto request = testSealDraft(app, task.tid, prompt, nonce);
		app.handleWsMessage(fixture.socket.client, toJson(request));
		drainNextTicks();
		auto row = app.persistence.loadTasks()[0];
		assert(task.status == TaskStatus.pending && !task.firstSubmissionAccepted && !task.agentBound);
		assert(task.agentName == "pool" && row.agentName == "pool");
		assert(task.draft == prompt && row.draft == prompt && task.outbox.length == 0);
		assert(app.persistence.loadOutbox().length == 0 && fixture.session.sendCalls == 0);
		auto returned = testOutboxReturns(fixture.socket.sent);
		assert(returned.length == 1 && returned[0].text == prompt);
		assert(returned[0].reason is null);
		assert(task.failureText.canFind("Pool pool: score_formula failed for member developer-prompt"));
	}
}

@("An initial harness message uses the bound leaf's role framing")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	configurePoolSubmission(fixture, scratch.path,
		PoolSpec(["developer-prompt", "test"], PoolStrategy.round_robin));
	assert(app.runtimeState.poolAllocator.allocate("pool", null, 0) == "developer-prompt");
	auto task = fixture.tid in app.tasks;
	enum role = "Role embedded for the Codex pool member";
	TaskOverrides updatedOverrides = task.overrides;
	updatedOverrides.system_prompt_template = Nullable!string(role);
	task.overrides = updatedOverrides;
	app.runtimeState.testConfig.agents["developer-prompt"].sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	app.runtimeState.testConfig.agents["test"].sandbox.allow_privileged_task_overrides = SetInfo!bool(true);

	app.submitInitialMessage(task.tid, [ContentBlock("text", "hello")]).ignoreResult();
	drainNextTicks();
	assert(task.agentName == "test" && app.persistence.loadTasks()[0].agentName == "test");
	assert(fixture.session.sendCalls == 1 && fixture.session.contents[0][0].text.canFind(role));
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
}

@("Usage attribution requires a concrete agent that supports usage")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configureTestPool(fixture, PoolStrategy.round_robin);
	fixture.task.agentName = "pool";
	fixture.task.agentSessionId = null;
	auto app = fixture.app;
	auto usageRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		taskTypeCatalog: app.taskTypeCatalog,
		getTask: (int tid) => tid in app.tasks,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentAgentScopeHost: () => app.runtimeState.agentScopeHost,
	));
	assert(usageRunner.usageAgentForTask(fixture.tid) is null);
	fixture.task.agentName = "claude";
	assert(usageRunner.usageAgentForTask(fixture.tid) == "claude");
	fixture.task.agentName = "missing";
	assert(usageRunner.usageAgentForTask(fixture.tid) is null);

	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.agent.drivers.pi : PiAgent;
	app.runtimeState.testConfig.agents["copilot"] = app.runtimeState.testConfig.agents["claude"];
	app.runtimeState.testConfig.agents["pi"] = app.runtimeState.testConfig.agents["claude"];
	app.runtimeState.testAgentsByName["copilot"] = new CopilotAgent;
	app.runtimeState.testAgentsByName["pi"] = new PiAgent;
	foreach (name; ["copilot", "pi"])
	{
		fixture.task.agentName = name;
		assert(usageRunner.usageAgentForTask(fixture.tid) is null);
	}
}

@("Live-file lookup reports an unallocated pool as unavailable")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configureTestPool(fixture, PoolStrategy.round_robin);
	auto app = fixture.app;
	auto tid = app.createTask("local", scratch.path, "pool");
	auto path = buildPath(scratch.path, "file.md");
	write(path, "File contents");
	Nullable!SandboxReadResult result;
	app.makeSandboxFiles().lookupLiveFile(tid, path, (SandboxReadResult value) { result = value; });
	drainNextTicks();
	assert(!result.isNull && result.get.status == SandboxReadStatus.unavailable);
	assert(app.tasks[tid].agentName == "pool" && app.persistence.loadTasks()[$ - 1].agentName == "pool");
}

@("A task with native history or a running launch cannot use a pool under its stored name")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configureTestPool(fixture, PoolStrategy.round_robin);
	fixture.task.agentName = "pool";
	assertUnavailableTaskAgent(fixture, TaskAgentState.boundPool, boundTestPoolReason);
	fixture.task.agentSessionId = null;
	{
		fixture.task.installLaunch(testLaunch(profile: NativeHistoryProfile(AgentDriver.claude, fixture.profileRoot)).launch);
	}
	assertUnavailableTaskAgent(fixture, TaskAgentState.boundPool, boundTestPoolReason);
}

@("A failed workflow child can replace an unallocated pool only with a concrete agent")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configureTestPool(fixture, PoolStrategy.round_robin);
	fixture.task.agentName = "pool";
	fixture.app.persistence.setAgentName(fixture.tid, "pool");
	fixture.task.agentSessionId = null;
	fixture.task.firstSubmissionAccepted = true;
	fixture.task.status = TaskStatus.failed;
	fixture.app.runtimeState.testConfig.agents.pools["other-pool"] =
		fixture.app.runtimeState.testConfig.agents.pools["pool"];
	assert(fixture.app.taskAgent(fixture.task).name.state == TaskAgentState.unallocatedPool);

	auto poolRequest = fixture.changeAgent("other-pool");
	fixture.app.taskList.publisher.flush();
	fixture.base.socket.sent = null;
	fixture.send(poolRequest);
	assert(fixture.base.socket.sent.length == 1);
	assertTaskWriteResult(fixture.base.socket.sent[0], poolRequest,
		"Pick a concrete agent; a pool assigns an agent when a draft's first message is sent.");
	assert(fixture.task.agentName == "pool" && fixture.app.persistence.loadTasks()[0].agentName == "pool");

	auto app = fixture.app;
	app.runtimeState.testConfig.agents["codex"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.codex, true));
	app.runtimeState.testAgentsByName["codex"] = new CodexAgent;
	assert(app.runtimeState.tryAgentByName("claude").driver == AgentDriver.claude);
	auto request = fixture.changeAgent("codex");
	fixture.base.socket.sent = null;
	fixture.send(request);
	assertTaskWriteResult(fixture.base.socket.sent[$ - 1], request);
	assert(fixture.task.agentName == "codex" && !fixture.task.agentBound);
	assert(fixture.app.persistence.loadTasks()[0].agentName == "codex");
	assert(app.taskAgent(fixture.task).require().driver == AgentDriver.codex);
}

@("A removed concrete agent is unavailable to both settings and execution")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.task.agentName = "removed";
	assertUnavailableTaskAgent(fixture, TaskAgentState.unconfigured, removedTestAgentReason);
}

@("A first harness message records a failed launch when the concrete agent was removed")
unittest { testRemovedAgentFirstMessage(false); }

@("Sealing a first message refuses a removed agent before launch")
unittest { testRemovedAgentFirstMessage(true); }

@("Sealing to a stopped bound task refuses a removed agent before launch")
unittest { testRemovedAgentFirstMessage(true, true); }

@("Compaction reports a skipped reminder when native history names a pool")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configureUnavailableAgentTaskType(fixture.base, scratch.path);
	fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, fixture.base.session);
	configureTestPool(fixture, PoolStrategy.round_robin);
	fixture.task.agentName = "pool";
	assertUnavailableAgentReminder(fixture.base, boundTestPoolReason);
}

@("Compaction reports a skipped reminder when the live concrete agent was removed")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configureUnavailableAgentTaskType(fixture, scratch.path);
	fixture.app.tasks[fixture.tid].agentName = "removed";
	fixture.app.tasks[fixture.tid].agentSessionId = "native-session";
	assertUnavailableAgentReminder(fixture, removedTestAgentReason);
}

@("Title generation reports a removed agent as a warning")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	task.agentName = "removed";
	app.initializeDerivedTextJobs();

	app.derivedTextJobs.generateTitle(fixture.tid, "hello");

	assert(task.history.length == 1);
	auto diagnostic = jsonParse!TaskDiagnosticEvent(
		parseRawTaskEnvelope(task.history.lastEventContents()).event);
	assert(diagnostic.subject == "Title generation skipped" && diagnostic.body == removedTestAgentReason);
	assert(diagnostic.severity == TaskDiagnosticSeverity.warning);
}

@("A live browser send rejects a name reconfigured as a pool before a native session ID arrives")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new AgentChangeFixture(scratch.path);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, fixture.base.session);
	configureTestPool(fixture, PoolStrategy.round_robin);
	fixture.task.agentName = "pool";
	fixture.task.agentSessionId = null;
	assertUnavailableLiveBrowserSend(fixture.base, boundTestPoolReason);
}

@("A live browser send rejects a removed concrete agent and subsequent submissions still work")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "removed";
	assertUnavailableLiveBrowserSend(fixture, removedTestAgentReason);
}

@("A live task with an unaccepted first submission rejects a removed agent without failing the task")
unittest
{
	import std.algorithm : find, map;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	configureUnavailableAgentTaskType(fixture, scratch.path);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	task.agentName = "test";
	task.status = TaskStatus.active;
	task.firstSubmissionAccepted = false;
	{
		task.installLaunch(testLaunch(profile: NativeHistoryProfile(AgentDriver.claude, scratch.path)).launch);
	}

	auto first = testSealDraft(app, fixture.tid, "hold the first receipt",
		"00000000-0000-4000-8000-000000000079");
	app.handleWsMessage(fixture.socket.client, toJson(first));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && !task.firstSubmissionAccepted);
	assert(app.taskAlive(fixture.tid));

	app.runtimeState.testConfig.agents.remove("test");
	auto second = testSealDraft(app, fixture.tid, "send before the first receipt",
		"00000000-0000-4000-8000-00000000007a");
	app.handleWsMessage(fixture.socket.client, toJson(second));
	drainNextTicks();
	assertTaskWriteResult(fixture.socket.sent[$ - 1], second, "Unknown configured agent: test");
	assert(task.outbox.length == 0 && fixture.session.sendCalls == 1);
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();

	assert(task.status == TaskStatus.active && app.taskAlive(fixture.tid));
	assert(fixture.session.sendCalls == 1 && task.firstSubmissionAccepted);
	assert(task.sending.isNull && task.draft.length == 0);
}

@("A stopped task keeps its allocated pool member when changing type")
unittest { testPoolTypeChange(); }

@("Claude fresh browser admission does constant work with a detached or attached mirror")
unittest
{
	import std.array : appender;
	import std.file : append;
	import cydo.domain.tasks.model : historyStoreFullTraversals;
	import cydo.workflow.history.jsonl_tracker : claudePromptVerdictReads;

	enum rows = 3000;
	string uuid(size_t index)
	{
		return format("00000000-0000-4000-8000-%012x", index);
	}
	auto transcript = appender!string();
	string parent = "null";
	foreach (i; 1 .. rows + 1)
	{
		auto id = `"` ~ uuid(i) ~ `"`;
		transcript.put(`{"type":"user","uuid":` ~ id ~ `,"parentUuid":` ~ parent
			~ `,"isSidechain":false,"message":{"role":"user","content":"Previous prompt"}}` ~ "\n");
		parent = id;
	}

	foreach (attached; [false, true])
		withDeferredBrowserTranscript(transcript.data, "claude", (fixture) {
			auto app = fixture.app;
			auto tid = fixture.tid;
			app.historyPipeline.ensureHistoryLoaded(tid);
			assert(app.tasks[tid].history.length >= rows);
			TestDir mirrorScratch;
			scope(exit) app.jsonlTracker.stopJsonlWatch(tid);
			auto path = app.resolveTaskHistory(tid).requireAccess().path;
			if (attached)
				mirrorScratch = fixture.attachClaudeMirror(tid, path, true);

			append(path, `{"type":"user","message":{"role":"user","content":"unfinished`);
			assert(!app.jsonlTracker.persistedClaudeUserUuids(tid).containsUser(uuid(rows + 1)));
			auto reads = claudePromptVerdictReads;
			auto classifications = ClaudeCodeAgent.historyRowClassifications;
			auto traversals = historyStoreFullTraversals;
			foreach (i; 0 .. 3)
			{
				auto nonce = uuid(rows + i + 1);
				submitBrowserTestMessage(fixture, nonce);
				assert(fixture.session.sendCalls == i + 1);
				assert(fixture.session.nativeSubmissionUuids[i] == nonce);
				assert(ClaudeCodeAgent.historyRowClassifications == classifications);
				assert(historyStoreFullTraversals == traversals);
				assert(claudePromptVerdictReads == reads,
					"An attached mirror answers from memory");
				fixture.session.accept(i, AgentSubmissionReceipt.localEnqueued);
				drainNextTicks();
			}
		});
}

@("The first Claude browser send classifies only the rows needed by cold replay")
unittest
{
	import cydo.workflow.history.jsonl_tracker : claudePromptVerdictReads;

	enum transcript = canonicalBrowserTranscript
		~ `{"type":"user","message":{"role":"user","content":"unfinished`;
	size_t replayClassifications;
	withDeferredBrowserTranscript(transcript, "claude", (fixture) {
		auto before = ClaudeCodeAgent.historyRowClassifications;
		fixture.app.historyPipeline.ensureHistoryLoaded(fixture.tid);
		replayClassifications = ClaudeCodeAgent.historyRowClassifications - before;
		assert(replayClassifications > 0);
	});

	withDeferredBrowserTranscript(transcript, "claude", (fixture) {
		auto before = ClaudeCodeAgent.historyRowClassifications;
		auto reads = claudePromptVerdictReads;
		submitBrowserTestMessage(fixture, freshBrowserNonce);
		assert(fixture.session.sendCalls == 1);
		assert(fixture.session.nativeSubmissionUuids[0] == freshBrowserNonce);
		assert(ClaudeCodeAgent.historyRowClassifications - before == replayClassifications);
		assert(claudePromptVerdictReads == reads, "Cold replay already observed the unfinished tail");
	});
}

@("A detached Claude prompt verdict classifies only complete appended rows until lineage changes")
unittest
{
	import std.file : append;
	import cydo.workflow.history.jsonl_tracker : claudePromptVerdictReads;

	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto path = app.resolveTaskHistory(tid).requireAccess().path;
		auto history = &app.tasks[tid].history();
		auto tracker = &app.jsonlTracker;
		app.historyPipeline.ensureHistoryLoaded(tid);
		string[] notifications;
		tracker.onClaudePromptUuidsBecameAmbiguous = (int reportedTid, const(string)[] uuids) {
			assert(reportedTid == tid);
			notifications ~= uuids;
		};

		enum second = `{"type":"user","uuid":"` ~ persistedBrowserNonce
			~ `","message":{"role":"user","content":"different prompt"}}`;
		auto classified = ClaudeCodeAgent.historyRowClassifications;
		auto reads = claudePromptVerdictReads;
		append(path, second);
		auto beforeCompletion = tracker.persistedClaudeUserUuids(tid);
		assert(beforeCompletion.containsUser(persistedBrowserNonce));
		assert(!beforeCompletion.ambiguous(persistedBrowserNonce));
		assert(ClaudeCodeAgent.historyRowClassifications == classified && !notifications.length);
		assert(claudePromptVerdictReads == reads + 1);
		assert(!tracker.persistedClaudeUserUuids(tid).ambiguous(persistedBrowserNonce));
		assert(claudePromptVerdictReads == reads + 1);

		append(path, "\n");
		assert(tracker.persistedClaudeUserUuids(tid).ambiguous(persistedBrowserNonce));
		assert(ClaudeCodeAgent.historyRowClassifications == classified + 1);
		assert(notifications == [persistedBrowserNonce]);
		assert(claudePromptVerdictReads == reads + 2);
		assert(tracker.persistedClaudeUserUuids(tid).ambiguous(persistedBrowserNonce));
		assert(claudePromptVerdictReads == reads + 2);
		assert(ClaudeCodeAgent.historyRowClassifications == classified + 1);
		assert(notifications == [persistedBrowserNonce]);

		history.reload(watermarkFromPath(path));
		assert(tracker.persistedClaudeUserUuids(tid).ambiguous(persistedBrowserNonce));
		assert(ClaudeCodeAgent.historyRowClassifications == classified + 1);
		assert(notifications == [persistedBrowserNonce]);

		write(path, canonicalBrowserTranscript);
		history.reset(watermarkFromPath(path));
		auto afterReset = tracker.persistedClaudeUserUuids(tid);
		assert(afterReset.containsUser(persistedBrowserNonce) && !afterReset.ambiguous(persistedBrowserNonce));
		assert(ClaudeCodeAgent.historyRowClassifications == classified + 2);
	});
}

@("A Claude prompt verdict rejects transcript shrinkage within its lineage")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto path = app.resolveTaskHistory(tid).requireAccess().path;
		assert(app.jsonlTracker.persistedClaudeUserUuids(tid).containsUser(persistedBrowserNonce));
		write(path, "");
		assertThrown!AssertError(app.jsonlTracker.persistedClaudeUserUuids(tid));
	});
}

@("A continuation repair without a removed UUID refreshes the same-lineage Claude prompt verdict")
unittest
{
	import cydo.agent.contract : InterruptedToolCallRepair;
	import cydo.workflow.history.jsonl_store : repairInterruptedToolCallFile;

	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto path = app.resolveTaskHistory(tid).requireAccess().path;
		auto lineage = app.tasks[tid].history.lineage;
		assert(app.jsonlTracker.persistedClaudeUserUuids(tid).containsUser(persistedBrowserNonce));

		enum rewritten = `{"type":"user","uuid":"replacement","message":{"role":"user","content":"replacement"}}`;
		assert(repairInterruptedToolCallFile(path,
			lines => new InterruptedToolCallRepair([rewritten]),
			() => app.jsonlTracker.forgetClaudePromptVerdict(tid)) is null);
		assert(app.tasks[tid].history.lineage == lineage);
		auto verdict = app.jsonlTracker.persistedClaudeUserUuids(tid);
		assert(!verdict.containsUser(persistedBrowserNonce) && verdict.containsUser("replacement"));
	});
}

@("A non-browser Claude send generates a native UUID without classifying the transcript")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.history.reset(Watermark.none());
		auto before = ClaudeCodeAgent.historyRowClassifications;
		app.sendPreparedTaskMessage(tid, fixture.session, task.claimTurn(TurnPurpose.mainWork),
			[ContentBlock("text", "Internal follow-up")]).ignoreResult();
		drainNextTicks();

		assert(fixture.session.sendCalls == 1);
		assert(fixture.session.nativeSubmissionUuids[0].length > 0);
		assert(ClaudeCodeAgent.historyRowClassifications == before);
	});
}

@("R8-1: an unsubscribed Codex child still follows its hosting server")
unittest
{
	import cydo.agent.drivers.codex : AppServerProcess, CodexChildRouteFixture, completeCodexResourceTurnForTest;
	import cydo.workflow.workspace.archive_manager : ArchiveExecutionPlan;
	import std.typecons : tuple;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto owner = createResourceTestOwner(app);
	auto ownerThread = app.tasks[owner].agentSessionId;
	auto f = new CodexChildRouteFixture(ownerThread);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, f.agent),
		closeToolCalls: (int tid) {},
		discoverResource: &app.taskResources.discoverLive,
		releaseResourceRuns: &app.taskResources.releaseRuns,
		resourceHistoryStale: &app.historyPipeline.resourceHistoryStale,
		appendResourceEvent: &app.historyPipeline.appendLive,
		catalogChanged: &app.taskList.catalogChanged,
		broadcastHistoryOperations: (int tid) {},
		shuttingDown: () => false,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, f.owner, f.agent,
		NativeHistoryProfile(AgentDriver.codex));

	typeof(tuple(0, ""))[] errors;
	typeof(tuple(0, false))[] writes;
	int[] plans;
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
		plans ~= plan.transitionTid;
		return resolve(plan.goal);
	});

	auto child = TaskResource(TaskResourceKind.codex_thread, "child");
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"` ~ ownerThread
		~ `","turn":{"id":"root-turn","rootTurnId":"root-turn"}}}`);
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"prior","rootTurnId":"root-turn"}}}`);
	completeCodexResourceTurnForTest(f.owner, "root-turn");
	auto tid = app.taskResources.allocate(owner, [ResourceDiscovery(child, null, "Child")])[0];
	assert(f.hasThreadRoute(child.id));
	auto finishOneShot = f.reserveOperation();
	f.owner.end(EndMode.finishTurn);
	f.connection.receiveThreadClosed(ownerThread);
	drainNextTicksAndDueTimers();
	assert(!f.hasThreadRoute(child.id) && f.server.state == AppServerProcess.State.ready);

	f.status(child.id, "active");
	f.connection.takeRequest("thread/unsubscribe");
	f.connection.takeRequest("thread/unsubscribe");
	auto interrupt = f.connection.takeRequest("turn/interrupt");
	assert(toJson(interrupt.params) == `{"threadId":"child","turnId":""}`);
	assert(app.tasks[tid].isRunning(false));
	app.archiveManager.handleSetArchived(null, owner, true);
	drainNextTicks();
	assert(errors == [tuple(owner, format!"Cannot archive: task %d is still running"(tid))]);
	assert(writes.length == 0 && plans.length == 0);
	f.status(child.id, "idle");
	assert(!app.tasks[tid].isRunning(false));
	app.archiveManager.handleSetArchived(null, owner, true);
	drainNextTicks();
	assert(writes == [tuple(owner, true)] && plans == [owner]);
	finishOneShot();
	f.exitAppServer();
	drainNextTicksAndDueTimers();
	assert(app.tasks[tid].resourceNativeRun.hostGone);
}

@("A nested V1 Codex turn started before route attachment blocks archive until native completion")
unittest
{
	import cydo.agent.drivers.codex : CodexChildRouteFixture;
	import cydo.workflow.workspace.archive_manager : ArchiveExecutionPlan;
	import std.string : splitLines;

	enum childId = "01a226c8-db15-79d1-8435-e3edb1a1e409";
	enum grandchildId = "01a226c8-dc18-7e10-bfa0-9f2ea269b01a";
	auto capture = import("codex-child/v1-depth-2.jsonl").splitLines();

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto owner = createResourceTestOwner(app);
	auto f = new CodexChildRouteFixture(app.tasks[owner].agentSessionId);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, f.agent),
		discoverResource: &app.taskResources.discoverLive,
		resourceHistoryStale: &app.historyPipeline.resourceHistoryStale,
		appendResourceEvent: &app.historyPipeline.appendLive,
		catalogChanged: &app.taskList.catalogChanged,
		shuttingDown: () => false,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, f.owner, f.agent,
		NativeHistoryProfile(AgentDriver.codex));

	string[] refusals;
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: &app.tryGetArchiveTask,
		snapshotTasks: &app.snapshotArchiveTasks,
		tryTaskDir: (int tid, string workspace, string projectPath) => "",
		updateTaskState: &app.updateArchiveTaskState,
		persistArchived: &app.persistence.setArchived,
		sendAsyncError: (Client, int tid, string message) { refusals ~= message; },
		markArchiveQueued: &app.markArchiveQueued,
		pendingBatchParent: (int) => 0,
	), new TreeTurns, (ArchiveExecutionPlan plan) => resolve(plan.goal));

	void receive(int line)
	{
		f.connection.receiveNotification(capture[line - 1][4 .. $]);
		drainNextTicks();
	}

	auto child = TaskResource(TaskResourceKind.codex_thread, childId);
	auto childTid = app.taskResources.allocate(owner, [ResourceDiscovery(child, null, "Child")])[0];
	assert(f.hasThreadRoute(childId));

	// The root turn is known before the nested child starts.
	receive(12);
	// Native active status and turn start arrive before spawn completion names the grandchild.
	receive(40);
	receive(42);
	receive(43);
	auto grandchild = TaskResource(TaskResourceKind.codex_thread, grandchildId);
	assert(!f.hasThreadRoute(grandchildId) && grandchild !in app.taskResources.testIndex[owner]);
	receive(44);

	auto tid = app.taskResources.testIndex[owner][grandchild];
	auto task = &app.tasks[tid];
	assert(task.parentTid == childTid && f.hasThreadRoute(grandchildId));
	assert(!task.history.liveNativeTurnIds.length && !task.history.resourceTail.holds);
	assert(task.isRunning(false));
	app.archiveManager.handleSetArchived(null, tid, true);
	drainNextTicks();
	assert(refusals == [format!"Cannot archive: task %d is still running"(tid)]);
	assert(!task.archived && !task.archiving);

	// The capture reports idle immediately before the terminal turn notification.
	receive(66);
	receive(67);
	assert(!task.isRunning(false));
	assert(!task.history.liveNativeTurnIds.length);
	app.archiveManager.handleSetArchived(null, tid, true);
	drainNextTicks();
	assert(task.archived && !task.archiving && refusals.length == 1);
}

@("The server rejects unsupported seal, undo, and resume commands for Codex children")
unittest
{
	import cydo.agent.drivers.codex : CodexChildRouteFixture;

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto owner = createResourceTestOwner(app);
	auto f = new CodexChildRouteFixture(app.tasks[owner].agentSessionId);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, null),
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		catalogChanged: &app.taskList.catalogChanged,
		shuttingDown: () => false,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, f.owner, f.agent,
		NativeHistoryProfile(AgentDriver.codex, "/profile"));
	auto child = TaskResource(TaskResourceKind.codex_thread, "child");
	auto tid = app.taskResources.allocate(owner, [ResourceDiscovery(child, null, "Child")])[0];
	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);

	enum nonce = "00000000-0000-4000-8000-000000000093";
	auto request = testSealDraft(app, tid, "hello", nonce);
	app.handleWsMessage(socket.client, toJson(request));
	assert(socket.sent.length == 1);
	assertTaskWriteResult(socket.sent[0], request, "This kind of task does not support sending messages");

	foreach (command, noun; ["undo_task": "undo", "resume": "resuming sessions"])
	{
		auto before = socket.sent.length;
		app.handleWsMessage(socket.client, toJson(WsMessage(type: to!WsRequestType(command), tid: tid)));
		assert(socket.sent.length == before + 1, command);
		auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
		assert(error.type == "error" && error.tid == tid);
		assert(error.message == "This kind of task does not support " ~ noun, command);
	}
}

@("The server interrupts unobserved Codex child turns and returns plain RPC errors")
unittest
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode, JsonRpcResponse;
	import cydo.agent.drivers.codex : CodexChildRouteFixture;

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto owner = createResourceTestOwner(app);
	auto f = new CodexChildRouteFixture(app.tasks[owner].agentSessionId);
	assert(owner == f.ownerTid);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, null),
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		discoverResource: &app.taskResources.discoverLive,
		resourceHistoryStale: &app.historyPipeline.resourceHistoryStale,
		appendResourceEvent: &app.historyPipeline.appendLive,
		catalogChanged: &app.taskList.catalogChanged,
		shuttingDown: () => false,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, f.owner, f.agent,
		NativeHistoryProfile(AgentDriver.codex, "/profile"));

	auto child = TaskResource(TaskResourceKind.codex_thread, "child");
	f.status(child.id, "active");
	auto tid = app.taskResources.allocate(owner, [ResourceDiscovery(child, null, "Child")])[0];
	auto route = cast(CodexSession) app.taskSessionRunner.resourceSessionForTask(app.tasks[tid]);
	assert(route !is null && app.tasks[tid].isRunning(false));

	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	auto interrupt = toJson(WsMessage(type: WsRequestType.interrupt, tid: tid));

	auto before = socket.sent.length;
	app.handleWsMessage(socket.client, interrupt);
	auto request = f.connection.takeRequest("turn/interrupt");
	assert(toJson(request.params) == `{"threadId":"child","turnId":""}`);
	drainNextTicks();
	assert(socket.sent.length == before, "The server must wait for the app-server response");

	enum reason = "The child turn cannot be interrupted";
	JsonRpcResponse response;
	response.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, reason);
	f.connection.respond(request, response);
	drainNextTicks();
	assert(socket.sent.length == before + 1);
	auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
	assert(error.type == "error" && error.tid == tid && error.message == reason);
	assert(error.operation == ErrorOperation.none && error.correlation_id.length == 0);
	assert(f.connection.sentMessages.length == 0);
}

@("Codex child forks validate the bound owner profile and inherit owner overrides")
unittest
{
	import ae.utils.promise : Promise;
	import cydo.workflow.sessions.task_runner : LaunchGitProbes;
	import ae.utils.jsonrpc : JsonRpcResponse;
	import cydo.foundation.json : SerializedObject;
	import cydo.agent.drivers.codex : CodexChildRouteFixture;
	import cydo.agent.drivers.codex.rpc : ThreadStartResult;
	import std.conv : to;
	import std.json : parseJSON;

	alias SO = SerializedObject!(immutable char);
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto f = new CodexChildRouteFixture("owner");
	auto ownerTask = &app.tasks[owner];
	ownerTask.agentName = "test";
	ownerTask.workspace = "";
	ownerTask.agentSessionId = "owner";
	{
		TaskOverrides updatedOverrides = ownerTask.overrides;
		updatedOverrides.model_class = "large";
		ownerTask.overrides = updatedOverrides;
	}
	{
		TaskOverrides updatedOverrides = ownerTask.overrides;
		updatedOverrides.effort = "high";
		ownerTask.overrides = updatedOverrides;
	}
	const ownerOverrides = toJson(ownerTask.overrides);
	app.persistence.setOverrides(owner, ownerOverrides);
	app.runtimeState.testAgentsByName["test"] = f.agent;
	auto root = buildPath(scratch.path, "codex-profile");
	app.runtimeState.testConfig.agents["test"].sandbox.env["CODEX_HOME"] = root;
	auto profile = NativeHistoryProfile(AgentDriver.codex, root);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentAgentScopeHost: () => app.runtimeState.agentScopeHost,
		taskTypeCatalog: app.taskTypeCatalog,
		catalogChanged: (int) {},
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, f.owner, f.agent, profile);

	auto resource = TaskResource(TaskResourceKind.codex_thread, "child");
	auto tid = app.persistence.allocateResourceTask(owner, owner, resource.kind, resource.id,
		"native-subagent", "Child", "completed", 0, 0);
	auto child = TaskData(tid, "", ownerTask.projectPath);
	child.parentTid = owner;
	child.resource = resource;
	child.title = "Child";
	app.tasks[tid] = move(child);
	auto task = &app.tasks[tid];
	assert(app.taskSessionRunner.attachResourceRoute(owner, tid));
	assert(app.currentTaskRefusals(*task).fork.isNull);
	assert(app.historyOperationsPublisher.nativeSessionState(tid) == NativeSessionState.liveReady);

	auto source = HistoryAccess.driverServed(f.agent, profile, "owner",
		HistoryTarget(task.resource.kind, task.resource.id));
	task.history.reset(Watermark.driverServed());
	auto generation = task.history.beginDriverLoad();
	task.history.completeDriverLoad(generation, LoadedHistory.init, 0);
	enum stop = `{"type":"turn/stop","history_boundary":{"anchor":"through:first","kind":"agent_turn"}}`;
	auto envelope = toJson(TaskEventEnvelope(tid, 1, JSONFragment(stop)));
	task.history.appendLive(Data(envelope.representation), null);
	app.persistence.db.db.exec("CREATE TEMP TRIGGER require_codex_child_fork_overrides BEFORE INSERT ON tasks "
		~ "WHEN NEW.parent_tid = " ~ to!string(tid) ~ " AND NEW.relation_type = 'fork' "
		~ "AND NEW.overrides IS NOT (SELECT overrides FROM tasks WHERE tid = " ~ to!string(owner) ~ ") "
		~ "BEGIN SELECT RAISE(ABORT, 'Codex child fork inserted without owner overrides'); END;");
	int forkTid, historyResolutions;
	void delegate() historyReady;
	Nullable!(TaskRefusal.Kind) refusal;
	auto probe = new Promise!LaunchGitProbes;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		taskCreationRefusal: (const TaskData*) => cast(string) null,
		getTask: &app.lookupTask,
		putTask: (int id, TaskData data) { app.tasks[id] = move(data); },
		deleteTask: &app.deleteWorkflowTask,
		persistence: () => &app.persistence,
		resolveTaskHistory: (int id) {
			assert(id == tid);
			++historyResolutions;
			return TaskHistoryResolution.access(source);
		},
		whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { historyReady = ready; },
		probeLaunchGitMetadata: (int id) {
			assert(id == owner);
			return probe;
		},
		nativeSessionState: &app.historyOperationsPublisher.nativeSessionState,
		servedHistoryMode: &app.historyOperationsPublisher.servedHistoryMode,
		admitTaskAction: &app.admitTaskAction,
		reportTaskRefusal: (MutationReplySocket reply, int id, const ref TaskActionDecision decision) {
			refusal = decision.refusal.get.kind;
			app.reportTaskRefusal(reply, id, decision, "fork_task");
		},
		resourceSessionForTask: &app.taskSessionRunner.resourceSessionForTask,
		historySourceAgent: (const TaskData* task) => app.taskAgent(task, true),

		setRelationType: (int id, string relation) { app.persistence.setRelationType(id, relation); },
		setTitle: (int id, string title) { app.persistence.setTitle(id, title); },
		taskTypeForProject: (string projectPath, string name) =>
			app.taskTypeCatalog.getTaskTypesForProject(projectPath).byName(name),
		captureHistoryOperationLaunch: (int, const ref HistoryAccess, ref HistoryOperationLaunchContext, bool, GitMetadataSource) {},
		prepareHistoryOperationLaunch: (int id, HistoryOperationLaunchContext destination) {
			auto fork = app.lookupTask(id);
			assert(fork.parentTid == tid && fork.relationType == "fork");
			assert(toJson(fork.overrides) == ownerOverrides, "Fork launch must receive the owner overrides");
			forkTid = id;
			TaskSessionLaunch launch;
			launch.processLaunch = testLaunch(profile: destination.history.profile).launch;
			return launch;
		},
		setAgentSessionId: (int id, string sessionId) { app.persistence.setAgentSessionId(id, sessionId); },
		makeProcessQueueSF: &app.makeProcessQueueSF,
		emitTaskReload: (int id, TaskReloadReason reason, string anchor) {
			assert(id == forkTid && reason == TaskReloadReason.history_lineage && anchor is null);
		},
		broadcastTaskCreated: (TaskCreatedMessage) {},
		broadcastFocusHint: (int, int) {},
	));
	app.taskList.publisher.flush();
	auto before = fixture.socket.sent.length;
	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket.client, data), WsMessage(tid: tid, anchor: "through:first"));
	drainNextTicks();
	assert(historyReady is null && fixture.socket.sent.length == before && task.historyOperations == 1);
	assert(historyResolutions == 1);
	app.runtimeState.testConfig.agents["test"].sandbox.env["CODEX_HOME"] = root ~ "-reconfigured";
	assert(!app.currentTaskRefusals(*task).fork.isNull);
	probe.fulfill(LaunchGitProbes.init);
	drainNextTicks();
	assert(historyReady !is null);
	app.taskList.publisher.taskChangedAll();
	app.taskList.publisher.flush();
	before = fixture.socket.sent.length;
	historyReady();
	assert(fixture.socket.sent.length == before + 1);
	auto error = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(error.tid == tid && error.message == "Fork failed: History children cannot move between native history profiles",
		error.message);
	assert(!refusal.isNull && refusal.get == TaskRefusal.Kind.destination);
	assert(forkTid == 0 && f.connection.sentMessages.length == 0 && task.historyOperations == 0);
	assert(historyResolutions == 1);

	app.runtimeState.testConfig.agents["test"].sandbox.env["CODEX_HOME"] = root;
	app.taskList.publisher.taskChangedAll();
	app.taskList.publisher.flush();
	historyReady = null;
	probe = new Promise!LaunchGitProbes;
	before = fixture.socket.sent.length;
	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket.client, data), WsMessage(tid: tid, anchor: "through:first"));
	probe.fulfill(LaunchGitProbes.init);
	drainNextTicks();
	assert(historyReady !is null);
	historyReady();
	assert(forkTid != 0 && fixture.socket.sent.length == before, toJson(fixture.socket.sent));
	auto request = f.connection.takeRequest("thread/fork");
	assert(parseJSON(toJson(request.params))["threadId"].str == resource.id);
	ThreadStartResult result;
	result.thread.id = "forked-child";
	JsonRpcResponse forked;
	forked.result = SO.from(result);
	f.connection.respond(request, forked);
	drainNextTicks();
	JsonRpcResponse unsubscribed;
	unsubscribed.result = SO.from(["status": "unsubscribed"]);
	f.connection.respond(f.connection.takeRequest("thread/unsubscribe"), unsubscribed);
	f.connection.receiveThreadClosed("forked-child");
	drainNextTicks();
	assert(app.tasks[forkTid].agentSessionId == "forked-child", toJson(fixture.socket.sent));
	foreach (row; app.persistence.loadTasks())
		if (row.tid == forkTid)
		{
			assert(row.parentTid == tid && row.relationType == "fork");
			assert(row.overrides == ownerOverrides);
			return;
		}
	assert(false, "Expected a persisted Codex child fork");
}

@("An attached cold-running Codex child blocks fork and archive until its turn completes")
unittest
{
	import cydo.agent.drivers.codex : CodexChildRouteFixture;
	import cydo.workflow.workspace.archive_manager : ArchiveExecutionPlan;

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto owner = createResourceTestOwner(app);
	auto f = new CodexChildRouteFixture(app.tasks[owner].agentSessionId);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, f.agent),
		discoverResource: &app.taskResources.discoverLive,
		resourceHistoryStale: &app.historyPipeline.resourceHistoryStale,
		appendResourceEvent: &app.historyPipeline.appendLive,
		catalogChanged: &app.taskList.catalogChanged,
		shuttingDown: () => false,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, f.owner, f.agent,
		NativeHistoryProfile(AgentDriver.codex));
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: &app.tryGetArchiveTask,
		snapshotTasks: &app.snapshotArchiveTasks,
		tryTaskDir: (int tid, string workspace, string projectPath) => "",
		updateTaskState: &app.updateArchiveTaskState,
		persistArchived: &app.persistence.setArchived,
		sendAsyncError: &app.sendAsyncArchiveError,
		markArchiveQueued: &app.markArchiveQueued,
		pendingBatchParent: (int) => 0,
	), new TreeTurns, (ArchiveExecutionPlan plan) => resolve(plan.goal));

	auto child = TaskResource(TaskResourceKind.codex_thread, "child");
	f.status(child.id, "active");
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"unseen","rootTurnId":"unseen"}}}`);
	auto tid = app.taskResources.allocate(owner, [ResourceDiscovery(child, null, "Child")])[0];
	auto task = &app.tasks[tid];
	assert(task.isRunning(false) && !task.history.resourceTail.holds);

	auto caps = app.currentTaskRefusals(*task);
	assert(!caps.fork.isNull && caps.interrupt.isNull);
	app.tasks[owner].paused = true;
	caps = app.currentTaskRefusals(*task);
	assert(!caps.interrupt.isNull && !task.paused);
	app.tasks[owner].paused = false;
	assert(app.currentTaskRefusals(*task).interrupt.isNull);
	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.fork_task, tid: tid)));
	auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
	assert(error.tid == tid && error.message == "Wait for this task's turn to finish");
	app.archiveManager.handleSetArchived(socket.client, tid, true);
	drainNextTicks();
	error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
	assert(error.tid == tid && error.message == format!"Cannot archive: task %d is still running"(tid));
	assert(!task.archived && !task.archiving);

	f.status(child.id, "idle");
	f.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"child",`
		~ `"turn":{"id":"unseen","status":"completed"}}}`);
	drainNextTicks();
	assert(!task.isRunning(false));
	assert(app.currentTaskRefusals(*task).fork.isNull);
	app.tasks[owner].paused = true;
	caps = app.currentTaskRefusals(*task);
	assert(!caps.fork.isNull && !task.paused);
	app.tasks[owner].paused = false;
	assert(app.currentTaskRefusals(*task).fork.isNull);

	app.archiveManager.handleSetArchived(null, tid, true);
	drainNextTicks();
	assert(task.archived && !task.archiving);
}

@("A live Codex grandchild run preserves its launch identity and terminal persisted status")
unittest
{
	import std.algorithm : find;
	import cydo.agent.drivers.codex : makeCodexResourceOwnerForTest, startCodexResourceTurnForTest;

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto owner = createResourceTestOwner(app);
	auto agent = new CodexAgent;
	auto session = cast(CodexResourceOwnerForTest)
		makeCodexResourceOwnerForTest!CodexResourceOwnerForTest(owner, app.tasks[owner].agentSessionId);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, null),
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		discoverResource: &app.taskResources.discoverLive,
		catalogChanged: &app.taskList.catalogChanged,
		shuttingDown: () => false,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, session, agent,
		NativeHistoryProfile(AgentDriver.codex, "/profile"));

	auto child = TaskResource(TaskResourceKind.codex_thread, "child");
	auto grandchild = TaskResource(TaskResourceKind.codex_thread, "grandchild");
	auto tids = app.taskResources.allocate(owner, [
		ResourceDiscovery(child, null, "Child"),
		ResourceDiscovery(grandchild, child.id, "Grandchild"),
	]);
	auto tid = tids[1];
	assert(session.children.length == 2 && app.tasks[tid].parentTid == tids[0]);

	startCodexResourceTurnForTest(session.children[grandchild.id], "run");
	auto task = &app.tasks[tid];
	assert(task.isRunning(false));
	auto entry = buildCatalogRow(*task, 0, false, task.projectPath, false, Nullable!TaskActionRefusals(app.currentTaskRefusals(*task)));
	assert(entry.status == "active" && entry.isProcessing);
	assert(entry.action_refusals.get.manage.isNull && !entry.action_refusals.get.send.isNull && !entry.action_refusals.get.stop.isNull);
	auto row = app.persistence.loadTasks().find!(row => row.tid == tid)[0];
	assert(row.status == "completed" && task.status == TaskStatus.completed);
}

@("Allocating a Codex route reloads a provisional prefix before appending live turns")
unittest
{
	import cydo.agent.contract : DriverHistory;
	import cydo.agent.drivers.codex : completeCodexResourceTurnForTest, makeCodexResourceOwnerForTest,
		startCodexResourceTurnForTest;

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto owner = createResourceTestOwner(app);
	auto resource = TaskResource(TaskResourceKind.codex_thread, "child");
	auto discovery = ResourceDiscovery(resource, null, "Child");
	auto agent = new CodexAgent;
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	CodexResourceOwnerForTest session;
	int reads, invalidations;
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		subscribers: (int) => cast(Client[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(
			HistoryAccess.driverServed(agent, profile, app.tasks[owner].agentSessionId, HistoryTarget(resource.kind, resource.id))),
		loadDriverHistory: (int, HistoryAccess) {
			++reads;
			if (reads == 1)
			{
				assert(session is null);
				return resolve(DriverHistory(recheckResource: true));
			}
			assert(reads == 2 && resource.id in session.children);
			return resolve(DriverHistory.init);
		},
		resourceHistoryInvalidated: (int tid, Client[], TaskReloadReason, string) {
			++invalidations;
			app.historyPipeline.whenHistoryLoaded(tid, () {});
		},
		sendToSubscribed: (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {},
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		resourceFeedActivity: (int) {},
	));
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, null),
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		discoverResource: &app.taskResources.discoverLive,
		resourceHistoryStale: &app.historyPipeline.resourceHistoryStale,
		appendResourceEvent: &app.historyPipeline.appendLive,
		catalogChanged: (int) {},
		shuttingDown: () => false,
	));
	auto tid = app.taskResources.allocate(owner, [discovery])[0];
	app.historyPipeline.whenHistoryLoaded(tid, () {});
	drainNextTicks();
	assert(reads == 1 && app.tasks[tid].history.needsResourceRecheck);

	session = cast(CodexResourceOwnerForTest)
		makeCodexResourceOwnerForTest!CodexResourceOwnerForTest(owner, app.tasks[owner].agentSessionId);
	app.taskSessionRunner.bindResourceTestOwner(owner, session, agent, profile);
	assert(app.taskResources.allocate(owner, [discovery]) == [tid]);
	drainNextTicks();
	assert(invalidations == 1 && reads == 2 && app.tasks[tid].history.isLoaded);
	assert(!app.tasks[tid].history.needsResourceRecheck);

	auto route = session.children[resource.id];
	startCodexResourceTurnForTest(route, "next");
	completeCodexResourceTurnForTest(route, "next");
	app.historyPipeline.whenHistoryLoaded(tid, () {});
	drainNextTicks();
	assert(invalidations == 1 && reads == 2 && app.tasks[tid].history.length == 1);
}

@("A terminal native run refreshes an unrouted child history and preserves an attached route")
unittest
{
	import cydo.agent.contract : DriverHistory;
	import cydo.agent.drivers.codex : makeCodexResourceOwnerForTest;
	import cydo.agent.session : NativeRunOutcome, NativeRunView;

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto owner = createResourceTestOwner(app);
	auto resource = TaskResource(TaskResourceKind.codex_thread, "child");
	auto discovery = ResourceDiscovery(resource, null, "Child");
	auto agent = new CodexAgent;
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	CodexResourceOwnerForTest session;
	int reads, invalidations;
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		subscribers: (int) => cast(Client[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(
			HistoryAccess.driverServed(agent, profile, app.tasks[owner].agentSessionId, HistoryTarget(resource.kind, resource.id))),
		loadDriverHistory: (int, HistoryAccess) {
			++reads;
			return resolve(DriverHistory.init);
		},
		resourceHistoryInvalidated: (int tid, Client[], TaskReloadReason, string) {
			++invalidations;
			app.historyPipeline.whenHistoryLoaded(tid, () {});
		},
		sendToSubscribed: (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {},
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		resourceFeedActivity: (int) {},
	));
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, null),
		discoverResource: &app.taskResources.discoverLive,
		resourceHistoryStale: &app.historyPipeline.resourceHistoryStale,
		appendResourceEvent: &app.historyPipeline.appendLive,
		catalogChanged: (int) {},
		shuttingDown: () => false,
	));
	auto tid = app.taskResources.allocate(owner, [discovery])[0];
	app.historyPipeline.whenHistoryLoaded(tid, () {});
	drainNextTicks();
	assert(reads == 1 && app.tasks[tid].history.isLoaded);
	app.taskResources.applyNativeRun(tid, NativeRunView(running: true));
	app.taskResources.applyNativeRun(tid, NativeRunView(outcome: NativeRunOutcome.completed));
	drainNextTicks();
	assert(invalidations == 1 && reads == 2 && app.tasks[tid].history.isLoaded);

	session = cast(CodexResourceOwnerForTest)
		makeCodexResourceOwnerForTest!CodexResourceOwnerForTest(owner, app.tasks[owner].agentSessionId);
	app.taskSessionRunner.bindResourceTestOwner(owner, session, agent, profile);
	assert(app.taskResources.allocate(owner, [discovery]) == [tid]);
	drainNextTicks();
	assert(invalidations == 1 && reads == 2 && app.tasks[tid].history.isLoaded);
	assert(!app.tasks[tid].history.needsResourceRecheck);

	assert(app.taskSessionRunner.resourceSessionForTask(app.tasks[tid]) !is null);
	app.taskResources.applyNativeRun(tid, NativeRunView(running: true));
	app.taskResources.applyNativeRun(tid, NativeRunView(outcome: NativeRunOutcome.completed));
	drainNextTicks();
	assert(invalidations == 1 && reads == 2);
}


@("Cold Codex discovery keeps a loaded prefix while the owner is retiring")
unittest
{
	import cydo.agent.contract : DriverHistory;
	import cydo.agent.drivers.codex : makeCodexResourceOwnerForTest, retireCodexResourceOwnerForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto scratch = TestDir("a");
	auto app = makeResourceTestApp(scratch.path);
	auto owner = createResourceTestOwner(app);
	auto agent = new CodexAgent;
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	auto session = cast(CodexResourceOwnerForTest)
		makeCodexResourceOwnerForTest!CodexResourceOwnerForTest(owner, app.tasks[owner].agentSessionId);
	int reads;
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		subscribers: (int) => cast(Client[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: (int tid) {
			auto resource = app.tasks[tid].resource;
			return TaskHistoryResolution.access(HistoryAccess.driverServed(agent,
				profile, app.tasks[owner].agentSessionId, HistoryTarget(resource.kind, resource.id)));
		},
		loadDriverHistory: (int, HistoryAccess) {
			++reads;
			return resolve(DriverHistory.init);
		},
		resourceHistoryInvalidated: (int, Client[], TaskReloadReason, string) { assert(0, "Discovery must not invalidate the loaded prefix"); },
	));
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, null),
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		closeToolCalls: (int) {},
		broadcastHistoryOperations: (int) {},
		catalogChanged: (int) {},
		shuttingDown: () => false,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, session, agent, profile);
	auto child = TaskResource(TaskResourceKind.codex_thread, "child");
	auto tid = app.taskResources.allocate(owner, [ResourceDiscovery(child, null, "Child")])[0];
	app.historyPipeline.whenHistoryLoaded(tid, () {});
	drainNextTicks();
	assert(reads == 1 && app.tasks[tid].history.isLoaded && !app.tasks[tid].history.needsResourceRecheck);
	auto generation = app.tasks[tid].history.generation;
	assert(child.id in session.children);

	retireCodexResourceOwnerForTest(session);
	assert(app.taskSessionRunner.sessionForTask(owner) is session);
	auto discovered = TaskResource(TaskResourceKind.codex_thread, "new-child");
	auto newTid = app.taskResources.allocate(owner, [ResourceDiscovery(discovered, null, "New child")])[0];
	assert(app.tasks[newTid].resource == discovered && discovered.id !in session.children);
	assert(app.tasks[tid].history.isLoaded && app.tasks[tid].history.generation == generation);
	assert(reads == 1);
	drainNextTicksAndDueTimers();
	assert(app.taskSessionRunner.sessionForTask(owner) is null && reads == 1);
}

@("permission admission reports a removed or reclassified alias without settling the prompt")
unittest
{
	import core.time : seconds;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;
	import cydo.workflow.tools.backend : PermissionQueueTest;

	foreach (pool; [false, true])
	{
		auto scratch = TestDir("permission-admission");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto task = &app.tasks[fixture.tid];
		task.agentName = "claude";
		task.agentSessionId = "native";
		auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
		runner.binding.agent = app.runtimeState.registeredAgent("claude");
		auto permissions = new PermissionQueueTest(3600.seconds, false);
		assert(fixture.tid == permissions.tid);
		permissions.request("pending-permission");
		app.workflowTools = permissions.backend;

		app.runtimeState.testConfig.agents.remove("claude");
		if (pool)
			app.runtimeState.testConfig.agents.pools["claude"] = AgentPoolConfig(null, PoolSpec(["test"], PoolStrategy.round_robin));
		auto reason = app.taskAgent(task).name.unavailable;
		assert(reason.length > 0);
		app.taskList.publisher.taskChangedAll();
		app.taskList.publisher.flush();
		foreach (command; ["permission_prompt_response", "permission_prompt_cancel_timeout"])
		{
			auto first = fixture.socket.sent.length;
			auto request = WsMessage(type: to!WsRequestType(command), tid: task.tid, tool_use_id: "pending-permission",
				content: JSONFragment(toJson(`{"behavior":"allow"}`)),
				correlation_id: command == "permission_prompt_response" ? "permission-answer" : null);
			app.handleWsMessage(fixture.socket.client, toJson(request));
			if (command == "permission_prompt_response")
				assertTaskWriteResult(fixture.socket.sent[first], request, reason);
			else
			{
				auto refusal = jsonParse!ErrorMessage(fixture.socket.sent[first]);
				assert(refusal.type == "error" && refusal.message == reason);
			}
			assert(task.history.lastEventContents().canFind("Permission denied"));
			assert(task.history.lastEventContents().canFind(reason));
			assert(permissions.replay() == ["pending-permission"] && !permissions.cancelledTimers.length);
			assert(permissions.decisions.length == 0);
		}
		permissions.backend.failPendingPermissionPromptOnExit(task.tid);
		drainNextTicks();
	}
}

@("unmapped Claude history admission uses its configured workspace and profile")
unittest
{
	import cydo.domain.tasks.history_operations : HistoryOperation;
	import cydo.workflow.history.operations : allowsOperation;

	auto scratch = TestDir("unmapped-history-admission");
	auto fixture = rewindCaptureFixture(scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	auto runner = app.taskSessionRunner;
	runner.unmapTestSession(tid);
	app.taskList.catalogChanged(tid);
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig("local", scratch.path)];
	app.runtimeState.testConfig.agents["claude"].sandbox.env["CLAUDE_CONFIG_DIR"] = scratch.path;
	app.runtimeState.testConfig.sandbox = SandboxConfig(
		isolate_filesystem: SetInfo!bool(false),
		isolate_processes: SetInfo!bool(false),
		isolate_environment: SetInfo!bool(false));
	app.runtimeState.testConfig.sandbox.env["HOME"] = scratch.path;
	auto access = app.resolveTaskHistory(tid).requireAccess();
	assert(access.profile.root == scratch.path);
	auto cap = app.currentTaskRefusals(*task);
	assert(cap.fork.isNull && cap.undo.isNull);

	int child;
	app.taskMutationService = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: &app.lookupTask,
		admitTaskAction: &app.admitTaskAction,
		putTask: (int id, TaskData data) { child = id; app.tasks[id] = move(data); },
		persistence: () => &app.persistence,
		nativeSessionState: (int) => NativeSessionState.dead,
		resolveTaskHistory: &app.resolveTaskHistory,
		readHistorySnapshot: &app.historyPipeline.readHistorySnapshot,
		prepareHistoryForkDestination: &app.prepareHistoryForkDestination,
		makeProcessQueueSF: &app.makeProcessQueueSF,
		broadcastTaskCreated: (TaskCreatedMessage) {},
		broadcastFocusHint: (int, int) {},
	));
	string anchor;
	auto operations = selectHistoryOperations(AgentDriver.claude, NativeSessionState.dead, 0);
	foreach (ref entry; app.historyPipeline.readHistorySnapshot(tid, access).boundaries)
		if (allowsOperation(entry.boundary, entry.opensConversation, operations, HistoryOperation.fork))
			anchor = entry.boundary.anchor;
	assert(anchor.length > 0);
	auto workspaces = app.runtimeState.testConfig.workspaces;
	app.runtimeState.testConfig.workspaces = [];
	app.taskList.catalogChanged(tid);
	cap = app.currentTaskRefusals(*task);
	assert(!cap.fork.isNull && !cap.undo.isNull);
	foreach (command; ["fork_task", "undo_task"])
	{
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: to!WsRequestType(command), tid: tid,
			anchor: anchor, dry_run: command == "undo_task")));
		auto error = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
		auto prefix = command == "fork_task" ? "Fork failed: " : "Undo failed: ";
		assert(error.message == prefix ~ "Configured native history workspace was deleted or is unknown: local");
	}
	assert(child == 0);
	app.runtimeState.testConfig.workspaces = workspaces;
	app.taskList.catalogChanged(tid);
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: WsRequestType.fork_task, tid: tid, anchor: anchor)));
	assert(child != 0 && app.tasks[child].parentTid == tid, toJson(fixture.socket.sent));
}

@("Editing a Claude queue acknowledgement requires a physical JSONL line")
unittest
{
	import cydo.domain.storage.persistence : noSourceLine;
	import cydo.foundation.client : TestClient;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : readText, write;
	import std.path : buildPath;

	enum tid = 1;
	auto scratch = TestDir("claude-edit-ack");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum original = `{"type":"queue-operation","operation":"enqueue","content":"prompt"}` ~ "\n";
	write(path, original);
	auto task = TaskData(tid, "local", scratch.path);
	task.agentSessionId = "session";
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path),
		task.agentSessionId, path);
	task.history.reset(watermarkFromPath(path));
	task.history.load((ulong) => LoadedHistory.init);
	enum raw = `{"type":"command_lifecycle","command_uuid":"u","state":"queued"}`;
	auto receipt = UnconfirmedUserEventEnvelope(tid,
		JSONFragment(`{"type":"item/started","item_type":"user_message","pending":true}`),
		"n", null, "u", true);
	auto seq = task.history.appendLive(Data(toJson(receipt).representation), raw);
	assert(task.history.rawAt(seq) == raw && task.history.sourceLineAt(seq) == noSourceLine);

	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: id => id == tid ? &task : null,
		historyOwner: (int) => HistoryOwner.none,
		admitTaskAction: (int, TaskAction action, OwnHistoryLease own) => TaskActionDecision(action, launchTid: tid),
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		ensureHistoryLoaded: (int) {},
	));
	auto socket = new TestClient;
	// The missing source line takes precedence over parsing the proposed edit.
	service.handleEditRawEvent(&socket.sendForTest, WsMessage(type: WsRequestType.edit_raw_event, tid: tid,
		seq: cast(int) seq, content: JSONFragment(toJson("invalid JSON"))));
	assert(socket.sent.length == 1);
	auto reply = jsonParse!ErrorMessage(socket.sent[0]);
	assert(reply.tid == tid && reply.message == "Raw event not found in JSONL file");
	assert(readText(path) == original);
}

@("Claude edit replies use the session refusal while live or sleeping")
unittest
{
	auto scratch = TestDir("edit-session-admission");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	task.agentSessionId = "edit-session";
	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	runner.binding.agent = app.runtimeState.registeredAgent("claude");
	assert(app.taskAlive(tid));

	foreach (status, expected; [TaskStatus.active: "Stop the session before editing messages",
		TaskStatus.sleeping: "Wake or end the wait before editing"])
	{
		task.status = status;
		foreach (command, action; ["edit_message": TaskAction.edit_message, "edit_raw_event": TaskAction.edit_raw_event])
		{
			assert(runner.admitTask(*task).decide(action).admitted);
			auto edit = app.userAdmission(*task).decide(action);
			auto reason = refusalText(edit.refusal.get, action, false);
			assert(reason == expected, command);

			auto before = fixture.socket.sent.length;
			app.handleWsMessage(fixture.socket.client, toJson(WsMessage(type: to!WsRequestType(command), tid: tid)));
			auto replies = fixture.socket.sent[before .. $].filter!(frame =>
				!jsonParse!TestPublicationProbe(frame).isCatalogUpdate).array;
			assert(replies.length == 1, command);
			auto error = jsonParse!ErrorMessage(replies[0]);
			assert(error.type == "error" && error.tid == tid && error.message == reason, command);
		}
	}
}

@("task admission: projection, gate and handler inputs agree for every action")
unittest
{
	import std.algorithm : canFind, filter, sort;
	import std.array : array;
	import std.conv : text;
	import std.file : readText;
	import std.format : format;
	import std.path : dirName;
	import std.regex : matchAll, regex;
	import std.string : indexOf;
	import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest, readyCodexSessionForTest,
		startCodexResourceTurnForTest;
	import cydo.agent.drivers.codex.history : CodexHistoryMode;
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.domain.tasks.history_operations : NativeSessionState;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;
	import cydo.workflow.history.jsonl_store : HistorySnapshot;

	enum Mapping { unmapped, idle, busy, ending }
	enum Alias { available, removed, unboundRemoved, pool, reclassified, profileChanged, workspaceRemoved,
		worktreeConflict, workspaceIneligible, projectIneligible }
	alias A = TaskAction;
	alias K = TaskRefusal.Kind;

	auto commands = [
		"seal_draft": A.send, "interrupt": A.interrupt, "close_stdin": A.stop,
		"resume": A.resume, "fork_task": A.fork, "undo_task": A.undo,
		"edit_message": A.edit_message, "edit_raw_event": A.edit_raw_event, "unsend_message": A.unsend,
		"send_now": A.send_now,
		"set_draft": A.draft, "remove_draft_images": A.draft,
		"set_task_type": A.configure, "set_entry_point": A.configure,
		"set_agent_name": A.configure, "set_task_overrides": A.overrides, "set_draft_selection": A.configure,
		"permission_prompt_response": A.respond, "permission_prompt_cancel_timeout": A.respond,
		"ask_user_response": A.respond, "agent_dialog_response": A.respond,
		"agent_dialog_cancel_timeout": A.respond, "set_ask_user_draft": A.respond,
		"set_permission_draft": A.respond, "set_agent_dialog_draft": A.respond, "approve_retry": A.approve_retry,
		"set_archived": A.archive, "set_task_title": A.manage, "dismiss_attention": A.manage,
		"delete_task": A.manage, "promote_task": A.promote,
		"background_tool_call": A.background_tool_call,
		"request_mcp_status": A.mcp_status,
		"mcp_reconnect": A.mcp_reconnect,
		"mcp_toggle": A.mcp_toggle,
		"request_disk_cleanup": A.disk_cleanup,
	];
	// Compact shares the live history operation between its projection and handler.
	string[] globals = ["check_condition_wait", "create_task", "request_history", "locate_question_event", "unsubscribe_history", "recall_outbox_item", "compact_task", "pause", "unpause",
		"request_task_settings", "request_task_prompts", "refresh_workspaces", "request_task_types"];
	// Kill uses the same dedicated predicate as the published Kill capability.
	string[] separatelyAdmitted = ["kill", "request_disk_usage"];
	import cydo.server.session_steering : commandAction;
	string[] commandCases(string file, string signature, string switchHead, string switchEndMarker)
	{
		auto source = readText(repositoryTestPath("source/cydo/server/" ~ file));
		auto start = source.indexOf(signature);
		assert(start >= 0);
		auto body = source[start .. $];
		auto switchStart = body.indexOf(switchHead);
		assert(switchStart >= 0);
		body = body[switchStart .. $];
		auto switchEnd = body.indexOf(switchEndMarker);
		assert(switchEnd >= 0);
		auto labels = regex(`(?m)^\s*case\s+WsRequestType\.\w+(?:\s*,\s*WsRequestType\.\w+)*\s*:`);
		auto members = regex(`WsRequestType\.(\w+)`);
		string[] result;
		foreach (label; body[0 .. switchEnd].matchAll(labels))
			foreach (value; label[0].matchAll(members))
				result ~= value[1];
		return result.sort().release;
	}
	assert(commandCases("session_steering.d", "Nullable!TaskAction commandAction", "switch (command)", "default:")
		== commands.keys.sort().release);
	assert(commandCases("app.d", "void handleWsMessage(", "switch (json.type)", "\n\t\t}")
		== (commands.keys ~ globals ~ separatelyAdmitted).sort().release);
	foreach (command, action; commands)
		assert(commandAction(command).get == action, command);
	foreach (command; globals ~ ["kill", "request_disk_usage"])
		assert(commandAction(command).isNull, command);


	enum family = [A.send, A.respond, A.approve_retry, A.ask_target, A.resume, A.unsend, A.send_now,
		A.background_tool_call, A.fork, A.undo, A.file_revert, A.edit_message, A.edit_raw_event,
		A.mcp_status, A.mcp_reconnect, A.mcp_toggle];
	enum common = [A.send, A.interrupt, A.stop, A.resume, A.fork, A.undo,
		A.draft, A.configure, A.respond, A.approve_retry, A.manage, A.ask_target, A.background_tool_call, A.archive, A.overrides];
	enum claudeExtra = [A.edit_message, A.edit_raw_event, A.unsend, A.file_revert];
	enum mcpActions = [A.mcp_status, A.mcp_reconnect, A.mcp_toggle];
	enum fallback = [A.manage, A.configure, A.archive, A.overrides];

	void verify(AgentDriver driver, Mapping mapping, Alias change, bool legacy = false)
	{
		auto cell = text(driver, " / ", mapping, " / ", change);
		auto scratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(scratch.path);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = tid in app.tasks;
		task.agentName = "matrix";
		task.agentSessionId = change == Alias.unboundRemoved ? null : "test-thread";
		task.projectPath = scratch.sub("project");
		auto definitions = buildPath(scratch.path, "task-types.yaml");
		write(definitions, "task_types:\n  test: {read_only: true}\n");
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"),
			definitions, (string name) => [name]);
		app.taskTypeCatalog.reloadGlobal();
		assert(app.taskTypeCatalog.getTaskTypesForProject(task.projectPath).byName("test").read_only);
		auto profileRoot = buildPath(scratch.path, "history");
		auto configuredRoot = change == Alias.profileChanged ? profileRoot ~ "-changed" : profileRoot;
		auto configuredDriver = change == Alias.reclassified
			? (driver == AgentDriver.claude ? AgentDriver.codex : AgentDriver.claude) : driver;
		Agent selectDriver(AgentDriver chosen)
		{
			final switch (chosen)
			{
			case AgentDriver.claude: return app.runtimeState.registeredAgent("claude");
			case AgentDriver.codex: return app.runtimeState.registeredAgent("test");
			case AgentDriver.copilot: return new CopilotAgent;
			case AgentDriver.agy:
				import cydo.agent.drivers.agy : AgyAgent;
				return new AgyAgent;
			case AgentDriver.opencode:
			case AgentDriver.pi: assert(false);
			}
		}
		auto configured = selectDriver(configuredDriver);
		AgentConfig config;
		config.driver = typeof(config.driver)(configuredDriver, true);
		config.sandbox.env[configured.nativeHistoryRule.profileEnvName] = configuredRoot;
		const removed = change == Alias.removed || change == Alias.unboundRemoved;
		if (change == Alias.pool)
			app.runtimeState.testConfig.agents.pools["matrix"] = AgentPoolConfig(null, PoolSpec(["claude"], PoolStrategy.round_robin));
		else if (!removed)
		{
			app.runtimeState.testConfig.agents["matrix"] = config;
			app.runtimeState.testAgentsByName["matrix"] = configured;
		}

		auto mapped = mapping != Mapping.unmapped;
		auto bound = selectDriver(driver);
		AgentSession session;
		void delegate(int) confirmedExit;
		void delegate() closeAgy;
		scope (exit)
		{
			if (closeAgy !is null)
				closeAgy();
			if (confirmedExit !is null)
			{
				confirmedExit(0);
				drainNextTicksAndDueTimers();
			}
		}
		if (mapped && driver == AgentDriver.codex)
		{
			auto codex = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
			readyCodexSessionForTest(codex);
			if (mapping == Mapping.busy)
				startCodexResourceTurnForTest(codex, "busy");
			assert(codex.threadIdle == (mapping != Mapping.busy), cell);
			session = codex;
		}
		else if (mapped && driver == AgentDriver.copilot)
		{
			import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
			auto copilot = new TestCopilotEchoOrder(false);
			copilot.connection.respond(copilot.request, copilot.success());
			drainNextTicksAndDueTimers();
			copilot.echo();
			drainNextTicksAndDueTimers();
			assert(!copilot.session.nativeHistoryBoundaryIdle, cell);
			session = copilot.session;
			confirmedExit = &copilot.confirmedExit;
		}
		else if (mapped && driver == AgentDriver.agy)
		{
			import cydo.agent.drivers.agy : AgyLifecycleFixture, AgySession;

			auto agy = new AgyLifecycleFixture(scratch.path);
			agy.start(task.agentSessionId);
			drainNextTicksAndDueTimers();
			agy.reply(drain: &drainNextTicksAndDueTimers);
			if (mapping == Mapping.busy)
			{
				agy.session.sendMessage([ContentBlock("text", "busy")]).ignoreResult();
				drainNextTicksAndDueTimers();
			}
			assert((cast(AgySession) agy.session).nativeHistoryIdle == (mapping != Mapping.busy), cell);
			session = agy.session;
			closeAgy = {
				if (mapping == Mapping.busy)
					agy.reply(`{"stopReason":"end_turn"}`, drain: &drainNextTicksAndDueTimers);
				session.end(EndMode.finishTurn);
				agy.finish(&drainNextTicksAndDueTimers);
				agy.assertWritesComplete();
			};
		}
		else if (mapped)
			session = fixture.session;
		task.status = change == Alias.unboundRemoved ? TaskStatus.pending
			: mapping == Mapping.busy ? TaskStatus.active : TaskStatus.completed;
		if (change == Alias.workspaceRemoved)
			app.runtimeState.testConfig.workspaces = [];
		if (change == Alias.worktreeConflict)
		{
			app.runtimeState.testConfig.workspaces[0].sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
			task.worktreeTid = tid;
			{
				TaskOverrides updatedOverrides = task.overrides;
				updatedOverrides.read_only = false;
				task.overrides = updatedOverrides;
			}
		}
		if (change == Alias.workspaceIneligible)
			app.runtimeState.testConfig.workspaces[0].root = scratch.sub("new-root");
		if (change == Alias.projectIneligible)
			task.projectPath = dirName(scratch.path);
		auto runner = new GatedSubmissionRunner(app, session, false, TaskSessionRunnerHost(
			taskCreationRefusal: (const TaskData* task) => app.taskLaunchRefusal(*task),
			transitionTaskFrom: &app.transitionTask,
			recordChildTerminal: &app.workflowTools.recordChildTerminal,
			appendTaskDiagnostic: &app.historyPipeline.appendTaskDiagnostic,
			permissionSettings: (const TaskData*) => PermissionSettings.init,
		));
		runner.binding.agent = bound;
		runner.binding.profile = NativeHistoryProfile(driver, profileRoot, true);
		task.ending = mapping == Mapping.ending;
		app.taskSessionRunner = runner;

		auto available = !removed && change != Alias.pool;
		auto effective = mapped ? bound : (available ? configured : null);
		auto effectiveDriver = mapped ? driver : configuredDriver;
		auto expectedProfile = mapped ? runner.binding.profile
			: NativeHistoryProfile(effectiveDriver, configuredRoot, true);
		auto inPlace = driver == AgentDriver.codex && mapping == Mapping.idle;
		string destinationFailure;
		final switch (change)
		{
		case Alias.available, Alias.removed, Alias.unboundRemoved, Alias.pool: break;
		case Alias.reclassified:
			if (mapped)
				destinationFailure = "History children cannot convert between native history drivers";
			break;
		case Alias.profileChanged:
			if (mapped)
				destinationFailure = "History children cannot move between native history profiles";
			break;
		case Alias.workspaceRemoved:
			destinationFailure = "Configured native history workspace was deleted or is unknown: local";
			break;
		case Alias.worktreeConflict:
			destinationFailure = "A shared worktree cannot be made writable. Reset the override or use a task with its own worktree.";
			break;
		case Alias.workspaceIneligible, Alias.projectIneligible:
			destinationFailure = outsideWorkspaceReason;
			break;
		}

		const mode = legacy ? CodexHistoryMode.legacy : CodexHistoryMode.paginated;
		if (legacy)
		{
			task.history.reset(Watermark.driverServed());
			LoadedHistory loaded;
			task.history.completeDriverLoad(task.history.beginDriverLoad(), move(loaded), mode);
		}
		if ((mapping == Mapping.busy || mapping == Mapping.ending) && driver != AgentDriver.claude)
		{
			const matrix = selectHistoryOperations(driver, runner.nativeHistoryState(*task), mode);
			assert(matrix.fork == matrix.fork.init, cell);
		}
		auto admission = runner.admitTask(*task);
		auto userAdmission = app.userAdmission(*task);
		Agent displayed;
		auto caps = app.currentTaskRefusals(*task, &displayed);
		assert(displayed is (available ? configured : null), cell);
		if (driver == AgentDriver.claude && mapping == Mapping.idle && change == Alias.available)
		{
			assert(caps.send_now.isNull && caps.mcp_status.isNull && caps.mcp_reconnect.isNull && caps.mcp_toggle.isNull);
			task.paused = true;
			const paused = app.currentTaskRefusals(*task);
			assert(paused.send_now.get == "Task is paused"
				&& paused.mcp_status.get == "Task is paused"
				&& paused.mcp_reconnect.get == "Task is paused" && paused.mcp_toggle.get == "Task is paused");
			task.paused = false;
		}
		static foreach (name; __traits(allMembers, TaskAction))
		static if (name != "disk_cleanup")
		{{
			enum action = __traits(getMember, A, name);
			auto decision = admission.decide(action);
			auto context = cell ~ " / " ~ name;
			const sendNowSupported = effective !is null && effectiveDriver == AgentDriver.claude && action == A.send_now;
			const mcpSupported = effective !is null && mcpActions.canFind(action)
				&& (effectiveDriver == AgentDriver.claude || effectiveDriver == AgentDriver.copilot
					|| (effectiveDriver == AgentDriver.codex && action == A.mcp_status));
			auto supported = effective is null ? fallback.canFind(action)
				: common.canFind(action) && (effectiveDriver != AgentDriver.agy || action != A.background_tool_call)
					|| mcpSupported || sendNowSupported
					|| (effectiveDriver == AgentDriver.claude && claudeExtra.canFind(action));
			Nullable!K refusal;
			string reason;
			if (!supported && (effective !is null || !family.canFind(action)))
				refusal = K.unsupported;
			else if (!available && family.canFind(action))
			{
				refusal = K.unavailableAgent;
				reason = removed ? "Unknown configured agent: matrix"
					: format("Task %s has native history but names pool matrix. Restore the original agent under this name in the config to resume its history.", tid);
				assert(decision.refusal.get.agentState == (removed
					? TaskAgentState.unconfigured : TaskAgentState.boundPool), context);
			}
			else if ((mcpSupported || sendNowSupported) && (!mapped || !session.alive))
			{
				refusal = K.resourceState;
				assert(decision.refusal.get.state == ActionState.ownerStopped, context);
			}
			else if ((action == A.approve_retry
				|| ((!mapped || task.ending) && (action == A.send || action == A.resume)))
				&& (change == Alias.workspaceRemoved || change == Alias.workspaceIneligible
					|| change == Alias.projectIneligible))
			{
				refusal = K.launch;
				reason = outsideWorkspaceReason;
			}
			else if (!mapped && change == Alias.workspaceRemoved && (action == A.edit_message || action == A.edit_raw_event))
			{
				refusal = K.destination;
				reason = "Edit failed: " ~ destinationFailure;
			}
			else if ((driver == AgentDriver.codex || driver == AgentDriver.copilot || driver == AgentDriver.agy)
				&& (mapping == Mapping.busy || mapping == Mapping.ending) && action == A.fork)
			{
				refusal = K.destination;
				reason = "Wait for the session to become idle before forking";
			}
			else if (legacy && action == A.undo)
			{
				refusal = K.destination;
				reason = "Undo needs a Codex thread with indexed history";
			}
			else if (destinationFailure.length && (action == A.fork || ((action == A.undo || action == A.file_revert) && !inPlace)))
			{
				refusal = K.destination;
				reason = (action == A.fork ? "Fork failed: " : "Undo failed: ") ~ destinationFailure;
			}
			assert(decision.admitted == refusal.isNull, context);
			if (!refusal.isNull)
			{
				assert(decision.refusal.get.kind == refusal.get, context);
				assert(decision.refusal.get.reason == reason, context);
			}
			else
			{
				assert(decision.agent is effective, context);
				if (action == A.fork || action == A.undo || action == A.file_revert)
				{
					assert(decision.launchTid == tid && decision.sourceProfile.sameHistory(expectedProfile), context);
					assert(decision.inPlace == ((action == A.undo || action == A.file_revert) && inPlace), context);
					if (!decision.inPlace)
						assert(decision.destination.history.profile.sameHistory(expectedProfile), context);
				}
			}

			auto user = userAdmission.decide(action);
			const edit = action == A.edit_message || action == A.edit_raw_event;
			const needsWritable = action == A.interrupt || action == A.unsend || action == A.send_now || action == A.approve_retry
				|| action == A.background_tool_call || mcpActions.canFind(action);
			if ((refusal.isNull || refusal.get == K.launch || refusal.get == K.destination)
				&& ((edit && (mapped || !task.agentSessionId.length))
					|| (needsWritable && (!mapped || task.ending))
					|| (action == A.stop && task.ending)))
				assert(user.refusal.get.kind == K.session, context);
			else
				assert(user.refusal == decision.refusal, context);
			static if (__traits(hasMember, TaskActionRefusals, name))
			{
				auto published = __traits(getMember, caps, name);
				assert(published.isNull == user.admitted, context);
				if (!user.admitted)
					assert(published.get == refusalText(user.refusal.get, action, false), context);
			}
		}}
		auto undo = userAdmission.decide(A.undo);
		assert(undo.fileRevert == (undo.admitted && caps.file_revert.isNull), cell);

		if (driver == AgentDriver.agy && mapping == Mapping.unmapped)
		{
			import cydo.domain.tasks.model : HistoryLeaseKind;

			auto sessionId = task.agentSessionId;
			task.agentSessionId = null;
			auto missing = app.currentTaskRefusals(*task);
			assert(missing.fork.get == "Task has no agent session ID"
				&& missing.undo.get == missing.fork.get, cell);
			task.agentSessionId = sessionId;

			auto releasePreview = runner.beginHistoryOperation(tid, HistoryLeaseKind.preview);
			assert(app.admitTaskAction(tid, A.undo, OwnHistoryLease.preview).admitted, cell);
			assert(app.currentTaskRefusals(*task).undo.isNull, cell);
			releasePreview();

			auto releaseMutation = runner.beginHistoryOperation(tid, HistoryLeaseKind.mutation);
			assert(app.currentTaskRefusals(*task).undo.get == "Fork or undo is in progress", cell);
			assert(app.admitTaskAction(tid, A.undo, OwnHistoryLease.mutation).admitted, cell);
			releaseMutation();

			task.beginNativeUndoBackup((int) {});
			auto backingUp = app.currentTaskRefusals(*task);
			assert(backingUp.fork.get == "An undo is already in progress"
				&& backingUp.undo.get == "Native undo is already in progress", cell);
			task.releaseNativeUndoBackup((int) {});
			task.beginConfirmedNativeUndo((int) {});
			auto inFlight = app.currentTaskRefusals(*task);
			assert(inFlight.fork == backingUp.fork && inFlight.undo == backingUp.undo, cell);
			task.completeVerifiedNativeUndoCleanup((int) {});
			assert(app.currentTaskRefusals(*task) == caps, cell);
		}

		HistoryAccess access;
		if (auto serving = HistoryAccess.driverServingHistory(effective))
		{
			access = HistoryAccess.driverServed(serving, expectedProfile, task.agentSessionId);
			task.history.reset(Watermark.driverServed());
			LoadedHistory loaded;
			task.history.completeDriverLoad(task.history.beginDriverLoad(), move(loaded), mode);
			foreach (event; [
				`{"type":"item/started","item_type":"user_message","history_boundary":{"anchor":"before:matrix","kind":"user"}}`,
				`{"type":"turn/stop","history_boundary":{"anchor":"through:matrix","kind":"agent_turn"}}`,
			])
				task.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0, JSONFragment(event))).representation), null);
		}
		else
		{
			auto historyPath = buildPath(scratch.path, "history.jsonl");
			write(historyPath, "");
			access = HistoryAccess(effective, expectedProfile, task.agentSessionId, historyPath);
		}

		string[] entries;
		TaskActionDecision[] handlerDecisions;
		Nullable!TaskActionDecision gateDecision;
		app.clientHub.subscribe(fixture.socket.client, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);
		app.interceptTaskCommand = (string command, Nullable!TaskActionDecision decision) {
			gateDecision = decision;
			entries ~= command;
			return command != "fork_task" && command != "undo_task"
				&& command != "edit_message" && command != "edit_raw_event";
		};
		app.taskMutationService = makeTestTaskMutationService(TaskMutationServiceHost(
			getTask: &app.lookupTask,
			historyOwner: &runner.historyOwner,
			ensureHistoryLoaded: (int id) {
				auto history = &app.tasks[id].history();
				history.reset(watermarkFromPath(access.path));
				history.load((ulong) => LoadedHistory.init);
			},
			resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
			readHistorySnapshot: (int, HistoryAccess) => HistorySnapshot.init,
			whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { ready(); },
			// Use a forkable history boundary so transient native busy state does not
			// prevent the mutation handler from reading the admission decision.
			nativeSessionState: (int) => NativeSessionState.dead,
			servedHistoryMode: (int) => mode,
			sessionForTask: &runner.sessionForTask,
			writableSession: &runner.writableSession,
			admitTaskAction: (int id, TaskAction action, OwnHistoryLease own) {
				auto decision = app.admitTaskAction(id, action, own);
				handlerDecisions ~= decision;
				return decision;
			},
			captureHistoryOperationLaunch: (int, const ref HistoryAccess,
				ref HistoryOperationLaunchContext, bool, GitMetadataSource) {
				throw new Exception("Stop after Codex fork admission");
			},
		));

		foreach (command; commands.keys.sort())
		{
			auto action = commands[command];
			auto decision = userAdmission.decide(action);
			auto context = cell ~ " / " ~ command;
			auto isEdit = action == A.edit_message || action == A.edit_raw_event;
			auto request = WsMessage(type: to!WsRequestType(command), tid: tid,
				correlation_id: action == A.send ? "00000000-0000-4000-8000-000000000001" : "matrix",
				dry_run: true, anchor: action == A.fork ? "through:matrix" : "before:matrix",
				item_id: "00000000-0000-4000-8000-000000000002",
				content: JSONFragment(toJson(command == "set_archived" ? "true" : "matrix message")),
				mcp_server: "fixture", enabled: Nullable!bool(true), seq: 0);
			entries = null;
			handlerDecisions = null;
			gateDecision.nullify();
			fixture.socket.sent = null;
			app.handleWsMessage(fixture.socket.client, command == "seal_draft"
				? format!`{"type":"seal_draft","tid":%d,"base_rev":0,"item_id":"00000000-0000-4000-8000-000000000002","text":"matrix message","image_ids":[],"composer":"","correlation_id":"%s"}`(
					tid, request.correlation_id)
				: toJson(request));
			if (action == A.fork)
				drainNextTicks();
			if (!decision.admitted)
			{
				assert(!entries.length && !handlerDecisions.length, context);
				auto reason = refusalText(decision.refusal.get, action, false);
				bool found;
				auto correlatedWrite = action == A.draft || action == A.configure || action == A.overrides || command == "resume"
					|| command == "set_task_title" || command == "set_ask_user_draft"
					|| command == "set_permission_draft" || command == "set_agent_dialog_draft"
					|| command == "seal_draft"
					|| command == "ask_user_response" || command == "permission_prompt_response"
					|| action == A.send_now || action == A.disk_cleanup || mcpActions.canFind(action);
				foreach (payload; fixture.socket.sent)
				{
					switch (jsonParse!TestPublicationProbe(payload).type)
					{
					case "error":
						auto error = jsonParse!ErrorMessage(payload);
						assert(action != A.send && !correlatedWrite && error.tid == tid
							&& error.message == reason, context ~ ": " ~ payload);
						if (action == A.undo)
							assert(error.operation == "undo_preview" && error.correlation_id == request.correlation_id, context);
						found = true;
						break;
					case "task_write_result":
						auto result = jsonParse!TaskWriteResultMessage(payload);
						assert(correlatedWrite && result.tid == tid && result.error == reason
							&& result.correlation_id == request.correlation_id, context ~ ": " ~ payload);
						found = true;
						break;
					default: break;
					}
				}
				assert(found, context ~ ": " ~ text(fixture.socket.sent));
			}
			else
			{
				assert(entries == [command], context);
				assert(!gateDecision.isNull && gateDecision.get.admitted && gateDecision.get.action == action, context);
				if (isEdit)
				{
					const message = action == A.edit_message;
					auto expectedError = message ? "Message UUID not found in history" : "Seq out of range or no raw source";
					auto replies = fixture.socket.sent.filter!(frame => !jsonParse!TestPublicationProbe(frame).isCatalogUpdate).array;
					assert(replies.length == 1, context ~ ": " ~ text(fixture.socket.sent));
					auto error = jsonParse!ErrorMessage(replies[0]);
					assert(error.type == "error" && error.tid == tid && error.message == expectedError,
						context ~ ": " ~ replies[0]);
				}
				if (action == A.fork || action == A.undo || isEdit)
				{
					assert(handlerDecisions.length == 1, context ~ ": " ~ text(fixture.socket.sent));
					auto handler = handlerDecisions[0];
					auto gate = gateDecision.get;
					assert(handler.admitted && handler.action == action && handler.agent is gate.agent
						&& handler.launchTid == gate.launchTid
						&& handler.sourceProfile == gate.sourceProfile
						&& handler.inPlace == gate.inPlace
						&& handler.destination.history.profile == gate.destination.history.profile, context);
				}
			}
		}
	}

	foreach (driver; [AgentDriver.claude, AgentDriver.codex])
		foreach (mapping; [Mapping.unmapped, Mapping.idle, Mapping.busy])
			foreach (change; [Alias.available, Alias.removed, Alias.unboundRemoved, Alias.pool, Alias.reclassified,
				Alias.profileChanged, Alias.workspaceRemoved, Alias.worktreeConflict,
				Alias.workspaceIneligible, Alias.projectIneligible])
			{
				if ((change == Alias.workspaceRemoved || change == Alias.unboundRemoved)
					&& mapping != Mapping.unmapped)
					continue;
				verify(driver, mapping, change);
			}
	verify(AgentDriver.claude, Mapping.idle, Alias.workspaceRemoved);
	verify(AgentDriver.claude, Mapping.ending, Alias.workspaceRemoved);
	verify(AgentDriver.codex, Mapping.unmapped, Alias.available, true);
	verify(AgentDriver.copilot, Mapping.busy, Alias.available);
	verify(AgentDriver.copilot, Mapping.unmapped, Alias.available);
	verify(AgentDriver.copilot, Mapping.unmapped, Alias.workspaceRemoved);
	verify(AgentDriver.agy, Mapping.idle, Alias.available);
	verify(AgentDriver.agy, Mapping.busy, Alias.available);
	verify(AgentDriver.agy, Mapping.unmapped, Alias.available);
}

@("A newly discovered Claude virtual task publishes pre-init native asks")
unittest
{
	auto scratch = TestDir("virtual-ask");
	auto app = makeResourceTestApp(scratch.path);
	AgentConfig config;
	config.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	app.runtimeState.testConfig.agents["claude"] = config;
	auto owner = createResourceTestOwner(app);
	auto agent = app.taskAgent(owner).agent;
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, `{"type":"assistant","uuid":"70bffad0-15d8-4dee-9cd3-b2d6ee5a12b1","message":{"role":"assistant","id":"msg_ask","content":[{"type":"tool_use","id":"tool_ask","name":"AskUserQuestion","input":{"questions":[{"question":"Choose","options":[]}]}}]}}` ~ "\n");
	auto profile = NativeHistoryProfile(AgentDriver.claude, scratch.path);
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		getTask: &app.lookupTask,
		resolveTaskHistory: (int tid) => TaskHistoryResolution.access(
			HistoryAccess(agent, profile, app.tasks[owner].agentSessionId, path)),
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		broadcastHistoryOperations: (int) {},
		subscribers: (int) => cast(Client[]) null,
	));
	auto resource = TaskResource(TaskResourceKind.claude_pre_undo, "cut");
	auto discovered = app.taskResources.discover(owner, [ResourceDiscovery(resource, title: "Backup")],
		ResourceDiscoveryOrigin.live);
	assert(discovered.length == 1 && resource in discovered);
	auto tid = app.taskResources.testIndex[owner][resource];
	auto task = app.lookupTask(tid);
	app.historyPipeline.ensureHistoryLoaded(tid);
	assert(task.history.isLoaded && !task.history.hasSessionInit);
	bool foundAsk;
	foreach (seq; 0 .. task.history.length)
		foundAsk |= task.history.baseAt(seq).ask.json == `{"questions":[{"question":"Choose","options":[]}]}`;
	assert(foundAsk);
}
