module cydo.server.app_test_support;

version (unittest):

import cydo.foundation.testing.websocket : TestWebSocket;

version (unittest) import cydo.workflow.sessions.task_runner : GitMetadataSource, makeTestTaskSessionRunner, withTestAdmissionDefaults;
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
import cydo.protocol : KillScope;
import cydo.protocol : TaskStateMessage;
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, CompactOperation, CompactionMechanism, ErrorMessage, HistoryOperations, NoticeLevel, TaskCreatedMessage, TaskStatus, TaskUpdatedMessage, WsMessage;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	BrowserSubmissionDuplicateEvent, BrowserSubmissionRejectedEvent, BrowserSubmissionRejectionKind, ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskCapabilities, TaskDiagnosticEvent, TaskResourceKind,
	TaskDiagnosticSeverity, TaskEventEnvelope, TaskEventSeqEnvelope, historyFrame,
	TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage, TaskSettingsDefaults, TaskSettingsMessage, TranslatedEvent, UnconfirmedUserEventEnvelope, UserMessageConsumedEvent,
	extractContentText, translatedEventAs;
import cydo.agent.process : ExecFailure, SandboxInitLaunch;
import cydo.agent.session : unsupportedImageInput, InputState, ResourceSessionCallbacks, AbortedToolCallCorrection, ActiveTurnInput, AgentSession, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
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
version (unittest) import cydo.workflow.tools.backend : RecordingEnricher, awaitTestMailboxEvent, parseMailboxIncomingEvent, makeTestWorkflowToolsBackend;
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

import cydo.server.app;
import cydo.server.task_prompts : isKnownPromptParityAgent;

version (unittest) package(cydo.server) final class ShutdownTestMcpServer : HttpServer
{
	int closes;
	void delegate() onClose;

	override void close()
	{
		closes++;
		if (onClose)
			onClose();
	}
}

version (unittest) package(cydo.server) void withShutdownTestApp(void delegate(App) test)
{
	import std.uuid : randomUUID;
	import cydo.agent.process : withAgentProcessRegistryForTest;
	import cydo.auth.credential : PasswordCredential;
	import cydo.runtime.launch.sandbox_materialization : makePrivateDirectory;
	import cydo.web.auth_http : AuthGate;
	import cydo.web.transport : McpCallbacks, WebSocketCallbacks;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	makePrivateDirectory(root);

	withAgentProcessRegistryForTest({
		auto configScratch = TestDir("a");
		auto app = new App(configScratch.path);
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			taskAgent: &app.taskAgent));
		app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
		app.derivedTextJobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			snapshotTaskIds: () => app.tasks.keys,
		));
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost());
		auto auth = new AuthGate(false, null, Nullable!PasswordCredential.init);
		app.transport = new TransportAdapter("", WebSocketCallbacks.init, null, null, McpCallbacks.init, auth);
		app.transport.setMcpServerForTest(new ShutdownTestMcpServer);
		app.controlServer = new ControlServer(auth, null, 0, false, buildPath(root, "control"));
		test(app);
	});
}

version (unittest) package(cydo.server) final class TestClaudePromptAgent : ClaudeCodeAgent
{
	override string executableName(string[string] env)
	{
		return "/bin/sh";
	}
}

version (unittest) package(cydo.server) final class TestCopilotPromptAgent : CopilotAgent
{
	override string executableName(string[string] env)
	{
		return "/bin/sh";
	}
}

version (unittest) package(cydo.server) final class TestCodexPromptAgent : CodexAgent
{
	override string executableName(string[string] env)
	{
		return "/bin/sh";
	}
}

version (unittest) package(cydo.server) class GatedSubmissionSession : AgentSession, AbortedToolCallCorrection, ActiveTurnInput
{
	Promise!void setModel(ModelChange change) { assert(false, "Live model changes are unsupported"); }

	Promise!AgentSubmissionReceipt[] gates;
	string[] correlations;
	string[] nativeSubmissionUuids;
	ContentBlock[][] contents;
	MessageSource[] sources;
	size_t sendCalls;
	bool acceptsImages;
	private void delegate(TranslatedEvent) outputHandler_;
	private void delegate(string) nativeSessionStartedHandler_;
	private void delegate(int) exitHandler_;
	private string nativeSessionId_;
	private bool alive_ = true;
	package(cydo.server) bool closed_;

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content,
		string correlationId = null, bool isContextBootstrap = false,
		string nativeSubmissionUuid = null, MessageSource source = MessageSource.harness)
	{
		sendCalls++;
		correlations ~= correlationId;
		nativeSubmissionUuids ~= nativeSubmissionUuid;
		contents ~= content.dup;
		sources ~= source;
		auto gate = new Promise!AgentSubmissionReceipt;
		gates ~= gate;
		return gate;
	}

	size_t activeTurnSteerCalls;
	Promise!AgentSubmissionReceipt steerActiveTurn(const(ContentBlock)[] content, string correlationId)
	{
		activeTurnSteerCalls++;
		return sendMessage(content, correlationId);
	}

	string[] corrections;
	Promise!void correctAbortedToolCall(string correction)
	{
		corrections ~= correction;
		return resolve();
	}

	void accept(size_t index, AgentSubmissionReceipt receipt)
	{
		gates[index].fulfill(receipt);
	}

	void reject(size_t index, string message)
	{
		gates[index].reject(new Exception(message));
	}

	void deliverServerExit(int status)
	{
		alive_ = false;
		beginEnding(EndingCause.exited);
		auto cb = exitHandler_;
		exitHandler_ = null;
		if (cb !is null)
			cb(status);
	}

	TranslatedEvent nativeUserEcho(string text, string correlationId = null,
		string nativeSubmissionUuid = null)
	{
		ItemStartedEvent event;
		event.item_id = "gated-user";
		event.uuid = nativeSubmissionUuid;
		event.item_type = "user_message";
		event.content = [ContentBlock("text", text)];
		event.correlation_id = correlationId;
		return TranslatedEvent(toJson(event), null);
	}

	void emitNativeUserEcho(string text, string correlationId = null,
		string nativeSubmissionUuid = null)
	{
		auto event = nativeUserEcho(text, correlationId, nativeSubmissionUuid);
		auto output = outputHandler_;
		onNextTick(socketManager, {
			if (output)
				output(event);
		});
	}

	void acceptAndEmitUserEcho(size_t index, string text)
	{
		accept(index, AgentSubmissionReceipt.appServerAccepted);
		emitNativeUserEcho(text, correlations[index]);
	}

	void emitNativeSessionStarted(string sessionId)
	{
		nativeSessionId_ = sessionId;
		if (nativeSessionStartedHandler_ !is null)
			nativeSessionStartedHandler_(sessionId);
	}

	void invalidatePendingSubmittedMessages() {}
	@property string imageInputRefusal() { return acceptsImages ? null : unsupportedImageInput; }
	int interrupts;
	void interrupt() { ++interrupts; }

	int stops, closes;
	EndMode endMode;
	bool reapedForTest;
	bool exitsOnClose;
	bool kill()
	{
		++stops;
		return true;
	}
	void end(EndMode mode)
	{
		++closes;
		endMode = mode;
		closed_ = true;
		beginEnding(EndingCause.requested);
		if (exitsOnClose)
			deliverServerExit(0);
	}
	@property bool canKill() const { return !reapedForTest; }
	@property string pauseUnavailable() const { return "Agent scope unavailable"; }
	void setFrozen(bool frozen) { assert(0, "Test session has no freezer"); }
	@property void onPauseAvailabilityChanged(void delegate() callback) {}
	void signalScopeKill() {}
	@property string killScope() const { return "test process"; }
	BackgroundWork[] runningWork;
	@property const(BackgroundWork)[] backgroundWork() { return runningWork; }
	@property void onNativeSessionStarted(void delegate(string) dg)
	{
		nativeSessionStartedHandler_ = dg;
		if (nativeSessionId_.length > 0 && dg !is null)
			dg(nativeSessionId_);
	}
	mixin ResourceSessionCallbacks;

	@property void onOutput(void delegate(TranslatedEvent) dg) { outputHandler_ = dg; }
	string startupFailure_;
	@property string startupFailure() { return startupFailure_; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	Nullable!ExecFailure execFailureForTest;
	private void delegate(string) nativeSessionPersistedHandler_;
	@property void onNativeSessionPersisted(void delegate(string) callback) { nativeSessionPersistedHandler_ = callback; }
	void emitNativeSessionPersisted(string id) { nativeSessionPersistedHandler_(id); }
	@property Nullable!MemoryKill memoryKill() { return Nullable!MemoryKill.init; }
	@property Nullable!ExecFailure execFailure() { return execFailureForTest; }
	void delegate(string) stderrHandler;
	@property void onStderr(void delegate(string line) dg) { stderrHandler = dg; }
	private SessionEnding ending_;
	void delegate() reapedHandler;
	@property bool frozen() const { return false; }
	@property void onHeldReaped(void delegate() callback) {}
	@property void onReaped(void delegate() callback) { reapedHandler = callback; }
	@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }
	private void beginEnding(EndingCause cause)
	{
		if (ending_.begin(cause))
			ending_.notify("test ending");
	}

	@property void onExit(void delegate(int status) dg) { exitHandler_ = dg; }
	@property void onToolCallsAbandoned(void delegate() dg) {}
	bool surviveStdinClose;
	@property bool toolCallsSurviveStdinClose() { return surviveStdinClose; }
	@property bool inputClosed() { return closed_ || !alive_; }
	bool starting;
	void delegate() inputStateChanged;
	@property InputState inputState()
	{
		return starting ? InputState.starting : inputClosed ? InputState.busy : InputState.ready;
	}
	@property void onInputStateChanged(void delegate() callback) { inputStateChanged = callback; }
	@property bool alive() { return alive_; }
}

version (unittest) package(cydo.server) final class GatedSubmissionRunner : TaskSessionRunner
{
	SessionBinding binding;
	private bool deferSessionUntilAlive_;
	private bool[int] launched_;
	size_t[int] sessionForTaskLookups;
	void delegate(int) onLaunch;
	/// When set, replaces the default `noSession()` resolution — used by
	/// tests that need `resolveTaskHistory` to resolve some other kind.
	TaskHistoryResolution delegate(int tid) resolveTaskHistoryOverride;

	this(App app, AgentSession session, bool deferSessionUntilAlive = false,
		TaskSessionRunnerHost host = TaskSessionRunnerHost.init)
	{
		if (host.getTask is null)
			host.getTask = (int tid) => tid in app.tasks;
		if (host.taskTypeCatalog is null)
			host.taskTypeCatalog = app.taskTypeCatalog;
		if (host.hasLiveBatchOwner is null)
			host.hasLiveBatchOwner = (int tid) => false;
		if (host.shuttingDown is null)
			host.shuttingDown = () => false;
		if (host.pauseUnavailableReason is null)
			host.pauseUnavailableReason = &app.runtimeState.pauseUnavailableReason;
		if (host.pump is null)
			host.pump = (int tid) => false;
		if (host.publishTaskSnapshot is null)
			host.publishTaskSnapshot = (int tid) {};
		if (host.taskAgent is null)
			host.taskAgent = &app.taskAgent;
		if (host.currentConfig is null)
			host.currentConfig = () => &app.runtimeState.testConfig();
		if (host.currentNativeHistoryEnv is null)
			host.currentNativeHistoryEnv = () => &app.runtimeState.nativeHistoryEnv;
		if (host.currentAgentScopeHost is null)
			host.currentAgentScopeHost = () => app.runtimeState.agentScopeHost;
		super(withTestAdmissionDefaults(host));
		binding = SessionBinding(session, new TestCodexPromptAgent);
		deferSessionUntilAlive_ = deferSessionUntilAlive;
		foreach (tid, ref task; app.tasks)
			if (task.processQueue is null)
				task.processQueue = new TaskProcessQueue(makeProcessQueueSF(tid));
	}

	override SessionBinding* sessionBinding(int tid)
	{
		sessionForTaskLookups[tid]++;
		if (binding.session is null || (deferSessionUntilAlive_ && tid !in launched_))
			return null;
		return &binding;
	}

	override TaskHistoryResolution resolveTaskHistory(int tid)
	{
		return resolveTaskHistoryOverride is null
			? TaskHistoryResolution.noSession()
			: resolveTaskHistoryOverride(tid);
	}

	override void preflightRetryableTaskLaunch(int tid) {}

	override Promise!ProcessState delegate(ProcessState) makeProcessQueueSF(int tid)
	{
		return (ProcessState state) {
			if (state == ProcessState.Dead)
			{
				launched_.remove(tid);
				return resolve(state);
			}
			assert(state == ProcessState.Alive);
			if (deferSessionUntilAlive_ && tid !in launched_)
				binding.agent = launchAgent(tid);
			if (onLaunch !is null)
				onLaunch(tid);
			launched_[tid] = true;
			return resolve(state);
		};
	}
}

version (unittest) private final class GatedSubmissionCodexAgent : CodexAgent
{
	GatedSubmissionSession session;
	int failedLaunchAttempts;
	bool failLaunch;
	bool useNoticeRoute;
	void delegate(int) noticeRouteExit;

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config = SessionConfig.init)
	{
		if (failLaunch)
		{
			++failedLaunchAttempts;
			throw new Exception("replacement launch failed");
		}
		if (useNoticeRoute)
		{
			import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest;
			return makeUnattachedCodexSessionForTest(tid, config, noticeRouteExit);
		}
		auto created = new GatedSubmissionSession;
		session = created;
		return created;
	}

	override Promise!DriverHistory loadHistory(string sessionId,
		const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
		const(bool[string]) delegate() liveTurnIds,
		DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init)
	{
		assert(0, "Exit fixture does not request driver history");
	}
}

version (unittest) private final class GatedSubmissionCopilotAgent : CopilotAgent
{
	GatedSubmissionSession session;

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config = SessionConfig.init)
	{
		session = new GatedSubmissionSession;
		return session;
	}
}

/// Avoid process-launch setup while retaining TaskSessionRunner's production
/// session callback wiring and exit handling.
version (unittest) private final class PreparedSubmissionExitRunner : TaskSessionRunner
{
	private string sharedTmpPath_;
	private void delegate(int) checkWorkspace_;

	this(string fixtureRoot, TaskSessionRunnerHost host, void delegate(int) checkWorkspace = null)
	{
		import std.file : mkdirRecurse;

		super(withTestAdmissionDefaults(host));
		checkWorkspace_ = checkWorkspace;
		sharedTmpPath_ = buildPath(fixtureRoot, "shared-tmp");
		mkdirRecurse(sharedTmpPath_);
	}

	override TaskSessionLaunch prepareTaskSessionLaunch(int tid, TaskAgent taskAgent,
		TaskTypeDef* typeDef, GitMetadataSource gitMetadata)
	{
		if (checkWorkspace_ !is null)
			checkWorkspace_(tid);
		TaskSessionLaunch launch;
		launch.processLaunch.sandbox.sharedTmpPath = sharedTmpPath_;
		launch.processLaunch.nativeHistoryProfile = NativeHistoryProfile(taskAgent.require().driver, sharedTmpPath_);
		host_.getTask(tid).launch = launch.processLaunch;
		return launch;
	}
}

version (unittest) package(cydo.server) final class GatedSubmissionFixture
{
	import cydo.protocol : DraftImage;

	App app;
	GatedSubmissionSession session;
	TestWebSocket socket;
	string[] submissionMessages;
	int[] submissionTids;
	string[] publicationOrder;
	LocalUserProvenance[] liveProvenances;
	size_t titlePromptReads;
	int suggestionChecks;
	int[] titlePromptTids;
	Exception submissionPublicationFailure;
	int tid;

	TestDir attachClaudeMirror(int tid, string path = null, bool resuming = false)
	{
		import cydo.runtime.launch.types : NativeHistoryProfile;
		import cydo.agent.contract : LiveHistoryContext;

		auto agent = app.runtimeState.registeredAgent("claude");
		auto scratch = TestDir("a");
		auto context = LiveHistoryContext(agent,
			NativeHistoryProfile(agent.driver, scratch.path),
			"attachment-session", resuming);
		auto target = LiveHistoryWatchTarget(context, path is null
			? buildPath(context.profile.root, "attachment-session.jsonl") : path);
		app.jsonlTracker.admitClaudeQueueRow = &app.jsonlTracker.admitClaudeQueueRowForTask;
		app.jsonlTracker.onClaudeTranscriptRow = &app.onClaudeTranscriptRow;
		app.jsonlTracker.resolveLiveHistoryWatch = (int lookupTid) {
			assert(lookupTid == tid);
			return LiveHistoryWatchResolution.target(target);
		};
		app.jsonlTracker.startJsonlWatch(tid);
		return scratch;
	}

	/// Resolves history for both the tracker and the history pipeline.
	void resolveHistoryWith(TaskHistoryResolution delegate(int tid) resolve)
	{
		app.jsonlTracker.resolveTaskHistory = resolve;
		auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
		runner.resolveTaskHistoryOverride = resolve;
	}

	DraftImage uploadTestDraftPng(int tid, string id)
	{
		import ae.net.http.common : HttpStatusCode;
		import cydo.web.transport : DraftImageUploadResult;

		DraftImage image;
		app.uploadDraftImage(tid, id, "draft.png", "image/png",
			cast(immutable(ubyte)[]) "\x89PNG\r\n\x1a\n", (DraftImageUploadResult result) {
				assert(result.status == HttpStatusCode.OK);
				image = result.image;
			});
		assert(image.id == id);
		return image;
	}

	this(string dbPath, string root, Promise!DriverHistory delegate(int, HistoryAccess) loadDriverHistory = null)
	{
		app = new App(buildPath(root, "config"));
		app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
			getTask: (int tid) => tid in app.tasks,
			workspaces: () => app.config.workspaces,
			taskDirTemplate: () => app.taskDirTemplate,
			entryPointsForProject: (string path) => app.taskTypeCatalog.getEntryPointsForProject(path),
		));
		app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
		app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: root)];
		app.persistence = Persistence(dbPath, Durability.fast);
		app.initializeDraftImageService();
		app.taskLifecycle = TaskLifecycle(
			getTask: (int tid) => tid in app.tasks,
			persistStatus: &app.persistence.setLifecycleStatus,
			persistNeedsAttention: (int tid, bool needsAttention) =>
				app.persistence.setNeedsAttention(tid, needsAttention),
			publishSnapshot: &app.taskList.broadcastTaskUpdate,
		);
		tid = app.persistence.createTask();
		app.tasks[tid] = TaskData(tid, "local", buildPath(root, "project"));
		app.tasks[tid].taskType = "test";
		app.tasks[tid].description = "existing description";
		app.tasks[tid].firstSubmissionAccepted = true;
		app.tasks[tid].title = "existing title";
		app.tasks[tid].status = TaskStatus.active;
		app.tasks[tid].history.reset(Watermark.none());
		AgentConfig testConfig;
		testConfig.driver = typeof(testConfig.driver)(AgentDriver.codex, true);
		app.runtimeState.testConfig.agents["test"] = testConfig;
		app.runtimeState.testAgentsByName["test"] = new TestCodexPromptAgent;
		AgentConfig claudeConfig;
		claudeConfig.driver = typeof(claudeConfig.driver)(AgentDriver.claude, true);
		app.runtimeState.testConfig.agents["claude"] = claudeConfig;
		app.runtimeState.testAgentsByName["claude"] = new TestClaudePromptAgent;
		{
			auto defsScratch = TestDir("a");
			auto defs = buildPath(defsScratch.path, "cydo-app-submission-task-types");
			mkdirRecurse(defs);
			scope (exit) rmdirRecurse(defs);
			auto definitions = buildPath(defs, "task-types.yaml");
			write(definitions, "task_types: {}\n");
			auto bundled = repositoryTestPath("defs");
			app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, bundled, definitions, (string name) => [name]);
			app.taskTypeCatalog.reloadGlobal();
		}
		socket = new TestWebSocket((string payload) {
			auto publication = jsonParse!TestPublicationProbe(payload);
			switch (publication.type)
			{
			case "task_updated": publicationOrder ~= "task_update"; break;
			case "task_reload", "title_update", "draft_updated":
				publicationOrder ~= publication.type;
				break;
			default:
				break;
			}
		});
		scope (failure) socket.disconnectIfConnected("fixture setup failed", DisconnectType.requested);
		registerTestWebSocket(app, socket);
		app.clientHub.subscribe(socket, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);
		app.tasks[tid].processQueue = new TaskProcessQueue(
			(ProcessState state) { return resolve(state); },
			ProcessState.Alive,
		);
			app.jsonlTracker.getTask = (int lookupTid) {
				auto task = lookupTid in app.tasks;
				return task is null ? null : task;
			};
		app.jsonlTracker.resolveTaskHistory = (int lookupTid) =>
			TaskHistoryResolution.noSession();
		app.jsonlTracker.historyGeneration = (int lookupTid) {
			auto task = lookupTid in app.tasks;
			assert(task !is null,
				"history generation requested for missing task");
			return task.history.generation;
		};
		app.jsonlTracker.onHistoryError = (int tid, string body) {
			app.historyPipeline.appendTaskDiagnostic(tid, "Failed to load session history", body);
		};
		app.jsonlTracker.onBoundaryResolved = (int resolvedTid, size_t seq,
			HistoryBoundary boundary, ulong generation) {
			auto task = resolvedTid in app.tasks;
			if (task is null || task.history.generation != generation)
				return;
			app.historyPipeline.backfillHistoryBoundary(resolvedTid, seq, boundary);
		};
		app.archiveManager = new ArchiveManager(ArchiveManagerHost(
			tryGetTask: (int lookupTid, out ArchiveTaskSnapshot snapshot) {
				auto task = lookupTid in app.tasks;
				if (task is null)
					return false;
				snapshot.tid = lookupTid;
				snapshot.archiving = task.archiving;
				return true;
			},
		), new TreeTurns);
		void captureSubmission(int broadcastTid, Data data)
		{
			auto payload = cast(string) data.toGC().as!string;
			auto event = jsonParse!TestPublicationProbe(payload).event.json;
			auto type = event.length > 0 ? jsonParse!TestPublicationProbe(event).type : null;
			if (type == "cydo/task_diagnostic")
			{
				app.clientHub.sendToSubscribed(broadcastTid, data);
				return;
			}
			if (submissionPublicationFailure !is null)
				throw submissionPublicationFailure;
			submissionTids ~= broadcastTid;
			submissionMessages ~= payload;
			publicationOrder ~= "unconfirmed";
		}
		app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			subscribers: &app.clientHub.subscribers,
			publishTaskSnapshot: &app.taskList.broadcastTaskUpdate,
			getTask: (int lookupTid) {
				auto task = lookupTid in app.tasks;
				return task is null ? null : task;
			},
			resolveTaskHistory: &app.resolveTaskHistory,
			reportUnavailableHistory: &app.historyLineage.reportUnavailableHistory,
			injectAgentNameIntoSessionInit: (string event, string) => event,
			makeTaskDiagnosticEventJson: (string subject, string body) {
				TaskDiagnosticEvent event;
				event.severity = TaskDiagnosticSeverity.error;
				event.subject = subject;
				event.body = body;
				return toJson(event);
			},
			latchClaudeHistoryRejection: &app.jsonlTracker.latchClaudeHistoryRejection,
			seedClaudePromptVerdict: &app.jsonlTracker.seedClaudePromptVerdict,
			sendToSubscribed: (int id, Data data, Nullable!ulong generation, scope void delegate() onEnqueued) {
				captureSubmission(id, data);
				if (onEnqueued !is null) onEnqueued();
			},
			sendBrowserSubmissionReceipt: (WebSocketAdapter origin, int id, Data data, bool publishLive, ulong generation) {
				if (publishLive)
					captureSubmission(id, data);
				app.sendBrowserSubmissionReceipt(origin, id, data, publishLive, generation);
			},
			normalizeKnownSystemMessageMeta: (string translated, int) => translated,
			noteLiveBoundaryCandidate: (int broadcastTid, size_t seq, string event,
				string raw, int sourceLine,
				LocalUserProvenance localUserProvenance) {
				liveProvenances ~= localUserProvenance;
				if (!app.tasks[broadcastTid].history.isDriverServed
					&& HistoryAccess.driverServingHistory(app.taskAgent(broadcastTid).agent) is null)
					app.jsonlTracker.noteLiveBoundaryCandidate(broadcastTid, seq, event, raw,
						sourceLine,
						localUserProvenance == LocalUserProvenance.registeredLocal);
			},
			planBroadcast: (int broadcastTid, TranslatedEvent event) {
				return app.planHistoryBroadcast(broadcastTid, event);
			},
			isSubscribed: &app.clientHub.isSubscribed,
			subscribe: (WebSocketAdapter ws, int id, Nullable!HistoryOperations operations, ulong generation) {
				app.clientHub.subscribe(ws, id, operations, generation);
			},
			lastHistoryDelivery: &app.clientHub.lastHistoryDelivery,
			recordHistoryRequest: &app.clientHub.recordHistoryRequest,
			recordHistoryDelivery: &app.clientHub.recordHistoryDelivery,
			historyOperations: (int tid, Agent) => app.historyOperationsPublisher.forTask(tid),
			taskState: &app.taskState,
			onHistorySubscribed: &app.onHistorySubscribed,
			broadcastHistoryOperations: (int) {},
			loadDriverHistory: loadDriverHistory,
		));
		app.derivedTextJobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int lookupTid) {
				auto task = lookupTid in app.tasks;
				return task is null ? null : task;
			},
			snapshotTaskIds: () => app.tasks.keys,
			suggestionsEnabled: () => app.config.suggestions,
			devMode: () => true,
			isUserFacingTask: (int tid) => true,
			hasSubscribers: (int tid) { ++suggestionChecks; return false; },
			persistTitle: (int lookupTid, string title) {
				app.persistence.setTitle(lookupTid, title);
			},
			broadcastTitleUpdate: &app.broadcastTitleUpdate,
			loadPromptTemplate: (int lookupTid, string relativePath) {
				assert(relativePath == "prompts/generate-title.md");
				titlePromptReads++;
				titlePromptTids ~= lookupTid;
				return "";
			},
		));
		app.workflowTools = makeSubmissionWorkflowTools(false);
		session = new GatedSubmissionSession;
		app.taskSessionRunner = new GatedSubmissionRunner(app, session);
	}

	void configureInitialSubmission(string workspaceRoot)
	{
		app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: workspaceRoot)];
		app.taskDirTemplate = parsePromptTemplateText("{{ workspace_root }}/tasks/{{ tid }}");
		app.systemMessageNormalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);
		app.workflowTools = makeSubmissionWorkflowTools(true);
	}

	private WorkflowToolsBackend makeSubmissionWorkflowTools(bool canReceiveAsk)
	{
		return makeAppDispatchTestBackend(app, WorkflowToolsHost(
			canReceiveAsk: (int tid) => canReceiveAsk,
			getTask: (int tid) => withTestProcessQueue(tid in app.tasks),
			taskSessionRunner: () => app.taskSessionRunner,
			persistYieldGatesNagged: &app.persistence.setYieldGatesNagged,
			derivedTextJobs: () => app.derivedTextJobs,
			isSingletonTask: &app.taskCreation.isSingletonTask,
			persistNeedsAttention: &app.persistence.setNeedsAttention,
			transitionTaskFrom: (tid, from, to, notification) =>
				app.taskLifecycle.transitionTask(tid, from, to, notification),
			readPromptFile: &app.taskPrompts.readPromptFile,
			sendKnownSystemMessage: (tid, target, claim, kind, body) =>
				app.sendKnownSystemMessage(tid, target, claim, kind, body),
			onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
		));
	}

}

version (unittest) package(cydo.server) WorkflowToolsBackend makeAppDispatchTestBackend(App app, WorkflowToolsHost host)
{
	import std.datetime : Clock;

	host.liveToolCalls = app.liveToolCalls;
	host.taskAgent = tid => app.taskAgent(tid);
	host.activateRunningTurn = tid => app.activateRunningTurn(tid, false);
	host.touchTask = (int tid) { app.tasks[tid].lastActive = Clock.currStdTime; };
	host.persistLastActive = &app.persistence.setLastActive;
	host.broadcastTaskUpdate = &app.taskList.broadcastTaskUpdate;
	return makeTestWorkflowToolsBackend(host);
}

version (unittest) package(cydo.server) WsMessage testBrowserSubmission(int tid, string text,
	string nonce)
{
	WsMessage message;
	message.type = "message";
	message.tid = tid;
	message.content = JSONFragment(toJson([ContentBlock("text", text)]));
	message.correlation_id = nonce;
	return message;
}

version (unittest)
{
	package(cydo.server) enum persistedBrowserNonce = "00000000-0000-4000-8000-000000000001";
	package(cydo.server) enum freshBrowserNonce = "00000000-0000-4000-8000-000000000099";

	// Standalone prompt from the Claude 2.1.330 burst captured in claude_queue.d.
	package(cydo.server) enum canonicalBrowserTranscript = q"JSONL
{"parentUuid":null,"isSidechain":false,"promptId":"5715c8e6-89b0-4f7f-b1fb-a0538039204c","type":"user","message":{"role":"user","content":"reply with text 1"},"uuid":"00000000-0000-4000-8000-000000000001","timestamp":"2026-11-25T14:19:39.312Z","permissionMode":"bypassPermissions","promptSource":"sdk","turnOrigin":"sdk","turnPosition":{"promptIndex":0,"turnIndex":1},"turnAttributionKey":"00000000-0000-4000-8000-000000000001","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-burst-3-False/cwd","sessionId":"917b218a-5e19-494b-9937-4ad3b016c631","version":"2.1.330","gitBranch":"HEAD"}
JSONL";

	package(cydo.server) enum steeringBrowserTranscript = q"JSONL
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-29T20:26:45.233Z","sessionId":"3b82c6d6-b915-4f81-8c1e-86596ec2d008","content":"reply with text 1"}
{"type":"queue-operation","operation":"remove","timestamp":"2026-11-29T20:26:46.867Z","sessionId":"3b82c6d6-b915-4f81-8c1e-86596ec2d008","content":"reply with text 1","reason":"absorbed_mid_turn","commandUuid":"00000000-0000-4000-8000-000000000001","deliveryId":"3fcdfb32-1125-41f9-93ad-574fbcfe8011"}
{"parentUuid":"baf7611e-e057-40b6-bbe3-bef2474a8215","isSidechain":false,"attachment":{"type":"queued_command","prompt":"reply with text 1","source_uuid":"00000000-0000-4000-8000-000000000001","delivery_id":"3fcdfb32-1125-41f9-93ad-574fbcfe8011","commandMode":"prompt","origin":{"kind":"human"},"timestamp":"2026-11-29T20:26:45.233Z","humanTurn":true},"type":"attachment","uuid":"c46fa9d8-c8ea-4643-8be9-f6e3377d84e8","timestamp":"2026-11-29T20:26:45.233Z","rendered":[{"content":"<system-reminder>\nThe user sent a new message while you were working:\nreply with text 1\n\nThis is how Claude Code surfaces messages the user sends mid-turn — within the running turn, often alongside the next tool result, rather than as a separate conversation turn. Address the message above as you continue this turn.\n</system-reminder>"}],"renderedRole":"system","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/56906/merged-runs/330-steer-1-False-human/cwd","sessionId":"3b82c6d6-b915-4f81-8c1e-86596ec2d008","version":"2.1.330","gitBranch":"HEAD"}
JSONL";

	package(cydo.server) void withDeferredBrowserTranscript(string transcript, string agentName,
		void delegate(GatedSubmissionFixture) verify)
	{
		import std.uuid : randomUUID;
		import cydo.runtime.launch.types : NativeHistoryProfile;

		auto historyScratch = TestDir("a");
		auto path = buildPath(historyScratch.path, "history.jsonl");
		write(path, transcript);
		scope(exit) remove(path);
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto td = &fixture.app.tasks[fixture.tid];
		td.agentName = agentName;
		td.agentSessionId = "browser-session";
		auto agent = fixture.app.runtimeState.registeredAgent(agentName);
		(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent = agent;
		fixture.resolveHistoryWith((int tid) {
			assert(tid == fixture.tid);
			auto profile = NativeHistoryProfile(agent.driver, projectScratch.path);
			if (auto driver = HistoryAccess.driverServingHistory(agent))
				return TaskHistoryResolution.access(
					HistoryAccess.driverServed(driver, profile, td.agentSessionId));
			return TaskHistoryResolution.access(
				HistoryAccess(agent, profile, td.agentSessionId, path));
		});
		td.history.reset(watermarkFromPath(path));
		fixture.app.clientHub.subscribe(fixture.socket, fixture.tid, Nullable!HistoryOperations.init, td.history.deliveryGeneration);
		assert(!td.history.isLoaded);
		verify(fixture);
	}

	package(cydo.server) void submitBrowserTestMessage(GatedSubmissionFixture fixture, string nonce)
	{
		fixture.app.handleUserMessage(fixture.socket,
			testBrowserSubmission(fixture.tid, "browser submission", nonce));
		drainNextTicks();
	}

	package(cydo.server) void assertBrowserDuplicate(GatedSubmissionFixture fixture, string nonce)
	{
		assert(fixture.socket.sent.length == 1);
		auto receipt = jsonParse!BrowserSubmissionDuplicateEvent(fixture.socket.sent[0]);
		assert(receipt.type == "cydo/submission_duplicate"
			&& receipt.tid == fixture.tid && receipt.browser_nonce == nonce);
	}

	package(cydo.server) void verifyPersistedBrowserDuplicate(string transcript, string nonce)
	{
		withDeferredBrowserTranscript(transcript, "claude", (fixture) {
			auto observer = new TestWebSocket();
			scope(exit) observer.disconnectIfConnected("test complete", DisconnectType.requested);
			registerTestWebSocket(fixture.app, observer);
			fixture.app.clientHub.subscribe(observer, fixture.tid, Nullable!HistoryOperations.init, fixture.app.tasks[fixture.tid].history.deliveryGeneration);

			submitBrowserTestMessage(fixture, nonce);
			assertBrowserDuplicate(fixture, nonce);
			assert(fixture.session.sendCalls == 0 && fixture.submissionMessages.length == 0);
			assert(observer.sent.length == 0);
			assert(fixture.app.tasks[fixture.tid].history.isLoaded);
		});
	}

	package(cydo.server) void acceptClaudeBrowserTestMessage(GatedSubmissionFixture fixture, string nonce)
	{
		assert(fixture.session.sendCalls == 1);
		fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		assert(submissionRejectionCount(fixture.socket.sent) == 0);
		assert(fixture.submissionMessages.length == 1);
		auto envelope = jsonParse!UnconfirmedUserEventEnvelope(fixture.submissionMessages[0]);
		assert(envelope.tid == fixture.tid);
		assert(envelope.browser_nonce == nonce);
	}
}

version (unittest) package(cydo.server) string testUserCorrelation(TranslatedEvent event)
{
	return jsonParse!ItemStartedEvent(event.translated).correlation_id;
}

version (unittest) package(cydo.server) auto assertBrowserRejection(
	TestWebSocket socket, string nonce, int tid, BrowserSubmissionRejectionKind kind)
{
	import std.algorithm : find;
	import std.conv : to;

	assert(submissionRejectionCount(socket.sent) == 1);
	auto frame = socket.sent.find!(frame =>
		jsonParse!SubmissionRejectionProbe(frame).type == "cydo/submission_rejected")[0];
	auto rejection = parseJSON(frame);
	assert(rejection["type"].str == "cydo/submission_rejected"
		&& rejection["correlation_id"].str == nonce && rejection["kind"].str == kind.to!string);
	if (tid >= 0)
		assert(rejection["tid"].integer == tid);
	else
		assert("tid" !in rejection);
	return rejection;
}

version (unittest) package(cydo.server) enum HistorySubmissionCase { ordered, invalidWindow, disconnected, paused }

version (unittest) package(cydo.server) void testDeferredBrowserSubmission(HistorySubmissionCase scenario)
{
	import std.algorithm : countUntil;
	import cydo.workflow.history.native_history : DriverHistoryTestAgent;

	auto scratch = TestDir("a");
	auto read = new Promise!DriverHistory;
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path,
		(int, HistoryAccess) => read);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	app.clientHub.unsubscribeAll(tid);
	task.history.reset(Watermark.driverServed());
	auto agent = new DriverHistoryTestAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, "/unused-profile"), "driver-session");
	size_t wakes;
	if (scenario == HistorySubmissionCase.paused)
	{
		auto host = TaskSessionRunnerHost(
			persistTaskPaused: &app.persistence.setTaskPaused,
			pauseUnavailableReason: &app.runtimeState.pauseUnavailableReason,
		);
		auto runner = new GatedSubmissionRunner(app, fixture.session, true, host);
		runner.onLaunch = (int) { ++wakes; };
		app.taskSessionRunner = runner;
		task.status = TaskStatus.alive;
		task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Dead);
	}
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(access));

	enum first = "00000000-0000-4000-8000-0000000000a1";
	enum second = "00000000-0000-4000-8000-0000000000a2";
	enum third = "00000000-0000-4000-8000-0000000000a3";
	auto message = testBrowserSubmission(tid, "first", first);
	TestWebSocket sender;
	sender = new TestWebSocket((string frame) {
		if (scenario == HistorySubmissionCase.ordered
			&& jsonParse!TestPublicationProbe(frame).type == "task_history_end")
			app.handleUserMessage(sender, testBrowserSubmission(tid, "third", third));
	});
	scope (exit)
		sender.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, sender);
	app.handleRequestHistory(sender, RequestHistory(tid: tid,
		start_before: scenario == HistorySubmissionCase.invalidWindow ? 1 : 0));
	app.handleWsMessage(sender, toJson(message));
	if (scenario == HistorySubmissionCase.ordered)
		app.handleUserMessage(sender, testBrowserSubmission(tid, "second", second));
	assert(task.history.isLoading && sender.sent.length == 0 && fixture.session.sendCalls == 0);
	if (scenario == HistorySubmissionCase.disconnected)
	{
		assert(sender.state == ConnectionState.connected);
		sender.disconnect("sender left", DisconnectType.requested);
	}
	if (scenario == HistorySubmissionCase.paused)
	{
		app.handleWsMessage(sender, toJson(WsMessage(type: "pause", tid: tid)));
		assert(task.paused && app.taskSessionRunner.sessionForTask(tid) is null);
		app.handleWsMessage(sender, toJson(testBrowserSubmission(tid, "sent while paused", second)));
		assert(task.history.isLoading);
		assert(assertBrowserRejection(sender, second, tid,
			BrowserSubmissionRejectionKind.validation)["reason"].str == "Task is paused");
		assert(second !in task.cancelledNonces && second !in task.inFlightUiNonceLineage);
		sender.sent = null;
	}
	read.fulfill(DriverHistory.init);
	drainNextTicks();

	if (scenario == HistorySubmissionCase.disconnected)
	{
		assert(sender.sent.length == 0 && fixture.session.sendCalls == 0 && task.history.length == 0);
		return;
	}
	if (scenario == HistorySubmissionCase.invalidWindow)
	{
		assert(jsonParse!TestPublicationProbe(sender.sent[0]).type == "error");
		auto rejection = assertBrowserRejection(sender, first, tid, BrowserSubmissionRejectionKind.validation);
		assert(!app.clientHub.isSubscribed(sender, tid));
		app.handleUserMessage(fixture.socket, message);
		assert(assertBrowserRejection(fixture.socket, first, tid,
			BrowserSubmissionRejectionKind.validation)["reason"] == rejection["reason"]);
		drainNextTicks();
		assert(fixture.session.sendCalls == 0 && task.history.length == 0);
		return;
	}

	assert(app.clientHub.isSubscribed(sender, tid));
	const historyEnd = sender.sent.countUntil!(frame =>
		jsonParse!TestPublicationProbe(frame).type == "task_history_end");
	assert(historyEnd >= 0);
	assert(sender.sent[0 .. historyEnd].countUntil!(frame =>
		("unconfirmedUserEvent" in parseJSON(frame)) !is null) == -1);
	if (scenario == HistorySubmissionCase.paused)
	{
		auto rejection = assertBrowserRejection(sender, first, tid, BrowserSubmissionRejectionKind.validation);
		assert(rejection["reason"].str == "Task is paused");
		assert(fixture.session.sendCalls == 0 && wakes == 0);
		assert(task.turns.quiescent && !task.processQueue.alivePending && task.history.length == 0);
		assert(first !in task.inFlightUiNonceLineage && first !in task.cancelledNonces);

		app.handleWsMessage(sender, toJson(WsMessage(type: "unpause", tid: tid)));
		drainNextTicks();
		assert(!task.paused && wakes == 1 && fixture.session.sendCalls == 0);
		app.handleWsMessage(sender, toJson(message));
		drainNextTicks();
		assert(fixture.session.correlations == [first] && wakes == 1);
		fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(task.history.length == 1 && submissionRejectionCount(sender.sent) == 1);

		task.paused = true;
		assert(first in task.recentNonces);
		auto before = sender.sent.length;
		app.handleWsMessage(sender, toJson(message));
		assert(sender.sent.length == before + 1);
		auto duplicate = jsonParse!BrowserSubmissionDuplicateEvent(sender.sent[$ - 1]);
		assert(duplicate.type == "cydo/submission_duplicate" && duplicate.browser_nonce == first);

		task.cancelledNonces[second] = BrowserSubmissionRejection(
			BrowserSubmissionRejectionKind.session_ended, "Session closed");
		task.inFlightUiNonceLineage[third] = task.history.lineage;
		app.handleWsMessage(sender, toJson(testBrowserSubmission(tid, "cancelled", second)));
		auto cancelled = jsonParse!BrowserSubmissionRejectedEvent(sender.sent[$ - 1]);
		assert(cancelled.correlation_id == second && cancelled.kind == BrowserSubmissionRejectionKind.session_ended
			&& cancelled.reason == "Session closed");
		before = sender.sent.length;
		app.handleWsMessage(sender, toJson(testBrowserSubmission(tid, "in flight", third)));
		assert(sender.sent.length == before && fixture.session.sendCalls == 1);
		return;
	}

	foreach (i, text; ["first", "second", "third"])
	{
		assert(fixture.session.sendCalls > i);
		assert(fixture.session.contents[i] == [ContentBlock("text", text)]);
		fixture.session.accept(i, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
	}
	string[] receiptNonces;
	foreach (frame; sender.sent[historyEnd + 1 .. $])
		if ("unconfirmedUserEvent" in parseJSON(frame))
			receiptNonces ~= jsonParse!UnconfirmedUserEventEnvelope(frame).browser_nonce;
	assert(receiptNonces == [first, second, third]);
	assert(fixture.session.sendCalls == 3 && task.history.length == 3);
	auto outsider = new TestWebSocket;
	scope(exit) outsider.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, outsider);
	app.handleUserMessage(outsider, message);
	assert(outsider.sent.length == 1);
	assert(jsonParse!TestPublicationProbe(outsider.sent[0]).type == "cydo/submission_duplicate");
	assert(fixture.session.sendCalls == 3);
}

version (unittest) package(cydo.server) final class PendingBatchDeletionFixture
{
	App app;
	int parent, deleted, survivor;
	string[] deliveries;
	int[2][] focusHints;

	this(bool hasSibling)
	{
		auto configScratch = TestDir("a");
		app = new App(configScratch.path);
		app.persistence = Persistence(":memory:", Durability.fast);
		app.initializeDraftImageService();
		parent = app.persistence.createTask();
		deleted = app.persistence.createTask();
		app.tasks[parent] = TaskData(parent, "local", "/tmp/cydo-app-delete-batch");
		app.tasks[parent].firstSubmissionAccepted = true;
		addChild(deleted, 0);
		if (hasSibling)
		{
			survivor = app.persistence.createTask();
			addChild(survivor, 1);
			app.tasks[survivor].status = TaskStatus.active;
		}
		app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: (int tid) => tid in app.tasks,
		));
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(getTask: (int tid) => tid in app.tasks, taskAgent: &app.taskAgent));
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			canReceiveAsk: (int tid) => true,
			validateContinuationLaunch: &app.taskSettings.validateContinuationLaunch,
			validateStoredTemplateOverrides: &app.taskSettings.validateStoredTemplateOverrides,
			getTask: (int tid) => withTestProcessQueue(tid in app.tasks),
			broadcastFocusHint: (int fromTid, int toTid) {
				focusHints ~= [fromTid, toTid];
			},
			persistTaskDepResult: &app.persistence.setTaskDepResult,
			loadTaskDeps: &app.persistence.loadTaskDeps,
			loadQuestions: &app.persistence.loadQuestions,
			persistRemoveTaskBatch: &app.persistence.removeTaskBatch,
			shuttingDown: () => false,
			systemKeyword: () => "SYSTEM",
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
				string[string] vars, string bodyVar) => "{}",
			sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
				string meta, string nonce, void delegate(TaskData*) commit) {
				assert(tid == parent && blocks.length == 1);
				deliveries ~= blocks[0].text;
				if (commit !is null) commit(&app.tasks[tid]);
				app.tasks[tid].turns.accept(claim);
				return resolve(SubmissionOutcome());
			},
			wakeSession: (int tid, TaskWakeWrite write) => resolve().then(() => write(null)),
			broadcastTaskUpdate: (int tid) {},
			outputPath: (const TaskData* td) => "",
			taskProducesCommitOutput: (string path, string typ) => false,
		));
	}

	private void addChild(int tid, size_t ordinal)
	{
		app.tasks[tid] = TaskData(tid, "local", "/tmp/cydo-app-delete-batch");
		app.tasks[tid].parentTid = parent;
		app.tasks[tid].relationType = "subtask";
		app.persistence.addTaskDep(parent, tid, cast(ulong) deleted, ordinal);
	}

	void deletePendingChild()
	{
		app.handleDeleteTaskMsg(WsMessage(type: "delete_task", tid: deleted));
		assert(deleted !in app.tasks);
		drainNextTicks();
	}

	void completeSibling()
	{
		app.tasks[survivor].status = TaskStatus.completed;
		app.tasks[survivor].resultText = "survivor-result";
		assert(app.workflowTools.recordChildTerminal(survivor));
		drainNextTicks();
	}

	void assertBatchCleared()
	{
		assert(!app.workflowTools.hasOutstandingWork(parent));
		assert(app.persistence.loadTaskDeps().length == 0);
	}
}

version (unittest) package(cydo.server) GatedSubmissionFixture deferredClaudeHistoryFixture()
{
	GatedSubmissionFixture fixture;
	scope (failure)
		if (fixture !is null)
			fixture.socket.disconnectIfConnected("fixture setup failed", DisconnectType.requested);
	auto projectScratch = TestDir("a");
	fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	td.history.reset(Watermark.unreadable());
	fixture.resolveHistoryWith((int) =>
		TaskHistoryResolution.unavailable(UnavailableHistory(
			UnavailableHistoryKind.context, "claude", "missing-session",
			"The derived history file does not exist")));
	return fixture;
}

version (unittest) package(cydo.server) void assertTaskWriteResult(string frame, const WsMessage request, string error = null)
{
	auto result = jsonParse!TaskWriteResultMessage(frame);
	assert(result.type == "task_write_result" && result.tid == request.tid
		&& result.correlation_id == request.correlation_id);
	assert(result.error == error, result.error);
}

version (unittest) @JSONPartial package(cydo.server) struct TestDiagnosticProbe
{
	string type;
	string subject;
	string body;
}

version (unittest) @JSONPartial package(cydo.server) struct TestPublicationProbe
{
	@JSONOptional string type;
	@JSONOptional JSONFragment unconfirmedUserEvent;
	@JSONOptional JSONFragment event;
}

version (unittest) @JSONPartial package(cydo.server) struct SubmissionRejectionProbe
{
	@JSONOptional string type;
	@JSONOptional string correlation_id;
	@JSONOptional int tid;
	@JSONOptional string kind;
	@JSONOptional string reason;
}

version (unittest) package(cydo.server) size_t submissionRejectionCount(string[] frames)
{
	return frames.count!(frame => jsonParse!SubmissionRejectionProbe(frame).type == "cydo/submission_rejected");
}

version (unittest) package(cydo.server) enum ObsoleteEndScanOutcome { pass, retry, fail }

version (unittest) package(cydo.server) void testSubmissionThroughExit(string scenario, bool withdrawFirst = true,
	ObsoleteEndScanOutcome scanOutcome = ObsoleteEndScanOutcome.pass)
{
	import std.algorithm : canFind, endsWith, find, startsWith;
	import std.conv : to;
	import cydo.protocol : AnswerResult;
	import cydo.workflow.sessions.disk_usage : DiskEvaluation;
	import cydo.domain.tasks.model : PendingContinuation;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	void drainSubmissionTick()
	{
		auto handlers = &__traits(getMember, socketManager, "nextTickHandlers");
		assert(handlers.length);
		handlers.drain();
	}

	@JSONPartial struct RejectionReceipt
	{
		int tid;
		string correlation_id;
		string kind;
		string reason;
	}

	bool noticeOnly = scenario == "startup notice only";
	bool checkWireOrder = scenario.canFind("-wire");
	bool failedConsumer = scenario == "question during failed consumer auto-end";
	bool batchDuringConsumerExit = scenario == "question and batch during consumer auto-end";
	bool consumerAutoEnd = failedConsumer || batchDuringConsumerExit
		|| scenario == "question during consumer auto-end";
	bool crashAfterPresentation = scenario == "question during auto-end then crash";
	bool copilotAsk = scenario == "copilot ask during shutdown";
	bool completionScenario = scenario == "completed turn with refused successor"
		|| scenario == "refused successor before the turn result"
		|| scenario == "accepted successor supersedes the deferred result";
	bool deliveryRefusal = scenario.startsWith("refused") && scenario.endsWith("mailbox delivery");
	bool awaitedDeliveryRefusal = scenario == "refused awaited mailbox delivery";
	bool senderPurpose = scenario.startsWith("purpose: ");
	bool gatePurpose = scenario == "purpose: gate retry";
	bool liveSubtaskSteering = scenario == "live subtask steering";
	bool heldEnd = scenario.startsWith("held End");
	bool mailboxWithdrawal = scenario.startsWith("held End fixture only mailbox withdrawal");
	bool parkedAskReminder = scenario == "held End disk scan with parked Ask and owed question";
	bool heldEndGate = scenario.startsWith("held End gate");
	bool endDiskProbe = scenario.startsWith("held End disk scan") || scenario.startsWith("held End MCP first");
	auto firstDiskScan = new Promise!DiskEvaluation;
	auto secondDiskScan = new Promise!DiskEvaluation;
	bool historyCancelledGate = scenario == "held End gate history cancelled after send";
	bool undoIdleAfterRefusal = scenario == "held End gate refused before undo becomes idle";
	bool mootGateRefusal = historyCancelledGate || undoIdleAfterRefusal;
	bool missingOutputs = (!heldEnd && !liveSubtaskSteering) || heldEndGate;
	bool answerReminder = scenario.canFind("answer reminder");
	bool emptyMailboxAtGrant = scenario == "empty mailbox at grant";
	bool questionAutoEnd = consumerAutoEnd || scenario == "question during auto-end"
		|| crashAfterPresentation || copilotAsk;

	auto gitEnv = testGitEnvironment();
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-initial-submission-exit");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	mkdirRecurse(root);

	auto projectPath = buildPath(root, "project");
	mkdirRecurse(projectPath);
	auto defs = buildPath(root, "defs");
	mkdirRecurse(buildPath(defs, "prompts"));
	write(buildPath(defs, "prompts", "blank.md"), "Blank prompt\n");
	mkdirRecurse(buildPath(defs, "system_prompts"));
	write(buildPath(defs, "system_prompts", "master.md"), "{{role_prompt}}");
	if (senderPurpose || heldEnd)
	{
		write(buildPath(defs, "system_prompts", "role.md"), "Task role");
		write(buildPath(defs, "prompts", "approve_and_retry.md"), "Retry {{tool_name}}");
		write(buildPath(defs, "prompts", "background_work_reminder.md"), "{{background_work}}");
	}
	mkdirRecurse(buildPath(defs, "gates"));
	write(buildPath(defs, "gates", "missing_outputs.md"), "{{missing_outputs}}\n");
	if (endDiskProbe)
		write(buildPath(defs, "gates", "disk_cleanup.md"), "Clean disk now\n");
	write(buildPath(defs, "prompts", "start.md"), "{{task_description}}\n");
	write(buildPath(defs, "task-types.yaml"),
		"user_entry_points:\n"
		~ "  direct:\n"
		~ "    task_type: direct_test\n"
		~ "    description: Direct\n"
		~ "    prompt_template: prompts/start.md\n"
		~ "task_types:\n"
		~ "  direct_test:\n"
		~ "    model_class: large\n"
		~ (senderPurpose ? "    system_prompt_template: system_prompts/role.md\n" : "")
		~ "  worker:\n    model_class: large\n"
		~ "  yielding:\n"
		~ "    model_class: large\n"
		~ "    on_yield:\n"
		~ "      task_type: direct_test\n"
		~ "      prompt_template: prompts/blank.md\n");

	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-codex-initial-submission-exit.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope (exit)
		fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.runtimeState.testConfig.system_keyword = "SYSTEM";
	if (endDiskProbe)
		fixture.app.runtimeState.testConfig.disk_cleanup_threshold_bytes = 1;
	fixture.app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "test", root: root)];
	fixture.app.taskDirTemplate = parsePromptTemplateText("{{ workspace_root }}/tasks/{{ tid }}");
	fixture.app.taskTypeCatalog = new TaskTypeCatalog(fixture.app.configDir, defs,
		buildPath(defs, "task-types.yaml"), (string name) => (name == "codex" || name == "copilot") ? [name] : null);
	fixture.app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		getTask: (int tid) {
			auto task = tid in fixture.app.tasks;
			return task is null ? null : task;
		},
		workspaces: () => fixture.app.config.workspaces,
		taskDirTemplate: () => fixture.app.taskDirTemplate,
	));
	int branchProbes, diskScans;
	int terminalWakes, yieldWakes, restartNudges;
	int completedTurns;
	bool historyReset;
	bool shuttingDown;
	auto endWakeGate = new Promise!void;
	int endWakeAttempts;
	fixture.app.taskLifecycle = TaskLifecycle(
		getTask: (int tid) {
			auto task = tid in fixture.app.tasks;
			return task is null ? null : task;
		},
		persistStatus: &fixture.app.persistence.setLifecycleStatus,
		persistNeedsAttention: (int tid, bool needsAttention) {
			fixture.app.persistence.setNeedsAttention(tid, needsAttention);
		},
		onTaskTerminal: (int tid) {
			if (questionAutoEnd || mailboxWithdrawal || parkedAskReminder)
				fixture.app.workflowTools.onTaskTerminal(tid);
			if (scenario == "terminal mailbox wake" || scenario.startsWith("mailbox rejected"))
			{
				++terminalWakes;
				fixture.app.workflowTools.pump(tid);
			}
		},
		publishSnapshot: (int tid) {
			fixture.app.taskList.broadcastTaskUpdate(tid);
		},
	);
	fixture.app.systemMessageNormalizer = new SystemMessageNormalizer(
		SystemMessageNormalizerHost(
			systemKeyword: () => fixture.app.config.system_keyword,
			projectPathForTask: (int tid) {
				auto task = tid in fixture.app.tasks;
				return task is null ? null : task.projectPath;
			},
			taskTypesForProject: (string path) =>
				fixture.app.taskTypeCatalog.getTaskTypesForProject(path),
			entryPointsForProject: (string path) =>
				fixture.app.taskTypeCatalog.getEntryPointsForProject(path),
			loadTemplateText: (string templateName, string path) => "",
		));
	string[] recoveryDiagnostics;
	fixture.app.workflowTools = makeAppDispatchTestBackend(fixture.app, WorkflowToolsHost(
		canReceiveAsk: (int tid) => true,
		taskSessionRunner: () => fixture.app.taskSessionRunner,
		persistYieldGatesNagged: &fixture.app.persistence.setYieldGatesNagged,
		sessionForTask: &fixture.app.sessionForTask,
		canWrite: (tid, session) => fixture.app.taskSessionRunner.canWrite(tid, session),
		appendTaskDiagnostic: (tid, subject, body) =>
			fixture.app.historyPipeline.appendTaskDiagnostic(tid, subject, body),
		derivedTextJobs: () => fixture.app.derivedTextJobs,
		isSingletonTask: &fixture.app.taskCreation.isSingletonTask,
		persistNeedsAttention: &fixture.app.persistence.setNeedsAttention,
		sendKnownSystemMessage: (tid, target, claim, kind, body) =>
			fixture.app.sendKnownSystemMessage(tid, target, claim, kind, body),
		appendAndBroadcastRecoveryDeliveryDiagnostic: (int tid, string subject, string body) {
			recoveryDiagnostics ~= subject ~ ": " ~ body;
		},
		taskAlive: (int tid) => fixture.app.taskSessionRunner.sessionForTask(tid) !is null,
		claimTurn: (int tid, TurnPurpose purpose) => fixture.app.taskSessionRunner.claimTurn(tid, purpose),
		getTask: (int tid) => withTestProcessQueue(tid in fixture.app.tasks),
		loadTaskDeps: &fixture.app.persistence.loadTaskDeps,
		persistAddTaskDep: &fixture.app.persistence.addTaskDep,
		persistTaskDepResult: &fixture.app.persistence.setTaskDepResult,
		persistResultText: &fixture.app.persistence.setResultText,
		outputPath: (const TaskData* task) => "",
		taskProducesCommitOutput: (string path, string type) => false,
		loadQuestions: &fixture.app.persistence.loadQuestions,
		persistRemoveTaskBatch: &fixture.app.persistence.removeTaskBatch,
		persistInsertQuestion: &fixture.app.persistence.insertQuestion,
		persistAnswerQuestion: &fixture.app.persistence.answerQuestion,
		persistRemindQuestion: &fixture.app.persistence.remindQuestion,
		persistDeleteQuestion: &fixture.app.persistence.deleteQuestion,
		afterWorkspacesSettled: lookup => resolve().then(lookup),
		placementsShareWorkspace: (aWorkspace, aProjectPath, bWorkspace, bProjectPath) => true,
		transitionTask: (int tid, TaskStatus from, TaskStatus to, TaskNotificationChange notify) {
			fixture.app.taskLifecycle.transitionTask(tid, from, to, notify);
		},
		transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange notify) {
			fixture.app.taskLifecycle.transitionTask(tid, from, to, notify);
		},
		readPromptFile: (string path, string projectPath, string[string] vars) {
			if (path == "prompts/sub_task_waiting_for_answer.md")
			{
				if (scenario == "missing answer reminder template")
					throw new Exception("missing answer reminder template");
				return vars["question"];
			}
			if (path == "prompts/background_work_reminder.md" || path.startsWith("gates/"))
				return fixture.app.taskPrompts.readPromptFile(path, projectPath, vars);
			return vars["message"];
		},
		broadcastFocusHint: (int fromTid, int toTid) {},
		shuttingDown: () => shuttingDown,
		wakeSession: (int tid, TaskWakeWrite send) {
			if (scenario == "held End with refused delivery" || scenario == "held End with rejected wake"
				|| scenario == "held End with refused terminal delivery")
			{
				++endWakeAttempts;
				return endWakeGate.then(() => fixture.app.wakeWorkflowTask(tid, send));
			}
			return fixture.app.wakeWorkflowTask(tid, send);
		},
		systemKeyword: () => "SYSTEM",
		buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
			string[string] vars, string bodyVar) =>
			(kind == KnownSystemMessageKind.missingRequiredOutputs
				|| kind == KnownSystemMessageKind.diskCleanupRequest
				|| kind == KnownSystemMessageKind.worktreeBranchRequest)
				? fixture.app.systemMessageNormalizer.buildKnownSystemMessageMeta(kind, subject, vars, bodyVar)
				: "",
		sendTaskMessage: (int tid, AgentSession target, TurnClaim claim,
			const(ContentBlock)[] blocks, const(ContentBlock)[] broadcastContent, string meta, string nonce, void delegate(TaskData*) commit) =>
			fixture.app.sendTaskMessage(tid, target, claim, blocks, broadcastContent, meta, nonce, acceptedSubmissionMutation: commit),
		settleClaim: (int tid, TurnClaim claim, SubmissionOutcome outcome) =>
			fixture.app.taskSessionRunner.settleClaim(tid, claim, outcome),
		onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
		resettleIdle: (int tid) {
			if (mailboxWithdrawal || endDiskProbe)
				fixture.app.taskSessionRunner.resettleIdle(tid);
		},
		sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim,
			const(ContentBlock)[] blocks, string meta, string nonce, void delegate(TaskData*) commit) =>
			fixture.app.sendTaskMessage(tid, target, claim, blocks, null, meta, nonce, acceptedSubmissionMutation: commit),
	));

	auto codexAgent = new GatedSubmissionCodexAgent;
	codexAgent.useNoticeRoute = noticeOnly;
	auto copilotAgent = copilotAsk ? new GatedSubmissionCopilotAgent : null;
	auto agent = copilotAsk ? cast(Agent) copilotAgent : codexAgent;
	auto agentName = copilotAsk ? "copilot" : "codex";
	GatedSubmissionSession latestSession()
	{
		return copilotAsk ? copilotAgent.session : codexAgent.session;
	}
	fixture.app.runtimeState.testAgentsByName[agentName] = agent;
	fixture.app.runtimeState.testConfig.agents[agentName] = fixture.app.runtimeState.testConfig.agents["test"];
	string[] launchDiagnostics;
	string launchDiagnosticBody;
	auto runner = new PreparedSubmissionExitRunner(root, TaskSessionRunnerHost(
		currentConfig: () => &fixture.app.runtimeState.testConfig(),
		getTask: (int tid) {
			auto task = tid in fixture.app.tasks;
			return task is null ? null : task;
		},
		agentForTask: (int tid) => cast(Agent) agent,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		setAgentSessionId: (int tid, string sessionId) {},
		startJsonlWatch: (int tid) {},
		broadcastHistoryOperations: (int tid) {},
		currentAgentScopeHost: () => fixture.app.runtimeState.agentScopeHost,
		broadcastTask: (int tid, TranslatedEvent event) {
			if (noticeOnly)
				fixture.app.clientHub.sendTo(fixture.socket, Data(event.translated.representation));
		},
		publishTaskSnapshot: (int tid) {
			fixture.app.taskList.broadcastTaskUpdate(tid);
		},
		pump: (int tid) => fixture.app.workflowTools.pump(tid),
		hasOutstandingWork: (int tid) => (endDiskProbe || mailboxWithdrawal) && fixture.app.workflowTools.hasOutstandingWork(tid),
		hasLiveBatchOwner: (int tid) => ((gatePurpose || liveSubtaskSteering) && fixture.app.workflowTools.hasLiveBatchOwner(tid))
			|| scenario == "yield retry wake" || consumerAutoEnd || answerReminder
			|| emptyMailboxAtGrant || awaitedDeliveryRefusal,
		checkOutputGate: (int tid) =>
			YieldGateFinding(YieldGate.outputs, missingOutputs ? "missing output" : null),
		taskDir: (const TaskData* task) => fixture.app.taskPathResolver.taskDir(task),
		worktreePath: &fixture.app.taskPathResolver.worktreePath,
		resolveSharedTmpPath: (int tid) => buildPath(root, "shared-tmp"),
		evaluateDiskUsage: (int tid) {
			++diskScans;
			if (endDiskProbe)
				return diskScans == 1 ? firstDiskScan : secondDiskScan;
			return mootGateRefusal
				? reject!DiskEvaluation(new Exception("Unexpected disk scan after moot End gate refusal"))
				: resolve(DiskEvaluation.init);
		},
		checkWorktreeBranchGate: (int tid) {
			++branchProbes;
			return fixture.app.taskSessionRunner.checkWorktreeBranchGate(tid);
		},
		markYieldGateNagged: (tid, gate) => fixture.app.workflowTools.markYieldGateNagged(tid, gate),
		requestYieldGateRetry: (int tid, YieldGateFinding finding) {
			++yieldWakes;
			fixture.app.workflowTools.requestYieldGateRetry(tid, finding);
		},
		hasPendingChildQuestion: &fixture.app.workflowTools.hasPendingChildQuestion,
		failPresentedChildQuestions: &fixture.app.workflowTools.failPresentedChildQuestions,
		persistYieldedOutcome: &fixture.app.persistence.setYieldedOutcome,
		finalizeCompletedSubTask: &fixture.app.workflowTools.finalizeCompletedSubTask,
		sendPendingChildAnswerReminder: (int tid, AgentSession target) =>
			(answerReminder || heldEnd) && fixture.app.workflowTools.sendPendingChildAnswerReminder(tid, target),
		sendBackgroundWorkReminder: (tid, target, running) => fixture.app.workflowTools.sendBackgroundWorkReminder(tid, target, running),
		onTaskTurnCompletedAlive: (int tid) {
			++completedTurns;
			if (completionScenario || mailboxWithdrawal)
				fixture.app.workflowTools.onTaskTurnCompletedAlive(tid);
		},
		recordChildTerminal: (int tid) => false,
		failSessionQuestionsOnExit: &fixture.app.workflowTools.failSessionQuestionsOnExit,
		failPendingPermissionPromptOnExit: (int tid) {},
		abandonToolCalls: (int tid) {},
		closeToolCalls: (int tid) {},
		openToolCalls: (int tid) {},
		decideToolPermission: delegate Promise!string(int tid, PermissionPrompt prompt,
			PermissionEscalation escalation) { assert(0, "unexpected call"); },
		decidePreToolUse: delegate ToolCallRuling(int tid, string toolName,
			JSONFragment input) { assert(0, "unexpected call"); },
		withdrawToolPermissionPrompt: (int tid, string toolUseId) {},
		cancelExitBackgroundWork: (int tid) {},
		spawnContinuation: (int tid) {},
		spawnOnYieldContinuation: (int tid) {},
		unparkMailbox: (int) {},
		sendSystemRestartNudge: (int tid, AgentSession target, TurnClaim claim, bool retry) {
			++restartNudges;
			return fixture.app.sendTaskMessage(tid, target, claim, [ContentBlock("text", "restart nudge")]);
		},
		resetHistoryWatermarkOnly: (int tid) {
			fixture.app.tasks[tid].history.reset(Watermark.none());
		},
		resetHistoryWatermarkAfterExit: (int tid) {
			fixture.app.tasks[tid].history.reload(Watermark.none());
			historyReset = true;
			fixture.app.emitTaskReload(tid);
		},
		touchAndPersistLastActive: (int tid) {},
		transitionTask: (int tid, TaskStatus expectedFrom, TaskStatus to,
			TaskNotificationChange notification) {
			fixture.app.taskLifecycle.transitionTask(tid, expectedFrom, to,
				notification);
		},
		transitionTaskFrom: (int tid, TaskStatus[] expectedFrom, TaskStatus to,
			TaskNotificationChange notification) {
			fixture.app.taskLifecycle.transitionTask(tid, expectedFrom, to,
				notification);
		},
		persistResultText: (int tid, string resultText) {
			fixture.app.persistence.setResultText(tid, resultText);
		},
		ensureHistoryLoadedForExit: delegate Nullable!TaskHistoryResolution(int tid) {
			assert(copilotAsk, "Driver-served exit must skip file history loading");
			return Nullable!TaskHistoryResolution.init;
		},
		finalReconcileJsonlIfPresent: (int tid, Nullable!TaskHistoryResolution resolution) {
			assert(copilotAsk, "Driver-served exit must skip file reconciliation");
		},
		appendTaskDiagnostic: (int tid, string subject, string body) {
			launchDiagnostics ~= subject;
			launchDiagnosticBody = body;
		},

		stopJsonlWatch: (int tid) {},
		shuttingDown: () => shuttingDown,
		taskTypeCatalog: fixture.app.taskTypeCatalog,
	), scenario == "manual resume loses workspace" ? (int tid) {
		auto current = &fixture.app.tasks[tid];
		fixture.app.taskPathResolver.workspaceRootForTask(tid, current.workspace, current.projectPath);
	} : null);
	fixture.app.taskSessionRunner = runner;

	WsMessage message;
	message.type = "create_task";
	message.workspace = "test";
	message.project_path = projectPath;
	message.agent_name = agentName;
	message.correlation_id = "00000000-0000-4000-8000-00000000003b";
	message.entry_point = "direct";
	if (scenario == "atomic create then end")
		message.correlation_id = "00000000-0000-4000-8000-000000000100";
	if (!noticeOnly && scenario != "first message then end" && scenario != "send then delete")
		message.content = JSONFragment(toJson(
			[ContentBlock("text", "first Codex message")]));
	fixture.app.taskCreation.createTask(fixture.socket, message);

	int createdTid;
	foreach (row; fixture.app.persistence.loadTasks())
		if (row.tid > createdTid)
			createdTid = row.tid;
	auto task = &fixture.app.tasks[createdTid];
	auto originalLineage = task.history.lineage;
	if (noticeOnly)
	{
		import cydo.protocol : ProcessStderrEvent;
		enum notice = "Waiting for the previous Codex app-server for /tmp/not found (pid 123) to exit";
		runner.resumeTask(createdTid).ignoreResult();
		drainNextTicks();
		auto route = cast(CodexSession) runner.sessionForTask(createdTid);
		assert(route !is null && !task.hadTurnResult);
		route.emitStartupWaitForTest(notice);
		import cydo.agent.drivers.codex : readyCodexSessionForTest;
		readyCodexSessionForTest(route);
		codexAgent.noticeRouteExit(1);
		drainNextTicksAndDueTimers();
		assert(launchDiagnostics.length == 0 && task.history.lineage == originalLineage,
			"Informational startup wait notice was treated as evidence of a missing executable");
		assert(task.error == "Process exited unexpectedly");
		@JSONPartial struct EventType { string type; }
		int displayed;
		foreach (frame; fixture.socket.sent)
		{
			if (jsonParse!EventType(frame).type == "process/stderr")
			{
				assert(jsonParse!ProcessStderrEvent(frame).text == notice);
				++displayed;
			}
		}
		assert(displayed == 1);
		return;
	}
	if (scenario == "send then delete")
	{
		fixture.app.clientHub.subscribe(fixture.socket, createdTid, Nullable!HistoryOperations.init, fixture.app.tasks[createdTid].history.deliveryGeneration);
		fixture.app.handleUserMessage(fixture.socket,
			testBrowserSubmission(createdTid, "pending message", "00000000-0000-4000-8000-000000000101"));
		auto deletingQueue = task.processQueue;
		assert(task.status == TaskStatus.pending && deletingQueue.alivePending);
		fixture.app.handleDeleteTaskMsg(WsMessage(type: "delete_task", tid: createdTid));
		drainNextTicks();
		assert(createdTid !in fixture.app.tasks && deletingQueue.taskDeleted);
		assert(latestSession is null && submissionRejectionCount(fixture.socket.sent) == 0);
		return;
	}
	if (scenario == "first message then end" || scenario == "atomic create then end")
	{
		bool atomic = scenario == "atomic create then end";
		if (!atomic)
		{
			fixture.app.clientHub.subscribe(fixture.socket, createdTid, Nullable!HistoryOperations.init, fixture.app.tasks[createdTid].history.deliveryGeneration);
			fixture.app.handleUserMessage(fixture.socket,
				testBrowserSubmission(createdTid, "first Codex message", "00000000-0000-4000-8000-000000000102"));
		}
		while (latestSession is null)
			drainSubmissionTick();
		auto session = latestSession;
		assert(session.sendCalls == 0);
		fixture.app.taskSessionRunner.endTask(createdTid);
		drainNextTicks();
		assert(session.closes == 1 && session.sendCalls == 0);
		assert(submissionRejectionCount(fixture.socket.sent) == 1 && task.history.length == 0);
		import std.algorithm : filter;
		@JSONPartial struct EventType { string type; }
		auto receipts = fixture.socket.sent.filter!(frame =>
			jsonParse!EventType(frame).type == "cydo/submission_rejected");
		auto receipt = jsonParse!RejectionReceipt(receipts.front);
		assert(receipt.kind == cast(string) BrowserSubmissionRejectionKind.session_ended
			&& receipt.tid == createdTid
			&& receipt.correlation_id == (atomic ? message.correlation_id : "00000000-0000-4000-8000-000000000102"));
		assert("00000000-0000-4000-8000-000000000102" !in task.inFlightUiNonceLineage);
		session.deliverServerExit(0);
		drainNextTicks();
		assert(task.status == TaskStatus.pending);
		return;
	}
	if (scenario == "initial wake superseded")
	{
		runner.requestDead(createdTid).ignoreResult();
		drainNextTicks();
		assert(latestSession is null && task.status != TaskStatus.failed);
		assert(task.history.length == 0);
		return;
	}
	drainNextTicks();
	assert(latestSession !is null && latestSession.gates.length == 1
		&& task.status == TaskStatus.pending);

	enum unsavedExitErrorNotice =
		"The agent stopped before it saved this conversation. The earlier prompt was not delivered.";
	if (scenario == "kill during reap drain" || scenario == "kill during failed startup drain")
	{
		auto exiting = latestSession;
		exiting.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		exiting.beginEnding(EndingCause.lost);
		auto afterEnding = fixture.socket.sent.length;
		assert(runner.taskCanKill(createdTid));
		exiting.reapedForTest = true;
		exiting.reapedHandler();
		assert(!runner.taskCanKill(createdTid)
			&& fixture.socket.sent.length == afterEnding + 1);
		if (scenario == "kill during failed startup drain")
		{
			import core.stdc.errno : ENOENT;
			exiting.execFailureForTest = Nullable!ExecFailure(ExecFailure("/missing/codex", ENOENT));
		}
		assert(runner.killPlan(createdTid, true).action == TaskSessionRunner.KillAction.none);
		assert(!exiting.canKill && exiting.stops == 0 && !task.wasKilledByUser && !task.sessionKilled);
		exiting.deliverServerExit(7);
		drainNextTicks();
		assert(task.status == TaskStatus.failed);
		if (scenario == "kill during failed startup drain")
			assert(launchDiagnostics == ["Failed to resume session"]
				&& launchDiagnosticBody.canFind("CYDO_CODEX_BIN"));
		else
			assert(launchDiagnostics == ["Conversation not saved"] && task.error == "Process exited unexpectedly"
				&& launchDiagnosticBody == unsavedExitErrorNotice);
		return;
	}

	if (scenario.startsWith("ordinary status") || scenario == "bare status 143")
	{
		auto exiting = latestSession;
		exiting.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(!task.sessionKilled && !task.hadTurnResult);
		auto stderr = scenario == "bare status 143" ? null : "codex wrapper: executable not found";
		if (stderr.length)
			exiting.stderrHandler(stderr);
		exiting.deliverServerExit(scenario == "ordinary status 1" ? 1 : 143);
		drainNextTicks();
		assert(launchDiagnostics == ["Conversation not saved"] && task.history.lineage == originalLineage
			&& launchDiagnosticBody == unsavedExitErrorNotice);
		assert(task.error == (stderr.length ? stderr : "Process exited unexpectedly"));
		return;
	}
	if (scenario == "ordinary 143 during startup")
	{
		auto exiting = latestSession;
		exiting.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		exiting.startupFailure_ = "thread/resume failed: Codex app-server exited";
		fixture.app.handleUserMessage(fixture.socket,
			testBrowserSubmission(createdTid, "queued during startup", "00000000-0000-4000-8000-000000000112"));
		assert(task.processQueue.alivePending);
		exiting.deliverServerExit(143);
		drainNextTicks();
		assert(task.history.lineage != originalLineage && launchDiagnostics == ["Agent startup failed"],
			"An ordinary Codex status 143 hid a thread startup failure");
		assert(latestSession is exiting && exiting.sendCalls == 1);
		assert(submissionRejectionCount(fixture.socket.sent) == 1);
		return;
	}

	if (scenario != "initial rejection")
	{
		auto old = latestSession;
		old.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		if (heldEnd)
		{
			import std.algorithm : all, any, filter, map;
			import std.array : array;

			auto app = fixture.app;
			auto request = WsMessage(type: "close_stdin", tid: createdTid);
			auto wire = cast(string) toJson(request);
			void end() { app.handleWsMessage(fixture.socket, wire); }
			void assertHeld()
			{
				assert(task.turns.endRequested);
				assert(!task.processQueue.deadPending && !old.inputClosed && old.closes == 0);
				assert(old.interrupts == 0);
			}
			void result()
			{
				old.emitNativeSessionStarted("held-end-session");
				old.emitNativeSessionPersisted("held-end-session");
				old.outputHandler_(TranslatedEvent(
					`{"type":"turn/result","subtype":"success","result":"finished"}`, null));
				drainNextTicks();
			}
			void accept(size_t index)
			{
				old.accept(index, AgentSubmissionReceipt.appServerAccepted);
				drainNextTicks();
			}
			int question(string text, bool presented = true)
			{
				auto asker = app.persistence.createTask();
				app.tasks[asker] = TaskData(asker, "test", projectPath);
				app.tasks[asker].status = TaskStatus.active;
				if (presented)
				{
					awaitTestMailboxEvent(app.workflowTools, createdTid).then((McpResult item) {
						app.workflowTools.onToolCallDelivered(createdTid.to!string, item);
					}).ignoreResult();
				}
				app.workflowTools.handleAsk(asker.to!string, new RecordingEnricher, text, createdTid, new ToolCallCancellation).ignoreResult();
				drainNextTicks();
				return asker;
			}
			void assertClose(EndMode mode = EndMode.finishTurn)
			{
				drainNextTicks();
				assert(task.processQueue.deadPending);
				auto intent = task.processQueue.deadIntentFor(task.sessionIncarnation);
				assert(intent.userEnd && intent.mode == mode);
				drainNextTicks();
				assert(old.closes == 1 && old.inputClosed && old.endMode == mode);
			}
			void completeObsoleteScan()
			{
				if (scanOutcome == ObsoleteEndScanOutcome.fail)
					firstDiskScan.reject(new Exception("obsolete scan failed"));
				else
				{
					DiskEvaluation evaluation;
					if (scanOutcome == ObsoleteEndScanOutcome.retry)
						evaluation.usage.totalBytes = 1;
					firstDiskScan.fulfill(evaluation);
				}
				drainNextTicks();
				assertHeld();
				assert(launchDiagnostics.length == 0 && yieldWakes == 0);
			}

			size_t heldSnapshots()
			{
				return fixture.socket.sent.count!(frame =>
					jsonParse!TestPublicationProbe(frame).type == "task_updated"
					&& jsonParse!TaskUpdatedMessage(frame).task.end_requested);
			}

			switch (scenario)
			{
			case "held End disk scan superseded by browser turn":
				result();
				end();
				assertHeld();
				assert(diskScans == 1);
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "browser supersedes the scan",
					"00000000-0000-4000-8000-000000000250"));
				drainNextTicks();
				assert(old.sendCalls == 2);
				accept(1);
				result();
				assertHeld();
				assert(diskScans == 2);
				completeObsoleteScan();
				assert(task.status != TaskStatus.failed && diskScans == 2);
				secondDiskScan.fulfill(DiskEvaluation.init);
				assertClose();
				assert(yieldWakes == 0);
				break;
			case "held End disk scan refusal retries":
				result();
				end();
				assertHeld();
				assert(diskScans == 1);
				DiskEvaluation high;
				high.usage.totalBytes = 1;
				firstDiskScan.fulfill(high);
				drainNextTicks();
				assertHeld();
				assert(old.sendCalls == 2 && yieldWakes == 1);
				assert(task.naggedYieldGates.contains(YieldGate.diskCleanup));
				assert(old.contents[1][0].text.canFind("Clean disk now"));
				accept(1);
				assert(task.turns.turnPurpose == TurnPurpose.gate);
				result();
				assertClose();
				assert(diskScans == 1 && yieldWakes == 1 && launchDiagnostics.length == 0);
				break;
			case "held End disk scan with parked Ask and owed question":
				result();
				end();
				assertHeld();
				assert(diskScans == 1);
				question("first question needs an answer", false);
				assert(old.sendCalls == 2);
				accept(1);
				assert(task.turns.turnOpen);
				auto parkedAsker = question("second question will be withdrawn", false);
				assert(old.sendCalls == 2);
				result();
				assert(old.sendCalls == 3 && task.turns.busy && !task.turns.turnOpen);
				old.reject(2, "second question refused");
				drainNextTicks();
				assert(task.status == TaskStatus.waiting && task.turns.quiescent && !task.turns.owed.isNull);
				assert(app.workflowTools.describeWait(createdTid).queued_events == 1);

				if (!withdrawFirst)
				{
					completeObsoleteScan();
					assert(old.sendCalls == 3 && diskScans == 1);
				}
				app.transitionTask(parkedAsker, TaskStatus.waiting, TaskStatus.completed, TaskNotificationChange.preserve);
				drainNextTicks();
				assertHeld();
				assert(old.sendCalls == 4 && diskScans == 1);
				assert(old.contents[3][0].text.canFind("first question needs an answer"));
				accept(3);
				result();
				assertHeld();
				assert(diskScans == 2 && old.sendCalls == 4);
				if (withdrawFirst)
					completeObsoleteScan();
				secondDiskScan.fulfill(DiskEvaluation.init);
				assertClose();
				assert(launchDiagnostics.length == 0 && yieldWakes == 0);
				break;
			case "held End disk scan precedes owed question":
				result();
				end();
				assertHeld();
				assert(diskScans == 1);
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "one more turn before End",
					"00000000-0000-4000-8000-000000000251"));
				drainNextTicks();
				accept(1);
				question("answer requested during the newer turn");
				result();
				assertHeld();
				assert(old.sendCalls == 3 && diskScans == 1);
				assert(old.contents[2][0].text.canFind("answer requested during the newer turn"));
				firstDiskScan.reject(new Exception("Scan invalidated before the answer reminder"));
				drainNextTicks();
				assertHeld();
				assert(launchDiagnostics.length == 0);
				accept(2);
				assert(task.turns.turnPurpose == TurnPurpose.aside);
				result();
				assertHeld();
				assert(diskScans == 2 && old.sendCalls == 3);
				secondDiskScan.fulfill(DiskEvaluation.init);
				assertClose();
				break;
			case "held End disk scan with rejected claim":
				end();
				result();
				assertHeld();
				assert(diskScans == 1 && !task.turns.owed.isNull);
				foreach (_; 0 .. 3)
					app.taskSessionRunner.resettleIdle(createdTid);
				drainNextTicks();
				assertHeld();
				assert(diskScans == 1 && old.sendCalls == 1 && !task.turns.owed.isNull);
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "driver rejects this turn",
					"00000000-0000-4000-8000-000000000252"));
				drainNextTicks();
				assert(old.sendCalls == 2 && task.turns.busy && !task.turns.turnOpen);
				old.reject(1, "submission rejected before acceptance");
				drainNextTicks();
				assertHeld();
				assert(task.turns.quiescent && diskScans == 1 && !task.turns.owed.isNull);
				firstDiskScan.fulfill(DiskEvaluation.init);
				assertClose();
				break;
			case "held End MCP first with delivery":
			case "held End MCP first":
			case "held End MCP first with pending browser claim":
				bool hasPendingClaim = scenario.endsWith("pending browser claim");
				result();
				end();
				assertHeld();
				assert(diskScans == 1);
				if (hasPendingClaim)
				{
					app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "claim before MCP",
						"00000000-0000-4000-8000-000000000293"));
					drainNextTicks();
					assert(old.sendCalls == 2 && task.turns.busy && !task.turns.turnOpen);
				}
				auto peer = app.persistence.createTask();
				app.tasks[peer] = TaskData(peer, "test", projectPath);
				app.tasks[peer].status = TaskStatus.active;
				app.tasks[peer].firstSubmissionAccepted = true;
				app.tasks[peer].turns.observeTurn();
				app.liveToolCalls.openTask(createdTid);
				McpResult[] replies;
				app.workflowTools.dispatchTool("Ask", createdTid.to!string, "first-tool-of-native-turn",
					JSONFragment(`{"message":"pending","tid":` ~ peer.to!string ~ "}"),
					new ToolCallCancellation).then((McpResult reply) { replies ~= reply; }).ignoreResult();
				drainNextTicks();
				assert(task.turns.turnOpen == !hasPendingClaim && task.status == TaskStatus.waiting && replies.length == 0,
					"Admitted MCP Ask must open the turn and hold its carrier");
				question("a peer interrupts the outgoing Ask", false);
				assert(replies.length == 1 && !replies[0].isError
					&& replies[0].text.canFind("a peer interrupts the outgoing Ask"));
				app.workflowTools.onToolCallDelivered(createdTid.to!string, replies[0]);
				assert(task.status == (hasPendingClaim ? TaskStatus.waiting : TaskStatus.active));
				// On the separate agent-output channel a CyDo tool-use start
				// deliberately does not observe work a second time.
				old.outputHandler_(TranslatedEvent(
					`{"type":"item/started","item_id":"first-tool-of-native-turn","item_type":"tool_use","tool_server":"cydo"}`, null));
				if (hasPendingClaim)
				{
					assert(!task.turns.turnOpen);
					old.reject(1, "pending browser submission refused");
					drainNextTicks();
				}
				else
					result();
				assert(task.turns.quiescent && task.status == TaskStatus.waiting
					&& app.workflowTools.hasOutstandingWork(createdTid));
				firstDiskScan.reject(new Exception("Disk scan completed after the admitted MCP Ask"));
				drainNextTicks();
				assert(task.status == TaskStatus.waiting && launchDiagnostics.length == 0);
				assertHeld();
				if (scenario == "held End MCP first with delivery")
				{
					auto wait = app.workflowTools.describeWait(createdTid);
					assert(wait.questions.length == 1);
					auto qid = wait.questions[0].qid;
					McpResult[] questions;
					awaitTestMailboxEvent(app.workflowTools, peer)
						.then((McpResult item) { questions ~= item; }).ignoreResult();
					drainNextTicks();
					assert(questions.length == 1 && !questions[0].isError);
					app.workflowTools.onToolCallDelivered(peer.to!string, questions[0]);
					app.workflowTools.handleAnswer(peer.to!string, new RecordingEnricher, qid, "answer after stale scan")
						.ignoreResult();
					drainNextTicks();
					assertHeld();
					assert(old.sendCalls == 2 && old.contents[1][0].text.canFind("answer after stale scan"));
					accept(1);
					result();
					assertHeld();
					assert(old.sendCalls == 3 && old.contents[2][0].text.canFind("a peer interrupts the outgoing Ask"));
					accept(2);
					result();
					assert(diskScans == 2 && launchDiagnostics.length == 0);
					secondDiskScan.fulfill(DiskEvaluation.init);
				}
				else
					end();
				assertClose();
				break;
			case "held End gate history cancelled after send", "held End gate refused before undo becomes idle":
				result();
				end();
				assertHeld();
				assert(yieldWakes == 1 && branchProbes == 0 && diskScans == 0);
				assert(task.naggedYieldGates.contains(YieldGate.outputs)
					&& !task.naggedYieldGates.contains(YieldGate.worktreeBranch)
					&& !task.naggedYieldGates.contains(YieldGate.diskCleanup));
				auto historyLength = task.history.length;
				auto lastEvent = task.history.lastEventContents().idup;
				if (historyCancelledGate)
				{
					drainNextTicks();
					assertHeld();
					assert(old.sendCalls == 2 && runner.canWrite(createdTid, old));
					old.gates[1].reject(new SubmissionHistoryCancelled("Message submission invalidated"));
				}
				else
				{
					assert(task.processQueue.alivePending && old.sendCalls == 1);
					task.beginConfirmedNativeUndo((int) {});
					while (task.processQueue.alivePending)
						drainSubmissionTick();
					assertHeld();
					assert(task.turns.busy && old.sendCalls == 1 && runner.canWrite(createdTid, old));
					task.clearNativeUndoRefusalBeforeDispatch((int) {});
				}
				assertClose();
				assert(branchProbes == 0 && diskScans == 0,
					"Moot End gate refusal must close without rechecking branch or disk usage");
				assert(yieldWakes == 1 && old.sendCalls == (historyCancelledGate ? 2 : 1));
				assert(task.status != TaskStatus.failed && task.error.length == 0);
				assert(launchDiagnostics.length == 0 && task.history.length == historyLength
					&& task.history.lastEventContents() == lastEvent);
				old.deliverServerExit(0);
				drainNextTicks();
				assert(old.closes == 1 && task.status != TaskStatus.failed && task.error.length == 0);
				assert(launchDiagnostics.length == 0);
				break;
			case "held End gate refused by native undo":
				result();
				end();
				assertHeld();
				assert(yieldWakes == 1 && old.sendCalls == 1);
				task.beginConfirmedNativeUndo((int) {});
				drainNextTicks();
				assert(old.sendCalls == 1 && task.status != TaskStatus.failed && task.error.length == 0);
				assert(!task.history.lastEventContents().canFind("Failed to request missing outputs"));
				assertClose();
				break;
			case "held End gate during native undo":
				result();
				task.beginConfirmedNativeUndo((int) {});
				end();
				assert(yieldWakes == 0 && old.sendCalls == 1 && task.status != TaskStatus.failed);
				assertClose();
				break;
			case "held End gate retry refused":
				result();
				end();
				drainNextTicks();
				assertHeld();
				assert(old.sendCalls == 2 && yieldWakes == 1);
				old.reject(1, "gate send refused");
				drainNextTicks();
				assert(task.status == TaskStatus.failed);
				assert(task.error.canFind("gate send refused"));
				assert(task.history.lastEventContents().canFind("Failed to request missing outputs"));
				assertClose();
				assert(yieldWakes == 1);
				break;
			case "held End gate queued at shutdown":
				result();
				end();
				assertHeld();
				assert(task.processQueue.alivePending && yieldWakes == 1 && old.sendCalls == 1);
				auto historyBeforeShutdown = task.history.lastEventContents().idup;
				import cydo.agent.process : withAgentProcessRegistryForTest;
				withAgentProcessRegistryForTest({
					shuttingDown = true;
					app.shutdown();
					drainNextTicks();
				});
				assert(!task.processQueue.alivePending && old.sendCalls == 1);
				assert(old.closes == 1 && old.endMode == EndMode.terminate);
				assert(task.status != TaskStatus.failed && task.error.length == 0,
					"Shutdown must not fail the task for a gate that never reached the agent");
				assert(task.history.lastEventContents() == historyBeforeShutdown,
					"Shutdown must not append a gate diagnostic");
				assert(app.persistence.loadTasks().count!(row =>
					row.tid == createdTid && row.status != TaskStatus.failed) == 1);
				old.deliverServerExit(0);
				drainNextTicks();
				break;
			case "held End gate cancelled by End now":
				result();
				end();
				assertHeld();
				assert(task.turns.busy && task.processQueue.alivePending);
				assert(old.sendCalls == 1 && yieldWakes == 1);
				auto historyBeforeCancel = task.history.lastEventContents().idup;
				end();
				assertClose();
				assert(task.turns.quiescent && !task.processQueue.alivePending);
				assert(old.sendCalls == 1 && yieldWakes == 1);
				assert(task.history.lastEventContents() == historyBeforeCancel);
				old.deliverServerExit(0);
				drainNextTicks();
				assert(old.sendCalls == 1 && old.closes == 1);
				assert(task.status != TaskStatus.failed && task.error.length == 0);
				assert(launchDiagnostics.length == 0);
				assert(app.persistence.loadTasks().count!(row =>
					row.tid == createdTid && row.status != TaskStatus.failed
					&& row.naggedYieldGates.contains(YieldGate.outputs)) == 1);
				break;
			case "held End gate refusal with follow-up":
				result();
				end();
				drainNextTicks();
				assertHeld();
				assert(old.sendCalls == 2 && yieldWakes == 1);
				enum nonce = "00000000-0000-4000-8000-000000000278";
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "follow-up", nonce));
				drainNextTicks();
				assert(old.sendCalls == 3 && old.correlations[2] == nonce);
				accept(2);
				assert(nonce in task.recentNonces && task.processing);
				old.reject(1, "gate send refused");
				drainNextTicks();
				assert(task.status == TaskStatus.failed && task.error.canFind("gate send refused"));
				assert(task.history.lastEventContents().canFind("Failed to request missing outputs"));
				assert(task.processQueue.deadPending, "Gate refusal must close during the follow-up turn");
				assertClose();
				void assertGateFailure()
				{
					assert(task.status == TaskStatus.failed && task.resultText == "gate send refused");
					assert(app.persistence.loadTasks().count!(row =>
						row.tid == createdTid && row.status == TaskStatus.failed
						&& row.resultText == "gate send refused") == 1);
				}
				assertGateFailure();
				result();
				assertGateFailure();
				assert(old.sendCalls == 3 && yieldWakes == 1);
				old.deliverServerExit(0);
				drainNextTicks();
				assertGateFailure();
				break;
			case "held End gate queued at transport loss", "held End gate late receipt after transport loss":
				bool lateReceipt = scenario == "held End gate late receipt after transport loss";
				result();
				end();
				if (lateReceipt)
					drainNextTicks();
				assertHeld();
				assert(yieldWakes == 1 && task.processQueue.alivePending == !lateReceipt);
				assert(old.sendCalls == (lateReceipt ? 2 : 1));
				enum nonce = "00000000-0000-4000-8000-000000000279";
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "resume after loss", nonce));
				old.alive_ = false;
				old.beginEnding(EndingCause.lost);
				assert(task.processQueue.deadPending);
				old.deliverServerExit(0);
				drainNextTicks();
				auto replacement = latestSession;
				assert(replacement !is old && replacement.sendCalls == 1,
					"Only the browser wake may send to the replacement");
				assert(replacement.correlations[0] == nonce);
				assert(replacement.contents[0][0].text == "resume after loss");
				if (lateReceipt)
					accept(1);
				replacement.accept(0, AgentSubmissionReceipt.appServerAccepted);
				drainNextTicks();
				assert(nonce in task.recentNonces);
				replacement.outputHandler_(TranslatedEvent(
					`{"type":"turn/result","subtype":"success","result":"resumed result"}`, null));
				drainNextTicks();
				assert(task.turns.quiescent && !task.turns.endRequested && !task.processQueue.deadPending,
					"The detached End gate must not keep the replacement busy");
				assert(task.resultText == "resumed result" && task.error.length == 0);
				assert(replacement.closes == 0 && replacement.sendCalls == 1 && yieldWakes == 1);
				assert(submissionRejectionCount(fixture.socket.sent) == 0);
				break;
			case "held End gate turn":
				result();
				fixture.socket.sent = null;
				end();
				drainNextTicks();
				assertHeld();
				assert(task.processing && old.sendCalls == 2 && yieldWakes == 1);
				assert(fixture.socket.sent.any!(frame =>
					jsonParse!TestPublicationProbe(frame).type == "task_updated"
					&& jsonParse!TaskUpdatedMessage(frame).task.isProcessing
					&& jsonParse!TaskUpdatedMessage(frame).task.end_requested));
				assert(old.contents[1][0].text == wrapKnownSystemMessage("SYSTEM",
					KnownSystemMessageKind.missingRequiredOutputs, "missing output\n"));
				accept(1);
				assertHeld();
				enum nonce = "00000000-0000-4000-8000-000000000277";
				app.handleUserMessage(fixture.socket,
					testBrowserSubmission(createdTid, "follow-up during gate", nonce));
				drainNextTicks();
				assert(old.sendCalls == 3 && task.naggedYieldGates.contains(YieldGate.outputs));
				result();
				assertHeld();
				accept(2);
				assertHeld();
				assert(task.naggedYieldGates.bits == 0);
				assert(app.persistence.loadTasks().count!(row =>
					row.tid == createdTid && row.naggedYieldGates.bits == 0) == 1);
				result();
				assertHeld();
				assert(old.sendCalls == 4 && yieldWakes == 2);
				accept(3);
				result();
				assertClose();
				break;
			case "held End fixture only mailbox withdrawal without a later turn":
			case "held End fixture only mailbox withdrawal during browser claim":
				result();
				assert(task.status == TaskStatus.alive && task.turns.quiescent);
				auto asker = app.persistence.createTask();
				app.tasks[asker] = TaskData(asker, "test", projectPath);
				app.tasks[asker].status = TaskStatus.active;
				app.persistence.setStatus(asker, "active");
				app.workflowTools.handleAsk(asker.to!string, new RecordingEnricher, "withdraw while a browser send is pending",
					createdTid, new ToolCallCancellation).ignoreResult();
				drainNextTicks();
				assert(old.sendCalls == 2 && task.turns.busy && !task.turns.turnOpen);
				old.reject(1, "mailbox send refused");
				drainNextTicks();
				assert(task.turns.quiescent && app.workflowTools.describeWait(createdTid).queued_events == 1);
				assert(task.status == TaskStatus.waiting && task.turns.owed.isNull);
				void withdrawQuestion()
				{
					app.transitionTask(asker, TaskStatus.waiting, TaskStatus.completed, TaskNotificationChange.preserve);
					drainNextTicks();
					assert(app.workflowTools.describeWait(createdTid).queued_events == 0);
				}
				if (scenario.endsWith("without a later turn"))
				{
					withdrawQuestion();
					assert(task.status == TaskStatus.waiting && task.turns.quiescent && !old.inputClosed);
					assert(completedTurns == 1 && fixture.suggestionChecks == 1);
					break;
				}

				old.outputHandler_(TranslatedEvent(`{"type":"turn/working"}`, null));
				assert(task.turns.turnOpen);
				result();
				assert(task.status == TaskStatus.waiting && task.turns.quiescent && !task.turns.owed.isNull);
				assert(app.workflowTools.describeWait(createdTid).queued_events == 1);

				enum nonce = "00000000-0000-4000-8000-000000000291";
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "pending browser prompt", nonce));
				drainNextTicks();
				assert(old.sendCalls == 3 && task.turns.busy && !task.turns.turnOpen);
				if (withdrawFirst)
				{
					withdrawQuestion();
					assert(task.turns.busy && !task.turns.turnOpen && !task.turns.owed.isNull);
				}
				old.reject(2, "browser send refused");
				drainNextTicks();
				if (!withdrawFirst)
				{
					assert(task.status == TaskStatus.waiting && !task.turns.owed.isNull);
					withdrawQuestion();
				}
				assert(task.turns.quiescent && !old.inputClosed && task.turns.owed.isNull);
				assert(task.status == TaskStatus.alive && completedTurns == 2 && fixture.suggestionChecks == 2);
				foreach (_; 0 .. 3)
					app.taskSessionRunner.resettleIdle(createdTid);
				drainNextTicks();
				assert(task.status == TaskStatus.alive && completedTurns == 2 && fixture.suggestionChecks == 2);
				assert(old.sendCalls == 3 && !old.inputClosed);
				break;
			case "held End idle":
				result();
				fixture.socket.sent = null;
				end();
				assertClose();
				assert(old.sendCalls == 1);
				auto snapshots = fixture.socket.sent
					.filter!(frame => jsonParse!TestPublicationProbe(frame).type == "task_updated")
					.map!(frame => jsonParse!TaskUpdatedMessage(frame).task).array;
				auto endingSnapshots = snapshots.find!(snapshot => snapshot.ending);
				auto heldSnapshotsBeforeEnding = snapshots[0 .. $ - endingSnapshots.length];
				assert(heldSnapshotsBeforeEnding.length
					&& heldSnapshotsBeforeEnding.all!(snapshot => snapshot.end_requested && !snapshot.ending));
				assert(heldSnapshotsBeforeEnding[$ - 1].input_state == "busy",
					"An idle End must publish busy before the exit grant");
				assert(endingSnapshots.length && endingSnapshots.all!(snapshot => snapshot.ending));
				break;
			case "held End during turn", "held End during turn with question":
				bool owes = scenario.endsWith("with question");
				if (owes) question("owed question");
				old.outputHandler_(TranslatedEvent(`{"type":"turn/working"}`, null));
				end();
				assertHeld();
				assert(old.sendCalls == 1 && heldSnapshots() > 0);
				result();
				if (owes)
				{
					assertHeld();
					assert(old.sendCalls == 2 && old.contents[1][0].text.canFind("owed question"));
					accept(1);
					result();
				}
				assertClose();
				assert(completedTurns == 0);
				break;
			case "held End idle with question", "held End idle with two questions",
				"held End with accepted browser claim", "held End with refused browser claim":
				result();
				question("first owed question");
				bool twoQuestions = scenario.canFind("two questions");
				if (twoQuestions) question("second owed question");
				size_t reminder = 1;
				if (scenario.endsWith("browser claim"))
				{
					app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "pending",
						"00000000-0000-4000-8000-000000000250"));
					drainNextTicks();
					assert(old.sendCalls == 2);
					end();
					assertHeld();
					assert(old.sendCalls == 2);
					reminder = 2;
					if (scenario.canFind("accepted"))
					{
						accept(1);
						assertHeld();
						assert(old.sendCalls == 2);
						result();
					}
					else
					{
						old.reject(1, "browser refused");
						drainNextTicks();
					}
				}
				else
				{
					end();
					drainNextTicks();
				}
				assertHeld();
				assert(heldSnapshots() > 0 && old.sendCalls == reminder + 1);
				assert(old.contents[reminder][0].text.canFind("first owed question"));
				accept(reminder);
				result();
				if (twoQuestions)
				{
					assertHeld();
					++reminder;
					assert(old.sendCalls == reminder + 1);
					assert(old.contents[reminder][0].text.canFind("second owed question"));
					accept(reminder);
					result();
				}
				assertClose();
				assert(old.sendCalls == reminder + 1);
				break;
			case "held End with refused delivery", "held End with rejected wake", "held End with refused terminal delivery":
				result();
				bool terminal = scenario.endsWith("terminal delivery");
				if (terminal)
					app.taskLifecycle.transitionTask(createdTid, task.status, TaskStatus.completed,
						TaskNotificationChange.preserve);
				question("undelivered question", false);
				end();
				assertHeld();
				if (scenario.endsWith("rejected wake"))
					endWakeGate.reject(new TaskWakeFailed(new Exception("wake refused")));
				else
				{
					endWakeGate.fulfill();
					drainNextTicks();
					assert(old.sendCalls == 2);
					old.reject(1, "delivery refused");
				}
				drainNextTicks();
				if (terminal)
					assert(task.status == TaskStatus.completed);
				assertClose();
				assert(!app.workflowTools.pump(createdTid));
				assert(endWakeAttempts == 1);
				assert(old.sendCalls == (scenario.endsWith("rejected wake") ? 1 : 2));
				break;
			case "held End extended by browser message":
				end();
				assertHeld();
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "follow-up during End",
					"00000000-0000-4000-8000-000000000253"));
				drainNextTicks();
				assert(old.sendCalls == 2);
				result();
				assertHeld();
				accept(1);
				assertHeld();
				result();
				assertClose();
				assert(old.sendCalls == 2);
				break;
			case "held End with queued browser wake":
				enum nonce = "00000000-0000-4000-8000-000000000254";
				end();
				assertHeld();
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "queued", nonce));
				assert(task.processQueue.alivePending && old.sendCalls == 1);
				assert(submissionRejectionCount(fixture.socket.sent) == 0);
				assertHeld();
				auto other = new TestWebSocket;
				scope (exit) other.disconnectIfConnected("test complete", DisconnectType.requested);
				app.handleWsMessage(other, wire);
				assert(task.processQueue.deadPending && !task.processQueue.alivePending);
				// The superseded wake reports its rejection when the queued grant is consumed.
				while (submissionRejectionCount(fixture.socket.sent) == 0)
					drainSubmissionTick();
				assert(old.sendCalls == 1);
				assertBrowserRejection(fixture.socket, nonce, createdTid, BrowserSubmissionRejectionKind.session_ended);
				assertClose();
				assert(old.sendCalls == 1 && submissionRejectionCount(fixture.socket.sent) == 1);
				break;
			case "held End from two tabs":
				old.surviveStdinClose = true;
				enum nonce = "00000000-0000-4000-8000-000000000251";
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "pending", nonce));
				drainNextTicks();
				assert(old.sendCalls == 2);
				end();
				assertHeld();
				auto other = new TestWebSocket;
				scope (exit) other.disconnectIfConnected("test complete", DisconnectType.requested);
				app.handleWsMessage(other, wire);
				assert(task.processQueue.deadPending);
				assertClose();
				end();
				drainNextTicks();
				assert(old.closes == 1 && old.sendCalls == 2);
				assert(submissionRejectionCount(fixture.socket.sent) == 0);
				accept(1);
				assert(submissionRejectionCount(fixture.socket.sent) == 0);
				assert(nonce in task.recentNonces);
				break;
			case "held End with background already reminded",
				"held End with background and question", "held End with new background work":
				bool newWork = scenario.endsWith("new background work");
				bool owes = scenario.endsWith("and question");
				if (owes) question("owed after background");
				if (newWork) result();
				old.runningWork = [BackgroundWork("w1", "build")];
				if (!newWork)
				{
					result();
					assert(old.sendCalls == 2 && old.contents[1][0].text.canFind("w1"));
					accept(1);
					result();
				}
				end();
				drainNextTicks();
				assertHeld();
				assert(old.sendCalls == 2 && old.contents[1][0].text.canFind("w1"));
				if (newWork)
				{
					accept(1);
					result();
					assertHeld();
				}
				old.runningWork = [];
				old.outputHandler_(TranslatedEvent(`{"type":"turn/working"}`, null));
				result();
				if (owes)
				{
					assertHeld();
					assert(old.sendCalls == 3 && old.contents[2][0].text.canFind("owed after background"));
					accept(2);
					result();
				}
				assertClose();
				assert(old.sendCalls == (owes ? 3 : 2));
				break;
			case "held End during shutdown":
				result();
				question("owed during shutdown");
				assert(task.turns.quiescent && app.workflowTools.hasPendingChildQuestion(createdTid));
				runner.shutdownSessions();
				shuttingDown = true;
				end();
				assertClose(EndMode.terminate);
				assert(!task.turns.endRequested && heldSnapshots() == 0 && old.sendCalls == 1);
				break;
			case "held End with successor control", "held End with successor duplicate":
				old.surviveStdinClose = true;
				end();
				assertHeld();
				end();
				assertClose();
				enum nonce = "00000000-0000-4000-8000-000000000276";
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "queued for successor", nonce));
				drainNextTicks();
				assert(task.processQueue.deadPending && task.processQueue.alivePending && old.sendCalls == 1);
				if (scenario.endsWith("duplicate"))
					end();
				old.deliverServerExit(0);
				drainNextTicks();
				if (scenario.endsWith("duplicate"))
				{
					assertBrowserRejection(fixture.socket, nonce, createdTid,
						BrowserSubmissionRejectionKind.session_ended);
					assert(submissionRejectionCount(fixture.socket.sent) == 1);
					assert(latestSession is old && runner.sessionForTask(createdTid) is null);
					assert(nonce !in task.recentNonces && !task.processQueue.alivePending);
					break;
				}
				assert(submissionRejectionCount(fixture.socket.sent) == 0);
				assert(latestSession !is old && latestSession.sendCalls == 1 && latestSession.closes == 0,
					"Successor must receive the queued submission and remain open");
				latestSession.accept(0, AgentSubmissionReceipt.appServerAccepted);
				drainNextTicks();
				assert(nonce in task.recentNonces);
				assert(submissionRejectionCount(fixture.socket.sent) == 0);
				break;
			case "held End already ending":
				int deadTransitions;
				auto transition = runner.makeProcessQueueSF(createdTid);
				task.processQueue = new TaskProcessQueue((ProcessState state) {
					assert(state == ProcessState.Dead);
					++deadTransitions;
					return transition(state);
				}, ProcessState.Alive);
				old.beginEnding(EndingCause.lost);
				auto pendingDeadCount() { return __traits(getMember, task.processQueue, "pendingDead_").length; }
				assert(pendingDeadCount() == 1);
				assert(!task.processQueue.deadIntentFor(task.sessionIncarnation).userEnd);
				end();
				assert(pendingDeadCount() == 1);
				assertClose();
				end();
				assert(pendingDeadCount() == 1);
				drainNextTicks();
				assert(!task.turns.endRequested && heldSnapshots() == 0 && old.closes == 1 && old.sendCalls == 1);
				old.deliverServerExit(0);
				drainNextTicks();
				assert(deadTransitions == 1 && !task.processQueue.deadPending);
				break;
			case "held End with pending continuation":
				question("continuation owns this question");
				task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.switchMode, "next");
				end();
				assertHeld();
				result();
				assertClose();
				assert(old.sendCalls == 1);
				break;
			case "held End overtaken by exit":
				end();
				assertHeld();
				old.deliverServerExit(1);
				drainNextTicks();
				assert(!task.turns.endRequested && !task.processQueue.deadPending && old.closes == 0);
				assert(!jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.end_requested);
				app.clientHub.subscribe(fixture.socket, createdTid, Nullable!HistoryOperations.init, task.history.deliveryGeneration);
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "new session",
					"00000000-0000-4000-8000-000000000252"));
				drainNextTicks();
				auto replacement = latestSession;
				assert(replacement !is old && replacement.sendCalls == 1);
				replacement.accept(0, AgentSubmissionReceipt.appServerAccepted);
				drainNextTicks();
				replacement.outputHandler_(TranslatedEvent(
					`{"type":"turn/result","subtype":"success","result":"finished"}`, null));
				drainNextTicks();
				assert(!task.turns.endRequested && !task.processQueue.deadPending && replacement.closes == 0);
				break;
			default:
				assert(0, scenario);
			}
			return;
		}
		if (senderPurpose)
		{
			auto app = fixture.app;
			old.outputHandler_(TranslatedEvent(
				`{"type":"turn/result","subtype":"success","result":"main report"}`, null));
			drainNextTicks();
			assert(task.resultText == "main report" && task.turns.quiescent);
			bool yielded = gatePurpose || scenario == "purpose: browser after yield";
			if (yielded)
			{
				task.turns.yield();
				app.persistence.setYieldedOutcome(createdTid, task.resultText);
			}

			string expected = "side text";
			switch (scenario)
			{
			case "purpose: approve retry":
				app.sessionSteering.approveRetry(fixture.socket, WsMessage(tid: createdTid,
					content: JSONFragment(`{"tool_name":"Bash","input":{"command":"pwd"}}`)));
				break;
			case "purpose: compaction":
				assert(app.sessionSteering.maybeSendCompactionReminderSteering(createdTid));
				expected = "main report";
				break;
			case "purpose: background":
				app.workflowTools.sendBackgroundWorkReminder(createdTid, old, [BackgroundWork("test", "build")]);
				expected = "main report";
				break;
			case "purpose: browser before yield", "purpose: browser after yield":
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "browser turn",
					"00000000-0000-4000-8000-00000000025b"));
				break;
			case "purpose: gate retry":
				app.persistence.addTaskDep(fixture.tid, createdTid, 1, 0);
				app.workflowTools.rebuildWaits();
				assert(app.workflowTools.hasLiveBatchOwner(createdTid));
				app.workflowTools.requestYieldGateRetry(createdTid, YieldGateFinding(YieldGate.outputs, "missing report"));
				expected = "main report\n\nNote added after a pre-yield check: side text";
				break;
			default:
				assert(0, scenario);
			}
			drainNextTicks();
			assert(old.sendCalls == 2, scenario);
			old.accept(1, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			assert(task.turns.turnOpen, scenario);
			old.outputHandler_(TranslatedEvent(
				`{"type":"turn/result","subtype":"success","result":"side text"}`, null));
			drainNextTicks();
			assert(task.resultText == expected, scenario ~ ": " ~ task.resultText);
			if (yielded)
				assert(app.persistence.loadTasks().count!(row =>
					row.tid == createdTid && row.yielded && row.resultText == expected) == 1, scenario);
			return;
		}
		if (completionScenario)
		{
			auto app = fixture.app;
			assert(task.turns.turnOpen && completedTurns == 0);
			app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "successor",
				"00000000-0000-4000-8000-00000000025b"));
			drainNextTicks();
			assert(old.sendCalls == 2);
			bool refusedFirst = scenario == "refused successor before the turn result";
			bool accepted = scenario == "accepted successor supersedes the deferred result";
			if (refusedFirst)
			{
				old.reject(1, "successor refused");
				drainNextTicks();
				assert(completedTurns == 0 && task.turns.turnOpen);
			}
			old.outputHandler_(TranslatedEvent(
				`{"type":"turn/result","subtype":"success","result":"finished original turn"}`, null));
			drainNextTicks();
			if (!refusedFirst)
			{
				assert(task.turns.busy && !task.turns.turnOpen);
				if (accepted)
				{
					old.accept(1, AgentSubmissionReceipt.appServerAccepted);
					drainNextTicks();
					assert(completedTurns == 0 && task.turns.turnOpen
						&& !task.needsAttention && task.status == TaskStatus.active
						&& fixture.suggestionChecks == 0);
					old.outputHandler_(TranslatedEvent(
						`{"type":"turn/result","subtype":"success","result":"finished successor turn"}`, null));
				}
				else
					old.reject(1, "successor refused");
				drainNextTicks();
			}
			assert(completedTurns == 1, "the only completed turn lost its completion notification");
			assert(task.turns.quiescent && task.status == TaskStatus.alive && task.needsAttention);
			assert(fixture.suggestionChecks == 1);
			assert(task.resultText == (accepted ? "finished successor turn" : "finished original turn"));
			return;
		}

		if (answerReminder || emptyMailboxAtGrant || scenario == "browser refusal pumps Ask")
		{
			auto app = fixture.app;
			auto backend = app.workflowTools;
			int ask(string question, void delegate(McpResult) receive = null)
			{
				auto asker = app.persistence.createTask();
				app.tasks[asker] = TaskData(asker, "test", projectPath);
				app.tasks[asker].status = TaskStatus.active;
				auto pending = backend.handleAsk(asker.to!string, new RecordingEnricher, question, createdTid, new ToolCallCancellation);
				if (receive !is null)
					pending.then(receive).ignoreResult();
				return asker;
			}
			void browserMessage()
			{
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "browser turn",
					"00000000-0000-4000-8000-00000000005b"));
				drainNextTicks();
			}
			void turnResult(string report = "main report")
			{
				old.outputHandler_(TranslatedEvent(
					`{"type":"turn/result","subtype":"success","result":` ~ toJson(report) ~ "}", null));
				drainNextTicks();
			}

			bool receiptBarrier = scenario == "answer reminder after receipt barrier";
			if (receiptBarrier || !answerReminder)
				task.turns.closeTurnForTest();
			if (scenario == "browser refusal pumps Ask")
			{
				browserMessage();
				assert(old.sendCalls == 2 && task.turns.busy && !task.turns.turnOpen);
				ask("held until browser refusal");
				drainNextTicks();
				assert(old.sendCalls == 2 && !backend.pump(createdTid));
				old.reject(1, "browser message refused");
				drainNextTicks();
				assert(old.sendCalls == 3 && old.contents[2][0].text.canFind("held until browser refusal"));
				return;
			}
			if (emptyMailboxAtGrant)
			{
				ask("consumed before mailbox grant");
				McpResult item;
				onNextTick(socketManager, {
					assert(task.turns.busy && !task.turns.turnOpen && old.sendCalls == 1);
					awaitTestMailboxEvent(backend, createdTid)
						.then((McpResult result) { item = result; }).ignoreResult();
				});
				drainNextTicks();
				turnResult();
				assert(item.text.canFind("consumed before mailbox grant") && old.sendCalls == 1);
				assert(task.turns.quiescent && task.turns.yielded && old.inputClosed);
				return;
			}

			void assertIdleYield()
			{
				assert(task.turns.yielded && task.turns.quiescent && old.inputClosed);
				assert(app.persistence.loadTasks().count!(row =>
					row.tid == createdTid && row.yielded && row.resultText == "main report") == 1);
			}

			McpResult[] replies;
			ask("first question", (McpResult result) { replies ~= result; });
			drainNextTicks();
			if (!receiptBarrier)
			{
				assert(old.sendCalls == 1 && task.turns.turnOpen);
				turnResult();
			}
			assert(old.sendCalls == 2 && old.contents[1][0].text.canFind("first question"));
			if (receiptBarrier)
			{
				import cydo.agent.session_output : releaseTestTurnResult;
				releaseTestTurnResult(old.outputHandler_,
					TranslatedEvent(`{"type":"turn/result","subtype":"success","result":"main report"}`, null),
					() { old.accept(1, AgentSubmissionReceipt.appServerAccepted); });
				drainNextTicks();
				assert(old.sendCalls == 3 && old.contents[2][0].text.canFind("first question"),
					"The receipt barrier released the result before the Ask was presented");
				assert(!old.inputClosed && !task.turns.yielded);
				return;
			}
			old.accept(1, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			ask("second question", (McpResult result) { replies ~= result; });
			drainNextTicks();
			assert(old.sendCalls == 2 && task.turns.turnOpen);
			turnResult("first question delivery");
			assert(old.sendCalls == 3 && old.contents[2][0].text.canFind("second question"));
			old.accept(2, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			turnResult("second question delivery");
			if (scenario == "missing answer reminder template")
			{
				assert(replies.length == 2 && old.sendCalls == 3);
				foreach (reply; replies)
					assert(reply.isError && reply.text.canFind("missing answer reminder template"));
				assertIdleYield();
				return;
			}

			assert(old.sendCalls == 4 && old.contents[3][0].text.canFind("first question"));
			if (scenario == "accepted answer reminder")
			{
				old.accept(3, AgentSubmissionReceipt.appServerAccepted);
				drainNextTicks();
				assert(task.turns.turnOpen);
				turnResult("standalone reminder reply");
				assert(task.resultText == "main report", "standalone reminder changed report: " ~ task.resultText);
				return;
			}
			int secondReminder = 4;
			if (scenario == "answer reminder with pending browser message")
			{
				browserMessage();
				++secondReminder;
				assert(old.sendCalls == 5);
			}
			old.reject(3, "first reminder refused");
			drainNextTicks();
			assert(replies.length == 1 && replies[0].isError
				&& replies[0].text.canFind("first reminder refused"));
			if (scenario == "answer reminder with pending browser message")
			{
				assert(old.sendCalls == 5 && !task.processQueue.deadPending);
				old.reject(4, "browser message refused");
				drainNextTicks();
			}
			assert(old.sendCalls == secondReminder + 1
				&& old.contents[secondReminder][0].text.canFind("second question"));
			old.reject(secondReminder, "second reminder refused");
			drainNextTicks();
			assert(replies.length == 2 && replies[1].isError
				&& replies[1].text.canFind("second reminder refused"));
			assertIdleYield();
			return;
		}
		if (scenario == "accepted delivery during End")
		{
			import std.algorithm : any;

			auto app = fixture.app;
			auto backend = app.workflowTools;
			task.turns.closeTurnForTest();
			app.taskLifecycle.onTaskTerminal = (int tid) => backend.onTaskTerminal(tid);
			app.transitionTask(createdTid, task.status, TaskStatus.completed,
				TaskNotificationChange.preserve);
			assert(task.status == TaskStatus.completed);
			auto childTid = app.persistence.createTask();
			app.tasks[childTid] = TaskData(childTid, "test", projectPath);
			app.tasks[childTid].status = TaskStatus.completed;
			app.tasks[childTid].resultText = "batch payload";
			app.persistence.addTaskDep(createdTid, childTid, 1, 0);
			backend.rebuildWaits();
			assert(backend.pump(createdTid));
			drainNextTicks();
			assert(old.sendCalls == 2 && !task.turns.turnOpen);
			old.outputHandler_(TranslatedEvent(`{"type":"turn/working"}`, null));
			assert(task.turns.turnOpen);
			app.taskSessionRunner.endTask(createdTid);
			drainNextTicks();
			assert(task.processQueue.deadPending && old.inputClosed);
			old.accept(1, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			assert(!backend.hasOutstandingWork(createdTid));
			assert(task.turns.turnOpen && task.status == TaskStatus.completed);
			fixture.socket.sent = null;
			old.deliverServerExit(0);
			drainNextTicks();
			assert(fixture.socket.sent.any!(frame =>
				jsonParse!TestPublicationProbe(frame).type == "task_updated"
					&& jsonParse!TaskUpdatedMessage(frame).task.tid == createdTid
					&& !jsonParse!TaskUpdatedMessage(frame).task.isProcessing));
			assert(task.status == TaskStatus.completed);
			assert(latestSession is old && app.taskSessionRunner.sessionForTask(createdTid) is null,
				"An accepted delivery must not wake a successor session after End");
			assert(!backend.hasOutstandingWork(createdTid));
			assert(app.persistence.loadTaskDeps().length == 0);
			return;
		}
		if (deliveryRefusal)
		{
			auto app = fixture.app;
			auto backend = app.workflowTools;
			task.turns.closeTurnForTest();
			auto childTid = app.persistence.createTask();
			app.tasks[childTid] = TaskData(childTid, "test", projectPath);
			app.tasks[childTid].status = TaskStatus.completed;
			app.tasks[childTid].resultText = "batch result";
			app.persistence.addTaskDep(createdTid, childTid, 1, 0);
			backend.rebuildWaits();
			assert(backend.pump(createdTid));
			drainNextTicks();
			assert(old.sendCalls == 2 && !old.inputClosed);
			bool overlapsBrowser = scenario == "refused overlapping mailbox delivery";
			if (overlapsBrowser)
			{
				app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "pending browser work",
					"00000000-0000-4000-8000-00000000025a"));
				drainNextTicks();
				assert(old.sendCalls == 3);
			}
			old.reject(1, "mailbox send refused");
			drainNextTicks();
			if (overlapsBrowser)
			{
				assert(task.turns.busy && !task.turns.turnOpen);
				old.reject(2, "browser send refused");
				drainNextTicks();
			}
			assert(old.sendCalls == (overlapsBrowser ? 3 : 2) && task.turns.quiescent);
			assert(backend.hasOutstandingWork(createdTid) && app.persistence.loadTaskDeps().length == 1);
			assert(recoveryDiagnostics == ["Failed to deliver recovered sub-task results: mailbox send refused"]);
			assert(old.inputClosed == awaitedDeliveryRefusal && task.turns.yielded == awaitedDeliveryRefusal);
			return;
		}
		if (scenario == "refused completed child follow-up")
		{
			auto app = fixture.app;
			task.turns.closeTurnForTest();
			task.relationType = "subtask";
			task.resultText = "main report";
			app.transitionTask(createdTid, task.status, TaskStatus.completed,
				TaskNotificationChange.preserve);
			app.handleUserMessage(fixture.socket, testBrowserSubmission(createdTid, "child follow-up",
				"00000000-0000-4000-8000-00000000005c"));
			drainNextTicks();
			assert(old.sendCalls == 2 && !old.inputClosed);
			old.reject(1, "follow-up refused");
			drainNextTicks();
			assert(task.status == TaskStatus.completed && task.resultText == "main report");
			assert(task.turns.quiescent && task.processQueue.deadPending && old.closes == 1);
			return;
		}
		if (scenario == "retry genuine delivery failure")
		{
			auto retryMessage = testBrowserSubmission(createdTid, "retryable failure", "00000000-0000-4000-8000-000000000104");
			fixture.app.handleUserMessage(fixture.socket, retryMessage);
			drainNextTicks();
			assert(old.sendCalls == 2);
			old.reject(1, "transient delivery failure");
			drainNextTicks();
			assert(submissionRejectionCount(fixture.socket.sent) == 1);
			auto receipt = jsonParse!RejectionReceipt(fixture.socket.sent[$-1]);
			assert(receipt.kind == cast(string) BrowserSubmissionRejectionKind.delivery_failed);
			assert("00000000-0000-4000-8000-000000000104" !in task.cancelledNonces);
			fixture.app.handleUserMessage(fixture.socket, retryMessage);
			drainNextTicks();
			assert(latestSession is old && old.sendCalls == 3);
			old.accept(2, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			return;
		}
		if (checkWireOrder)
		{
			auto sender = new TestWebSocket;
			scope (exit) {
				sender.disconnectIfConnected("probe complete", DisconnectType.requested);
			}
			registerTestWebSocket(fixture.app, sender);
			enum nonce = "00000000-0000-4000-8000-000000000105";
			auto request = WsMessage(tid: createdTid, scope_: Nullable!KillScope(KillScope.task));
			if (scenario == "pending-successor-kill-wire")
				task.relationType = "subtask";
			fixture.app.clientHub.subscribe(sender, createdTid, Nullable!HistoryOperations.init, fixture.app.tasks[createdTid].history.deliveryGeneration);
			fixture.app.handleUserMessage(sender,
				testBrowserSubmission(createdTid, "preserve in draft", nonce));
			drainNextTicks();
			assert(old.sendCalls == 2);
			auto replay = testBrowserSubmission(createdTid, "preserve in draft", nonce);
			fixture.socket.sent = null;
			fixture.app.handleUserMessage(fixture.socket, replay);
			drainNextTicks();
			assert(old.sendCalls == 2 && fixture.socket.sent.length == 0);
			if (scenario == "pending-successor-kill-wire")
			{
				old.outputHandler_(TranslatedEvent(
					`{"type":"turn/result","subtype":"success","result":"done"}`, null));
				assert(!task.processQueue.deadPending && task.turns.busy && !task.turns.turnOpen);
			}
			if (scenario == "end-reload-wire")
				fixture.app.taskSessionRunner.endTask(createdTid);
			else
				fixture.app.sessionSteering.killTask(fixture.socket, request);
			drainNextTicks();
			assert(old.closes == (scenario == "end-reload-wire" ? 1 : 0));
			assert(old.stops == (scenario == "end-reload-wire" ? 0 : 1));
			old.reject(1, "writer closed before acceptance");
			old.deliverServerExit(scenario == "end-reload-wire" ? 0 : 143);
			drainNextTicks();
			@JSONPartial struct EventType { @JSONOptional string type; }
			string[] relevant;
			foreach (line; sender.sent)
			{
				auto type = jsonParse!EventType(line).type;
				if (type == "task_reload")
					relevant ~= type;
				if (type == "cydo/submission_rejected")
				{
					auto receipt = jsonParse!RejectionReceipt(line);
					assert(receipt.kind == cast(string) BrowserSubmissionRejectionKind.session_ended
						&& receipt.correlation_id == nonce && receipt.tid == createdTid);
					relevant ~= "session_ended";
				}
			}
			assert(relevant == ["task_reload", "session_ended"], to!string(relevant));
			assert(submissionRejectionCount(fixture.socket.sent) == 0);
			assert(nonce !in task.inFlightUiNonceLineage);
			fixture.app.clientHub.subscribe(fixture.socket, createdTid, Nullable!HistoryOperations.init, fixture.app.tasks[createdTid].history.deliveryGeneration);
			fixture.app.handleUserMessage(fixture.socket, replay);
			drainNextTicks();
			assert(submissionRejectionCount(fixture.socket.sent) == 1);
			auto replayReceipt = jsonParse!RejectionReceipt(fixture.socket.sent[$-1]);
			assert(replayReceipt.kind == cast(string) BrowserSubmissionRejectionKind.session_ended
				&& replayReceipt.correlation_id == nonce && replayReceipt.tid == createdTid);
			assert(!task.processQueue.alivePending && nonce !in task.inFlightUiNonceLineage);
			assert(latestSession is old && task.error != "Process exited unexpectedly");
			if (scenario == "kill-reload-wire")
				assert(task.status == TaskStatus.failed);
			return;
		}
		if (questionAutoEnd)
		{
			task.relationType = "subtask";
			task.turns.closeTurnForTest();
			auto askerTid = fixture.app.persistence.createTask();
			fixture.app.tasks[askerTid] = TaskData(askerTid, "test", projectPath);
			fixture.app.tasks[askerTid].status = TaskStatus.active;
			auto asker = askerTid.to!string;
			auto backend = fixture.app.workflowTools;
			enum batchId = 1;
			enum batchResult = "batch child failed during consumer exit";
			int batchChildTid;
			McpResult answer;
			backend.handleAsk(asker, new RecordingEnricher, "first question", createdTid, new ToolCallCancellation).then((McpResult result) {
				answer = result;
			}).ignoreResult();
			drainNextTicks();
			assert(old.sendCalls == 2);
			old.accept(1, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			auto qid = fixture.app.persistence.loadQuestions()[0].qid;
			assert(latestSession.correlations[1] == "question:" ~ qid.to!string);
			if (consumerAutoEnd)
			{
				task.naggedYieldGates.mark(YieldGate.outputs);
				task.naggedYieldGates.mark(YieldGate.diskCleanup);
			}
			if (failedConsumer)
			{
				auto nextAsker = fixture.app.persistence.createTask();
				fixture.app.tasks[nextAsker] = TaskData(nextAsker, "test", projectPath);
				fixture.app.tasks[nextAsker].status = TaskStatus.active;
				asker = nextAsker.to!string;
			}
			else
			{
				backend.handleAnswer(createdTid.to!string, new RecordingEnricher, qid, "first answer").ignoreResult();
				drainNextTicks();
				assert(!answer.isError && parseMailboxIncomingEvent!AnswerResult(answer).message == "first answer");
				backend.onToolCallDelivered(asker, answer);
			}
			if (batchDuringConsumerExit)
			{
				batchChildTid = fixture.app.persistence.createTask();
				fixture.app.tasks[batchChildTid] = TaskData(batchChildTid, "test", projectPath);
				fixture.app.tasks[batchChildTid].status = TaskStatus.active;
				fixture.app.persistence.addTaskDep(createdTid, batchChildTid, batchId, 0);
				backend.rebuildWaits();
			}
			old.outputHandler_(TranslatedEvent(failedConsumer
				? `{"type":"turn/result","is_error":true,"result":"failed"}`
				: `{"type":"turn/result","subtype":"success","result":"done"}`, null));
			assert(task.processQueue.deadPending);
			if (!consumerAutoEnd)
			{
				drainNextTicks();
				assert(task.status == TaskStatus.completed && old.inputClosed);
			}
			else
				assert(task.status == (failedConsumer ? TaskStatus.failed : TaskStatus.active) && !old.inputClosed);

			bool secondAskSettled;
			McpResult secondAnswer;
			backend.handleAsk(asker, new RecordingEnricher, "second question", createdTid, new ToolCallCancellation).then((McpResult result) {
				secondAskSettled = true;
				secondAnswer = result;
			}).ignoreResult();
			drainNextTicks();
			assert(task.turns.quiescent && old.sendCalls == 2 && old.closes == 1);
			assert(!secondAskSettled && fixture.app.persistence.loadQuestions().length == 1);
			if (batchDuringConsumerExit)
			{
				assert(task.processQueue.deadPending && latestSession is old);
				fixture.app.tasks[batchChildTid].resultText = batchResult;
				fixture.app.taskLifecycle.transitionTask(batchChildTid, TaskStatus.active,
					TaskStatus.failed, TaskNotificationChange.preserve);
				assert(backend.recordChildTerminal(batchChildTid));
				drainNextTicks();
				auto batches = fixture.app.persistence.loadTaskDeps();
				assert(batches.length == 1 && batches[0].parentTid == createdTid
					&& batches[0].batchId == batchId && batches[0].childTids == [batchChildTid]
					&& batches[0].results[0].canFind(batchResult));
				assert(!secondAskSettled && latestSession is old && old.sendCalls == 2
					&& task.turns.quiescent && !task.processQueue.alivePending);
			}
			old.deliverServerExit(0);
			drainNextTicks();
			assert(task.status == (failedConsumer ? TaskStatus.failed : TaskStatus.completed));
			if (consumerAutoEnd && !failedConsumer)
			{
				assert(secondAskSettled && secondAnswer.isError
					&& secondAnswer.text.canFind("Session ended while waiting for Ask response"));
				if (batchDuringConsumerExit)
				{
					auto replacement = latestSession;
					assert(replacement !is old && old.sendCalls == 2);
					assert(replacement.correlations == ["batch:" ~ batchId.to!string]);
					assert(replacement.contents[0][0].text.canFind(batchResult));
					assert(fixture.app.persistence.loadQuestions().length == 0);
					assert(fixture.app.persistence.loadTaskDeps().length == 1);
					replacement.accept(0, AgentSubmissionReceipt.appServerAccepted);
					drainNextTicks();
					backend.pump(createdTid);
					drainNextTicks();
					assert(fixture.app.persistence.loadTaskDeps().length == 0
						&& task.turns.turnOpen);
					assert(latestSession is replacement && replacement.sendCalls == 1);
					return;
				}
				assert(latestSession is old && task.turns.quiescent);
				return;
			}
			if (failedConsumer)
				assert(answer.isError && answer.text.canFind("failed"));
			assert(latestSession !is old && latestSession.sendCalls == 1);
			latestSession.accept(0, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			auto secondQid = fixture.app.persistence.loadQuestions()[0].qid;
			assert(task.turns.turnOpen && secondQid != qid);
			assert(latestSession.correlations == ["question:" ~ secondQid.to!string]);
			if (copilotAsk)
			{
				assert(!secondAskSettled);
				backend.handleAnswer(createdTid.to!string, new RecordingEnricher, secondQid, "fresh-session answer").ignoreResult();
				drainNextTicks();
				assert(secondAskSettled && !secondAnswer.isError
					&& parseMailboxIncomingEvent!AnswerResult(secondAnswer).message == "fresh-session answer");
			}
			if (crashAfterPresentation)
			{
				assert(!secondAskSettled && task.status == TaskStatus.completed);
				latestSession.deliverServerExit(1);
				drainNextTicks();
				assert(secondAskSettled && secondAnswer.isError,
					"Crash of the replacement session stranded an Ask on a completed subtask");
			}
			return;
		}
		// The separate sending tab holds the subscription. The original
		// creation socket stays unsubscribed in these routing scenarios.
		fixture.app.clientHub.unsubscribeAll(createdTid);
		auto tab = new TestWebSocket;
		scope (exit) tab.disconnectIfConnected("test complete", DisconnectType.requested);
		registerTestWebSocket(fixture.app, tab);
		fixture.app.clientHub.subscribe(tab, createdTid, Nullable!HistoryOperations.init, fixture.app.tasks[createdTid].history.deliveryGeneration);
		auto request = WsMessage(tid: createdTid, scope_: Nullable!KillScope(KillScope.task));
		void submit(string nonce = "00000000-0000-4000-8000-000000000106")
		{
			fixture.app.clientHub.subscribe(tab, createdTid, Nullable!HistoryOperations.init, fixture.app.tasks[createdTid].history.deliveryGeneration);
			fixture.app.handleUserMessage(tab, testBrowserSubmission(createdTid, "stale tab prompt", nonce));
		}
		void resume()
		{
			old.alive_ = false;
			task.agentSessionId = "retired-owner-session";
			fixture.app.runtimeState.testConfig.suggestions = false;
			fixture.app.sessionSteering.resumeTask(fixture.socket, request);
			assert(task.processQueue.alivePending);
		}

		if (scenario.startsWith("Resume refuses after superseding "))
		{
			auto app = fixture.app;
			assert(task.firstSubmissionAccepted && task.agentSessionId.length == 0);
			app.runtimeState.testConfig.suggestions = false;
			runner.endTask(createdTid);
			drainNextTicks();
			assert(runner.sessionForTask(createdTid) is old && task.processQueue.deadPending);
			enum nonce = "00000000-0000-4000-8000-000000000106";
			submit(nonce);
			assert(task.processQueue.alivePending);
			if (scenario.endsWith("End"))
				app.sessionSteering.closeStdin(WsMessage(tid: createdTid));
			else
			{
				if (scenario.endsWith("reaped Kill"))
				{
					old.reapedForTest = true;
					old.reapedHandler();
				}
				app.sessionSteering.killTask(fixture.socket, WsMessage(tid: createdTid, scope_: Nullable!KillScope(KillScope.task)));
				assert(old.stops == (old.reapedForTest ? 0 : 1));
			}
			auto resumeRequest = WsMessage(type: "resume", tid: createdTid, correlation_id: "resume-after-supersession");
			auto before = fixture.socket.sent.length;
			app.sessionSteering.resumeTask(fixture.socket, resumeRequest);
			assert(runner.sessionForTask(createdTid) is old);
			old.deliverServerExit(0);
			drainNextTicks();
			auto replies = resumeReplies(fixture.socket.sent[before .. $]);
			assert(replies.length == 1, scenario);
			assertTaskWriteResult(replies[0], resumeRequest, "This task has no saved session to resume");
			assertBrowserRejection(tab, nonce, createdTid, BrowserSubmissionRejectionKind.session_ended);
			assert(latestSession is old && runner.sessionForTask(createdTid) is null && task.status != TaskStatus.alive);
			assert(!task.processQueue.alivePending && !task.processQueue.deadPending);
			return;
		}

		if (scenario == "Resume joins behind retiring session" || scenario == "End cancels Resumes behind mapped exit"
			|| scenario == "Kill cancels Resumes after reap")
		{
			auto app = fixture.app;
			app.runtimeState.testConfig.suggestions = false;
			runner.endTask(createdTid);
			drainNextTicks();
			assert(runner.sessionForTask(createdTid) is old && task.processQueue.deadPending);
			auto before = fixture.socket.sent.length;
			auto first = WsMessage(type: "resume", tid: createdTid, correlation_id: "resume-first");
			if (scenario == "Resume joins behind retiring session")
			{
				assert(task.firstSubmissionAccepted && task.agentSessionId.length == 0);
				submit();
				assert(task.processQueue.alivePending);
				app.sessionSteering.resumeTask(fixture.socket, first);
				assert(resumeReplies(fixture.socket.sent[before .. $]).length == 0);
				old.deliverServerExit(0);
				drainNextTicks();
				auto replies = resumeReplies(fixture.socket.sent[before .. $]);
				assert(replies.length == 1 && latestSession !is old && latestSession.sendCalls == 1);
				assertTaskWriteResult(replies[0], first);
				return;
			}

			task.agentSessionId = "retired-owner-session";
			auto second = WsMessage(type: "resume", tid: createdTid, correlation_id: "resume-second");
			app.sessionSteering.resumeTask(fixture.socket, first);
			app.sessionSteering.resumeTask(fixture.socket, second);
			assert(task.processQueue.alivePending);
			auto beforeStop = tab.sent.length;
			if (scenario == "Kill cancels Resumes after reap")
			{
				old.reapedForTest = true;
				old.reapedHandler();
				app.sessionSteering.killTask(fixture.socket, WsMessage(tid: createdTid, scope_: Nullable!KillScope(KillScope.task)));
				assert(!task.sessionKilled && old.stops == 0);
			}
			else
				app.sessionSteering.closeStdin(WsMessage(tid: createdTid));
			old.deliverServerExit(0);
			drainNextTicks();
			auto replies = resumeReplies(fixture.socket.sent[before .. $]);
			assert(replies.length == 2);
			assertTaskWriteResult(replies[0], first, "superseded by a later end of the session");
			assertTaskWriteResult(replies[1], second, "superseded by a later end of the session");
			assert(latestSession is old && runner.sessionForTask(createdTid) is null && task.status == TaskStatus.completed);
			foreach (frame; tab.sent[beforeStop .. $])
				if (jsonParse!TestPublicationProbe(frame).type == "task_updated")
					assert(jsonParse!TaskUpdatedMessage(frame).task.status != "alive");
			foreach (row; app.persistence.loadTasks())
				if (row.tid == createdTid)
					assert(row.status == "completed");
			auto fresh = WsMessage(type: "resume", tid: createdTid, correlation_id: "resume-after-stop");
			before = fixture.socket.sent.length;
			app.sessionSteering.resumeTask(fixture.socket, fresh);
			drainNextTicks();
			replies = resumeReplies(fixture.socket.sent[before .. $]);
			assert(replies.length == 1 && latestSession !is old);
			assertTaskWriteResult(replies[0], fresh);
			return;
		}

		if (scenario.startsWith("reopen finished subtask") || scenario == "reopen failed subtask by message")
		{
			auto interactive = scenario.endsWith("interactive");
			auto manual = scenario.endsWith("via Resume");
			bool failed = scenario == "reopen failed subtask by message";
			if (!failed)
				runner.endTask(createdTid);
			drainNextTicks();
			old.deliverServerExit(failed ? 7 : 0);
			drainNextTicks();
			assert(task.status == (failed ? TaskStatus.failed : TaskStatus.completed));
			task.relationType = "subtask";
			if (!interactive)
				task.taskType = "worker";
			task.agentSessionId = "finished-child";
			if (manual)
			{
				fixture.app.runtimeState.testConfig.suggestions = false;
				fixture.app.sessionSteering.resumeTask(fixture.socket, request);
				drainNextTicks();
				assert(task.turns.userOwned, "Resume must take ownership of a finished child");
			}
			submit();
			drainNextTicks();
			auto reopened = latestSession;
			assert(reopened !is old && reopened.sendCalls == 1);
			reopened.accept(0, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			assert(task.turns.userOwned == !interactive);
			reopened.outputHandler_(TranslatedEvent(
				`{"type":"turn/result","subtype":"success","result":"follow-up"}`, null));
			drainNextTicks();
			assert(reopened.inputClosed == interactive);
			if (failed)
			{
				assert(task.status != TaskStatus.failed && task.turns.quiescent && task.turns.userOwned);
				assert(task.resultText == "follow-up" && runner.sessionForTask(createdTid) is reopened);
			}
			return;
		}

		if (liveSubtaskSteering)
		{
			assert(task.status == TaskStatus.active);
			task.relationType = "subtask";
			task.taskType = "worker";
			auto parentTid = fixture.app.persistence.createTask();
			fixture.app.tasks[parentTid] = TaskData(parentTid, "test", projectPath);
			fixture.app.tasks[parentTid].status = TaskStatus.active;
			fixture.app.tasks[parentTid].turns.observeTurn();
			task.parentTid = parentTid;
			fixture.app.persistence.setParentTid(createdTid, parentTid);
			McpResult parentResult;
			fixture.app.workflowTools.registerBatchAndAwait(parentTid.to!string,
				new RecordingEnricher, [LaunchedTask(createdTid)], new ToolCallCancellation)
				.then((McpResult result) { parentResult = result; }).ignoreResult();
			assert(fixture.app.workflowTools.hasLiveBatchOwner(createdTid));
			submit();
			drainNextTicks();
			assert(old.sendCalls == 2);
			old.accept(1, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			old.outputHandler_(TranslatedEvent(
				`{"type":"turn/result","subtype":"success","result":"steered result"}`, null));
			drainNextTicks();
			assert(old.inputClosed, "A browser message to an unfinished batch child must still let it settle");
			old.deliverServerExit(0);
			drainNextTicks();
			assert(task.status == TaskStatus.completed);
			assert(!parentResult.isError && parentResult.text.canFind("steered result"));
			return;
		}

		if (scenario == "queued sends during startup failure")
		{
			enum first = "00000000-0000-4000-8000-000000000106";
			enum second = "00000000-0000-4000-8000-000000000108";
			fixture.app.taskSessionRunner.endTask(createdTid);
			drainNextTicks();
			submit(first);
			submit(second);
			drainNextTicks();
			assert(task.processQueue.deadPending && task.processQueue.alivePending);
			assert(first in task.inFlightUiNonceLineage && second in task.inFlightUiNonceLineage);

			codexAgent.failLaunch = true;
			old.deliverServerExit(0);
			drainNextTicks();
			assert(codexAgent.failedLaunchAttempts == 1 && latestSession is old);
			assert(task.status == TaskStatus.failed && task.resultText == "replacement launch failed");
			assert(first in task.cancelledNonces && second in task.cancelledNonces);
			assert(first !in task.inFlightUiNonceLineage && second !in task.inFlightUiNonceLineage);
			assert(submissionRejectionCount(tab.sent) == 2);

			codexAgent.failLaunch = false;
			tab.sent = null;
			submit(first);
			submit(second);
			drainNextTicks();
			assert(submissionRejectionCount(tab.sent) == 2 && latestSession is old && old.sendCalls == 1);
			foreach (receipt; tab.sent)
				assert(jsonParse!RejectionReceipt(receipt).kind == "history_cancelled");
			return;
		}

		const undoBeforeExit = scenario.startsWith("undo before exit");
		const undoWithSavedId = scenario == "undo before exit with saved native ID";
		bool mailboxRetry = scenario.startsWith("mailbox rejected");
		if (scenario == "terminal mailbox wake" || mailboxRetry)
		{
			auto childTid = fixture.app.persistence.createTask();
			fixture.app.tasks[childTid] = TaskData(childTid, "test", projectPath);
			fixture.app.tasks[childTid].status = TaskStatus.failed;
			fixture.app.persistence.addTaskDep(createdTid, childTid, 1, 0);
			fixture.app.workflowTools.rebuildWaits();
			if (mailboxRetry)
			{
				task.turns.closeTurnForTest();
				assert(fixture.app.workflowTools.pump(createdTid));
				drainNextTicks();
				assert(task.turns.busy && !task.turns.turnOpen && old.sendCalls == 2);
			}
		}

		bool transportClosure = scenario.startsWith("transport");
		bool transportExitBetweenGrants = scenario == "transport exits between grants";
		bool lateThirdSend = scenario == "transport late third send"
			|| scenario == "transport closes after wake and queues a late send";
		bool twoBrowserSends = lateThirdSend || scenario == "two stale sends" || scenario == "transport closes after wake"
			|| transportExitBetweenGrants;
		bool sendBeforeEnd = scenario == "send before end" || scenario == "healthy send"
			|| scenario == "crash supersedes send" || scenario.startsWith("transport closes after");
		if (sendBeforeEnd)
			submit();
		if (scenario == "healthy send")
		{
			drainNextTicks();
			assert(old.sendCalls == 2);
			old.accept(1, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
		}

		if (transportClosure)
		{
			old.alive_ = false;
			old.beginEnding(EndingCause.lost);
			assert(task.ending && task.processQueue.deadPending);
		}
		else if (scenario == "kill before send")
		{
			old.exitsOnClose = true;
			fixture.app.sessionSteering.killTask(fixture.socket, request);
		}
		else if (scenario != "crash supersedes send" && scenario != "shutdown wake"
			&& !undoBeforeExit)
			fixture.app.taskSessionRunner.endTask(createdTid);

		if (scenario == "manual resume loses workspace")
		{
			request.type = "resume";
			request.correlation_id = "resume-loses-workspace";
			resume();
			assert(task.processQueue.deadPending && task.processQueue.alivePending);
			fixture.app.runtimeState.testConfig.workspaces = [];
			assert(fixture.app.taskLaunchRefusal(*task) !is null);
			auto replyStart = fixture.socket.sent.length;
			old.deliverServerExit(0);
			drainNextTicks();
			assert(launchDiagnostics == ["Failed to resume session"]
				&& launchDiagnosticBody.canFind("unknown workspace 'test'"));
			assert(task.status == TaskStatus.failed && runner.sessionForTask(createdTid) is null);
			assert(latestSession is old);
			assert(fixture.socket.state == ConnectionState.connected);
			auto replies = resumeReplies(fixture.socket.sent[replyStart .. $]);
			assert(replies.length == 1);
			auto result = jsonParse!TaskWriteResultMessage(replies[0]);
			assert(result.error.canFind("unknown workspace 'test'"));
			assertTaskWriteResult(replies[0], request, result.error);
			return;
		}
		if (scenario == "manual resume first")
			resume();
		if (scenario == "stale tab")
			drainNextTicks();
		bool undoSettled;
		if (undoBeforeExit)
		{
			// The mutation owns the new lineage and settles it at the Dead grant.
			task.setUndoStopInProgress(true, (int) {});
			runner.requestDead(createdTid, {
				task.history.reset(Watermark.none());
				fixture.app.emitTaskReload(createdTid, TaskReloadReason.undo);
				undoSettled = true;
			}, EndMode.cancelTurn).ignoreResult();
		}
		if (!sendBeforeEnd && scenario != "restart nudge" && !mailboxRetry)
			submit();
		if (twoBrowserSends)
			submit("00000000-0000-4000-8000-000000000108");
		if (scenario == "manual resume second" || scenario == "pre-exit wake after reset")
			resume();
		if (scenario == "restart nudge")
			runner.resumeActiveTask(createdTid, true);
		if (scenario == "kill after send")
			fixture.app.sessionSteering.killTask(fixture.socket, request);
		bool reset = scenario.canFind("reset") || undoBeforeExit;
		if (scenario.canFind("reset"))
			task.history.reset(Watermark.none());
		if (scenario == "mailbox rejected before exit")
		{
			old.reject(1, "transport closed before exit");
			drainNextTicks();
			assert(task.turns.quiescent && task.status == TaskStatus.active);
			assert(old.sendCalls == 2 && fixture.app.persistence.loadTaskDeps().length == 1);
			assert(recoveryDiagnostics.length == 0);

			auto incarnation = task.sessionIncarnation;
			old.deliverServerExit(0);
			drainNextTicks();
			assert(latestSession !is old && task.sessionIncarnation > incarnation);
			assert(latestSession.sendCalls == 1 && latestSession.correlations == ["batch:1"]);
			latestSession.accept(0, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			assert(fixture.app.persistence.loadTaskDeps().length == 0);
			assert(old.sendCalls == 2 && recoveryDiagnostics.length == 0);
			return;
		}
		if (scenario == "shutdown wake")
		{
			shuttingDown = true;
			old.deliverServerExit(0);
			drainNextTicks();
			assert(latestSession is old && old.sendCalls == 1);
			assert(submissionRejectionCount(tab.sent) == 1);
			Exception wakeError;
			runner.resumeTask(createdTid).except((Exception e) { wakeError = e; }).ignoreResult();
			drainNextTicks();
			assert(cast(TaskWakeFailed) wakeError && wakeError.msg == "Shutting down");
			return;
		}

		if (transportExitBetweenGrants || lateThirdSend)
		{
			foreach (_; 0 .. 32)
			{
				if (task.processQueue.deadPending)
					break;
				drainSubmissionTick();
			}
			assert(task.processQueue.deadPending);
			if (lateThirdSend)
			{
				submit("00000000-0000-4000-8000-000000000109");
				drainNextTicks();
			}
		}
		else if (scenario != "crash supersedes send")
			drainNextTicks();
		if (scenario == "manual resume after drain")
			resume();
		assert(old.sendCalls == (scenario == "healthy send" || mailboxRetry ? 2 : 1));
		if (scenario.canFind("kill"))
			assert(old.stops == 1 && old.closes == 0);
		else if (!transportClosure && scenario != "crash supersedes send"
			&& scenario != "manual resume first"
			&& scenario != "manual resume second" && scenario != "pre-exit wake after reset"
			&& !undoBeforeExit)
			assert(old.closes == 1);
		if (scenario != "crash supersedes send")
			assert(task.processQueue.deadPending);
		auto status = scenario == "crash supersedes send" ? 1
			: scenario.canFind("kill") ? 143 : 0;
		if (undoWithSavedId)
			task.agentSessionId = "undo-session";
		auto exitFramesStart = fixture.socket.sent.length;
		old.deliverServerExit(status);
		if (undoWithSavedId)
		{
			import std.algorithm : any;

			assert(task.processQueue.deadPending && !undoSettled);
			assert(runner.sessionForTask(createdTid) is null && task.agentSessionId.length > 0);
			assert(fixture.socket.sent[exitFramesStart .. $].any!(frame =>
				jsonParse!TestPublicationProbe(frame).type == "task_updated"
				&& jsonParse!TaskUpdatedMessage(frame).task.input_state == "stopped"),
				"Session removal must publish stopped while Codex undo settlement is pending");
		}
		if (scenario == "transport exits between grants")
			assert(task.status == TaskStatus.failed && task.error == "Process exited unexpectedly");
		if (scenario == "healthy send")
		{
			task.history.reset(Watermark.none());
			fixture.app.emitTaskReload(createdTid, TaskReloadReason.edit);
			submit();
			drainNextTicks();
			assert(latestSession is old && old.sendCalls == 2,
				"Retrying an accepted browser nonce after End started another session");
		}
		if (scenario == "same nonce after exit")
			submit();
		if (scenario == "mailbox rejected after exit")
			old.reject(1, "transport closed at exit");
		drainNextTicks();


		if (scenario == "carried submission ends")
		{
			assert(latestSession !is old && latestSession.sendCalls == 1);
			assert(task.inFlightUiNonceLineage["00000000-0000-4000-8000-000000000106"] == task.history.lineage);
			fixture.app.taskSessionRunner.endTask(createdTid);
			drainNextTicks();
			latestSession.reject(0, "writer closed before acceptance");
			latestSession.deliverServerExit(0);
			drainNextTicks();
			assertBrowserRejection(tab, "00000000-0000-4000-8000-000000000106", createdTid,
				BrowserSubmissionRejectionKind.session_ended);
			assert("00000000-0000-4000-8000-000000000106" in task.cancelledNonces);
			assert("00000000-0000-4000-8000-000000000106" !in task.inFlightUiNonceLineage);
			return;
		}

		bool cancelled = scenario == "kill after send" || scenario == "send before end"
			|| scenario == "crash supersedes send";
		bool oldOnly = cancelled || scenario == "healthy send";
		assert((latestSession is old) == oldOnly);
		if (!undoBeforeExit)
			assert(historyReset);
		if (scenario.startsWith("manual resume"))
			assert(task.status == TaskStatus.alive, scenario ~ ": " ~ cast(string) task.status);
		if (scenario == "crash supersedes send")
			assert(task.status == TaskStatus.failed && task.error == "Process exited unexpectedly");
		if (cancelled || reset)
		{
			import std.algorithm.searching : any;
			@JSONPartial struct EventType { string type; }
			string cancellationReason;
			auto kind = reset ? BrowserSubmissionRejectionKind.history_cancelled
				: BrowserSubmissionRejectionKind.session_ended;
			assert(tab.sent.any!((line) {
				if (jsonParse!EventType(line).type != "cydo/submission_rejected")
					return false;
				auto rejection = jsonParse!RejectionReceipt(line);
				cancellationReason = rejection.reason;
				return rejection.kind == cast(string) kind
					&& (reset || rejection.reason == "Session ended before the message was delivered");
			}));
			assert(submissionRejectionCount(fixture.socket.sent) == 0);
			assert("00000000-0000-4000-8000-000000000106" !in task.inFlightUiNonceLineage);
			if (reset || scenario == "kill after send")
			{
				auto oldCount = latestSession.sendCalls;
				fixture.app.clientHub.subscribe(fixture.socket, createdTid, Nullable!HistoryOperations.init, fixture.app.tasks[createdTid].history.deliveryGeneration);
				fixture.app.handleUserMessage(fixture.socket,
					testBrowserSubmission(createdTid, "stale tab prompt", "00000000-0000-4000-8000-000000000106"));
				drainNextTicks();
				assert(submissionRejectionCount(fixture.socket.sent) == 1);
				auto replayReceipt = jsonParse!RejectionReceipt(fixture.socket.sent[$-1]);
				assert(replayReceipt.kind == cast(string) kind && replayReceipt.reason == cancellationReason
					&& replayReceipt.correlation_id == "00000000-0000-4000-8000-000000000106" && replayReceipt.tid == createdTid);
				assert((!reset || oldCount == 0) && latestSession.sendCalls == oldCount
					&& !task.processQueue.alivePending && "00000000-0000-4000-8000-000000000106" !in task.inFlightUiNonceLineage);
			}
		}
		else if (!oldOnly)
		{
			assert(terminalWakes == (scenario == "terminal mailbox wake" || mailboxRetry ? 1 : 0));
			assert(yieldWakes == (scenario == "yield retry wake" ? 1 : 0));
			assert(restartNudges == (scenario == "restart nudge" ? 1 : 0));
			size_t expectedCalls = lateThirdSend ? 3 : scenario == "yield retry wake" || twoBrowserSends ? 2 : 1;
			assert(latestSession.sendCalls == expectedCalls, scenario);
			if (scenario != "restart nudge" && !mailboxRetry)
			{
				assert(latestSession.correlations[0] == "00000000-0000-4000-8000-000000000106");
				if (lateThirdSend)
					assert(latestSession.correlations == ["00000000-0000-4000-8000-000000000106", "00000000-0000-4000-8000-000000000108", "00000000-0000-4000-8000-000000000109"],
						"Transport recovery reordered browser sends: " ~ to!string(latestSession.correlations));
				else if (twoBrowserSends)
					assert(latestSession.correlations[1] == "00000000-0000-4000-8000-000000000108");
			}
			foreach (i; 0 .. expectedCalls)
				latestSession.accept(i, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			if (scenario != "restart nudge" && !mailboxRetry)
				assert("00000000-0000-4000-8000-000000000106" in task.recentNonces);
			if (scenario == "terminal mailbox wake")
			{
				assert(latestSession.sendCalls == 1 && task.turns.turnOpen);
				latestSession.outputHandler_(TranslatedEvent(
					`{"type":"turn/result","subtype":"success","result":"follow-up complete"}`, null));
				drainNextTicks();
				assert(latestSession.correlations ==
					["00000000-0000-4000-8000-000000000106", "batch:1"]);
				latestSession.accept(1, AgentSubmissionReceipt.appServerAccepted);
				drainNextTicks();
				assert(!fixture.app.workflowTools.hasOutstandingWork(createdTid));
			}
			if (mailboxRetry)
			{
				assert(latestSession.correlations == ["batch:1"]);
				assert(task.turns.turnOpen && !fixture.app.workflowTools.hasOutstandingWork(createdTid));
			}
		}
		if (scenario == "unrelated history reset" || scenario == "transport closes after wake with reset")
		{
			// The cancelled send leaves an idle terminal task on the replacement.
			assert(task.turns.quiescent && task.processQueue.deadPending && latestSession.inputClosed);
			latestSession.deliverServerExit(0);
			drainNextTicks();
			assert(runner.sessionForTask(createdTid) is null);
		}
		bool granted;
		runner.wakeSession(createdTid, (AgentSession target) {
			granted = true;
			return resolve();
		}).ignoreResult();
		drainNextTicks();
		assert(granted, scenario);
		return;
	}

	// A turn/start error rejects the submission without ending CodexSession.
	// Let the application's initial-submission callback commit active -> failed.
	latestSession.reject(0, "Codex turn/start rejected initial submission");
	drainNextTicks();
	assert(latestSession.alive && task.status == TaskStatus.failed);
	assert(task.turns.quiescent && task.processQueue.deadPending && latestSession.closes == 1);

	// If the app-server subsequently exits, the production runner callback must
	// accept that the task is already failed and leave it failed without throwing.
	latestSession.deliverServerExit(17);
	assert(runner.sessionForTask(createdTid) is null);
	assert(historyReset);
	assert(task.status == TaskStatus.failed
		&& task.error == "Codex turn/start rejected initial submission"
		&& task.resultText == "Codex turn/start rejected initial submission");
}

version (unittest) package(cydo.server) string[] collectClaudeContext(GatedSubmissionFixture fixture)
{
	import std.algorithm : sort;
	import std.array : array;

	fixture.app.historyPipeline.ensureHistoryLoaded(fixture.tid);
	auto td = &fixture.app.tasks[fixture.tid];
	string[] context;
	foreach (ref const(Data) entry; td.history)
	{
		auto envelope = cast(string) entry.toGC();
		auto event = extractEventFromEnvelope(envelope);
		if (parseJSON(event)["type"].str == "agent/context")
			context ~= event;
	}
	return context.sort.array;
}

version (unittest) package(cydo.server) void verifyClaudeAttachmentDiagnostics(bool mirror)
{
	import cydo.agent.drivers.claude_context : ClaudeContextChains, contextDiagnosticPrefix;
	import std.algorithm : startsWith;
	import std.array : join;
	enum fields = ["attachment", "attachment.type", "attachment.source_uuid"];
	enum payloads = ["[]", `{"type":{}}`, `{"type":"queued_command","source_uuid":88}`];
	string[] rows;
	foreach (i, payload; payloads)
		rows ~= format(`{"type":"attachment","uuid":"bad-%s","timestamp":"2026-11-25T15:44:37.685Z","attachment":%s}`,
			i, payload);
	auto content = rows.join("\n") ~ "\n";
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	write(path, content);
	scope(exit) remove(path);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	auto replay = fixture.app.runtimeState.registeredAgent("claude").createHistoryReplay();
	ClaudeContextChains chains;
	string[] replayReasons;
	foreach (i, row; rows)
	{
		// Replay rejects the two malformed attachment shapes before it reaches
		// the context classifier. Use that classifier directly for those rows.
		auto line = cast(int) i + 1;
		string translated;
		if (fields[i] == "attachment.source_uuid")
		{
			auto events = replay.translateHistoryLine(row, line);
			assert(events.length == 1);
			translated = events[0].translated;
		}
		else
		{
			auto probe = ClaudeCodeAgent.parseHistoryRow(row);
			auto result = chains.translate(row, probe, line);
			assert(result.length == 1);
			translated = result[0].translated;
		}
		auto event = parseJSON(translated);
		assert(event["type"].str == "agent/unrecognized" && event["reason"].str.startsWith(contextDiagnosticPrefix));
		replayReasons ~= event["reason"].str;
	}

	fixture.app.historyPipeline.ensureHistoryLoaded(tid);
	assert(td.history.isLoaded);
	auto firstBroadcast = fixture.socket.sent.length;
	write(path, mirror ? "" : content);
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	if (mirror)
	{
		write(path, content);
		fixture.app.jsonlTracker.ingestMirrorRows(tid, rows);
	}

	string[] queueBodies;
	foreach (envelope; fixture.socket.sent[firstBroadcast .. $])
	{
		auto event = parseJSON(extractEventFromEnvelope(envelope));
		if (event["type"].str == "cydo/task_diagnostic" && event["subject"].str == "Failed to load session history")
			queueBodies ~= event["body"].str;
	}
	assert(queueBodies.length == 1, format("queue diagnostic count with mirror=%s", mirror));
	assert(queueBodies[0].canFind("field " ~ fields[0] ~ "]"), queueBodies[0]);
	assert(td.history.length == 1);
}

version (unittest) package(cydo.server) void publishClaudeFixtureOwners(GatedSubmissionFixture fixture, string[] rows)
{
	import cydo.protocol.context_order : ContextOrder;
	import cydo.protocol : TurnStopEvent;
	@JSONPartial static struct OwnerProbe
	{
		string type;
		@JSONOptional string item_type, item_id, uuid;
	}
	auto replay = fixture.app.runtimeState.registeredAgent("claude").createHistoryReplay();
	void publish(TranslatedEvent[] events)
	{
		foreach (event; events)
		{
			auto probe = jsonParse!OwnerProbe(event.translated);
			if (!ContextOrder.target(probe.type, probe.item_type, probe.item_id, probe.uuid).id.length)
				continue;
			if (probe.type == "turn/stop")
			{
				auto stop = jsonParse!TurnStopEvent(event.translated);
				stop.api_block_count = cast(int) parseJSON(event.raw)["message"]["content"].array.length;
				event.translated = toJson(stop);
			}
			fixture.app.historyPipeline.appendAndBroadcastTaskEvent(fixture.tid, event);
		}
	}
	foreach (i, row; rows)
		publish(replay.translateHistoryLine(row, cast(int) i + 1));
	publish(replay.finishHistoryReplay());
}

version (unittest) package(cydo.server) enum ClaudeUndoMirrorCase
{
	separateFrames, sameFrame, exitBeforeMarker, markerMissingOnDisk, refusal,
}

version (unittest) package(cydo.server) void verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase scenario)
{
	import std.algorithm : any, count, filter;
	import std.array : array, join;
	import std.exception : collectException;
	import cydo.protocol : UndoPreviewMessage;
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
	import cydo.agent.drivers.claude : ClaudeUndoTestSession;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_store : HistoryForkDestination;

	alias Scenario = ClaudeUndoMirrorCase;
	enum sessionId = "attachment-session";
	enum member = "00000000-0000-4000-8000-000000000001";
	enum initial = `{"type":"user","uuid":"root","message":{"content":"first"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"retained","parentUuid":"root","message":{"id":"M","content":[{"type":"text","text":"retained"}]}}` ~ "\n";
	enum abandoned = `{"type":"user","uuid":"dead","parentUuid":"retained","message":{"content":"abandoned"}}`;
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","content":"abandoned steering"}`;
	enum removal = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"abandoned steering","commandUuid":"` ~ member ~ `"}`;
	enum marker = `{"type":"last-prompt","leafUuid":"retained","lastPrompt":"<retained>","rewound":true,"cutUuid":"dead"}`;
	enum canonical = "00000000-0000-4000-8000-000000000002";
	enum prompt = `{"type":"user","uuid":"` ~ canonical
		~ `","parentUuid":"retained","message":{"role":"user","content":"after rewind"}}`;
	enum before = initial ~ abandoned ~ "\n" ~ enqueue ~ "\n";
	enum withRemoval = before ~ removal ~ "\n";
	enum rewound = withRemoval ~ marker ~ "\n";

	auto driver = ClaudeUndoTestSession(sessionId);
	bool driverClosed;
	scope(exit) if (!driverClosed) driver.close();
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	// Cancel the socket's idle timer before the driver's event loop drains.
	scope (exit)
		fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto path = buildPath(scratch.path, sessionId ~ ".jsonl");
	auto backup = buildPath(scratch.path, "backup.jsonl");
	scope(exit) if (exists(backup)) remove(backup);
	write(path, before);
	scope(exit) remove(path);
	scope(exit) app.jsonlTracker.stopJsonlWatch(tid);
	auto runner = new GatedSubmissionRunner(app, driver.session);
	app.taskSessionRunner = runner;
	auto td = &app.tasks[tid];
	td.agentName = "claude";
	td.agentSessionId = sessionId;
	auto agent = app.runtimeState.registeredAgent("claude");
	runner.binding.agent = agent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path), sessionId, path);
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(access));
	size_t reloads;
	app.taskMutationService = makeTestTaskMutationService(TaskMutationServiceHost(
		taskCreationRefusal: (const TaskData* task) => app.taskLaunchRefusal(*task),
		getTask: (int id) => id in app.tasks,
		historySourceAgent: (const TaskData* task) => app.taskAgent(task, true),
		putTask: (int id, TaskData task) { app.tasks[id] = move(task); },
		persistence: () => &app.persistence,
		setRelationType: &app.persistence.setRelationType,
		setTitle: &app.persistence.setTitle,
		resolveTaskHistory: &app.resolveTaskHistory,
		readHistorySnapshot: &app.historyPipeline.readHistorySnapshot,
		validateHistorySnapshot: &app.historyPipeline.validateHistorySnapshot,
		attachClaudeRewindPrefix: &app.jsonlTracker.attachClaudeRewindPrefix,
		sessionForTask: &app.sessionForTask,
		nativeSessionState: &app.historyOperationsPublisher.nativeSessionState,
		historyOperationsChanged: (int tid) {
			app.historyOperationsPublisher.schedule(tid);
			app.schedulePauseAvailability(tid);
		},
		writableSession: &app.taskSessionRunner.writableSession,

		prepareHistoryForkDestination: (int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) => HistoryForkDestination("backup", backup),
		makeProcessQueueSF: &app.taskSessionRunner.makeProcessQueueSF,
		broadcastTaskCreated: (TaskCreatedMessage message) { app.clientHub.broadcast(toJson(message)); },
		broadcastTaskUpdate: &app.taskList.broadcastTaskUpdate,
		invalidateJsonlLineage: &app.jsonlTracker.invalidateLineage,
		resetSubmissionLineage: (int id, Watermark watermark, TaskReloadReason reason, string anchor) {
			++reloads;
			app.historyLineage.resetSubmissionLineage(id, watermark, reason, anchor);
		},
	));
	driver.session.onTranscriptRows = (const(string)[] rows) {
		app.jsonlTracker.ingestMirrorRows(tid, rows);
	};
	void mirror(string[] rows...)
	{
		driver.line(`{"type":"transcript_mirror","filePath":` ~ toJson(path)
			~ `,"entries":[` ~ rows.join(",") ~ "]}");
	}

	td.history.reset(watermarkFromPath(path));
	const generation = td.history.generation;
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	app.historyPipeline.ensureHistoryLoaded(tid);
	mirror(abandoned, enqueue);
	ulong[] promptGenerations;
	app.jsonlTracker.onClaudeTranscriptRow = (int id, string row, TranslatedEvent[] events) {
		if (row == prompt)
			promptGenerations ~= td.history.generation;
		app.onClaudeTranscriptRow(id, row, events);
	};

	string latestPublishedPauseReason(size_t since)
	{
		foreach_reverse (payload; fixture.socket.sent[since .. $])
		{
			if (jsonParse!TestPublicationProbe(payload).type != "task_updated")
				continue;
			auto task = jsonParse!TaskUpdatedMessage(payload).task;
			if (task.tid == tid)
				return task.pause_unavailable.get(null);
		}
		assert(false, "Expected a new task snapshot for Claude Undo");
	}

	const beforeSnapshot = fixture.socket.sent.length;
	app.taskList.broadcastTaskUpdate(tid);
	const initialPauseReason = latestPublishedPauseReason(beforeSnapshot);
	enum undoPauseReason = "Undo is in progress";
	assert(initialPauseReason != undoPauseReason);

	app.handleWsMessage(fixture.socket, `{"type":"undo_task","tid":` ~ to!string(tid)
		~ `,"anchor":"dead","dry_run":true,"correlation_id":"undo-preview"}`);
	driver.answer(`{"canRewind":false}`);
	auto preview = jsonParse!UndoPreviewMessage(fixture.socket.sent[$ - 1]);
	enum undoCorrelation = "undo-confirmation";
	const beforeAdmission = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket, `{"type":"undo_task","tid":` ~ to!string(tid)
		~ `,"anchor":"dead","revert_conversation":true,"expected_scope":` ~ toJson(preview.scope_)
		~ `,"correlation_id":"` ~ undoCorrelation ~ `"}`);
	drainNextTicks();
	assert(td.nativeUndoState == NativeUndoState.inFlight, fixture.socket.sent.join("\n"));
	assert(latestPublishedPauseReason(beforeAdmission) == undoPauseReason);
	const beforeSettlement = fixture.socket.sent.length;

	auto wireCount(string type)
	{
		return fixture.socket.sent.count!(payload => jsonParse!TestPublicationProbe(payload).type == type);
	}

	bool isDiagnostic(const(char)[] payload)
	{
		auto event = jsonParse!TestPublicationProbe(cast(string) payload).event;
		return event.json !is null && jsonParse!TestPublicationProbe(event.json).type == "cydo/task_diagnostic";
	}

	enum success = `{"rewound":true,"targetMessageUuid":"dead"}`;
	void assertAwaitingMarker()
	{
		assert(td.nativeUndoState == NativeUndoState.inFlight);
		assert(td.history.generation == generation && reloads == 0);
		assert(wireCount("undo_result") == 0 && wireCount("error") == 0);
		assert(!td.history.anyEvent(&isDiagnostic));
	}

	final switch (scenario)
	{
	case Scenario.sameFrame:
		write(path, rewound ~ prompt ~ "\n");
		driver.answer(success, false);
		assertAwaitingMarker();
		mirror(removal, marker, prompt);
		break;
	case Scenario.separateFrames:
		write(path, rewound);
		driver.answer(success);
		assertAwaitingMarker();
		mirror(removal);
		drainNextTicks();
		assertAwaitingMarker();
		mirror(marker);
		write(path, rewound ~ prompt ~ "\n");
		mirror(prompt);
		break;
	case Scenario.exitBeforeMarker:
		driver.answer(success);
		assertAwaitingMarker();
		driver.session.onExit = (int) {
			// Stdout closure settles the rewind before exit. Deliver its queued
			// callbacks before releasing the peer that keeps the loop alive.
			scope (exit)
				fixture.socket.disconnectIfConnected("Claude process exited", DisconnectType.requested);
			drainNextTicks();
		};
		driver.close();
		driverClosed = true;
		break;
	case Scenario.markerMissingOnDisk:
	{
		driver.answer(success);
		assertAwaitingMarker();
		// The test driver invokes the line handler directly. Forwarding the absent
		// marker to the old feed can throw from the ordinary tracker path.
		auto failure = collectException(mirror(marker));
		if (failure !is null)
			assert(failure.msg.canFind("Claude rewind mirror frame is missing from its transcript"), failure.msg);
		break;
	}
	case Scenario.refusal:
		driver.answer(`{"rewound":false,"reason":"target_not_found"}`);
		break;
	}
	drainNextTicks();
	if (scenario == Scenario.exitBeforeMarker)
	{
		auto peer = new TestWebSocket;
		scope (exit) peer.disconnectIfConnected("test complete", DisconnectType.requested);
		registerTestWebSocket(app, peer);
		app.taskList.broadcastTaskUpdate(tid);
		auto snapshot = jsonParse!TaskUpdatedMessage(peer.sent[$ - 1]).task;
		assert(snapshot.tid == tid && snapshot.pause_unavailable == "Task is ending", toJson(snapshot));
	}
	else
		assert(latestPublishedPauseReason(beforeSettlement) == initialPauseReason);

	if (scenario == Scenario.exitBeforeMarker || scenario == Scenario.markerMissingOnDisk
		|| scenario == Scenario.refusal)
	{
		const refused = scenario == Scenario.refusal;
		assert(td.nativeUndoState == (refused ? NativeUndoState.idle : NativeUndoState.unverified));
		assert(td.history.generation == generation && reloads == 0);
		assert(wireCount("task_reload") == 0 && wireCount("undo_result") == 0);
		auto errors = fixture.socket.sent[beforeSettlement .. $]
			.filter!(payload => jsonParse!TestPublicationProbe(payload).type == "error").array;
		assert(errors.length == 1);
		auto error = jsonParse!ErrorMessage(errors[0]);
		assert(error.type == "error" && error.tid == tid
			&& error.operation == "undo" && error.correlation_id == undoCorrelation);
		assert(error.message.canFind(refused ? "Claude refused to rewind"
			: "sends are blocked only in this running CyDo process"), error.message);
		if (scenario == Scenario.markerMissingOnDisk)
			assert(error.message.canFind("Claude rewind marker is missing from its transcript"), error.message);
		if (scenario == Scenario.exitBeforeMarker)
		{
			assert(error.message.canFind("Claude exited before mirroring its rewind marker"), error.message);
			auto sender = new TestWebSocket;
			scope(exit) sender.disconnectIfConnected("test complete", DisconnectType.requested);
			registerTestWebSocket(app, sender);
			app.clientHub.subscribe(sender, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);
			enum correlation = "00000000-0000-4000-8000-000000000003";
			app.handleUserMessage(sender, WsMessage(type: "message", tid: tid, correlation_id: correlation));
			assert(sender.sent.length == 2);
			auto sendError = jsonParse!ErrorMessage(sender.sent[0]);
			assert(sendError.message.canFind("sends are blocked only in this running CyDo process"));
			auto receipt = jsonParse!SubmissionRejectionProbe(sender.sent[1]);
			assert(receipt.type == "cydo/submission_rejected" && receipt.tid == tid
				&& receipt.correlation_id == correlation && receipt.kind == "native_undo_refused");
		}
		return;
	}

	assert(td.nativeUndoState == NativeUndoState.idle);
	assert(reloads == 1 && wireCount("task_reload") == 1 && wireCount("undo_result") == 1);
	assert(td.history.generation > generation);
	assert(td.history.watermark.maxBytes == rewound.length);
	assert(promptGenerations == [td.history.generation]);
	app.historyPipeline.ensureHistoryLoaded(tid);
	assert(!fixture.socket.sent.any!(payload => isDiagnostic(payload)));
	assert(!td.history.anyEvent(&isDiagnostic));

}

version (unittest) package(cydo.server) void verifyClaudeRewindCatchUp(bool withPrefix)
{
	import std.array : array, join;
	import cydo.agent.drivers.claude_transcript_fixtures : nativeRewind;
	import cydo.foundation.text.jsonl : jsonlRows;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto rows = nativeRewind.jsonlRows.array;
	enum marker = 27;
	auto cut = parseJSON(rows[marker])["cutUuid"].str;
	enum abandoned = "abandoned-hook";
	enum surviving = "surviving-hook";
	string hook(string uuid, string parent)
	{
		return format(`{"type":"attachment","uuid":"%s","parentUuid":"%s","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`,
			uuid, parent);
	}

	// Keep the captured final leaf. The later hook refers back to an abandoned
	// attachment, so replay binds it to the next prompt instead.
	auto prefix = (rows[0 .. marker] ~ hook(abandoned, cut)).join("\n") ~ "\n";
	auto content = prefix ~ (rows[marker .. marker + 1] ~ hook(surviving, abandoned)
		~ rows[marker + 1 .. $]).join("\n") ~ "\n";
	auto nextPrompt = parseJSON(rows[30])["uuid"].str;
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	write(path, content);
	scope(exit) remove(path);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	auto agent = fixture.app.runtimeState.registeredAgent("claude");
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, historyScratch.path), "attachment-session", path)));
	if (withPrefix)
	{
		write(path, prefix);
		td.history.reset(watermarkFromPath(path));
	}
	write(path, withPrefix ? content : "");
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	if (!withPrefix)
	{
		write(path, content);
		fixture.app.jsonlTracker.finalReconcileJsonlIfPresent(tid);
	}

	publishClaudeFixtureOwners(fixture, rows[marker + 1 .. $]);
	string[] survivingOwners;
	foreach (context; collectClaudeContext(fixture))
	{
		auto event = parseJSON(context);
		if (!withPrefix)
			assert(event["uuid"].str != abandoned, "catch-up published an abandoned attachment");
		if (event["uuid"].str == surviving)
			survivingOwners ~= event["owner"]["id"].str;
	}
	assert(survivingOwners == [nextPrompt], format("catch-up owner with watermark prefix=%s: %s",
		withPrefix, survivingOwners));
}

version (unittest) package(cydo.server) void writePromptParityFixture(string root)
{
	auto defsDir = buildPath(root, "defs");
	mkdirRecurse(buildPath(defsDir, "prompts"));
	mkdirRecurse(buildPath(defsDir, "system_prompts"));

	write(buildPath(defsDir, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(defsDir, "prompts", "create.md"), "Create prompt\n");
	write(buildPath(defsDir, "prompts", "review.md"), "Review prompt\n");
	write(buildPath(defsDir, "prompts", "verify.md"), "Verify prompt\n");
	write(buildPath(defsDir, "system_prompts", "role.md"),
		"ROLE MARKER {{output_file}}");
	write(buildPath(defsDir, "system_prompts", "master.md"),
		"MASTER\n{{role_prompt}}\nGUIDE\n{{generated_guidance}}\n");
	write(buildPath(defsDir, "task-types.yaml"),
		"task_types:\n"
		~ "  parent:\n"
		~ "    model_class: large\n"
		~ "    system_prompt_template: system_prompts/role.md\n"
		~ "    creatable_tasks:\n"
		~ "      execute:\n"
		~ "        task_type: implement\n"
		~ "        prompt_template: prompts/create.md\n"
		~ "    continuations:\n"
		~ "      review:\n"
		~ "        task_type: review\n"
		~ "        keep_context: true\n"
		~ "        prompt_template: prompts/review.md\n"
		~ "      verify:\n"
		~ "        task_type: verify\n"
		~ "        keep_context: false\n"
		~ "        prompt_template: prompts/verify.md\n"
		~ "  implement:\n"
		~ "    model_class: large\n"
		~ "    agent_description: GUIDANCE TASK MARKER\n"
		~ "    tool_guidance: GUIDANCE TASK TOOL MARKER\n"
		~ "  review:\n"
		~ "    model_class: large\n"
		~ "    agent_description: GUIDANCE SWITCH MARKER\n"
		~ "    tool_guidance: GUIDANCE SWITCH TOOL MARKER\n"
		~ "  verify:\n"
		~ "    model_class: large\n"
		~ "    agent_description: GUIDANCE HANDOFF MARKER\n"
		~ "    tool_guidance: GUIDANCE HANDOFF TOOL MARKER\n");
}

version (unittest) package(cydo.server) App setupProjectConfigReloadTest(string configDir, string root, string definitions)
{
	import cydo.runtime.image.converter : UnavailableHeicConverter;

	auto app = new App(configDir);
	app.runtimeState.testConfig = loadRuntimeConfig(configDir);
	app.configWatcher = new ConfigWatcher(configDir, ConfigWatcherHost.init);
	app.configWatcher.start(app.config.ui.custom_css.path);
	app.taskTypeCatalog = new TaskTypeCatalog(configDir, root, definitions,
		name => agentMembers(app.config, name), &app.notices.reportProjectTaskTypeLoad,
		&app.configWatcher.ensureProjectWatch);
	foreach (name; app.config.agents.keys)
		app.runtimeState.testAgentsByName[name] = app.runtimeState.createConfiguredAppAgent(app.runtimeState.testConfig, name);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost.init);
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost(
		snapshotTasks: &app.snapshotDiscoveryTasks,
		snapshotNativeSessionOwners: &app.snapshotNativeSessionOwners,
		broadcastWorkspaces: &app.broadcastDiscoveryWorkspaces,
		broadcastScanStatus: &app.broadcastDiscoveryScanStatus,
		workspacesDiscovered: &app.taskTypeSubscriptions.broadcastAll,
		reportDiscoveryFailures: &app.notices.reportDiscoveryFailures,
		reportImportFailures: &app.notices.reportImportFailures,
	));
	app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");
	return app;
}

version (unittest) package(cydo.server) struct KeepContextConfigReloadFixture
{
	enum matchingPools = q"YAML
workspaces: {}
default_agent: p
agents:
  p: {pool: {members: [b, c], strategy: least_recently_used}}
  a: {pool: {members: [b, c], strategy: least_recently_used}}
  b: {driver: claude}
  c: {driver: claude}
YAML";
	enum cluster = q"YAML
task_types:
  worker:
    agent: p
    continuations:
      continue: {task_type: successor, keep_context: true, prompt_template: prompts/blank.md}
  successor:
    agent: a
YAML";

	App app;
	string configFile, project, overridePath;

	this(string root, string config, string projectTypes)
	{
		import cydo.runtime.config : configPath;

		auto configDir = buildPath(root, "config");
		mkdirRecurse(configDir);
		configFile = configPath(configDir);
		write(configFile, config);

		mkdirRecurse(buildPath(root, "prompts"));
		write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
		auto definitions = buildPath(root, "task-types.yaml");
		write(definitions, "task_types: {worker: {}}\n");
		project = buildPath(root, "project");
		mkdirRecurse(buildPath(project, ".cydo"));
		project = canonicalProjectPath(project);
		overridePath = buildPath(project, ".cydo", "task-types.yaml");
		write(overridePath, projectTypes);

		app = setupProjectConfigReloadTest(configDir, root, definitions);
	}

	void reload(string config)
	{
		write(configFile, config);
		app.onConfigChanged();
		drainNextTicks();
	}
}

version (unittest) package(cydo.server) struct TaskTypeLoadNoticeFixture
{
	enum invalidYaml = "task_types: [\n";

	App app;
	string root, project, overridePath, projectNoticeId;
	void delegate() onNoticeCleared;

	void setup(string fixtureRoot)
	{
		import std.algorithm : map;
		import std.array : join;

		root = fixtureRoot;
		project = buildPath(root, "project");
		auto projectConfig = buildPath(project, ".cydo");
		mkdirRecurse(projectConfig);
		project = canonicalProjectPath(project);
		overridePath = buildPath(project, ".cydo", "task-types.yaml");
		projectNoticeId = "task-types:" ~ (cast(const(ubyte)[]) project).map!(b => format!"%02x"(b)).join;
		auto configDir = buildPath(root, "config");
		mkdirRecurse(configDir);

		auto defs = buildPath(root, "defs");
		mkdirRecurse(buildPath(defs, "prompts"));
		write(buildPath(defs, "prompts", "blank.md"), "Blank prompt\n");
		auto definitions = buildPath(defs, "task-types.yaml");
		write(definitions, "task_types:\n  worker: {}\n"
			~ "user_entry_points:\n  start:\n    task_type: worker\n    description: Start work\n"
			~ "    prompt_template: prompts/blank.md\n");
		app = new App(configDir);
		app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost.init);
		app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: root)];
		app.runtimeState.testConfig.default_agent = "claude";
		AgentConfig claudeConfig;
		claudeConfig.driver = typeof(claudeConfig.driver)(AgentDriver.claude, true);
		app.runtimeState.testConfig.agents["claude"] = claudeConfig;
		auto fixture = &this;
		app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost(
			onProjectConfigChanged: (string path) {
				fixture.app.onProjectConfigChanged(path);
				if (fixture.onNoticeCleared && fixture.projectNoticeId !in fixture.app.notices)
					fixture.onNoticeCleared();
			},
		));
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string name) => (name == "claude") ? [name] : null,
			&app.notices.reportProjectTaskTypeLoad, &app.configWatcher.ensureProjectWatch);
		app.taskTypeCatalog.reloadGlobal();
		app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int tid) => tid in app.tasks,
			taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog,
		));
	}

	void repairThroughWatcher()
	{
		import cydo.foundation.testing : HangGuard;

		auto watcher = app.configWatcher;
		auto kernel = __traits(getMember, watcher, "kernel_");
		auto connection = __traits(getMember, kernel, "conn");
		auto guard = HangGuard("project reload and task-type notice clearance", {
			auto flush = __traits(getMember, watcher, "flush_");
			if (flush !is null && flush.isWaiting)
				flush.cancel();
			kernel.close();
		});
		scope (exit) {
			onNoticeCleared = null;
			guard.cancel();
		}
		onNoticeCleared = {
			watcher.stop();
			auto flush = __traits(getMember, watcher, "flush_");
			if (connection.state == ConnectionState.disconnected && (flush is null || !flush.isWaiting))
				guard.cancel();
		};
		write(overridePath, "task_types: {}\n");
		socketManager.loop();
		guard.assertNotFired();
		assert(projectNoticeId !in app.notices, "Repair should clear the notice via the watcher");
	}


	void assertLoadNotice(string id, string description, string impact, string path)
	{
		auto notice = id in app.notices;
		assert(notice !is null, "Expected load failure notice " ~ id);
		assert(notice.level == NoticeLevel.alert);
		assert(notice.description == description);
		assert(notice.impact == impact);
		assert(notice.action.canFind(path) && notice.action.canFind("syntax error"), notice.action);
	}

	void assertSubmissionRefused(TestWebSocket socket, string correlationId, int tid)
	{
		import std.algorithm : startsWith;

		assert(submissionRejectionCount(socket.sent) == 1, "Expected one submission rejection");
		auto rejection = parseJSON(socket.sent[$ - 1]);
		assert(rejection["correlation_id"].str == correlationId);
		assert(tid == -1 ? "tid" !in rejection.object : rejection["tid"].integer == tid);
		assert(rejection["kind"].str == "validation");
		auto reason = rejection["reason"].str;
		assert(reason.startsWith("Task types for this project failed to load: ")
			&& reason.canFind(overridePath) && reason.canFind("syntax error"), reason);
	}
}

version (unittest) package(cydo.server) final class FailingLaunchAgent : CodexAgent
{
	enum failure = "Injected session creation failure";

	override string executableName(string[string] env)
	{
		return "/bin/sh";
	}

	override AgentSession createSession(int tid, string resumeSessionId,
		ProcessLaunch launch, SessionConfig config = SessionConfig.init)
	{
		assert(config.includeTools.canFind("UnsandboxedCommand"));
		throw new Exception(failure);
	}
}

version (unittest) package(cydo.server) void writeToolDescriptionLimitFixture(string root,
	string yaml)
{
	auto defsDir = buildPath(root, "defs");
	mkdirRecurse(buildPath(defsDir, "prompts"));
	mkdirRecurse(buildPath(defsDir, "system_prompts"));
	write(buildPath(defsDir, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(defsDir, "system_prompts", "role.md"), "Role prompt\n");
	write(buildPath(defsDir, "system_prompts", "master.md"),
		"{{role_prompt}}\n\n{{generated_guidance}}\n");
	write(buildPath(defsDir, "task-types.yaml"), yaml);
}

version (unittest) package(cydo.server) final class ArchivePendingExitProbeRunner : TaskSessionRunner
{
	bool pending = true;
	int deliveries;

	this(App app)
	{
		super(withTestAdmissionDefaults(TaskSessionRunnerHost(getTask: (int tid) => tid in app.tasks, taskAgent: &app.taskAgent)));
	}

	override void settlePendingExit(int tid)
	{
		assert(tid == 1);
		if (pending)
		{
			pending = false;
			deliveries++;
		}
	}
}

version (unittest) package(cydo.server) void withLegacyLastActiveTask(
	void delegate(GatedSubmissionFixture, GatedSubmissionRunner, string path) verify)
{
	import ae.sys.database : Database, selectValue;
	import std.file : mkdir, rmdirRecurse;
	import std.uuid : randomUUID;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-legacy-last-active");
	mkdir(root);
	scope (exit) rmdirRecurse(root);
	auto dbPath = buildPath(root, "tasks.sqlite");
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto db = Database(dbPath);
	auto tid = fixture.tid;
	db.stmt!"UPDATE tasks SET last_active = NULL WHERE tid = ?".exec(tid);
	auto row = fixture.app.persistence.loadTasks()[0];
	assert(row.tid == tid && row.lastActive == 0);
	fixture.app.tasks[tid].createdAt = row.createdAt;
	fixture.app.tasks[tid].agentSessionId = "legacy-session";

	verify(fixture, cast(GatedSubmissionRunner) fixture.app.taskSessionRunner,
		buildPath(root, "history.jsonl"));

	auto isNull = db.stmt!"SELECT last_active IS NULL FROM tasks WHERE tid = ?"
		.iterate(tid).selectValue!int;
	assert((isNull != 0) == (fixture.app.persistence.loadTasks()[0].lastActive == 0));
}

version (unittest) package(cydo.server) final class DriverHistoryTurnFixture
{
	GatedSubmissionFixture base;
	Promise!DriverHistory[] reads;
	TaskData* td;

	this(string root)
	{
		import cydo.workflow.history.native_history : DriverHistoryTestAgent;

		base = new GatedSubmissionFixture(":memory:", root);
		scope (failure) base.socket.disconnectIfConnected("fixture setup failed", DisconnectType.requested);
		auto app = base.app;
		app.runtimeState.testConfig.suggestions = false;
		auto agent = new DriverHistoryTestAgent;
		auto access = HistoryAccess.driverServed(agent,
			NativeHistoryProfile(agent.driver, "/unused-profile"), "driver-session");
		app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: (int tid) => tid in app.tasks,
			resolveTaskHistory: (int tid) => TaskHistoryResolution.access(access),
			injectAgentNameIntoSessionInit: (string translated, string agentName) => translated,
			broadcastHistoryOperations: (int tid) {},
			loadDriverHistory: (int tid, HistoryAccess resolved) {
				auto read = new Promise!DriverHistory;
				reads ~= read;
				return read;
			},
		));
		app.taskLifecycle = TaskLifecycle(
			getTask: (int tid) => tid in app.tasks,
			persistStatus: &app.persistence.setLifecycleStatus,
			persistNeedsAttention: (int tid, bool needsAttention) =>
				app.persistence.setNeedsAttention(tid, needsAttention),
			publishSnapshot: (int tid) => app.taskList.broadcastTaskUpdate(tid),
		);
		td = &app.tasks[base.tid];
		td.agentName = "claude";
		td.history.reset(Watermark.driverServed());
	}
}

version (unittest) package(cydo.server) final class CodexOfferFixture
{
	enum sessionId = "01a1feae-9e4c-7d83-a43c-dbd595e0221d";
	enum retainedEvent = `{"type":"item/started","item_id":"retained","item_type":"text","text":"retained turn"}`;
	GatedSubmissionFixture base;
	App app;
	string profileRoot;
	string rolloutPath;
	int tid;
	size_t driverReads;
	Promise!DriverHistory firstRead;
	Promise!DriverHistory blockedRead;

	this(string root, string dbPath = ":memory:", bool restart = false)
	{
		import cydo.agent.contract : DiscoveredSession;

		base = new GatedSubmissionFixture(restart ? ":memory:" : dbPath, root);
		scope (failure) base.socket.disconnectIfConnected("fixture setup failed", DisconnectType.requested);
		app = base.app;
		app.runtimeBase = RuntimeDirBase(root, "cydo");
		profileRoot = buildPath(root, "codex-profile");
		rolloutPath = buildPath(profileRoot, "sessions", "rollout.jsonl");
		mkdirRecurse(buildPath(profileRoot, "sessions"));
		write(rolloutPath, "{}\n");
		auto projectPath = buildPath(root, "project");
		mkdirRecurse(projectPath);

		auto sandbox = SandboxConfig(
			isolate_filesystem: SetInfo!bool(false),
			isolate_processes: SetInfo!bool(false),
			isolate_environment: SetInfo!bool(false),
		);
		app.runtimeState.testConfig.sandbox = sandbox;
		app.runtimeState.testConfig.agents["test"].sandbox = sandbox;
		app.runtimeState.testConfig.agents["test"].sandbox.env["HOME"] = root;
		app.runtimeState.testConfig.agents["test"].sandbox.env["CYDO_CODEX_BIN"] = buildPath(root, "codex");
		app.runtimeState.testConfig.agents["test"].sandbox.env["CODEX_HOME"] = profileRoot;
		app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: root, sandbox: sandbox)];
		app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
		app.discoveryService.workspacesInfo = [
			WorkspaceInfo("local", [ProjectInfo("project", projectPath, false, true)])
		];
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			runtimeBase: app.runtimeBase,
			getTask: (int taskId) => taskId in app.tasks,
			currentConfig: () => &app.runtimeState.testConfig(),
			currentAgentScopeHost: () => Nullable!AgentScopeHost.init,
			taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog,
		));
		app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: (int taskId) => taskId in app.tasks,
			resolveTaskHistory: &app.resolveTaskHistory,
			normalizeKnownSystemMessageMeta: (string event, int taskId) => event,
			historyOperations: (int taskId, Agent agent) => HistoryOperations.init,
			sendToSubscribed: &app.clientHub.sendToSubscribed,
			reportUnavailableHistory: &app.historyLineage.reportUnavailableHistory,
			makeTaskDiagnosticEventJson: &app.makeTaskDiagnosticEventJson,
			sendBrowserSubmissionReceipt: &app.sendBrowserSubmissionReceipt,
			isSubscribed: &app.clientHub.isSubscribed,
			sendBufferedHistory: &app.clientHub.sendToSubscribedExcept,
			taskState: (int tid) => TaskStateMessage(tid: tid),
			subscribe: (WebSocketAdapter ws, int taskId, Nullable!HistoryOperations, ulong generation) {},
			onHistorySubscribed: (int taskId) {},
			injectAgentNameIntoSessionInit: (string event, string agentName) => event,
			broadcastHistoryOperations: (int taskId) {},
			loadDriverHistory: (int taskId, HistoryAccess access) {
				assert(taskId == tid && access.sessionId == sessionId);
				assert(access.profile.root == profileRoot);
				driverReads++;
				if (driverReads == 1 && firstRead !is null)
					return firstRead;
				if (blockedRead !is null)
					return blockedRead;
				return resolve(DriverHistory([TranslatedEvent(retainedEvent, null)], 0));
			},
		));

		if (restart)
		{
			app.tasks.remove(base.tid);
			app.persistence = Persistence(dbPath, Durability.fast);
			app.initializeDraftImageService();
			app.loadPersistedTasks();
			return;
		}

		auto record = ImportableScanRecord(
			NativeSessionKey(AgentDriver.codex, profileRoot, sessionId),
			DiscoveredSession(sessionId, 42, rolloutPath),
			"test", [ConfiguredNativeHistoryContext("test", "local", "", false)], 1);
		reconcile(1, [ImportableTaskSpec(projectPath, "test", "Discovered Codex thread", 42, record)]);
		assert(app.importableScanRecords_.length == 1, "Reconciliation must publish the Codex offer");
		tid = app.importableScanRecords_.keys[0];
		assertTaskFrames([TaskFrame("task_created", tid), TaskFrame("task_updated", tid)]);
		base.socket.sent = null;
	}

	ImportableTaskSpec specFor(ulong generation)
	{
		auto offer = &app.tasks[tid];
		auto record = app.importableScanRecords_[tid];
		record.scanGeneration = generation;
		return ImportableTaskSpec(offer.projectPath, offer.agentName, offer.title,
			offer.lastActive, record);
	}

	void reconcile(ulong generation, ImportableTaskSpec[] specs)
	{
		ImportableReconciliationCommit publish;
		app.withTaskMutationTransaction(() {
			publish = app.reconcileImportableTasks(generation, specs);
		});
		assert(publish !is null);
		publish();
	}

	void requestHistory(string workspace = "local")
	{
		app.handleWsMessage(base.socket,
			toJson(RequestHistory(type: "request_history", tid: tid, workspace: workspace)));
		drainNextTicks();
	}

	struct TaskFrame
	{
		string type;
		int tid;
	}

	void assertTaskFrames(TaskFrame[] expected)
	{
		import std.json : parseJSON;

		TaskFrame[] actual;
		foreach (payload; base.socket.sent)
		{
			auto frame = parseJSON(payload);
			auto type = frame["type"].str;
			switch (type)
			{
			case "task_updated":
				actual ~= TaskFrame(type, cast(int) frame["task"]["tid"].integer);
				break;
			case "task_created":
			case "task_deleted":
			case "task_reload":
				actual ~= TaskFrame(type, cast(int) frame["tid"].integer);
				break;
			default:
				break;
			}
		}
		assert(actual == expected, format!"Expected task frames %s, got %s"(expected, actual));
	}
}

version (unittest) package(cydo.server) enum RejectedYieldRetry { missingTemplate, stopped, blankRejection, launchFailure, blankLaunchFailure, endDuringLaunch, holdDuringLaunch, lateSuccess, lateError, resultBeforeRefusal, heldReceiptAccepted, heldReceiptRejected }

version (unittest) package(cydo.server) void assertRejectedYieldGateReminder(RejectedYieldRetry retry)
{
	import std.algorithm : find;
	import std.exception : collectException;
	import std.range : empty, front;
	import cydo.workflow.sessions.task_runner : FollowUpExitRunner, YieldGateTestAgent,
		configureControllableSessionHost;
	import cydo.workflow.tasks.subtask_delivery : parseRecoveredBatchResults;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	mkdirRecurse(buildPath(root, "prompts"));
	write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
	mkdirRecurse(buildPath(root, "system_prompts"));
	write(buildPath(root, "system_prompts", "master.md"), "{{ role_prompt }}");
	bool holdDuringLaunch = retry == RejectedYieldRetry.holdDuringLaunch;
	bool heldReceipt = retry == RejectedYieldRetry.heldReceiptAccepted || retry == RejectedYieldRetry.heldReceiptRejected;
	if (holdDuringLaunch || heldReceipt)
	{
		mkdirRecurse(buildPath(root, "gates"));
		write(buildPath(root, "gates", "missing_outputs.md"), "{{missing_outputs}}");
		if (heldReceipt)
			write(buildPath(root, "gates", "disk_cleanup.md"), "Clear the task scratch directory.");
	}
	auto configPath = buildPath(root, "task-types.yaml");
	write(configPath, "task_types:\n  test:\n    model_class: large\n");
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, configPath, (string name) => [name]);
	auto child = fixture.tid;
	auto parent = app.persistence.createTask();
	app.tasks[parent] = TaskData(parent, "local", root);
	app.tasks[parent].status = TaskStatus.active;
	app.tasks[parent].firstSubmissionAccepted = true;
	app.tasks[child].status = TaskStatus.active;
	app.tasks[child].projectPath = root;
	app.tasks[child].parentTid = parent;
	app.tasks[child].firstSubmissionAccepted = true;
	app.persistence.addTaskDep(parent, child, cast(ulong) child, 0);
	string[] results;
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		taskSessionRunner: () => app.taskSessionRunner,
		derivedTextJobs: () => app.derivedTextJobs,
		isSingletonTask: &app.taskCreation.isSingletonTask,
		persistYieldGatesNagged: &app.persistence.setYieldGatesNagged,
		readPromptFile: &app.taskPrompts.readPromptFile,
		systemKeyword: () => app.config.system_keyword,
		buildKnownSystemMessageMeta: (kind, subject, vars, bodyVar) =>
			app.systemMessageNormalizer.buildKnownSystemMessageMeta(kind, subject, vars, bodyVar),
		sendTaskMessage: (tid, target, claim, blocks, broadcast, meta, nonce, commit) =>
			app.sendTaskMessage(tid, target, claim, blocks, broadcast, meta, nonce, acceptedSubmissionMutation: commit),
		appendTaskDiagnostic: (tid, subject, body) =>
			app.historyPipeline.appendTaskDiagnostic(tid, subject, body),
		sendKnownSystemMessage: (tid, target, claim, kind, body) =>
			app.sendKnownSystemMessage(tid, target, claim, kind, body),
		canReceiveAsk: (int tid) => true,
		getTask: (int tid) => withTestProcessQueue(tid in app.tasks),
		sessionForTask: &app.sessionForTask,
		persistTaskDepResult: &app.persistence.setTaskDepResult,
		persistResultText: &app.persistence.setResultText,
		outputPath: (const TaskData* task) => "",
		taskProducesCommitOutput: (string path, string type) => false,
		transitionTaskFrom: &app.transitionTask,
		loadTaskDeps: &app.persistence.loadTaskDeps,
		loadQuestions: &app.persistence.loadQuestions,
		persistRemoveTaskBatch: &app.persistence.removeTaskBatch,
		broadcastFocusHint: (int fromTid, int toTid) {},
		broadcastTaskUpdate: &app.taskList.broadcastTaskUpdate,
		onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
		shuttingDown: () => false,
		wakeSession: (int tid, TaskWakeWrite write) => resolve().then(() => write(app.sessionForTask(tid))),
		sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
			string meta, string nonce, void delegate(TaskData*) commit) {
			assert(tid == parent && blocks.length == 1);
			results ~= blocks[0].text;
			if (commit !is null) commit(&app.tasks[tid]);
			app.tasks[tid].turns.accept(claim);
			return resolve(SubmissionOutcome());
		},
	));
	app.taskLifecycle.onTaskTerminal = (int tid) => app.workflowTools.onTaskTerminal(tid);
	app.workflowTools.rebuildWaits();
	auto task = child in app.tasks;
	task.resultText = "main report";
	task.turns.yield();
	app.persistence.setYieldedOutcome(child, task.resultText);
	app.workflowTools.markYieldGateNagged(child, YieldGate.outputs);

	bool launchFails = retry == RejectedYieldRetry.launchFailure || retry == RejectedYieldRetry.blankLaunchFailure;
	bool endDuringLaunch = retry == RejectedYieldRetry.endDuringLaunch || holdDuringLaunch;
	bool resultBeforeRefusal = retry == RejectedYieldRetry.resultBeforeRefusal;
	bool lateResult = retry == RejectedYieldRetry.lateSuccess || retry == RejectedYieldRetry.lateError;
	bool overlappingTurn = resultBeforeRefusal || lateResult;
	bool liveSession = retry == RejectedYieldRetry.missingTemplate || retry == RejectedYieldRetry.stopped || overlappingTurn;
	enum launchError = "simulated gate reminder launch failure";
	auto launchReason = retry == RejectedYieldRetry.blankLaunchFailure ? "" : launchError;
	auto host = TaskSessionRunnerHost(
		taskAgent: &fixture.app.taskAgent,
		getTask: (int tid) => tid in app.tasks,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		shuttingDown: () => false,
		pump: &app.workflowTools.pump,
		publishTaskSnapshot: (int tid) {},
		hasLiveBatchOwner: &app.workflowTools.hasLiveBatchOwner,
		hasPendingChildQuestion: &app.workflowTools.hasPendingChildQuestion,
		sendPendingChildAnswerReminder: &app.workflowTools.sendPendingChildAnswerReminder,
		persistResultText: &app.persistence.setResultText,
		persistYieldedOutcome: &app.persistence.setYieldedOutcome,
		resetHistoryWatermarkOnly: &app.historyLineage.resetHistoryWatermarkOnly,

		transitionTaskFrom: &app.transitionTask,
		appendTaskDiagnostic: &app.historyPipeline.appendTaskDiagnostic,

		recordChildTerminal: &app.workflowTools.recordChildTerminal,
		finalizeCompletedSubTask: &app.workflowTools.finalizeCompletedSubTask,
	);
	auto agent = new YieldGateTestAgent;
	if (holdDuringLaunch)
	{
		app.runtimeState.testAgentsByName["claude"] = agent;
		task.agentName = "claude";
	}
	if (heldReceipt)
	{
		class FreezerReceiptSession : GatedSubmissionSession
		{
			private bool frozen_;
			override @property bool frozen() const { return frozen_; }
			override @property string pauseUnavailable() const { return null; }
			override void setFrozen(bool value) { frozen_ = value; }
		}

		auto session = new FreezerReceiptSession;
		host.pauseUnavailableReason = () => cast(string) null;
		host.persistTaskPaused = &app.persistence.setTaskPaused;
		string[] publishedReasons;
		host.pauseAvailabilityChanged = (int tid) {
			if (tid == child)
				publishedReasons ~= app.taskSessionRunner.pauseUnavailable(task, null);
		};
		app.taskSessionRunner = new GatedSubmissionRunner(app, session, false, host);
		task.processQueue = new TaskProcessQueue(
			app.taskSessionRunner.makeProcessQueueSF(child), ProcessState.Alive);

		assert(app.workflowTools.hasLiveBatchOwner(child));
		assert(app.taskSessionRunner.pauseUnavailable(task, null) is null);
		app.workflowTools.requestYieldGateRetry(child, YieldGateFinding(YieldGate.diskCleanup, "excess scratch usage"));
		drainNextTicks();
		assert(session.sendCalls == 1 && task.turns.busy && !task.turns.turnOpen);
		assert(app.taskSessionRunner.pauseTask(child) == "Task is starting");
		assert(!task.paused && !session.frozen);
		assert(publishedReasons[$ - 1] == "Task is starting");

		if (retry == RejectedYieldRetry.heldReceiptRejected)
		{
			session.reject(0, "native gate submission rejected");
			drainNextTicks();
			assert(!task.paused && task.status == TaskStatus.failed && results.length == 1);
		}
		else
		{
			session.accept(0, AgentSubmissionReceipt.localEnqueued);
			drainNextTicks();
			assert(publishedReasons[$ - 1] is null);
			assert(app.taskSessionRunner.pauseTask(child) is null && task.paused && session.frozen);
			assert(app.taskSessionRunner.unpauseTask(child) is null && !task.paused && !session.frozen);
			assert(task.status == TaskStatus.active && results.length == 0);
		}
		return;
	}

	if (liveSession)
	{
		task.agentSessionId = "yielded-session";
		configureControllableSessionHost(host, agent);
		app.taskSessionRunner = new FollowUpExitRunner(root, host);
		app.taskSessionRunner.spawnTaskSession(child);
		task.processQueue = new TaskProcessQueue(
			app.taskSessionRunner.makeProcessQueueSF(child), ProcessState.Alive);
	}
	else if (endDuringLaunch)
	{
		app.workflowTools.markYieldGateNagged(child, YieldGate.worktreeBranch);
		app.workflowTools.markYieldGateNagged(child, YieldGate.diskCleanup);
		configureControllableSessionHost(host, agent);
		app.taskSessionRunner = new FollowUpExitRunner(root, host);
		auto transition = app.taskSessionRunner.makeProcessQueueSF(child);
		task.processQueue = new TaskProcessQueue((ProcessState state) {
			auto result = transition(state);
			if (state == ProcessState.Alive)
				onNextTick(socketManager, () {
					app.sessionSteering.closeStdin(WsMessage(tid: child));
					if (holdDuringLaunch)
					{
						assert(task.turns.endRequested && task.turns.busy);
						assert(!task.processQueue.deadPending && !agent.session.inputClosed);
					}
					else
					{
						app.sessionSteering.closeStdin(WsMessage(tid: child));
						agent.session.exit(0);
					}
				});
			return result;
		}, ProcessState.Dead);
	}
	else if (launchFails)
	{
		static final class RejectedLaunchRunner : TaskSessionRunner
		{
			string reason;

			this(TaskSessionRunnerHost host, string reason)
			{
				super(withTestAdmissionDefaults(host));
				this.reason = reason;
			}

			override TaskSessionLaunch prepareTaskSessionLaunch(int tid, TaskAgent agent, TaskTypeDef* typeDef, GitMetadataSource gitMetadata)
			{
				throw new Exception(reason);
			}
		}
		app.taskSessionRunner = new RejectedLaunchRunner(host, launchReason);
		task.processQueue = new TaskProcessQueue(
			app.taskSessionRunner.makeProcessQueueSF(child), ProcessState.Dead);
	}
	else
	{
		app.taskSessionRunner = makeTestTaskSessionRunner(host);
		task.processQueue = new TaskProcessQueue(
			(ProcessState state) => reject!(ProcessState, Exception)(new TaskWakeFailed(new Exception(""))), ProcessState.Dead);
	}
	if (overlappingTurn)
	{
		task.relationType = "subtask";
		auto claim = app.taskSessionRunner.claimTurn(child, TurnPurpose.mainWork);
		app.sendPreparedTaskMessage(child, agent.session, claim, [ContentBlock("text", "parallel turn")])
			.ignoreResult();
		drainNextTicks();
		assert(claim.accepted && task.turns.turnOpen);
	}
	app.workflowTools.requestYieldGateRetry(child, YieldGateFinding(YieldGate.outputs, "missing report"));
	if (resultBeforeRefusal)
	{
		agent.session.result(false, "parallel result");
		assert(!task.turns.turnOpen && task.turns.busy);
		assert(task.status == TaskStatus.active && app.workflowTools.hasLiveBatchOwner(child));
		assert(results.length == 0 && !task.processQueue.deadPending && !agent.session.inputClosed);
	}
	auto escaped = collectException(drainNextTicks());
	assert(escaped is null, escaped.toString());

	if (endDuringLaunch)
	{
		string report = "main report";
		if (holdDuringLaunch)
		{
			assert(agent.session.submissions == 1 && task.turns.turnOpen);
			assert(task.turns.endRequested && !task.processQueue.deadPending && !agent.session.inputClosed);
			agent.session.result(false, "gate note");
			assert(task.processQueue.deadPending);
			assert(task.processQueue.deadIntentFor(task.sessionIncarnation).userEnd);
			drainNextTicks();
			assert(agent.session.endModes == [EndMode.finishTurn]);
			agent.session.exit(0);
			drainNextTicks();
			report ~= "\n\nNote added after a pre-yield check: gate note";
		}
		assert(task.status == TaskStatus.completed && task.resultText == report);
		assert(results.length == 1 && app.persistence.loadTaskDeps().length == 0);
		auto outcomes = parseRecoveredBatchResults(results[0]);
		assert(outcomes.length == 1 && outcomes[0].tid == child
			&& outcomes[0].status == "success" && outcomes[0].summary == report);
		assert(!task.history.lastEventContents().canFind("Failed to request missing outputs"));
		assert(agent.session.submissions == (holdDuringLaunch ? 1 : 0) && fixture.session.sendCalls == 0);
		assert(!task.turns.busy);
		return;
	}

	auto subject = launchFails ? "Failed to resume session" : "Failed to request missing outputs";
	string reason;
	final switch (retry)
	{
		case RejectedYieldRetry.endDuringLaunch, RejectedYieldRetry.holdDuringLaunch,
			RejectedYieldRetry.heldReceiptAccepted, RejectedYieldRetry.heldReceiptRejected: assert(0);
		case RejectedYieldRetry.missingTemplate, RejectedYieldRetry.stopped,
			RejectedYieldRetry.lateSuccess, RejectedYieldRetry.lateError, RejectedYieldRetry.resultBeforeRefusal:
			reason = "Prompt file not found: gates/missing_outputs.md";
			break;
		case RejectedYieldRetry.launchFailure:
			reason = launchError;
			break;
		case RejectedYieldRetry.blankRejection, RejectedYieldRetry.blankLaunchFailure:
			reason = subject;
			break;
	}
	auto report = resultBeforeRefusal ? "parallel result" : "main report";
	auto expected = report ~ "\n\nNote added after a pre-yield check: " ~ reason;
	void assertFailedOutcome()
	{
		assert(task.status == TaskStatus.failed && task.resultText == expected);
		auto rows = app.persistence.loadTasks().find!(row => row.tid == child);
		assert(!rows.empty && rows.front.status == "failed" && rows.front.resultText == expected);
		size_t diagnostics;
		foreach (ref const(Data) entry; task.history)
		{
			auto event = parseRawTaskEnvelope(cast(string) entry.toGC());
			if (event.isUnconfirmed
				|| event.event.jsonParse!TestPublicationProbe.type != "cydo/task_diagnostic")
				continue;
			assert(event.event.jsonParse!TestDiagnosticProbe.subject == subject);
			++diagnostics;
		}
		assert(diagnostics == 1);
		assert(results.length == 1 && app.persistence.loadTaskDeps().length == 0);
		auto outcomes = parseRecoveredBatchResults(results[0]);
		assert(outcomes.length == 1 && outcomes[0].tid == child && outcomes[0].status == "error"
			&& outcomes[0].summary == expected);
	}
	assert(fixture.session.sendCalls == 0);
	assertFailedOutcome();
	if (lateResult)
	{
		assert(task.turns.turnOpen && !task.processQueue.deadPending && !agent.session.inputClosed);
		agent.session.result(retry == RejectedYieldRetry.lateError, "parallel result");
		drainNextTicks();
		assertFailedOutcome();
	}
	if (liveSession)
	{
		assert(app.taskSessionRunner.sessionForTask(child) is agent.session);
		if (retry == RejectedYieldRetry.stopped)
		{
			WsMessage stop;
			stop.tid = child;
			stop.scope_ = Nullable!KillScope(KillScope.task);
			app.sessionSteering.killTask(fixture.socket, stop);
			assert(task.wasKilledByUser);
		}
		else
		{
			assert(task.turns.quiescent && task.processQueue.deadPending);
			assert(agent.session.endModes == [EndMode.finishTurn]);
		}
		agent.session.exit(0);
		drainNextTicks();
		assert(app.taskSessionRunner.sessionForTask(child) is null && task.turns.quiescent);
		assertFailedOutcome();
		if (retry != RejectedYieldRetry.stopped)
			assert(agent.session.endModes == [EndMode.finishTurn]);
	}
}

version (unittest) package(cydo.server) void assertLateBrowserReceipt(bool exits, AgentSubmissionReceipt receipt)
{
	import std.algorithm : find;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "claude";
	(cast(GatedSubmissionRunner) app.taskSessionRunner).binding.agent = app.runtimeState.registeredAgent("claude");
	auto lastActive = task.lastActive;
	enum nonce = "00000000-0000-4000-8000-000000000057";
	if (exits)
		fixture.session.onExit = (int status) {
			app.taskSessionRunner = new GatedSubmissionRunner(app, null);
		};
	enum prompt = "late receipt";
	app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, prompt, nonce));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && task.nativeSubmissionCount == 1);

	if (!exits)
	{
		// In production, End records Dead before the driver closes input.
		app.taskSessionRunner.endTask(tid);
		assert(task.processQueue.deadPending);
		fixture.session.end(EndMode.finishTurn);
	}
	fixture.session.accept(0, receipt);
	if (exits)
		fixture.session.deliverServerExit(0);
	drainNextTicks();

	if (!exits)
	{
		auto published = fixture.submissionMessages;
		if (receipt == AgentSubmissionReceipt.appServerAccepted)
		{
			const reserved = task.hasAppServerAcceptedCorrelationForTest(nonce);
			// Release the native echo after the receipt continuation, as the driver does.
			app.historyPipeline.broadcastTask(tid, fixture.session.nativeUserEcho(prompt, nonce));
			assert(reserved && !task.hasAppServerAcceptedCorrelationForTest(nonce));
			assert(task.history.length == 2);
			auto event = parseRawTaskEnvelope(cast(string) task.history[1].toGC());
			assert(!event.isUnconfirmed);
			auto echo = event.event.jsonParse!ItemStartedEvent;
			assert(echo.item_type == "user_message" && echo.browser_nonce == nonce);
			assert(extractContentText(echo.content) == prompt);
		}
		assert(published.length == 1);
		auto envelope = jsonParse!UnconfirmedUserEventEnvelope(published[0]);
		assert(envelope.tid == tid && envelope.browser_nonce == nonce);
		assert(submissionRejectionCount(fixture.socket.sent) == 0);
		assert(nonce in task.recentNonces);
		assert(task.turns.busy);
		return;
	}

	assert(fixture.submissionMessages.length == 0, "Detached receipt published an unconfirmed user event");
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	auto rejection = fixture.socket.sent.find!(frame =>
		jsonParse!SubmissionRejectionProbe(frame).type == "cydo/submission_rejected")[0];
	assert(jsonParse!SubmissionRejectionProbe(rejection).kind == "session_ended");
	assert(nonce !in task.recentNonces && !task.hasAppServerAcceptedCorrelationForTest(nonce));
	assert(task.history.length == 0 && task.nativeSubmissionCount == 0);
	assert(!task.turns.busy && task.lastActive == lastActive);
}

version (unittest) package(cydo.server) void testUnexpectedFirstPromptFailure(bool savedDraft)
{
	import std.algorithm : filter, find;

	enum nonce = "00000000-0000-4000-8000-0000000000f4";
	enum reason = "Unexpected task directory failure during prompt preparation";
	enum prompt = "first message";

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);
	auto app = fixture.app;
	auto definitions = buildPath(scratch.path, "task-types.yaml");
	write(definitions,
		"user_entry_points:\n"
		~ "  direct:\n"
		~ "    task_type: test\n"
		~ "    description: Direct\n"
		~ "    prompt_template: prompts/start.md\n"
		~ "task_types:\n"
		~ "  test:\n"
		~ "    model_class: large\n");
	mkdirRecurse(buildPath(scratch.path, "prompts"));
	write(buildPath(scratch.path, "prompts", "start.md"), "{{ task_description }}");
	write(buildPath(scratch.path, "prompts", "blank.md"), "Blank prompt\n");
	mkdirRecurse(buildPath(scratch.path, "system_prompts"));
	write(buildPath(scratch.path, "system_prompts", "master.md"), "{{ role_prompt }}");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, scratch.path, definitions, (string name) => [name]);
	bool failPreparation = true;
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		getTask: (int tid) => tid in app.tasks,
		workspaces: () => app.config.workspaces,
		taskDirTemplate: () {
			if (failPreparation)
				throw new Exception(reason);
			return app.taskDirTemplate;
		},
	));

	auto create = testBrowserSubmission(0, prompt, nonce);
	create.type = "create_task";
	create.agent_name = "test";
	create.workspace = "local";
	create.project_path = scratch.path;
	create.entry_point = "direct";
	if (savedDraft)
		create.content = JSONFragment.init;
	app.handleWsMessage(fixture.socket, toJson(create));
	drainNextTicks();

	auto created = fixture.socket.sent.find!(frame => frame.canFind(`"type":"task_created"`));
	assert(created.length > 0, "Expected the browser to receive a task ID");
	auto tid = jsonParse!TaskCreatedMessage(created[0]).tid;
	auto task = &app.tasks[tid];
	auto send = testBrowserSubmission(tid, prompt, nonce);
	if (savedDraft)
	{
		app.clientHub.subscribe(fixture.socket, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);
		assert(task.status == TaskStatus.pending);
		app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "set_draft",
			tid: tid, base_rev: Nullable!long(task.draftRev), content: JSONFragment(toJson(prompt)))));
		app.handleWsMessage(fixture.socket, toJson(send));
		drainNextTicks();
	}

	auto rejected = fixture.socket.sent.filter!(frame => frame.canFind(`"type":"cydo/submission_rejected"`));
	assert(!rejected.empty, "Expected a correlated submission rejection");
	auto rejection = jsonParse!BrowserSubmissionRejectedEvent(rejected.front);
	assert(rejection.tid == tid && rejection.correlation_id == nonce && rejection.reason == reason);
	assert(rejection.kind == BrowserSubmissionRejectionKind.delivery_failed);
	rejected.popFront();
	assert(rejected.empty);
	auto diagnostic = task.history.lastEventContents();
	auto subject = savedDraft ? "Failed to submit message" : "Failed to submit initial message";
	assert(diagnostic.canFind(subject) && diagnostic.canFind(reason), diagnostic);
	assert(fixture.session.sendCalls == 0 && !task.firstSubmissionAccepted);
	auto row = app.persistence.loadTasks().find!(row => row.tid == tid)[0];
	if (savedDraft)
	{
		assert(task.status == TaskStatus.pending && row.status == "pending");
		assert(task.draft == prompt && row.draft == prompt);
		assert(nonce !in task.inFlightUiNonceLineage);

		failPreparation = false;
		app.handleWsMessage(fixture.socket, toJson(send));
		drainNextTicks();
		assert(fixture.session.sendCalls == 1, "The same submission should dispatch after preparation recovers");
		fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(task.firstSubmissionAccepted);
	}
	else
	{
		assert(task.status == TaskStatus.failed && row.status == "failed");
		assert(task.resultText == reason);
	}
}

version (unittest) package(cydo.server) ResourceDiscovery claudeResourceDiscovery(string id,
	string parent = null, string title = null, ResourceRunState runState = ResourceRunState.unknown)
{
	return ResourceDiscovery(TaskResource(TaskResourceKind.claude_subagent, id),
		parent, title, runState, toolUseId: "tool-" ~ id);
}

version (unittest) package(cydo.server) App makeResourceTestApp(string configDir)
{
	auto app = new App(configDir);
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig("local", "/repo")];
	auto definitions = repositoryTestPath("defs");
	app.taskTypeCatalog = new TaskTypeCatalog(configDir, definitions,
		buildPath(definitions, "task-types.yaml"), (string name) => [name]);
	app.persistence = Persistence(":memory:", Durability.fast);
	app.taskDirTemplate = parsePromptTemplateText("{{ workspace_root }}/tasks/{{ tid }}");
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		getTask: &app.lookupTask,
		workspaces: () => app.config.workspaces,
		taskDirTemplate: () => app.taskDirTemplate,
	));
	app.initializeDraftImageService();
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		subscribers: (int) => cast(WebSocketAdapter[]) null,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		publishTaskSnapshot: &app.taskList.broadcastTaskUpdate,
	));
	app.archiveManager = new ArchiveManager(ArchiveManagerHost.init, new TreeTurns);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		currentConfig: () => &app.runtimeState.testConfig(),
		taskTypeCatalog: app.taskTypeCatalog,
		resourceTids: &app.taskResources.tids,
		applyNativeRun: &app.taskResources.applyNativeRun,
		resourceHistoryStale: &app.historyPipeline.resourceHistoryStale,
		appendResourceEvent: &app.historyPipeline.appendLive,
		shuttingDown: () => false,
		closeToolCalls: (int) {},
		broadcastHistoryOperations: (int) {},
		publishTaskSnapshot: &app.taskList.broadcastTaskUpdate,
		snapshotTaskIds: () => app.tasks.keys,
		taskAgent: &app.taskAgent,
	));
	return app;
}

version (unittest) package(cydo.server) int createResourceTestOwner(App app, string workspace = "local", string project = "")
{
	auto tid = app.createTask(workspace, project, "claude");
	enum sessionId = "test-owner-session";
	app.persistence.setAgentSessionId(tid, sessionId);
	app.tasks[tid].agentSessionId = sessionId;
	return tid;
}

version (unittest) package(cydo.server) TaskData loadedResource(int tid, int parent, string id)
{
	auto task = TaskData(tid, "local", "/repo");
	task.parentTid = parent;
	task.resource = TaskResource(TaskResourceKind.claude_subagent, id);
	task.resourceToolUseId = "tool-" ~ id;
	task.status = TaskStatus.completed;
	return task;
}

// Phase 2.3: missing resource resolution is published in task snapshots.
version (unittest) package(cydo.server) class ResourceSnapshotPathTestAgent : ClaudeCodeAgent
{
	bool omitResourceHistory;

	override string historyPath(string sessionId, const ref NativeHistoryProfile profile,
		HistoryTarget target = HistoryTarget.init)
	{
		if (omitResourceHistory && !target.isSession)
			return null;
		return buildPath(profile.root, sessionId ~ "-" ~ target.id ~ ".jsonl");
	}
}

version (unittest) package(cydo.server) class ResourceSnapshotAgentChangeTestAgent : ResourceSnapshotPathTestAgent
{
	override string historyPath(string sessionId, const ref NativeHistoryProfile profile,
		HistoryTarget target = HistoryTarget.init)
	{
		if (target.isSession)
			return buildPath(profile.root, "projects", sessionId ~ ".jsonl");
		return super.historyPath(sessionId, profile, target);
	}
}

version (unittest) package(cydo.server) GatedSubmissionFixture rewindCaptureFixture(string root)
{
	import std.path : dirName;

	enum sessionId = "c52ee7be-ca44-4591-927e-25814c861168";
	auto fixture = new GatedSubmissionFixture(":memory:", root);
	scope (failure) fixture.socket.disconnectIfConnected("fixture setup failed", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(AgentDriver.claude, root);
	auto path = buildPath(root, "projects", sessionId ~ ".jsonl");
	mkdirRecurse(dirName(path));
	write(path, import("claude-virtual/rewind-repeat.jsonl"));
	agent.registerHistoryPath(sessionId, path, profile);
	app.tasks[owner].projectPath = root;
	app.runtimeState.testAgentsByName["claude"] = agent;
	app.tasks[owner].agentName = "claude";
	app.tasks[owner].agentSessionId = sessionId;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &app.lookupTask,
		taskAgent: &app.taskAgent,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentAgentScopeHost: () => app.runtimeState.agentScopeHost,
		taskTypeCatalog: app.taskTypeCatalog,
	));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		subscribers: &app.clientHub.subscribers,
		recordHistoryRequest: &app.clientHub.recordHistoryRequest,
		recordHistoryDelivery: &app.clientHub.recordHistoryDelivery,
		getTask: &app.lookupTask,
		resolveTaskHistory: &app.resolveTaskHistory,
		discoverResources: &app.taskResources.discoverFromHistory,
		resourceHistoryInvalidated: &app.publishResourceHistoryReset,
		injectAgentNameIntoSessionInit: &app.injectAgentNameIntoSessionInit,
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		historyOperations: (int, Agent) => HistoryOperations.init,
		taskState: (int tid) => TaskStateMessage(tid: tid),
		subscribe: &app.clientHub.subscribe,
		onHistorySubscribed: (int) {},
		broadcastHistoryOperations: (int) {},
		publishTaskSnapshot: &app.taskList.broadcastTaskUpdate,
	));
	app.taskSessionRunner.bindResourceTestOwner(owner, fixture.session, agent, profile);

	return fixture;
}

version (unittest) package(cydo.server) size_t rewindSourceHost(const ref HistoryStore history, string marker)
{
	import std.algorithm : canFind;

	foreach (i; 0 .. history.length)
	{
		auto raw = history.rawAt(i);
		if (raw.length && jsonParse!RawHistorySource(raw).cydo_attached.canFind!(row => row.json == marker))
			return i;
	}
	return size_t.max;
}

version (unittest) package(cydo.server) final class ColdCodexDiscoveryTestAgent : CodexAgent
{
	int scans;

	override ResourceDiscovery[] discoverResources(const ref HistoryAccess owner, string content)
	{
		scans++;
		return null;
	}
}

version (unittest) package(cydo.server) final class GatedModelChangeSession : GatedSubmissionSession
{
	ModelChange[] requests;
	Promise!void gate;

	override Promise!void setModel(ModelChange change)
	{
		requests ~= change;
		gate = new Promise!void;
		return gate;
	}
}

version (unittest) package(cydo.server) final class AgentChangeFixture
{
	enum sessionId = "01a1feae-9e4c-7d83-a43c-dbd595e0221d";
	GatedSubmissionFixture base;
	App app;
	int tid;
	TaskData* task;
	string profileRoot;
	string transcript;
	ClaudeCodeAgent target;

	this(string root)
	{
		base = new GatedSubmissionFixture(":memory:", root);
		scope (failure) base.socket.disconnectIfConnected("fixture setup failed", DisconnectType.requested);
		app = base.app;
		tid = base.tid;
		task = tid in app.tasks;
		task.projectPath = root;
		task.taskType = "blank";
		app.persistence.setTaskType(tid, task.taskType);
		task.agentName = "claude";
		task.agentSessionId = sessionId;
		task.status = TaskStatus.completed;
		app.persistence.setAgentName(tid, task.agentName);
		app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: root)];
		app.runtimeState.testConfig.sandbox.isolate_filesystem = SetInfo!bool(false);
		app.runtimeState.testConfig.sandbox.isolate_processes = SetInfo!bool(false);
		app.runtimeState.testConfig.sandbox.isolate_environment = SetInfo!bool(false);
		profileRoot = buildPath(root, "profile");
		transcript = buildPath(profileRoot, "projects", "checkout", sessionId ~ ".jsonl");
		app.runtimeState.testConfig.agents["claude"].sandbox.env = ["HOME": root, "CLAUDE_CONFIG_DIR": profileRoot];
		app.runtimeState.testConfig.agents["target"] = app.runtimeState.testConfig.agents["claude"];
		app.runtimeState.testAgentsByName["claude"] = new ClaudeCodeAgent;
		target = new ClaudeCodeAgent;
		app.runtimeState.testAgentsByName["target"] = target;
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int id) => id in app.tasks,
			currentConfig: () => &app.runtimeState.testConfig(),
			currentAgentScopeHost: () => app.runtimeState.agentScopeHost,
			taskAgent: &app.taskAgent,
			taskTypeCatalog: app.taskTypeCatalog,
		));
	}

	void writeTranscript()
	{
		mkdirRecurse(buildPath(profileRoot, "projects", "checkout"));
		write(transcript, "");
	}

	WsMessage changeAgent(string name)
	{
		return WsMessage(type: "set_agent_name", tid: tid,
			correlation_id: "agent-change", agent_name: name);
	}

	void send(WsMessage request)
	{
		app.handleWsMessage(base.socket, toJson(request));
	}

	void assertRejected(WsMessage request, string[] details, string field)
	{
		assert(base.socket.sent.length == 1, "A rejected write must not broadcast a task update");
		auto reply = jsonParse!TaskWriteResultMessage(base.socket.sent[0]);
		assertTaskWriteResult(base.socket.sent[0], request, reply.error);
		assert(reply.error_field == field);
		foreach (detail; details)
			assert(reply.error.canFind(detail), reply.error);
		assert(task.agentName == "claude" && app.persistence.loadTasks()[0].agentName == "claude");
	}
}

version (unittest) package(cydo.server) void configureTestPool(AgentChangeFixture fixture,
	PoolStrategy strategy)
{
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;

	auto app = fixture.app;
	app.runtimeState.testConfig.agents.pools["pool"] = AgentPoolConfig(null, PoolSpec(["claude", "target"], strategy));
	auto prepared = app.runtimeState.preparePools(app.runtimeState.testConfig);
	app.runtimeState.poolAllocator.commit(prepared);
}

version (unittest) package(cydo.server) enum removedTestAgentReason = "Unknown configured agent: removed";

version (unittest) package(cydo.server) enum boundTestPoolReason = "Restore the original agent under this name";

version (unittest) package(cydo.server) void assertUnavailableTaskAgent(AgentChangeFixture fixture,
	TaskAgentState state, string reason)
{
	auto selected = fixture.app.taskAgent(fixture.task);
	assert(selected.name.state == state && selected.name.configured is null && selected.agent is null);
	foreach (failure; [
		collectException!TaskAgentUnavailable(fixture.app.permissionSettings(fixture.task)),
		collectException!TaskAgentUnavailable(fixture.app.agentForTask(fixture.tid)),
	])
		assert(failure !is null && failure.state == state && failure.msg.canFind(reason));
}

version (unittest) package(cydo.server) void configureUnavailableAgentTaskType(GatedSubmissionFixture fixture, string root)
{
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions, "task_types:\n  test:\n    model_class: large\n");
	fixture.app.taskTypeCatalog = new TaskTypeCatalog(fixture.app.configDir,
		repositoryTestPath("defs"), definitions, (string name) => [name]);
	fixture.app.tasks[fixture.tid].projectPath = root;
	assert(fixture.app.taskTypeCatalog.getTaskTypesForProject(root).byName("test") !is null);
	fixture.configureInitialSubmission(root);
}

version (unittest) package(cydo.server) void testRemovedAgentFirstMessage(bool browser, bool stoppedBound = false)
{
	import std.algorithm : find, map;

	foreach (overrides; [
		TaskOverrides(prompt_template: Nullable!string("{{ task_description }}")),
		TaskOverrides(system_prompt_template: Nullable!string("Instructions")),
		TaskOverrides.init,
	])
	{
		auto scratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		configureUnavailableAgentTaskType(fixture, scratch.path);
		auto app = fixture.app;
		auto task = fixture.tid in app.tasks;
		task.agentName = "removed";
		task.status = stoppedBound ? TaskStatus.completed : TaskStatus.pending;
		task.description = stoppedBound ? "Previously submitted" : null;
		task.firstSubmissionAccepted = stoppedBound;
		if (stoppedBound)
			task.agentSessionId = "previous-session";
		task.overrides = overrides;
		app.taskSessionRunner = new GatedSubmissionRunner(app, fixture.session, true,
			TaskSessionRunnerHost(
				transitionTaskFrom: &app.transitionTask,
				persistResultText: &app.persistence.setResultText,
				recordChildTerminal: &app.workflowTools.recordChildTerminal,
				appendTaskDiagnostic: &app.historyPipeline.appendTaskDiagnostic,
			));

		enum nonce = "00000000-0000-4000-8000-000000000075";
		Exception rejection;
		if (browser)
			app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid, "hello", nonce));
		else
			app.submitInitialMessage(fixture.tid, [ContentBlock("text", "hello")], MessageSource.harness)
				.then((SubmissionOutcome outcome) { rejection = outcome.rejection; }).ignoreResult();

		drainNextTicks();
		assert(task.status == (stoppedBound ? TaskStatus.failed : TaskStatus.pending)
			&& task.error.canFind(removedTestAgentReason));
		auto diagnostic = task.history.lastEventContents();
		assert(diagnostic.canFind("Failed to resume session") && diagnostic.canFind(removedTestAgentReason));
		assert(fixture.session.sendCalls == 0);
		if (browser)
		{
			assert(submissionRejectionCount(fixture.socket.sent) == 1);
			auto receipt = fixture.socket.sent.map!(line => jsonParse!SubmissionRejectionProbe(line))
				.find!(frame => frame.type == "cydo/submission_rejected").front;
			assert(receipt.tid == fixture.tid && receipt.correlation_id == nonce
				&& receipt.reason.canFind(removedTestAgentReason));
		}
		else
			assert(cast(TaskAgentUnavailable) rejection && rejection.msg == removedTestAgentReason);
	}
}

version (unittest) package(cydo.server) void assertUnavailableAgentReminder(GatedSubmissionFixture fixture, string reason)
{
	import cydo.protocol : SessionCompactedEvent;

	auto task = fixture.tid in fixture.app.tasks;
	task.status = TaskStatus.active;
	auto compacted = TranslatedEvent(toJson(SessionCompactedEvent.init), null);
	fixture.app.planHistoryBroadcast(fixture.tid, compacted);
	drainNextTicks();
	assert(task.status == TaskStatus.active && !task.compactionReminder.owed);
	assert(fixture.session.sendCalls == 0);
	auto diagnostic = task.history.lastEventContents();
	assert(diagnostic.canFind("Failed to deliver post-compaction reminder") && diagnostic.canFind(reason));
}

version (unittest) package(cydo.server) void assertUnavailableLiveBrowserSend(GatedSubmissionFixture fixture, string reason)
{
	import std.algorithm : find, map;

	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	task.status = TaskStatus.active;
	assert(task.agentSessionId.length == 0);
	task.launch.nativeHistoryProfile.root = task.projectPath;
	enum nonce = "00000000-0000-4000-8000-000000000077";
	app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid, "blocked", nonce));
	drainNextTicks();
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	auto receipt = fixture.socket.sent.map!(line => jsonParse!SubmissionRejectionProbe(line))
		.find!(frame => frame.type == "cydo/submission_rejected").front;
	assert(receipt.tid == fixture.tid && receipt.correlation_id == nonce && receipt.reason.canFind(reason));
	assert(task.status == TaskStatus.active && app.taskAlive(fixture.tid) && task.turns.quiescent);
	assert(fixture.session.sendCalls == 0);

	auto nextTid = app.persistence.createTask();
	app.tasks[nextTid] = TaskData(nextTid, task.workspace, task.projectPath);
	auto next = nextTid in app.tasks;
	next.agentName = "test";
	next.status = TaskStatus.active;
	next.firstSubmissionAccepted = true;
	next.history.reset(Watermark.none());
	next.processQueue = new TaskProcessQueue((ProcessState state) => resolve(state), ProcessState.Alive);
	auto message = testBrowserSubmission(nextTid, "follow-up", "00000000-0000-4000-8000-000000000078");
	app.clientHub.subscribe(fixture.socket, nextTid, Nullable!HistoryOperations.init, app.tasks[nextTid].history.deliveryGeneration);
	app.handleUserMessage(fixture.socket, message);
	drainNextTicks();
	assert(fixture.session.sendCalls == 1);
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(message.correlation_id in next.recentNonces);
}

version (unittest) package(cydo.server) void testPoolTypeChange(bool allocated)
{
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local", root: scratch.path)];
	app.runtimeState.testConfig.agents.pools["pool"] = AgentPoolConfig(null, PoolSpec(["claude"], PoolStrategy.round_robin));
	auto prepared = app.runtimeState.preparePools(app.runtimeState.testConfig);
	app.runtimeState.poolAllocator.commit(prepared);
	auto defs = repositoryTestPath("defs");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, buildPath(defs, "task-types.yaml"),
		(string name) => agentMembers(app.config, name));
	app.taskTypeCatalog.reloadGlobal();
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int id) => id in app.tasks,
		entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
	));
	app.taskSessionRunner = new GatedSubmissionRunner(app, fixture.session, true);

	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.taskType = "blank";
	task.entryPoint = "blank";
	task.agentName = "pool";
	app.persistence.setTaskType(tid, task.taskType);
	app.persistence.setEntryPoint(tid, task.entryPoint);
	app.persistence.setAgentName(tid, task.agentName);
	auto types = app.taskTypeCatalog.getTaskTypesForProject(task.projectPath);
	types.byName("blank").allowed_agents = SetInfo!(string[])(["pool"], true);
	types.byName("conversation").allowed_agents = SetInfo!(string[])(["pool"], true);

	if (allocated)
	{
		app.allocatePoolMember(tid);
		task.agentSessionId = "allocated-session";
		app.persistence.setAgentSessionId(tid, task.agentSessionId);
	}
	auto expectedAgent = allocated ? "claude" : "pool";
	assert(task.agentName == expectedAgent);
	task.status = TaskStatus.completed;
	task.firstSubmissionAccepted = true;
	app.persistence.setStatus(tid, cast(string) task.status);

	auto request = WsMessage(type: "set_task_type", tid: tid,
		correlation_id: "pool-type-change", task_type: "conversation");
	fixture.socket.sent = null;
	app.handleWsMessage(fixture.socket, toJson(request));
	drainNextTicks();
	assert(fixture.socket.sent.length > 0);
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	assert(task.taskType == "conversation" && task.agentName == expectedAgent);
	auto row = app.persistence.loadTasks()[0];
	assert(row.taskType == "conversation" && row.agentName == expectedAgent);
}

version (unittest) package(cydo.server) final class CodexResourceOwnerForTest : CodexSession
{
	import cydo.agent.drivers.codex : AppServerProcess;

	CodexSession[string] children;

	this(AppServerProcess server, int tid, SessionConfig config, string systemKeyword)
	{
		super(server, tid, config, systemKeyword);
	}

	override AgentSession attachResource(ResourceDiscovery identity)
	{
		auto route = super.attachResource(identity);
		if (route !is null)
			children[identity.resource.id] = cast(CodexSession) route;
		return route;
	}
}

version (unittest) package(cydo.server) void registerTestWebSocket(App app, TestWebSocket ws,
	string frontendBuildId = "", bool sendInitialSnapshots = false)
{
	ws.handleDisconnect = (reason, type) => app.onWebSocketDisconnected(ws, reason, type);
	if (sendInitialSnapshots)
		app.onWebSocketAccepted(ws, frontendBuildId);
	else
	{
		app.draftSync.connectionOpened(ws, frontendBuildId);
		app.clientHub.add(ws);
	}
}

package(cydo.server) string defaultAgentName(App app, string workspace)
	=> effectiveDefaultAgentName(app.config, workspace);

/// Resolved runtime driver for a task's configured agent, or "" if orphaned.
package(cydo.server) string driverForTask(App app, int tid)
{
	import std.conv : to;

	auto a = app.taskAgent(tid).agent;
	return a is null ? "" : to!string(a.driver);
}

@("Resume returns one correlated refusal without launching")
unittest
{
	import cydo.workflow.sessions.task_runner : CodexForkSourceOperation;

	foreach (reason; ["Task is archived", "Task is being archived",
		"Wait for the history operation before resuming this session",
		"Send a message to start this task"])
	{
		auto scratch = TestDir("resume-refusal");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.agentName = "claude";
		task.status = TaskStatus.completed;
		task.agentSessionId = "accepted-session";
		auto runner = new GatedSubmissionRunner(app, null, false, TaskSessionRunnerHost(
			broadcastHistoryOperations: (int) {},
		));
		app.taskSessionRunner = runner;
		size_t launches;
		task.processQueue = new TaskProcessQueue((ProcessState state) {
			++launches;
			return resolve(state);
		}, ProcessState.Dead);

		switch (reason)
		{
		case "Task is archived": task.archived = true; break;
		case "Task is being archived": task.archiving = true; break;
		case "Wait for the history operation before resuming this session":
			runner.registerForkSourceOperation(tid, new CodexForkSourceOperation(ProcessLaunch.init));
			break;
		case "Send a message to start this task":
			task.firstSubmissionAccepted = false;
			task.agentSessionId = null;
			task.status = TaskStatus.pending;
			break;
		default: assert(0);
		}

		auto request = WsMessage(type: "resume", tid: tid, correlation_id: "resume");
		auto before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket, toJson(request));
		drainNextTicks();
		auto replies = resumeReplies(fixture.socket.sent[before .. $]);
		assert(replies.length == 1, reason);
		assertTaskWriteResult(replies[0], request, reason);
		assert(launches == 0 && !task.processQueue.alivePending && runner.sessionForTask(tid) is null);
	}
}

version (unittest) private string[] resumeReplies(string[] frames)
{
	import std.array : array;
	import std.algorithm : filter;

	return frames.filter!(frame => jsonParse!TestPublicationProbe(frame).type == "task_write_result").array;
}

version (unittest) private TaskSessionRunner reconfigureForResumeStart(GatedSubmissionFixture fixture)
{
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	task.agentSessionId = "accepted-session";
	task.status = TaskStatus.completed;
	app.persistence.recordFirstSubmission(tid, task.description);
	app.persistence.setAgentSessionId(tid, task.agentSessionId);
	app.persistence.setStatus(tid, "completed");
	app.runtimeState.testConfig.suggestions = false;
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int id) => id in app.tasks,
		shuttingDown: () => false,
	));

	auto agent = app.runtimeState.registeredAgent("claude");
	auto host = TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		taskTypeCatalog: app.taskTypeCatalog,
		currentConfig: () => &app.runtimeState.testConfig(),
		hasLiveBatchOwner: (int) => false,
		hasPendingChildQuestion: (int) => false,
		recordChildTerminal: (int) => false,
		transitionTaskFrom: &app.transitionTask,
		resetHistoryWatermarkOnly: (int) {},
		appendTaskDiagnostic: (int tid, string subject, string body) {},
		persistResultText: (int, string) {},
	);
	configureControllableSessionHost(host, agent);
	auto runner = makeTestTaskSessionRunner(host);
	app.taskSessionRunner = runner;
	return runner;
}

@("Concurrent Resume requests share one start and settle on readiness or exit")
unittest
{
	foreach (exitError; [cast(string) null, "Handshake failed", "Session exited during startup"])
	{
		auto scratch = TestDir("resume-start");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto runner = reconfigureForResumeStart(fixture);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		auto agent = app.runtimeState.registeredAgent("claude");

		auto session = fixture.session;
		session.starting = true;
		size_t launches;
		task.processQueue = new TaskProcessQueue((ProcessState state) {
			if (state == ProcessState.Dead)
				return resolve(state);
			++launches;
			runner.installControllableSession(tid, session, agent,
				NativeHistoryProfile(agent.driver, scratch.path), task.agentSessionId);
			return resolve(state);
		}, ProcessState.Dead);

		auto first = WsMessage(type: "resume", tid: tid, correlation_id: "first-resume");
		auto second = WsMessage(type: "resume", tid: tid, correlation_id: "queued-resume");
		auto live = WsMessage(type: "resume", tid: tid, correlation_id: "mapped-resume");
		auto before = fixture.socket.sent.length;
		app.sessionSteering.resumeTask(fixture.socket, first);
		app.sessionSteering.resumeTask(fixture.socket, second);
		assert(task.status == TaskStatus.completed && task.processQueue.alivePending);
		drainNextTicks();
		assert(launches == 1 && runner.sessionForTask(tid) is session);
		assert(task.status == TaskStatus.alive && resumeReplies(fixture.socket.sent[before .. $]).length == 0);
		app.sessionSteering.resumeTask(fixture.socket, live);
		drainNextTicks();
		assert(resumeReplies(fixture.socket.sent[before .. $]).length == 0);

		if (exitError is null)
		{
			session.starting = false;
			session.inputStateChanged();
		}
		else
		{
			if (exitError == "Handshake failed")
				session.startupFailure_ = exitError;
			session.deliverServerExit(session.startupFailure_.length ? 1 : 0);
		}
		drainNextTicks();
		auto replies = resumeReplies(fixture.socket.sent[before .. $]);
		assert(replies.length == 3 && launches == 1);
		foreach (request; [first, second, live])
		{
			import std.algorithm : filter;
			import std.array : array;
			auto matching = replies.filter!(frame =>
				jsonParse!TaskWriteResultMessage(frame).correlation_id == request.correlation_id).array;
			assert(matching.length == 1, request.correlation_id);
			assertTaskWriteResult(matching[0], request, exitError);
		}
	}
}

@("Concurrent Resumes report a live initialize refusal or the worker exit stderr")
unittest
{
	import cydo.foundation.testing : HangGuard;
	import std.algorithm : filter;
	import std.array : array;
	import std.file : write;

	foreach (mode; ["refuse", "unanswered", "late-refusal"])
	{
		auto scratch = TestDir("resume-claude-initialize");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		fixture.socket.disconnectIfConnected("replace test peer", DisconnectType.requested);
		auto runner = reconfigureForResumeStart(fixture);
		auto app = fixture.app;
		TestWebSocket requester;
		size_t received;
		requester = new TestWebSocket((string frame) {
			if (jsonParse!TestPublicationProbe(frame).type == "task_write_result" && ++received == 2)
				onNextTick(socketManager, {
					requester.disconnectIfConnected("both Resume replies received", DisconnectType.requested);
				});
		});
		registerTestWebSocket(app, requester);
		scope (exit) requester.disconnectIfConnected("test complete", DisconnectType.requested);
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		auto agent = app.runtimeState.registeredAgent("claude");
		auto release = buildPath(scratch.path, "release");
		auto drain = buildPath(scratch.path, "drain");
		ClaudeCodeSession session;
		size_t launches;
		auto transition = runner.makeProcessQueueSF(tid);
		task.processQueue = new TaskProcessQueue((ProcessState state) {
			if (state == ProcessState.Dead)
				return transition(state);
			++launches;
			session = new ClaudeCodeSession("claude", task.agentSessionId,
				wrapperPrefix: ["sh", "-c", q"SH
					IFS= read -r initialize || exit 1
					while ! test -f "$1"; do sleep 0.05; done
					refuse() {
						id=${initialize#*'"request_id":"'}
						id=${id%%'"'*}
						printf '%s\n' '{"type":"control_response","response":{"request_id":"'"$id"'","subtype":"error","error":"hook refused"}}'
					}
					case "$2" in
						refuse)
							refuse
							while ! test -f "$3"; do sleep 0.05; done ;;
						late-refusal)
							(while ! test -f "$3"; do sleep 0.05; done; refuse) & ;;
					esac
					echo 'worker startup stderr' >&2
					exit 23
SH", "resume-claude-initialize", release, mode, drain]);
			runner.installControllableSession(tid, session, agent,
				NativeHistoryProfile(agent.driver, scratch.path), task.agentSessionId);
			if (mode == "refuse")
			{
				auto ending = __traits(getMember, session, "ending_").handler;
				session.onEnding = (EndingCause cause, string reason) {
					assert(cause == EndingCause.startupFailed);
					ending(cause, reason);
					write(drain, "");
				};
			}
			else if (mode == "late-refusal")
			{
				auto reaped = __traits(getMember, session, "process").onReaped;
				session.onReaped = {
					reaped();
					write(drain, "");
				};
			}
			return resolve(state);
		}, ProcessState.Dead);

		auto first = WsMessage(type: "resume", tid: tid, correlation_id: "first-resume");
		auto second = WsMessage(type: "resume", tid: tid, correlation_id: "joined-resume");
		auto before = requester.sent.length;
		app.handleWsMessage(requester, toJson(first));
		drainNextTicks();
		assert(launches == 1 && runner.sessionForTask(tid) is session);
		scope (failure) session.kill();
		app.handleWsMessage(requester, toJson(second));
		drainNextTicks();
		assert(launches == 1 && resumeReplies(requester.sent[before .. $]).length == 0);

		auto guard = HangGuard("Claude initialize failure during Resume", {
			write(drain, "");
			session.kill();
			requester.disconnectIfConnected("Resume timed out", DisconnectType.requested);
		}, daemon: true);
		scope (exit) guard.cancel();
		write(release, "");
		socketManager.loop();
		guard.assertNotFired();

		auto reason = mode == "refuse"
			? "Claude did not register the permission policy hook: Claude refused the control request: hook refused"
			: "worker startup stderr";
		auto replies = resumeReplies(requester.sent[before .. $]);
		assert(replies.length == 2 && launches == 1, reason);
		foreach (request; [first, second])
		{
			auto matching = replies.filter!(frame =>
				jsonParse!TaskWriteResultMessage(frame).correlation_id == request.correlation_id).array;
			assert(matching.length == 1, request.correlation_id);
			assertTaskWriteResult(matching[0], request, reason);
		}
	}
}

@("Resume joins an accepted live Claude session before its native ID is stored")
unittest
{
	auto scratch = TestDir("resume-live");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	assert(task.firstSubmissionAccepted && task.agentSessionId.length == 0);
	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	runner.binding.agent = app.runtimeState.registeredAgent("claude");

	auto request = WsMessage(type: "resume", tid: tid, correlation_id: "live-resume");
	auto before = fixture.socket.sent.length;
	app.sessionSteering.resumeTask(fixture.socket, request);
	drainNextTicks();
	auto replies = resumeReplies(fixture.socket.sent[before .. $]);
	assert(replies.length == 1);
	assertTaskWriteResult(replies[0], request);
	assert(app.taskSessionRunner.sessionForTask(tid) is fixture.session);
	assert(!task.processQueue.alivePending && task.agentSessionId.length == 0);
}

@("End and Kill cancel queued Resume while the accepted task stays stopped")
unittest
{
	foreach (stop; ["end", "kill", "legacy disconnect"])
	{
		auto scratch = TestDir("resume-cancel");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.status = TaskStatus.completed;
		task.agentSessionId = "accepted-session";
		app.persistence.recordFirstSubmission(tid, task.description);
		app.persistence.setAgentSessionId(tid, task.agentSessionId);
		app.persistence.setStatus(tid, "completed");
		class CancelledResumeRunner : TaskSessionRunner
		{
			this(TaskSessionRunnerHost host) { super(host); }

			override TaskSessionLaunch prepareTaskSessionLaunch(int tid, TaskAgent agent, TaskTypeDef* def, GitMetadataSource gitMetadata)
			{
				assert(0, "A cancelled Resume must not launch");
			}
		}

		auto runner = new CancelledResumeRunner(app.taskSessionRunner.host_);
		app.taskSessionRunner = runner;
		task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Dead);

		auto request = WsMessage(type: "resume", tid: tid, correlation_id: stop == "legacy disconnect" ? null : "queued-resume");
		auto before = fixture.socket.sent.length;
		app.sessionSteering.resumeTask(fixture.socket, request);
		assert(task.status == TaskStatus.completed && task.processQueue.alivePending);
		if (stop == "legacy disconnect")
			fixture.socket.disconnectIfConnected("requester left", DisconnectType.requested);
		if (stop == "kill")
			app.sessionSteering.killTask(fixture.socket, WsMessage(tid: tid, scope_: Nullable!KillScope(KillScope.task)));
		else
			app.sessionSteering.closeStdin(WsMessage(tid: tid));
		drainNextTicks();
		auto replies = resumeReplies(fixture.socket.sent[before .. $]);
		if (stop == "legacy disconnect")
			assert(fixture.socket.sent.length == before);
		else
		{
			assert(replies.length == 1);
			assertTaskWriteResult(replies[0], request, "superseded by a later end of the session");
		}
		assert(!task.processQueue.alivePending && runner.sessionForTask(tid) is null);
		assert(task.status == TaskStatus.completed);
		assert(app.persistence.loadTasks()[0].status == "completed");
	}
}

@("task Kill cancels a fresh user wake after a previous subtree Kill")
unittest
{
	foreach (treeFenced; [false, true])
	{
		auto scratch = TestDir("fresh-user-wake");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto runner = reconfigureForResumeStart(fixture);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		runner.host_.snapshotTaskIds = () => [tid];
		auto agent = app.runtimeState.registeredAgent("claude");
		size_t launches;
		task.processQueue = new TaskProcessQueue((ProcessState state) {
			if (state == ProcessState.Alive && !task.processQueue.deadPending)
			{
				++launches;
				runner.installControllableSession(tid, fixture.session, agent,
					NativeHistoryProfile(agent.driver, scratch.path), task.agentSessionId);
			}
			return resolve(state);
		});
		if (treeFenced)
		{
			assert(runner.killTaskTree(tid, (int) => true).length == 0);
			assert(task.treeKilled && task.treeKillGeneration != 0);
		}

		auto request = WsMessage(type: "resume", tid: tid, correlation_id: "fresh-resume");
		auto before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket, toJson(request));
		assert(task.processQueue.alivePending && task.processQueue.userWakePending);
		assert(task.currentUserWakePending);
		auto kill = WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task));
		app.handleWsMessage(fixture.socket, toJson(kill));
		drainNextTicks();
		auto replies = resumeReplies(fixture.socket.sent[before .. $]);
		assert(replies.length == 1);
		assertTaskWriteResult(replies[0], request, "superseded by a later end of the session");
		assert(launches == 0 && task.status == TaskStatus.completed);
	}
}

@("two fresh Resumes share a failed start after a subtree Kill")
unittest
{
	foreach (treeFenced; [false, true])
	{
		auto scratch = TestDir("fresh-user-start");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto runner = reconfigureForResumeStart(fixture);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		runner.host_.snapshotTaskIds = () => [tid];
		auto agent = app.runtimeState.registeredAgent("claude");
		size_t launches;
		GatedSubmissionSession replacement;
		task.processQueue = new TaskProcessQueue((ProcessState state) {
			if (state == ProcessState.Alive && !task.processQueue.deadPending)
			{
				++launches;
				replacement = new GatedSubmissionSession;
				replacement.starting = launches == 1;
				runner.installControllableSession(tid, replacement, agent,
					NativeHistoryProfile(agent.driver, scratch.path), task.agentSessionId);
			}
			return resolve(state);
		});
		if (treeFenced)
			assert(runner.killTaskTree(tid, (int) => true).length == 0);

		auto first = WsMessage(type: "resume", tid: tid, correlation_id: "first-fresh-resume");
		auto second = WsMessage(type: "resume", tid: tid, correlation_id: "second-fresh-resume");
		auto before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket, toJson(first));
		app.handleWsMessage(fixture.socket, toJson(second));
		drainNextTicks();
		assert(launches == 1 && resumeReplies(fixture.socket.sent[before .. $]).length == 0);
		replacement.startupFailure_ = "Handshake refused";
		replacement.deliverServerExit(1);
		drainNextTicks();
		auto replies = resumeReplies(fixture.socket.sent[before .. $]);
		assert(replies.length == 2 && launches == 1);
		assertTaskWriteResult(replies[0], first, "Handshake refused");
		assertTaskWriteResult(replies[1], second, "Handshake refused");
	}
}

@("A fresh user wake remains cancellable behind a stale fenced wake")
unittest
{
	import std.algorithm : filter;
	import std.array : array;

	foreach (stop; ["task Kill", "End", "none"])
	{
		auto scratch = TestDir("post-fence-stale-prefix");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto runner = reconfigureForResumeStart(fixture);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		runner.host_.snapshotTaskIds = () => [tid];
		auto agent = app.runtimeState.registeredAgent("claude");
		auto profile = NativeHistoryProfile(agent.driver, scratch.path);
		auto realTransition = runner.makeProcessQueueSF(tid);
		size_t launches;
		GatedSubmissionSession replacement;
		task.processQueue = new TaskProcessQueue((ProcessState state) {
			if (state == ProcessState.Dead || task.processQueue.deadPending
				|| (task.treeKilled && !task.currentUserWakePending))
				return realTransition(state);
			++launches;
			replacement = new GatedSubmissionSession;
			runner.installControllableSession(tid, replacement, agent, profile, task.agentSessionId);
			return resolve(state);
		}, ProcessState.Alive);

		auto old = fixture.session;
		runner.installControllableSession(tid, old, agent, profile, task.agentSessionId);
		auto send(WsMessage request)
		{
			app.handleWsMessage(fixture.socket, toJson(request));
		}
		auto subtreeKill = WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.subtree));
		auto taskKill = WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task));
		auto stale = WsMessage(type: "resume", tid: tid, correlation_id: "stale");
		auto first = WsMessage(type: "resume", tid: tid, correlation_id: "fresh-first");
		auto second = WsMessage(type: "resume", tid: tid, correlation_id: "fresh-second");
		auto before = fixture.socket.sent.length;
		send(subtreeKill);
		drainNextTicks();
		assert(task.sessionKilled && task.processQueue.deadPending);
		send(stale);
		assert(task.currentUserWakePending);
		send(subtreeKill);
		assert(task.treeKilled && !task.currentUserWakePending);
		send(first);
		send(second);

		assert(task.currentUserWakePending && runner.taskCanKill(tid));
		if (stop == "task Kill")
			send(taskKill);
		if (stop == "End")
			send(WsMessage(type: "close_stdin", tid: tid));

		old.reapedForTest = true;
		old.reapedHandler();
		old.deliverServerExit(-9);
		drainNextTicks();

		auto frames = fixture.socket.sent[before .. $];
		auto replies = resumeReplies(frames);
		assert(replies.length == 3);
		foreach (request; [stale, first, second])
		{
			auto matches = replies.filter!(raw =>
				jsonParse!TaskWriteResultMessage(raw).correlation_id == request.correlation_id).array;
			assert(matches.length == 1, request.correlation_id);
			const err = jsonParse!TaskWriteResultMessage(matches[0]).error;
			if (request.correlation_id == stale.correlation_id)
				assert(err.length, "A pre-fence wake must fail");
			else if (stop == "none")
				assert(err.length == 0, "Both post-fence Resumes should join the replacement");
			else
				assert(err == "superseded by a later end of the session", stop);
		}
		if (stop == "none")
			assert(launches == 1);
		else
			assert(launches == 0 && runner.sessionForTask(tid) is null, stop);
		if (replacement !is null)
		{
			replacement.deliverServerExit(0);
			drainNextTicks();
		}
	}
}
