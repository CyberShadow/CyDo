module cydo.server.app_shutdown_lifecycle_test;

version (unittest) import cydo.workflow.history.pipeline : taskDetailsFrameForTest;

version (unittest):

import cydo.foundation.platform.process : ProcessSpec;
import cydo.protocol : TasksListMessage, TaskCatalogUpdatedMessage, TaskUpdatedMessage, TaskCatalogRow;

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
import cydo.protocol : CydoMeta, TaskStateMessage;
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, CompactOperation, CompactionMechanism, ErrorMessage, HistoryOperations, TaskCreatedMessage, TaskCatalogRow, TaskStatus, TaskUpdatedMessage, TasksListMessage, WsMessage;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskCapabilities, TaskDiagnosticEvent, TaskResourceKind,
	TaskDiagnosticSeverity, TaskEventEnvelope, TaskEventSeqEnvelope, historyFrame,
	TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage, TaskSettingsDefaults, TaskSettingsMessage, TranslatedEvent, UnconfirmedUserEventEnvelope, UserMessageConsumedEvent,
	extractContentText, translatedEventAs;
import cydo.agent.process : ExecFailure, SpawnInvocation;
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
	import ae.net.asockets : ConnectionState;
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
import cydo.server.task_list : countTaskListChildren;

@("history broadcast consumes only outer queue operations")
unittest
{
	enum tid = 1;
	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[tid] = TaskData(tid, "local", "/tmp");

	assert(!app.planHistoryBroadcast(tid, TranslatedEvent(
		`{"item_type":"tool_use","input":{"type":"queue/operation"},"type":"item/started"}`, null)).consumeCurrent);
	assert(app.planHistoryBroadcast(tid, TranslatedEvent(
		`{"operation":"enqueue","type":"queue\/operation"}`, null)).consumeCurrent);
}

@("history broadcast recognizes only outer user message echoes")
unittest
{
	enum tid = 1;
	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.runtimeState.testConfig.system_keyword = "SYSTEM";
	app.tasks[tid] = TaskData(tid, "local", "/tmp");
	auto td = &app.tasks[tid];
	td.history.reset(Watermark.none());
	auto reminder = wrapKnownSystemMessage("SYSTEM",
		KnownSystemMessageKind.postCompactionTaskModeReminder, "Task instructions");
	td.reserveNativeSubmission("native-user", true, td.history.generation, "browser-user");
	td.publishNativeSubmissionReceipt("native-user", td.history.generation);

	auto body = `{"uuid":"native-user","pending":false,"text":` ~ toJson(reminder);
	td.compactionReminder.compacted();
	td.compactionReminder.submitted("reminder-nonce", new TurnClaim);
	auto tool = TranslatedEvent(body
		~ `,"item_type":"tool_use","input":{"type":"item/started","item_type":"user_message"},`
		~ `"type":"item/started"}`, null);
	auto toolPlan = app.planHistoryBroadcast(tid, tool);
	assert(toolPlan.currentEvent.translated == tool.translated);
	assert(td.compactionReminder.outstanding == "reminder-nonce");

	import cydo.protocol : translatedEventParses;
	auto before = translatedEventParses;
	auto userPlan = app.planHistoryBroadcast(tid, TranslatedEvent(body
		~ `,"item_type":"user_message","type":"item\/started"}`, null));
	assert(translatedEventParses == before + 1);
	assert(userPlan.localUserProvenance == LocalUserProvenance.registeredLocal);
	assert(translatedEventAs!(App.HistoryBroadcastProbe)(userPlan.currentEvent.translated)
		.correlation_id == "browser-user");
	assert(td.compactionReminder.outstanding == "reminder-nonce");

	td.reserveAppServerAcceptedCorrelation("reminder-nonce", td.history.generation, false);
	app.planHistoryBroadcast(tid, TranslatedEvent(
		`{"type":"item/started","item_type":"user_message","correlation_id":"reminder-nonce"}`, null));
	assert(!td.compactionReminder.owed);
}

@("agent name injection uses the outer session init type")
unittest
{
	import cydo.workflow.history.jsonl_store : injectAgentNameIntoSessionInit;
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.protocol : SessionInitEvent;

	import cydo.protocol : translatedEventParses;
	import std.algorithm : canFind;

	enum tool = `{"item_type":"tool_use","input":{"type":"session/init"},"type":"item/started"}`;
	auto before = translatedEventParses;
	assert(injectAgentNameIntoSessionInit(tool, "configured-agent") is tool);
	assert(translatedEventParses == before + 1);
	before = translatedEventParses;
	assert(injectAgentNameIntoSessionInit(tool, "") is tool);
	assert(translatedEventParses == before);
	assertThrown!AssertError(injectAgentNameIntoSessionInit(
		`{"type":"session/init","session_id":"session-id"`, "configured-agent"));

	auto init = SessionInitEvent.init;
	auto original = toJson(init);
	assert(!original.canFind(`"agent_name"`));
	before = translatedEventParses;
	auto translated = injectAgentNameIntoSessionInit(original, "configured-agent");
	assert(translatedEventParses == before + 1);
	init.agent_name = "configured-agent";
	assert(translatedEventAs!SessionInitEvent(translated) == init);
	assert(injectAgentNameIntoSessionInit(translated, "other-agent") is translated);
}

@("Native undo returns sealed sends and refuses internal delivery")
unittest
{
	import std.algorithm : canFind;

	auto scratch = TestDir("undo-seal");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto ws = fixture.socket;
	auto target = fixture.session;
	app.tasks[tid].beginConfirmedNativeUndo((int) {});

	// The outbox returns seals refused by native undo, whether idle or during a turn.
	import cydo.foundation.testing : drainNextTicks;
	auto first = testSealDraft(app, tid, "idle send", "00000000-0000-4000-8000-000000000020");
	app.handleWsMessage(ws.client, toJson(first));
	drainNextTicks();
	app.tasks[tid].observeTurn();
	auto second = testSealDraft(app, tid, "active send", "00000000-0000-4000-8000-000000000021");
	app.handleWsMessage(ws.client, toJson(second));
	drainNextTicks();
	auto returns = testOutboxReturns(ws.sent);
	assert(returns.length == 2);
	foreach (update; returns)
		assert(update.reason.canFind("in progress"));

	// The delivery funnel also reports undo refusal to internal callers.
	const beforeFunnel = ws.sent.length;

	string[] funnelRefusals;
	foreach (text; ["internal", "queued before undo"])
		app.sendPreparedTaskMessage(tid, target, app.tasks[tid].claimTurn(TurnPurpose.mainWork), [ContentBlock("text", text)])
			.then((SubmissionOutcome outcome) {
				assert(outcome.rejection !is null);
				funnelRefusals ~= outcome.rejection.msg;
			}).ignoreResult();
	drainNextTicks();
	assert(funnelRefusals.length == 2 && funnelRefusals[0].canFind("not sent")
		&& funnelRefusals[1].canFind("not sent"),
		"Refused funnel delivery must report native rejection");
	assert(ws.sent.length == beforeFunnel, "Funnel refusal must not emit a socket error");

	app.tasks[tid].markNativeUndoUnverified((int) {});
	auto third = testSealDraft(app, tid, "unverified send", "00000000-0000-4000-8000-000000000001");
	app.handleWsMessage(ws.client, toJson(third));
	drainNextTicks();
	returns = testOutboxReturns(ws.sent[beforeFunnel .. $]);
	assert(returns.length == 1 && returns[0].reason.canFind("may already have changed or lost history")
		&& returns[0].reason.canFind("blocked only in this running CyDo process"));
}

@("Shutdown keeps MCP and tool calls open until a runner session exits")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.workflow.sessions.task_runner : withShutdownTestSession;

	withShutdownTestApp((App app) {
		auto mcp = cast(ShutdownTestMcpServer) app.transport.mcpServer;
		auto pending = new ToolCallCancellation;
		app.liveToolCalls.openTask(1);
		app.liveToolCalls.register(1, "pending", pending);
		assert(!pending.cancelled);

		withShutdownTestSession((TaskSessionRunner runner) {
			app.taskSessionRunner = runner;
			app.shutdown();
			drainNextTicks();
			assert(!pending.cancelled && mcp.closes == 0);
			socketManager.loop();
			assert(runner.sessionForTask(1) is null);
			assert(pending.cancelled && mcp.closes == 1);
		});

		auto late = new ToolCallCancellation;
		app.liveToolCalls.openTask(2);
		app.liveToolCalls.register(2, "late", late);
		assert(late.cancelled);
	});
}

version (linux)
@("Shutdown discards an in-flight config reload without publishing it")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.config : configPath;
	import cydo.runtime.image.converter : UnavailableHeicConverter;
	import cydo.runtime.launch.agent_scope : AgentScopeProbeRequest;
	import cydo.server.runtime_state : AgentScopeProbeOutcome;
	import cydo.web.client_hub : addTestClient;
	import std.file : mkdir, write;
	import std.path : buildPath;

	@JSONPartial static struct FrameHeader { string type; }

	withShutdownTestApp((App app) {
		enum original = "workspaces: {}\n";
		auto path = configPath(app.configDir);
		write(path, original);
		app.runtimeState.loadConfig();
		app.runtimeState.createAgents();
		app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
		app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost.init);
		auto definitions = buildPath(app.configDir, "task-types.yaml");
		write(definitions, "task_types: {}\n");
		mkdir(buildPath(app.configDir, "prompts"));
		write(buildPath(app.configDir, "prompts", "blank.md"), "Blank prompt\n");
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, app.configDir, definitions,
			name => agentLeaves(app.config, name));

		auto accepted = app.config;
		app.notices.reportLoadFailure("config", "config.yaml was not reloaded", "Previous rejection", true);
		auto notices = app.notices.listMessage();

		auto pending = new Promise!AgentScopeProbeOutcome;
		size_t probes;
		app.runtimeState.testRunProbe((immutable AgentScopeProbeRequest request) {
			++probes;
			return pending;
		});
		write(path, original ~ "system_keyword: CANDIDATE\n");
		app.configWatcher.start(app.config.ui.custom_css.path);
		app.runtimeState.requestReload();
		drainNextTicks();
		assert(probes == 1 && app.config == accepted);

		app.shutdown();
		// Shutdown disconnects existing clients. Observe any broadcasts from the late completion.
		auto observer = new TestWebSocket;
		addTestClient(app.clientHub, observer);
		scope (exit) observer.disconnectIfConnected();
		pending.fulfill(AgentScopeProbeOutcome.init);
		drainNextTicks();

		assert(app.config == accepted);
		assert(app.notices.listMessage() == notices);
		foreach (frame; observer.sent)
		{
			auto type = jsonParse!FrameHeader(frame).type;
			assert(type != "notices_list" && type != "agents_list", frame);
		}
	});
}

private enum CopilotShutdownCase
{
	completedTurn, persistedPrompt, pendingRead, failedRead,
	pingError, protocolMismatch, malformedPing, stdoutLoss, replyRace,
}

@("Shutdown retains SDK-confirmed Copilot history after deferred SDK exit")
unittest
{
	checkCopilotHistoryOnShutdown(CopilotShutdownCase.completedTurn);
}

@("Shutdown confirms a saved Copilot prompt whose live echo was never delivered")
unittest
{
	checkCopilotHistoryOnShutdown(CopilotShutdownCase.persistedPrompt);
}

@("Forced shutdown kills a pending Copilot persistence reader and completes the drain")
unittest
{
	checkCopilotHistoryOnShutdown(CopilotShutdownCase.pendingRead);
}

@("Shutdown reaps a failed Copilot persistence reader without a second signal")
unittest
{
	checkCopilotHistoryOnShutdown(CopilotShutdownCase.failedRead);
}

@("Shutdown reaps a Copilot persistence reader that rejects ping")
unittest
{
	checkCopilotHistoryOnShutdown(CopilotShutdownCase.pingError);
}

@("Shutdown reaps a Copilot persistence reader with an unsupported protocol")
unittest
{
	checkCopilotHistoryOnShutdown(CopilotShutdownCase.protocolMismatch);
}

@("Shutdown reaps a Copilot persistence reader with a malformed ping reply")
unittest
{
	checkCopilotHistoryOnShutdown(CopilotShutdownCase.malformedPing);
}

@("Shutdown reaps a Copilot persistence reader that loses stdout during startup")
unittest
{
	checkCopilotHistoryOnShutdown(CopilotShutdownCase.stdoutLoss);
}

@("Shutdown retains a Copilot persistence reply written immediately before reader death")
unittest
{
	checkCopilotHistoryOnShutdown(CopilotShutdownCase.replyRace);
}

private void checkCopilotHistoryOnShutdown(CopilotShutdownCase scenario)
{
	import cydo.agent.drivers.copilot : CopilotAgent, CopilotSession;
	import cydo.agent.process : SpawnInvocation, liveAgentProcesses;
	import cydo.agent.sdk : SdkProcess;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	withShutdownTestApp((App app) {
		auto scratch = TestDir("copilot-shutdown-history");
		app.persistence = Persistence(":memory:", Durability.fast);
		app.initializeDraftImageService();
		auto tid = app.persistence.createTask();
		app.tasks[tid] = TaskData(tid, "local", scratch.path);
		app.derivedTextJobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int id) => id in app.tasks,
			snapshotTaskIds: () => app.tasks.keys,
		));
		auto task = tid in app.tasks;
		task.agentName = "copilot";
		task.status = TaskStatus.active;
		task.firstSubmissionAccepted = true;
		task.history.reset(Watermark.none());

		auto agent = new CopilotAgent;
		agent.setSystemKeyword("SYSTEM");
		auto profile = NativeHistoryProfile(AgentDriver.copilot, scratch.path);
		auto bundled = repositoryTestPath("defs");
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, bundled,
			buildPath(bundled, "task-types.yaml"), (string name) => [name]);
		app.taskTypeCatalog.reloadGlobal();
		app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: scratch.path)];
		string nativeId = scenario == CopilotShutdownCase.completedTurn ? "live-copilot-session" : null;
		void delegate(string) verifyIdWrite;
		TaskSessionRunnerHost host = TaskSessionRunnerHost(
			getTask: (int id) => id in app.tasks,
			taskTypeCatalog: app.taskTypeCatalog,
			currentConfig: () => &app.runtimeState.testConfig(),
			hasLiveBatchOwner: (int id) => false,
			pump: (int id) => true,
			setAgentSessionId: (int id, string sessionId) {
				if (verifyIdWrite)
					verifyIdWrite(sessionId);
				assert(id == tid && sessionId == nativeId);
				app.persistence.setAgentSessionId(id, sessionId);
				if (scenario == CopilotShutdownCase.completedTurn)
					onNextTick(socketManager, &app.shutdown);
			});
		configureControllableSessionHost(host, agent);
		host.shuttingDown = () => app.shuttingDown;
		void delegate(TranslatedEvent) observe;
		host.broadcastTask = (int id, TranslatedEvent event) {
			if (observe)
				observe(event);
		};
		auto runner = makeTestTaskSessionRunner(host);
		app.taskSessionRunner = runner;
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));

		auto mcp = cast(ShutdownTestMcpServer) app.transport.mcpServer;
		if (scenario != CopilotShutdownCase.completedTurn)
		{
			checkCopilotColdReaderOnShutdown(app, runner, agent, profile, tid, scratch.path,
				(string id) { nativeId = id; }, verifyIdWrite, observe, scenario);
			return;
		}
		bool sdkExited, drainedBeforeMcpClose;

		auto sdk = new SdkProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c", q"SCRIPT
trap 'exit 0' TERM
recv() {
  IFS= read -r header || exit 1
  IFS= read -r blank || exit 1
  size=${header#Content-Length: }
  size=${size%?}
  head -c "$size"
}
send() {
  printf 'Content-Length: %d\r\n\r\n%s' "${#1}" "$1"
}
case "$(recv)" in *'"method":"ping"'*) ;; *) exit 2 ;; esac
send '{"jsonrpc":"2.0","id":1,"result":{"message":"ready","timestamp":"2026-07-24T00:00:00Z","protocolVersion":4}}'
case "$(recv)" in *'"method":"session.send"'*) ;; *) exit 3 ;; esac
send '{"jsonrpc":"2.0","id":2,"result":{"messageId":"written"}}'
send '{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"live-copilot-session","event":{"type":"user.message","id":"first","timestamp":"2026-07-24T00:00:00Z","data":{"content":"first prompt","messageId":"written"}}}}'
send '{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"live-copilot-session","event":{"type":"session.idle","id":"idle","parentId":"first","ephemeral":true,"timestamp":"2026-07-24T00:00:01Z","data":{}}}}'
case "$(recv)" in *'"method":"sessions.readPersistedEvents"'*) ;; *) exit 4 ;; esac
send '{"jsonrpc":"2.0","id":3,"result":{"cursorStatus":"ok","events":[{"type":"user.message","id":"first","timestamp":"2026-07-24T00:00:00Z","data":{"content":"first prompt","messageId":"written"}}]}}'
while IFS= read -r line; do :; done
SCRIPT"]), null, null, "copilot-shutdown", {
			assert(liveAgentProcesses().length == 0 && runner.sessionForTask(tid) !is null);
			assert(task.agentSessionId == nativeId);
			sdkExited = true;
		});
		auto session = new CopilotSession(sdk, nativeId, "model", scratch.path);
		__traits(getMember, session, "currentModel_") = "model";
		__traits(getMember, session, "visionModels_") = ["model": true];
		sdk.registerSession(nativeId, session);
		runner.installControllableSession(tid, session, agent, profile, "");
		auto controlListener = __traits(getMember, app.controlServer, "server");
		auto guard = HangGuard("Copilot shutdown history drain", {
			controlListener.close();
			sdk.kill();
		});
		scope (exit) guard.cancel();
		mcp.onClose = {
			assert(liveAgentProcesses().length == 0);
			assert(!app.taskList.publisher.hasPending);
			drainedBeforeMcpClose = runner.sessionForTask(tid) is null
				&& task.agentSessionId == nativeId;
			guard.cancel();
		};
		sdk.onReady({
			assert(task.agentSessionId.length == 0);
			session.onSessionStarted("model", scratch.path);
			session.sendMessage([ContentBlock("text", "first prompt")], "nonce")
				.except((Exception error) { assert(guard.fired(), error.msg); }).ignoreResult();
		}, (Exception e) { assert(guard.fired(), e.msg); });
		socketManager.loop();
		guard.assertNotFired();

		assert(sdkExited);
		assert(task.agentSessionId == nativeId, "Shutdown lost the confirmed Copilot session");
		assert(app.persistence.loadTasks()[0].agentSessionId == nativeId);
		assert(task.status == TaskStatus.active);
		assert(drainedBeforeMcpClose && mcp.closes == 1);
	});
}

private void checkCopilotColdReaderOnShutdown(App app, TaskSessionRunner runner,
	CopilotAgent agent, NativeHistoryProfile profile, int tid, string root, void delegate(string) setNativeId,
	ref void delegate(string) verifyIdWrite, ref void delegate(TranslatedEvent) observe, CopilotShutdownCase scenario)
{
	import core.stdc.errno : errno, ESRCH;
	import core.sys.posix.signal : kill;
	import core.sys.posix.sys.stat : chmod;
	import core.time : msecs;
	import std.exception : errnoEnforce;
	import std.file : readText;
	import std.string : toStringz;
	import cydo.agent.drivers.copilot : CopilotSession, copilotFirstPromptReplyForTest;
	import cydo.foundation.testing : HangGuard;
	import cydo.protocol : translatedEventHead;

	auto executable = buildPath(root, "copilot");
	auto originalExit = executable ~ ".original-exit";
	auto readerReady = executable ~ ".reader-ready";
	auto readerRequest = executable ~ ".reader-request";
	auto triggerFault = executable ~ ".trigger-fault";
	auto release = executable ~ ".release";
	const startupFault = scenario == CopilotShutdownCase.pingError
		|| scenario == CopilotShutdownCase.protocolMismatch
		|| scenario == CopilotShutdownCase.malformedPing
		|| scenario == CopilotShutdownCase.stdoutLoss;
	write(executable ~ ".scenario", scenario.to!string);
	write(executable, "#!" ~ resolveExecutablePath("node", null) ~ "\n" ~ q"JS
const assert = require("node:assert/strict");
const fs = require("node:fs");
const { dirname, join } = require("node:path");
const executable = process.argv[1];
assert.deepEqual(process.argv.slice(2), ["--headless", "--no-auto-update", "--stdio"]);
const reader = fs.existsSync(executable + ".original-exit");
const scenario = fs.readFileSync(executable + ".scenario", "utf8");
const startupFault = ["pingError", "protocolMismatch", "malformedPing", "stdoutLoss"].includes(scenario);
const methods = reader
  ? ["ping", "sessions.readPersistedEvents"]
  : ["ping", "auth.getStatus", "session.create", "models.list", "session.send"];
let id, sequence = 0, buffer = Buffer.alloc(0);
const first = {
  type: "user.message", id: "first", timestamp: "2026-07-24T00:00:00Z",
  data: { content: "first prompt", messageId: "written" },
};
if (reader) {
  const prior = JSON.parse(fs.readFileSync(executable + ".original-exit"));
  assert.throws(() => process.kill(prior.pid, 0), { code: "ESRCH" });
  id = prior.id;
  fs.writeFileSync(executable + ".reader-pid", String(process.pid));
  fs.renameSync(executable + ".reader-pid", executable + ".reader-ready");
  // Keep the host alive even after it loses a pipe or receives stdin EOF.
  setInterval(() => {}, 1000);
} else {
  process.on("SIGTERM", () => {
    assert.equal(sequence, methods.length);
    fs.writeFileSync(executable + ".original-exit", JSON.stringify({ pid: process.pid, id }));
    process.exit(0);
  });
}
function send(message) {
  const body = JSON.stringify({ jsonrpc: "2.0", ...message });
  fs.writeSync(1, `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`);
}
process.stdin.on("data", chunk => {
  buffer = Buffer.concat([buffer, chunk]);
  while (buffer.length) {
    const headerEnd = buffer.indexOf("\r\n\r\n");
    if (headerEnd < 0) return;
    const length = Number(buffer.subarray(0, headerEnd).toString().split(":")[1]);
    const start = headerEnd + 4;
    if (buffer.length < start + length) return;
    const request = JSON.parse(buffer.subarray(start, start + length));
    buffer = buffer.subarray(start + length);
    assert.equal(request.method, methods[sequence++]);
    const reply = result => send({ id: request.id, result });
    switch (request.method) {
      case "ping":
        if (reader && startupFault) {
          const fault = setInterval(() => {
            if (!fs.existsSync(executable + ".trigger-fault")) return;
            clearInterval(fault);
            assert.equal(sequence, 1);
            fs.renameSync(executable + ".trigger-fault", executable + ".fault-entered");
            switch (scenario) {
              case "pingError":
                send({ id: request.id, error: { code: -32603, message: "ping refused" } });
                break;
              case "protocolMismatch":
                reply({ message: "ready", protocolVersion: 3 });
                break;
              case "malformedPing":
                reply("not an object");
                break;
              case "stdoutLoss":
                fs.closeSync(1);
                break;
            }
          }, 10);
        } else {
          reply({ message: "ready", protocolVersion: 4 });
        }
        break;
      case "auth.getStatus":
        reply({ isAuthenticated: true, login: "test" });
        break;
      case "session.create":
        id = request.params.sessionId;
        assert.ok(id);
        fs.mkdirSync(join(dirname(executable), "session-state", id), { recursive: true });
        reply({ sessionId: id });
        break;
      case "models.list":
        assert.deepEqual(request.params, {});
        reply({ models: [] });
        break;
      case "session.send":
        assert.equal(request.params.sessionId, id);
        assert.equal(request.params.prompt, "first prompt");
        reply({ messageId: "written" });
        break;
      case "sessions.readPersistedEvents": {
        assert.equal(request.params.sessionId, id);
        fs.writeFileSync(executable + ".reader-request", "");
        const operation = setInterval(() => {
          if (!fs.existsSync(executable + ".release")) return;
          clearInterval(operation);
          assert.equal(sequence, methods.length);
          if (scenario === "failedRead")
            send({ id: request.id, error: { code: -32603, message: "journal unavailable" } });
          else
            reply({ cursorStatus: "ok", events: [first] });
          if (scenario === "replyRace")
            process.kill(process.pid, "SIGKILL");
        }, 10);
        break;
      }
    }
  }
});
process.stdin.on("end", () => {
  if (!reader) {
    // Stay mid-turn until the app's cooperative stop signal arrives.
    setInterval(() => {}, 1000);
  }
});
JS");
	errnoEnforce(chmod(executable.toStringz, 448) == 0);

	auto task = tid in app.tasks;
	auto mcp = cast(ShutdownTestMcpServer) app.transport.mcpServer;
	auto session = cast(CopilotSession) agent.createSession(tid, "", ProcessLaunch(
		nativeHistoryProfile: profile, core: ProcessSpec(cwd: root), executablePath: executable),
		SessionConfig(model: "model"));
	runner.installControllableSession(tid, session, agent, profile, "");

	auto controlListener = __traits(getMember, app.controlServer, "server");
	TimerTask poll;
	int readerPid;
	auto guard = HangGuard("Copilot cold reader and shutdown drain (" ~ scenario.to!string ~ ")", {
		if (poll !is null && poll.isWaiting)
			poll.cancel();
		controlListener.close();
		if (!app.shuttingDown)
			app.shutdown();
		app.forceKillAgents();
		write(release, "");
	});
	scope (exit)
	{
		guard.cancel();
		if (poll !is null && poll.isWaiting)
			poll.cancel();
	}

	const expectsId = scenario == CopilotShutdownCase.persistedPrompt || scenario == CopilotShutdownCase.replyRace;
	const readerObserved = startupFault ? "reader spawned" : "reader pending";
	bool rejected;
	string nativeId;
	string[] order;
	observe = (TranslatedEvent event) {
		auto head = translatedEventHead(event.translated);
		assert(head.type != "turn/result" && head.item_type != "user_message",
			"Fixture delivered the first echo or completed the turn before shutdown");
	};
	verifyIdWrite = (string id) {
		assert(expectsId);
		assert(readerPid > 0 && kill(readerPid, 0) == -1 && errno == ESRCH,
			"The reader must exit before the task records the ID");
		assert(runner.sessionForTask(tid) !is null && mcp.closes == 0);
		@JSONPartial static struct Prior { string id; }
		nativeId = jsonParse!Prior(readText(originalExit)).id;
		assert(id == nativeId);
		setNativeId(nativeId);
		order ~= "ID write";
	};
	mcp.onClose = {
		if (guard.fired())
			return;
		assert(order == (expectsId ? [readerObserved, "ID write"] : [readerObserved]));
		assert(readerPid > 0 && kill(readerPid, 0) == -1 && errno == ESRCH);
		assert(runner.sessionForTask(tid) is null && liveAgentProcesses().length == 0);
		assert(task.agentSessionId == nativeId && task.status == TaskStatus.active);
		assert(app.persistence.loadTasks()[0].agentSessionId == nativeId);
		order ~= "MCP close";
		guard.cancel();
	};
	poll = setInterval({
		if (!app.shuttingDown)
		{
			if (copilotFirstPromptReplyForTest(session) != "written")
				return;
			assert(!rejected && liveAgentProcesses().length == 1 && task.agentSessionId.length == 0);
			app.shutdown();
			return;
		}
		if (!exists(startupFault ? readerReady : readerRequest))
			return;
		poll.cancel();
		readerPid = readText(readerReady).to!int;
		assert(liveAgentProcesses().length == 1);
		assert(kill(readerPid, 0) == 0);
		assert(task.agentSessionId.length == 0 && app.persistence.loadTasks()[0].agentSessionId.length == 0);
		assert(runner.sessionForTask(tid) !is null && mcp.closes == 0);
		order ~= readerObserved;
		if (startupFault)
			write(triggerFault, "");
		else if (scenario == CopilotShutdownCase.pendingRead)
			app.forceKillAgents();
		else
			write(release, "");
	}, 10.msecs);

	session.sendMessage([ContentBlock("text", "first prompt")], "nonce")
		.then((AgentSubmissionReceipt) { assert(false, "Fixture never sends a live echo"); },
			(Exception error) {
				assert(app.shuttingDown || guard.fired(), error.msg);
				rejected = true;
			}).ignoreResult();
	socketManager.loop();
	guard.assertNotFired();
	assert(rejected);
	assert(!startupFault || (exists(executable ~ ".fault-entered") && !exists(release)));
	assert(order == (expectsId ? [readerObserved, "ID write", "MCP close"]
		: [readerObserved, "MCP close"]) && mcp.closes == 1);
}

@("Shutdown rejects ordinary SDK launches after closing the agent process registry")
unittest
{
	import cydo.agent.process : SpawnInvocation;
	import cydo.agent.sdk : SdkProcess;

	withShutdownTestApp((App app) {
		app.shutdown();
		auto error = collectException(new SdkProcess(
			SpawnInvocation.wrappedForTest([], ["sh", "-c", "exit 0"]), null, null, "late-sdk"));
		socketManager.loop();
		assert(error !is null && error.msg == "agent spawn during shutdown");
	});
}

@("A Copilot SDK with a lost transport keeps MCP open until it exits")
unittest
{
	import ae.sys.timing : TimerTask, setInterval;
	import cydo.foundation.testing : HangGuard;
	import core.time : msecs;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.sdk : SdkProcess;
	import cydo.agent.process : FixtureProcessCleanup;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto disconnect = buildPath(root, "disconnect");
	auto release = buildPath(root, "release");
	withShutdownTestApp((App app) {
		auto mcp = cast(ShutdownTestMcpServer) app.transport.mcpServer;
		auto sdk = new SdkProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c", q"SCRIPT
read -r header
payload='{"jsonrpc":"2.0","id":1,"result":{"message":"health check","timestamp":"2026-07-24T00:00:00Z","protocolVersion":4}}'
printf 'Content-Length: %d\r\n\r\n%s' "${#payload}" "$payload"
while ! test -f "$1"; do sleep 0.02; done
exec 1>&-
while ! test -f "$2"; do sleep 0.02; done
SCRIPT", "shutdown-sdk", disconnect, release]), null, root, "shutdown-sdk");
		Exception readinessError;
		bool startedShutdown;
		bool openAtShutdown;
		bool openBeforeRelease;
		TimerTask poll;
		auto process = __traits(getMember, sdk, "process").value;
		auto fixture = new FixtureProcessCleanup(process, descendants: true);
		auto controlListener = __traits(getMember, app.controlServer, "server");
		auto acceptor = __traits(getMember, controlListener, "acceptor");
		auto guard = HangGuard("SDK exit and MCP close after transport loss", {
			if (poll !is null && poll.isWaiting)
				poll.cancel();
			controlListener.close();
			fixture.kill();
		});
		scope (exit)
		{
			// A stalled finishShutdown may leave its daemon log timer scheduled.
			if (app.shutdownLogTimer !is null && app.shutdownLogTimer.isWaiting)
				app.shutdownLogTimer.cancel();
			guard.cancel();
		}
		string[] completion;
		bool childExited, mcpClosed;
		void cancelAfterShutdown()
		{
			if (childExited && mcpClosed && !poll.isWaiting && !acceptor.isListening)
				guard.cancel();
		}
		auto sdkExit = process.onExit;
		process.onExit = (int status) {
			childExited = true;
			completion ~= "child exit";
			sdkExit(status);
			cancelAfterShutdown();
		};
		mcp.onClose = {
			mcpClosed = true;
			completion ~= "MCP close";
			cancelAfterShutdown();
		};
		sdk.onReady({ write(disconnect, ""); }, (Exception e) { readinessError = e; });
		poll = setInterval({
			if (sdk.state != SdkProcess.State.retiring)
				return;
			poll.cancel();
			startedShutdown = true;
			app.shutdown();
			openAtShutdown = mcp.closes == 0;
			onNextTick(socketManager, {
				openBeforeRelease = mcp.closes == 0;
				write(release, "");
			});
		}, 10.msecs);
		socketManager.loop();
		guard.assertNotFired();
		assert(readinessError is null, readinessError is null ? "" : readinessError.msg);
		assert(completion == ["child exit", "MCP close"]);
		assert(openAtShutdown && openBeforeRelease);
		assert(startedShutdown && sdk.state == SdkProcess.State.dead && mcp.closes == 1);
	});
}

@("Forced shutdown kills a live child before closing MCP")
unittest
{
	import cydo.foundation.testing : HangGuard;
	import core.sys.posix.signal : SIGKILL;
	import core.sys.posix.unistd : getpid;
	import std.algorithm : filter, startsWith;
	import std.string : indexOf;
	import std.array : array;
	import std.format : format;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import cydo.agent.process : AgentProcess, DiagnosticTestLogger, FixtureProcessCleanup;

	withShutdownTestApp((App app) {
		auto previousLog = stdThreadLocalLog;
		scope (exit) stdThreadLocalLog = previousLog;
		auto log = new DiagnosticTestLogger(LogLevel.info);
		stdThreadLocalLog = log;

		auto mcp = cast(ShutdownTestMcpServer) app.transport.mcpServer;
		auto child = new AgentProcess(["sh", "-c",
			`trap "" TERM; echo ready; exec sleep 600 </dev/null`]);
		auto pid = child.processId.processID;
		auto fixture = new FixtureProcessCleanup(child);
		auto controlListener = __traits(getMember, app.controlServer, "server");
		auto acceptor = __traits(getMember, controlListener, "acceptor");
		auto guard = HangGuard("forced shutdown child exit and MCP close", {
			controlListener.close();
			fixture.kill();
		});
		scope (exit)
		{
			// A stalled finishShutdown may leave its daemon log timer scheduled.
			if (app.shutdownLogTimer !is null && app.shutdownLogTimer.isWaiting)
				app.shutdownLogTimer.cancel();
			guard.cancel();
		}
		string[] completion;
		bool childExited, mcpClosed;
		void cancelAfterShutdown()
		{
			if (childExited && mcpClosed && !acceptor.isListening)
				guard.cancel();
		}
		mcp.onClose = {
			mcpClosed = true;
			completion ~= "MCP close";
			cancelAfterShutdown();
		};
		bool shutdownAtExit;
		bool openAtShutdown, openAfterKill;
		string[] output;
		int[] statuses;
		child.onStdoutLine = (string line) {
			if (guard.fired())
				return;
			output ~= line;
			app.shutdown();
			openAtShutdown = !child.exited && mcp.closes == 0 && app.shutdownLogTimer.isWaiting;
			app.logWaitingForAgents();
			app.forceKillAgents();
			openAfterKill = mcp.closes == 0;
		};
		child.onExit = (int status) {
			shutdownAtExit = app.shuttingDown && mcp.closes == 0;
			childExited = true;
			completion ~= "child exit";
			statuses ~= status;
			cancelAfterShutdown();
		};
		socketManager.loop();
		guard.assertNotFired();
		assert(completion == ["child exit", "MCP close"]);
		assert(output == ["ready"] && openAtShutdown && openAfterKill && shutdownAtExit);
		assert(statuses == [-SIGKILL] && mcp.closes == 1);
		assert(app.shutdownLogTimer is null || !app.shutdownLogTimer.isWaiting);

		enum waiting = "waiting for 1 agent processes: ";
		enum forcing = "forcing shutdown with SIGKILL for 1 agent processes: ";
		auto lines = log.messages.filter!(msg => msg.startsWith("waiting for ", "forcing shutdown ", "signal ")).array;
		assert(lines.length == 3, format("%s", lines));
		assert(lines[0].startsWith(waiting ~ format("sh (pid %s, age ", pid)), lines[0]);
		assert(lines[1].startsWith(forcing ~ format("sh (pid %s, age ", pid)), lines[1]);
		enum snapshot = "reaped no, exec status settled, stdout EOF no, stderr EOF no, input closed no, os state ";
		auto parentAndGroup = format(" ppid %s pgrp %s)", getpid(), pid);
		foreach (line; lines[0 .. 2])
		{
			auto state = line.indexOf(snapshot);
			assert(state >= 0, line);
			assert(line[state + snapshot.length + 1 .. $].startsWith(parentAndGroup), line);
		}
		assert(lines[2] == format("signal SIGKILL to sh pid %s", pid), lines[2]);
	});
}

// A windowed history request must survive the generic WebSocket message parse.
unittest
{
	import cydo.protocol : TaskHistoryStartMessage, TaskHistoryEndMessage;
	import cydo.workflow.history.native_history : DriverHistoryTestAgent;

	enum tid = 74;
	auto scratch = TestDir("a");
	auto app = new App(buildPath(scratch.path, "config"));
	app.tasks[tid] = TaskData(tid, "local", scratch.path);
	auto task = tid in app.tasks;
	task.history.reset(Watermark.none());
	enum user = `{"type":"item/started","item_type":"user_message"}`;
	enum stop = `{"type":"turn/stop"}`;
	string[] frames;
	foreach (seq, event; [user, stop, user, stop, user, stop])
	{
		auto stored = toJson(TaskEventEnvelope(tid, cast(long) seq, JSONFragment(event)));
		task.history.appendLive(Data(stored.representation), null);
		frames ~= toJson(historyFrame(tid, seq, cast(long) seq, JSONFragment(event), task.history.baseAt(seq)));
	}
	auto agent = new DriverHistoryTestAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, "/unused-profile"), "driver-session");
	Promise!DriverHistory read;
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		getTask: (int taskId) => taskId in app.tasks,
		resolveTaskHistory: (int taskId) => task.history.isDriverServed
			? TaskHistoryResolution.access(access) : TaskHistoryResolution.noSession(),
		loadDriverHistory: (int taskId, HistoryAccess resolved) => read,
		broadcastHistoryOperations: (int taskId) {},
		historyOperations: (int taskId, Agent historyAgent) => HistoryOperations.init,
		normalizeKnownSystemMessageMeta: (string event, int taskId) => event,
		taskState: (int tid) => TaskStateMessage(tid: tid),
		subscribe: (Client ws, int taskId, Nullable!HistoryOperations operations, ulong generation) {},
		lastHistoryDelivery: &app.clientHub.lastHistoryDelivery,
		recordHistoryDelivery: &app.clientHub.recordHistoryDelivery,
	));
	auto socket = new TestWebSocket;
	scope(exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	app.clientHub.subscribe(socket.client, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);

	app.handleWsMessage(socket.client, `{"type":"request_history","tid":74,"max_events":2,"start_before":4}`);

	assert(socket.sent.length == 8);
	auto header = jsonParse!TaskHistoryStartMessage(socket.sent[1]);
	assert(header.type == "task_history_start" && header.tid == tid);
	assert(header.window_start == 2 && header.history_length == 6 && header.total == 4);
	assert(socket.sent[2 .. $ - 2] == frames[2 .. $]);
	assert(socket.sent[$ - 1] == toJson(TaskHistoryEndMessage("task_history_end", tid)));

	socket.sent.length = 0;
	app.handleWsMessage(socket.client, `{"type":"request_history","tid":74,"max_events":2,"start_before":7}`);
	assert(socket.sent.length == 2);
	auto error = jsonParse!ErrorMessage(socket.sent[1]);
	assert(error.type == "error" && error.tid == tid && error.operation == "request_history");
	assert(error.message == "History start_before exceeds history length");
	assert(app.clientHub.isSubscribed(socket.client, tid));

	auto fresh = new TestWebSocket;
	scope(exit) fresh.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, fresh);
	enum outside = `{"type":"request_history","tid":74,"max_events":2,"start_before":7}`;
	app.handleWsMessage(fresh.client, outside);
	assert(fresh.sent.length == 2);
	auto freshError = jsonParse!ErrorMessage(fresh.sent[1]);
	assert(freshError.tid == tid && freshError.operation == "request_history");
	assert(freshError.message == "History start_before exceeds history length");

	fresh.sent.length = 0;
	socket.sent.length = 0;
	task.history.reset(Watermark.driverServed());
	read = new Promise!DriverHistory;
	app.handleWsMessage(socket.client, `{"type":"request_history","tid":74,"max_events":2}`);
	app.handleWsMessage(fresh.client, outside);
	assert(fresh.sent.length == 0 && socket.sent.length == 0);
	read.fulfill(DriverHistory([TranslatedEvent(user, "fresh")], 0));
	drainNextTicks();
	assert(socket.sent.length == 5 && fresh.sent.length == 2);
	assert(jsonParse!TaskHistoryEndMessage(socket.sent[$ - 1]).type == "task_history_end");
	assert(jsonParse!ErrorMessage(fresh.sent[1]) == freshError);

	// Malformed requests fail before joining an outstanding driver read.
	import std.exception : assertThrown;
	app.clientHub.unsubscribeAll(tid);
	foreach (invalid; [
		`{"type":"request_history","tid":74,"max_events":-1}`,
		`{"type":"request_history","tid":74,"start_before":-1}`,
		`{"type":"request_history","tid":74,"max_events":"bad"}`,
		`{"type":"request_history","tid":74,"start_before":"bad"}`,
		`{"type":"request_history","tid":74,"max_events":1.5}`,
		`{"type":"request_history","tid":74,"start_before":1.5}`,
	])
	{
		socket.sent.length = 0;
		task.history.reset(Watermark.driverServed());
		read = new Promise!DriverHistory;
		app.handleWsMessage(socket.client, `{"type":"request_history","tid":74,"max_events":2}`);
		assertThrown(app.handleWsMessage(socket.client, invalid));
		assert(socket.sent.length == 0);

		read.fulfill(DriverHistory([], 0));
		drainNextTicks();
		assert(socket.sent.length == 4, "Expected only the earlier history bundle: " ~ invalid);
		header = jsonParse!TaskHistoryStartMessage(socket.sent[1]);
		assert(header.type == "task_history_start" && header.tid == tid && header.total == 0);
		assert(socket.sent[3] == toJson(TaskHistoryEndMessage("task_history_end", tid)));
	}
}

@("Task snapshots, updates and reloads handle directory failure rows 7, 9, 12 and 15")
unittest
{
	import std.file : remove;
	import std.logger : sharedLog;
	import cydo.runtime.config : configPath;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.web.transport : WebSocketFeed;
	import cydo.runtime.image.converter : UnavailableHeicConverter;
	import cydo.workflow.discovery.service : WorkspaceDiscoveryJob, WorkspaceDiscoveryOutcome;

	@JSONPartial static struct FrameHeader { string type; }

	auto defsScratch = TestDir("a");
	auto defs = buildPath(defsScratch.path, "cydo-app-websocket-snapshot");
	mkdirRecurse(buildPath(defs, "prompts"));
	scope (exit) rmdirRecurse(defs);
	auto definitions = buildPath(defs, "task-types.yaml");
	write(definitions, "task_types: {}\n");
	write(buildPath(defs, "prompts", "blank.md"), "Blank prompt\n");

	auto app = new App(buildPath(defsScratch.path, "config"));
	mkdirRecurse(app.configDir);
	auto templateBase = buildPath(defsScratch.path, "task-dir-base");
	write(templateBase, buildPath(defsScratch.path, "tasks"));
	app.taskDirTemplate = parsePromptTemplateText(`{{ read_file("` ~ templateBase ~ `") }}/{{ tid }}`);
	auto configFile = configPath(app.configDir);
	string configWithWorkspace(string name, string root)
	{
		return "workspaces:\n  " ~ name ~ ": {root: " ~ root ~ "}\n"
			~ "default_agent: claude\nagents: {claude: {driver: claude}}\n"
			~ "task_dir: '" ~ app.taskDirTemplate.text ~ "'\n";
	}
	write(configFile, configWithWorkspace("main", defsScratch.path));
	app.runtimeState.testConfig = loadRuntimeConfig(app.configDir);
	app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost.init);
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		projectRepo: path => app.projectRepos.lookup(path),
		getTask: (int tid) => tid in app.tasks,
		workspaces: () => app.config.workspaces,
		dataDir: () => buildPath(defsScratch.path, "data"),
		taskDirTemplate: () => app.taskDirTemplate,
	));
	app.persistence = Persistence(":memory:", Durability.fast);
	app.initializeDraftImageService();
	app.runtimeState.testAgentsByName["claude"] = new TestClaudePromptAgent;
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string name) => [name]);
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: (const(string)[] paths) { app.projectRepos.admitBeforeLoop(paths); return resolve(); },
		snapshotTasks: &app.snapshotDiscoveryTasks,
		snapshotNativeSessionOwners: &app.snapshotNativeSessionOwners,
		broadcastWorkspaces: (WorkspaceInfo[]) {},
		broadcastScanStatus: (bool) {},
		workspacesDiscovered: () {},
		reportDiscoveryFailures: (string[string]) {},
		reportImportFailures: (ImportFailure[]) {},
	), null, (WorkspaceDiscoveryJob[] jobs) {
		WorkspaceDiscoveryOutcome[] outcomes;
		foreach (job; jobs)
			outcomes ~= WorkspaceDiscoveryOutcome(job.workspace, true);
		return resolve(outcomes);
	});
	app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
	auto runner = new GatedSubmissionRunner(app, new GatedSubmissionSession);
	app.taskSessionRunner = runner;

	void addTask(int tid, int parentTid, string workspace, string projectPath,
		bool archived = false)
	{
		app.projectRepos.admitBeforeLoop([projectPath]);
		app.tasks[tid] = TaskData(tid, workspace, projectPath);
		app.tasks[tid].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid)));
		app.tasks[tid].parentTid = parentTid;
		app.tasks[tid].archived = archived;
	}

	addTask(1, 0, "main", "/repo");
	addTask(2, 1, "main", "/repo", true);
	addTask(3, 2, "main", defs);
	addTask(4, 1, "main", "/other-project");
	addTask(5, 1, "other", "/repo");
	addTask(6, 0, "other", "");
	addTask(7, 6, "other", "");
	app.tasks[1].status = TaskStatus.completed;
	app.tasks[1].agentSessionId = "ended-session";
	app.tasks[3].worktreeTid = 3;

	auto checkout = buildPath(defsScratch.path, "tasks", "3", "worktree");
	string[int] expectedCwds = [1: "/repo", 4: "/other-project", 3: checkout];

	auto bulkCounts = countTaskListChildren(app.taskList.captureTaskListScopes());
	foreach (tid; [1, 2, 3, 4, 5, 6, 7])
		assert(app.taskList.countTaskListChildrenOf(tid) == bulkCounts[tid],
			"Single-task and bulk child counts agree");

	auto ws = new TestWebSocket;
	scope (exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
	ws.client = app.clientHub.register(ws);
	ws.handleDisconnect = (reason, type) {
		app.onWebSocketDisconnected(ws.client, reason, type);
		app.clientHub.unregister(ws.client);
	};
	app.seedCatalog();
	runner.sessionForTaskLookups.clear();
	app.onWebSocketAccepted(ws.client, "", WebSocketFeed.app, 999);
	assert(ws.sent.length == 6);
	assert(jsonParse!FrameHeader(ws.sent[5]).type == "notices_list");
	drainNextTicksAndDueTimers();
	foreach (tid; [1, 2, 3, 4, 5, 6, 7])
		assert(runner.sessionForTaskLookups[tid] == 16,
			"Each packet samples liveness once and verifies the canonical row");
	foreach (tid; [1, 4, 3])
		app.tasks[tid].title = "Catalog update";
	app.taskList.publisher.flush();

	assert(ws.sent.length == 12);
	assert(jsonParse!FrameHeader(ws.sent[0]).type == "server_status");
	assert(jsonParse!FrameHeader(ws.sent[1]).type == "workspaces_list");
	assert(jsonParse!FrameHeader(ws.sent[2]).type == "task_types_list");
	assert(jsonParse!FrameHeader(ws.sent[3]).type == "agents_list");

	int[] snapshotTids;
	foreach (index; [4, 6, 7, 8])
	{
		auto packet = jsonParse!TasksListMessage(ws.sent[index]);
		assert(packet.type == "tasks_list");
		assert(packet.complete == (index == 8));
		foreach (entry; packet.tasks)
		{
			assert(!snapshotTids.canFind(entry.tid));
			snapshotTids ~= entry.tid;
			if (auto expected = entry.tid in expectedCwds)
				assert(decodedCatalogCwd(entry) == *expected, ws.sent[index]);
		}
	}
	assert(snapshotTids == [1, 6, 4, 5, 7, 2, 3]);
	auto earlyPacket = jsonParse!TasksListMessage(ws.sent[4]);
	assert(earlyPacket.tasks.length == 2);
	assert(earlyPacket.tasks[0].tid == 1);
	assert(earlyPacket.tasks[0].childCount == 1,
		"Raw-archived same-scope children count in the early packet");
	auto finalPacket = jsonParse!TasksListMessage(ws.sent[8]);
	assert(finalPacket.tasks.length == 2);
	assert(finalPacket.tasks[0].tid == 2 && finalPacket.tasks[0].archived);
	assert(finalPacket.tasks[1].tid == 3 && !finalPacket.tasks[1].archived,
		"Archived ancestry delivers descendants last without changing raw archive state");

	auto update = jsonParse!TaskCatalogUpdatedMessage(ws.sent[9]);
	assert(update.type == "task_catalog_updated" && update.task.tid == 1);
	assert(decodedCatalogCwd(update.task) == expectedCwds[1], ws.sent[9]);
	foreach (index, tid; [3, 4])
	{
		auto frame = ws.sent[10 + index];
		auto taskUpdate = jsonParse!TaskCatalogUpdatedMessage(frame);
		assert(taskUpdate.type == "task_catalog_updated" && taskUpdate.task.tid == tid, frame);
		assert(decodedCatalogCwd(taskUpdate.task) == expectedCwds[tid], frame);
	}
	assert(update.task.childCount == 1,
		"Raw-archived same-scope children count, while cross-scope rows do not");

	auto oldLogLevel = (cast()sharedLog).logLevel;
	scope (exit) (cast()sharedLog).logLevel = oldLogLevel;

	void reloadAndCheckCwd(string workspace, string root, string cwd, bool browseOnly)
	{
		auto start = ws.sent.length;
		write(configFile, configWithWorkspace(workspace, root));
		reloadConfigAndWaitForCommit(app);
		drainNextTicks();
		TaskCatalogRow[] updates;
		foreach (frame; ws.sent[start .. $])
			if (jsonParse!FrameHeader(frame).type == "task_catalog_updated")
			{
				auto updated = jsonParse!TaskCatalogUpdatedMessage(frame).task;
				if (updated.tid == 3)
					updates ~= updated;
			}
		assert(updates.length == 1);
		assert(decodedCatalogCwd(updates[0]) == cwd);
		assert(updates[0].browse_only == browseOnly);
	}
	reloadAndCheckCwd("renamed", defsScratch.path, null, true);
	reloadAndCheckCwd("main", defsScratch.path, checkout, false);

	auto missingInputTemplate = app.taskDirTemplate.text;
	app.taskDirTemplate = parsePromptTemplateText("{{ workspace_root }}/tasks/{{ tid }}");
	assert(!app.taskLaunchAvailability(app.tasks[3]).nonOfferBrowseOnly);
	reloadAndCheckCwd("main", defs, buildPath(defs, "tasks", "3", "worktree"), false);
	reloadAndCheckCwd("main", defsScratch.path, checkout, false);

	remove(templateBase);
	auto alternateRoot = buildPath(defsScratch.path, "alternate");
	mkdirRecurse(alternateRoot);
	foreach (template_; ["/x/{{ range(tid) }}", "tasks/{{ tid }}", missingInputTemplate])
	{
		app.taskDirTemplate = parsePromptTemplateText(`{% if workspace_root == "` ~ alternateRoot ~ `" %}`
			~ template_ ~ "{% else %}" ~ buildPath(defsScratch.path, "tasks")
			~ "/{{ tid }}{% endif %}");
		reloadAndCheckCwd("main", alternateRoot, null, true);

		string[int] directories;
		foreach (entry; app.taskList.buildCurrentTaskListRows(app.tasks.keys, ws.client))
			directories[entry.tid] = decodedCatalogCwd(entry);
		assert(directories.length == app.tasks.length);
		assert(3 in directories && directories[3] is null);
		assert(directories[4] == expectedCwds[4]);

		assert(toJson(app.taskList.buildCurrentTaskListRows([3], ws.client)[0]).canFind(`"effective_cwd":""`));
		reloadAndCheckCwd("main", defsScratch.path, checkout, false);
	}
}

@("Dispatch in a closed tool scope leaves the task quiescent")
unittest
{
	import std.conv : to;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.status = TaskStatus.alive;
	app.openToolCalls(tid);
	app.closeToolCalls(tid);

	McpResult[] results;
	app.workflowTools.dispatchTool("Task", tid.to!string, "closed-call", JSONFragment(`{"tasks":[]}`),
		new ToolCallCancellation).then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();

	assert(results.length == 1 && results[0].isError);
	assert(task.status == TaskStatus.alive && task.turns.quiescent);
}

@("A live Codex task revokes Undo when its configured alias is removed or becomes a pool")
unittest
{
	import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest, readyCodexSessionForTest;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;

	auto scratch = TestDir("codex-undo-availability");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	task.agentSessionId = "native";
	void delegate(int) confirmedExit;
	auto session = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
	scope (exit) confirmedExit(0);
	readyCodexSessionForTest(session);
	app.taskSessionRunner = new GatedSubmissionRunner(app, session);
	assert(session.threadIdle && app.currentTaskCapabilities(*task).undo);

	app.runtimeState.testConfig.agents.remove("test");
	assert(!app.currentTaskCapabilities(*task).undo);
	app.runtimeState.testConfig.agents.pools["test"] = AgentPoolConfig(null, PoolSpec(["claude"], PoolStrategy.round_robin));
	assert(!app.currentTaskCapabilities(*task).undo);
}

@("Known system acceptance precedes the Codex echo and preserves a wait entered during flush")
unittest
{
	import cydo.agent.drivers.codex : deliverCodexUserEchoForTest, makeUnattachedCodexSessionForTest, readyCodexSessionForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : translatedEventHead;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);
	auto app = fixture.app;
	app.runtimeState.testConfig.system_keyword = "SYSTEM";
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	task.status = TaskStatus.waiting;
	void delegate(int) confirmedExit;
	auto session = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
	readyCodexSessionForTest(session);
	app.taskSessionRunner = new GatedSubmissionRunner(app, session);
	auto text = wrapKnownSystemMessage(app.config.system_keyword, KnownSystemMessageKind.subTaskResults, "A child has finished");
	size_t echoes;
	session.onOutput = (TranslatedEvent event) {
		auto head = translatedEventHead(event.translated);
		if (head.type != "item/started" || head.item_type != "user_message")
			return;
		++echoes;
		assert(task.status == TaskStatus.active && task.turns.turnOpen);
		app.transitionTask(tid, TaskStatus.active, TaskStatus.waiting);
	};

	bool accepted;
	app.sendPreparedKnownSystemMessage(tid, session, task.claimTurn(TurnPurpose.mainWork),
		[ContentBlock("text", text)], [CydoMeta.init], null).then((SubmissionOutcome outcome) {
		assert(outcome.rejection is null);
		accepted = true;
	}).ignoreResult();
	deliverCodexUserEchoForTest(session, text);
	assert(echoes == 0 && task.status == TaskStatus.waiting);
	// The driver settles the written submission from the held native echo on exit.
	confirmedExit(0);
	drainNextTicksAndDueTimers();

	assert(accepted && echoes == 1 && task.status == TaskStatus.waiting);
}

@("a timer-driven WebSocket disconnect removes the silent peer from the client hub")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.foundation.testing.websocket : expireWebSocketDeadline;

	auto scratch = TestDir("websocket-keepalive");
	auto app = new App(buildPath(scratch.path, "config"));
	auto socket = new TestWebSocket(null, TestWebSocket.PongDelivery.silent);
	scope (exit)
		socket.disconnectIfConnected();
	registerTestWebSocket(app, socket);
	assert(app.clientHub.snapshotConnections() == [socket.client]);

	expireWebSocketDeadline(socket);
	drainNextTicksAndDueTimers();
	assert(socket.state == ConnectionState.connected);
	assert(socket.pings == 1 && socket.pongs == 0);

	expireWebSocketDeadline(socket);
	drainNextTicksAndDueTimers();
	assert(socket.state == ConnectionState.disconnected);
	assert(socket.disconnectReason == "Time-out");
	assert(app.clientHub.snapshotConnections().length == 0);
	app.clientHub.sendTo(socket.client, Data("late delivery".representation));
	assert(socket.sent.length == 0);
}

@("Focused catalog bootstrap reconciles interleaved live publications")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.image.converter : UnavailableHeicConverter;
	import std.algorithm : map, sort;
	import std.array : array;
	import cydo.web.transport : WebSocketFeed;
	import cydo.protocol : TaskDeletedMessage, TitleUpdateMessage;

	@JSONPartial static struct FrameHeader { string type; }

	foreach (mutationTurn; 1 .. 4)
	{
		auto scratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
		app.tasks[fixture.tid].agentName = "test";

		void addTask(int tid, int parent = 0, bool archived = false)
		{
			app.tasks[tid] = TaskData(tid, "local", scratch.path);
			app.tasks[tid].installProcessQueue(new TaskProcessQueue(app.taskSessionRunner.makeProcessQueueSF(tid)));
			app.tasks[tid].parentTid = parent;
			app.tasks[tid].archived = archived;
			app.tasks[tid].title = format!"Task %d"(tid);
		}
		addTask(10, 0, true);
		addTask(11, 10);
		addTask(12, 11);
		addTask(13, 12);
		addTask(14, 13);
		addTask(20, 0, true);
		addTask(21, 20);
		addTask(30);
		addTask(31, 30, true);
		addTask(40);

		void deleteTask(int tid)
		{
			assert(app.tasks.remove(tid));
			app.publishTaskDeletion(tid);
		}

		TestWebSocket peer;
		TasksListMessage[] packets;
		size_t drainedPackets;
		size_t buildsStarted;
		app.taskList.onBuildTaskListRows = {
			assert(drainedPackets == buildsStarted,
				"The queued drain must run before the next row build starts");
			++buildsStarted;
		};
		peer = new TestWebSocket((string frame) {
			if (jsonParse!FrameHeader(frame).type != "tasks_list")
				return;
			packets ~= jsonParse!TasksListMessage(frame);
			// Model ae's queued socket drain on the event loop.
			onNextTick(socketManager, {
				++drainedPackets;
				if (drainedPackets != mutationTurn)
					return;
				app.tasks[12].draft = "Listed task changed";
				app.taskList.catalogChanged(12);
				app.tasks[21].draft = "Unlisted task changed";
				app.taskList.catalogChanged(21);
				app.tasks[12].title = "Title changed after the upsert";
				app.clientHub.broadcastTitleUpdate(12, app.tasks[12].title);
				deleteTask(40);
				deleteTask(31);
				addTask(22, 20);
				app.taskList.catalogChanged(22);
				app.tasks[20].archived = false;
				app.taskList.catalogChanged(20);
			});
		});
		peer.client = app.clientHub.register(peer);
		peer.handleDisconnect = (string reason, DisconnectType type) {
			app.onWebSocketDisconnected(peer.client, reason, type);
			app.clientHub.unregister(peer.client);
		};
		scope (exit) peer.disconnectIfConnected("test complete", DisconnectType.requested);

		app.onWebSocketAccepted(peer.client, "frontend-test", WebSocketFeed.app, 12);
		assert(packets.length == 1 && drainedPackets == 0);
		assert(packets[0].tasks.map!(entry => entry.tid).array.sort().release
			== [fixture.tid, 10, 11, 12, 13, 30, 40]);
		drainNextTicks();
		assert(drainedPackets == 1 && packets.length == 1,
			"The early drain must finish before the first continuation turn");
		drainNextTicksAndDueTimers();
		assert(packets.length == 4 && drainedPackets == 4 && buildsStarted == 4);
		app.taskList.onBuildTaskListRows = null;
		foreach (index, packet; packets)
			assert(packet.complete == (index == packets.length - 1));

		TaskCatalogRow[int] catalog;
		bool[int] listed;
		foreach (frame; peer.sent)
		{
			switch (jsonParse!FrameHeader(frame).type)
			{
			case "tasks_list":
				foreach (entry; jsonParse!TasksListMessage(frame).tasks)
				{
					assert(entry.tid !in listed, "A task was listed twice");
					listed[entry.tid] = true;
					catalog[entry.tid] = entry;
				}
				break;
			case "task_updated":
			case "task_catalog_updated":
				auto entry = jsonParse!TestCatalogPublication(frame).task;
				catalog[entry.tid] = entry;
				break;
			case "task_deleted":
				catalog.remove(jsonParse!TaskDeletedMessage(frame).tid);
				break;
			case "title_update":
				auto update = jsonParse!TitleUpdateMessage(frame);
				assert(update.tid in catalog);
				catalog[update.tid].title = update.title;
				break;
			default:
				break;
			}
		}

		assert(31 !in listed && 40 in listed);
		assert(20 in listed && 21 in listed && 22 in listed);
		auto currentRows = app.taskList.buildCurrentTaskListRows(app.tasks.keys, peer.client);
		assert(catalog.length == currentRows.length);
		foreach (entry; currentRows)
		{
			assert(entry.tid in catalog);
			auto observed = catalog[entry.tid];
			if (entry.tid == 30)
				assert(observed.childCount == 1 && entry.childCount == 0);
			// child_count is an early loading hint. Deleting an unlisted child
			// need not refresh the already delivered parent's count.
			observed.childCount = entry.childCount;
			assert(toJson(observed) == toJson(entry), format!"Catalog differs for tid %d: %s vs %s"(entry.tid, toJson(observed), toJson(entry)));
		}
	}
}

@("Disconnecting after the early catalog packet stops the bootstrap")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.image.converter : UnavailableHeicConverter;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
	app.tasks[fixture.tid].agentName = "test";

	auto peer = new TestWebSocket;
	registerTestWebSocket(app, peer, "", true);
	auto frameCount = peer.sent.length;
	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	auto lookups = runner.sessionForTaskLookups.dup;
	peer.disconnect("closed during bootstrap", DisconnectType.requested);
	drainNextTicksAndDueTimers();
	assert(peer.sent.length == frameCount);
	assert(runner.sessionForTaskLookups == lookups);
}

@("Opted-in focus history matches the explicit request bytes")
unittest
{
	import std.algorithm : map;
	import std.array : array;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : TaskHistoryStartMessage;
	import cydo.runtime.image.converter : UnavailableHeicConverter;

	auto scratch = TestDir("focus-history");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
	app.runtimeState.testConfig.ui.history.initial_events = SetInfo!int(1);
	auto task = tid in app.tasks;
	task.agentName = "test";
	foreach (seq, raw; [`{"type":"turn/stop"}`, `{"type":"item/started","item_type":"text"}`])
	{
		auto event = toJson(TaskEventEnvelope(tid, cast(long) seq, JSONFragment(raw)));
		task.history.appendLive(Data(event.representation), null);
	}

	@JSONPartial static struct FrameHeader { string type; }
	auto requested = new TestWebSocket;
	scope (exit) requested.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, requested, "test", true, tid, false);
	drainNextTicksAndDueTimers();
	assert(!app.clientHub.isSubscribed(requested.client, tid));
	const explicitStart = requested.sent.length;
	app.handleWsMessage(requested.client, toJson(RequestHistory(tid: tid, max_events: 1)));
	const expected = requested.sent[explicitStart .. $];
	const expectedKinds = expected.map!(wire => jsonParse!FrameHeader(wire).type).array;
	assert(expectedKinds == ["task_details", "task_history_start", null, "task_state", "task_history_end"],
		toJson(expectedKinds));
	auto header = jsonParse!TaskHistoryStartMessage(expected[1]);
	assert(header.total == 1 && header.window_start == 1 && header.history_length == 2);

	auto pushed = new TestWebSocket;
	scope (exit) pushed.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, pushed, "test", true, tid, true);
	auto packetIndex = pushed.sent.countUntil!(wire => jsonParse!FrameHeader(wire).type == "tasks_list");
	assert(packetIndex >= 0);
	auto packet = jsonParse!TasksListMessage(pushed.sent[packetIndex]);
	assert(!packet.complete && packet.history_tid == tid);
	const start = packetIndex + 1;
	assert(pushed.sent.length >= start + expected.length);
	assert(pushed.sent[start .. start + expected.length] == expected);
	assert(app.clientHub.isSubscribed(pushed.client, tid));
	drainNextTicksAndDueTimers();
}

@("Opted-in focus history matches the explicit request bytes after a deferred file load")
unittest
{
	import std.algorithm : map;
	import std.array : array;
	import std.file : write;
	import std.path : buildPath;
	import cydo.domain.tasks.model : historyWatermark;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : TaskHistoryStartMessage;
	import cydo.runtime.image.converter : UnavailableHeicConverter;
	import cydo.workflow.history.file_load : FileHistoryRead;
	import cydo.workflow.history.pipeline : FileHistoryDone;

	auto scratch = TestDir("focus-file-history");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
	app.runtimeState.testConfig.ui.history.initial_events = SetInfo!int(1);
	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	runner.binding = typeof(runner.binding).init;
	auto task = tid in app.tasks;
	task.agentName = "claude";
	task.agentSessionId = "focus-file-history";
	auto agent = app.runtimeState.registeredAgent("claude");
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, `{"type":"user","uuid":"prompt","timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"hello"}}` ~ "\n");
	auto access = HistoryAccess(agent, profile, task.agentSessionId, path);
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(access));
	app.clientHub.unsubscribeAll(tid);
	task.history.reset(historyWatermark(access));

	void delegate() completeRead;
	app.historyPipeline.host_.runFileHistoryJob = (FileHistoryRead delegate() job, FileHistoryDone done) {
		assert(completeRead is null);
		auto result = job();
		completeRead = () => done(result, null);
	};

	@JSONPartial static struct FrameHeader { string type; }
	auto requested = new TestWebSocket;
	scope (exit) requested.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, requested, "test", true, tid, false);
	drainNextTicksAndDueTimers();
	assert(!app.clientHub.isSubscribed(requested.client, tid));
	const explicitStart = requested.sent.length;
	app.handleWsMessage(requested.client, toJson(RequestHistory(tid: tid, max_events: 1)));
	assert(completeRead !is null && task.history.isLoading);

	auto pushed = new TestWebSocket;
	scope (exit) pushed.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, pushed, "test", true, tid, true);
	auto packetIndex = pushed.sent.countUntil!(wire => jsonParse!FrameHeader(wire).type == "tasks_list");
	assert(packetIndex >= 0);
	auto packet = jsonParse!TasksListMessage(pushed.sent[packetIndex]);
	assert(!packet.complete && packet.history_tid == tid);
	drainNextTicksAndDueTimers();
	assert(requested.sent.length == explicitStart);
	assert(pushed.sent.countUntil!(wire => jsonParse!FrameHeader(wire).type == "task_details") == -1);
	assert(!app.clientHub.isSubscribed(pushed.client, tid));

	completeRead();
	const expected = requested.sent[explicitStart .. $];
	const expectedKinds = expected.map!(wire => jsonParse!FrameHeader(wire).type).array;
	assert(expectedKinds == ["task_details", "task_history_start", null, "task_state", "task_history_end"],
		toJson(expectedKinds));
	auto header = jsonParse!TaskHistoryStartMessage(expected[1]);
	assert(header.total == 1 && header.window_start == 0 && header.history_length == 1);
	auto start = pushed.sent.countUntil!(wire => jsonParse!FrameHeader(wire).type == "task_details");
	assert(start > packetIndex);
	assert(pushed.sent.length >= start + expected.length);
	assert(pushed.sent[start .. start + expected.length] == expected);
	assert(app.clientHub.isSubscribed(pushed.client, tid));
}
