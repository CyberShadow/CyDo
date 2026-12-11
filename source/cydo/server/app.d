module cydo.server.app;

version (unittest) import cydo.foundation.testing.websocket : TestWebSocket;

import cydo.runtime.launch.types : MemoryKill, MemoryKiller;

import core.lifetime : move;
import core.time : MonoTime, seconds;

import std.algorithm : sort, uniq;
import std.array : join;
import std.exception : collectException, enforce;
import std.file : FileException, exists, isFile, thisExePath;
import std.format : format;
import std.meta : AliasSeq;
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

mixin SSLUseLib;

import cydo.agent.process : closeAgentProcesses, killAllAgentProcesses, liveAgentProcesses, LiveAgentProcess;
import cydo.mcp : McpResult, ToolCallCancellation;
import cydo.server.task_list : TaskList, TaskListHost, TaskLaunchAvailability;
import cydo.server.drafts : DraftSync, DraftSyncHost;
import cydo.server.notices : NoticeBoard, NoticeBoardHost;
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
import cydo.web.snapshots : buildAgentsList,
	buildServerStatus, buildTaskTypesList,
	buildTaskTypesListForProject, buildWorkspacesList, TaskSettingsDefaultsScope;
import cydo.workflow.tools.live_calls : LiveToolCalls, LiveToolCallsHost;
import cydo.workflow.history.pipeline : HistoryBroadcastPlan, HistoryEventPipeline, HistoryEventRetention,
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
import cydo.workflow.sessions.capabilities : taskCapabilities;
import cydo.workflow.tasks.mutations : MutationReplySocket, TaskMutationService, TaskMutationServiceHost;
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

import cydo.agent.resolver : createConfiguredAgent, displayNameForDriver,
	TaskAgent, TaskAgentName, TaskAgentState, TaskAgentUnavailable, resolveTaskAgentName, agentMembers, effectiveDefaultAgentName, TaskAgentCheck, isPoolName, isConfiguredAgentName, isSelectableAgentName, viewAgentName, PrivilegedTaskOverrideRefusal, privilegedTaskOverrideError, taskOverrideLabel,
	renderEntryDefaultAgent, resolveAllowPrivilegedTaskOverrides, resolveConfiguredAgent, resolveTaskAgentPolicy, resolvePermissionSettings, tryCreateConfiguredAgent;
import cydo.agent.contract : HistoryTarget, Agent;
import cydo.protocol : DeniedCall, RetryCommandInput, WsRequestType, WsMessage, PoolStrategy, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, AgentAvailability, AgentInfoEntry, AskUserQuestionMessage, CompactOperation, CompactionMechanism, ErrorMessage, FocusHintMessage, HistoryOperations, ModelChoice, Notice, NoticeLevel, NoticePart, NoticePartKind, PermissionPromptMessage, ScanStatusMessage, SuggestionsUpdateMessage, TaskCreatedMessage, TaskDeletedMessage, TaskStatus, TitleUpdateMessage, AskQuestion, ImportUnavailableReason;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	BrowserSubmissionDuplicateEvent, BrowserSubmissionRejectedEvent, BrowserSubmissionRejectionKind, ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskCapabilities, TaskDiagnosticEvent, TaskResourceKind,
	TaskDiagnosticSeverity, TaskEventEnvelope, TaskEventSeqEnvelope, historyFrame,
	CydoTaskWaitingEvent, TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage, TaskSettingsDefaults, TaskSettingsMessage, TranslatedEvent, UnconfirmedUserEventEnvelope, UserMessageConsumedEvent,
	extractContentText, translatedEventAs;
import cydo.agent.process : ExecFailure, SandboxInitLaunch;
import cydo.agent.session : ResourceSessionCallbacks, AbortedToolCallCorrection, AgentSession, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
	MessageSource, ModelChange, SessionSubmissionCancelled, SubmissionHistoryCancelled, SubmissionOutcome, TaskWakeFailed, betweenTurnsRejection;
import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, normalizeClaudeEffort;
import cydo.agent.drivers.codex : CodexSession;
import cydo.agent.drivers.pi.session : PiSession;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, ModelSpec, PathMode, SandboxConfig, WorkspaceConfig, driverSupportsEffort, memoryLimitingInUse;
import cydo.runtime.config.paths : configPath;
import cydo.domain.storage.persistence : Durability, LoadedHistory, Persistence, logDraftWrite, openDatabase;
import cydo.server.config_resolution : loadRuntimeConfig;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
import cydo.runtime.image.converter : HeicConverter, createHeicConverter;
import cydo.runtime.launch.sandbox_resolver : globalUsesBwrap, renderResolvedEnv, resolveIsolationFlags;
import cydo.server.draft_images : DraftImageService, draftImageSubmissionBlock;
import cydo.server.environment : consumeServerEnvironment;
import cydo.runtime.launch.sandbox : cleanup, resolveExecutablePath, sharedTmpBaseDir, selectRuntimeDirBase;
import cydo.runtime.launch.types : RuntimeDirBase, AgentScopeHost, NativeHistoryProfile, NativeHistoryRule, ResolvedSandbox, TaskIsolationOverrides;
import cydo.domain.task_types.definition : DjinjaTemplate, TaskOverrideCarry, TaskOverrideDrop, TaskTemplateSource, TaskTypeDef, UserEntryPointDef, OutputType, WorktreeMode, byName, loadTaskTypes,
	loadTaskTypeSystemPrompt, formatCompactSingletonToolSummary, singletonsOfferedTo, promptTemplateSource, resolvePromptSource, renderPromptSource, substituteVars,
	PromptTemplate, parsePromptTemplateText,
	isInteractive, isUserFacingTask, taskTypeChangeDestinationRefusal, taskTypeChangeDestinations, taskTypeChangeInteractiveSet, loadProjectMemory, readProjectMemory,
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
private string[] changedTaskOverrides(const TaskOverrides current, const TaskOverrides replacement)
{
	import std.traits : FieldNameTuple;

	string[] changed;
	foreach (field; FieldNameTuple!TaskOverrides)
		if (__traits(getMember, current, field) != __traits(getMember, replacement, field))
			changed ~= field;
	return changed;
}

package(cydo.server) string validateLiveOverrideChange(string[] changed, bool supportsLive, bool submissionInFlight,
	string driverDisplayName, string* errorField)
{
	import std.algorithm : filter, map;
	import std.array : array;

	auto restartFields = changed.filter!(field => field != "model_class" && field != "effort").array;
	if (restartFields.length > 0)
	{
		*errorField = restartFields.length == 1 ? restartFields[0] : null;
		return "End the task to change " ~ restartFields.map!taskOverrideLabel.join(", ");
	}
	*errorField = changed.length == 1 ? changed[0] : null;
	if (!supportsLive)
		return driverDisplayName ~ " can't switch models in a running session. End the task to change.";
	if (submissionInFlight)
		return betweenTurnsRejection;
	*errorField = null;
	return null;
}

package(cydo.server) string validateTaskOverrides(ref CydoConfig config, const TaskData* td, TaskAgentName selected,
	const TaskTypeDef inherited, const TaskOverrides replacement, bool interactive,
	AgentDriver driver, void delegate(string field) validateTemplate, string* errorField = null)
{
	import std.traits : FieldNameTuple;

	string reject(string field, string reason)
	{
		if (errorField !is null)
			*errorField = field;
		return reason;
	}

	TaskOverrides privilegedChanges;
	TaskOverrides sandboxChanges;
	foreach (field; FieldNameTuple!TaskOverrides)
	{
		if (__traits(getMember, td.overrides, field) == __traits(getMember, replacement, field))
			continue;
		static if (field == "prompt_template" || field == "system_prompt_template")
		{
			static if (field == "prompt_template")
				if (td.firstSubmissionAccepted)
					return reject(field, "The first message template cannot change after the first message");
			__traits(getMember, privilegedChanges, field) = __traits(getMember, replacement, field);
		}
		else static if (field == "allow_native_subagents")
		{
			if (!replacement.allow_native_subagents.isNull && replacement.allow_native_subagents.get
				&& inherited.creatable_tasks.length > 0)
				return reject(field, "Native subagents require a task type that cannot create tasks");
		}
		else static if (field == "effort")
		{
			if (!replacement.effort.isNull && replacement.effort.get.length > 0
				&& !driverSupportsEffort(driver))
				return reject(field, "The configured agent does not support effort");
		}
		else static if (field != "model_class")
		{
			__traits(getMember, sandboxChanges, field) = __traits(getMember, replacement, field);
		}
	}

	string[] loosenedFields;
	if (sandboxChanges != TaskOverrides.init)
	{
		try
		{
			auto policy = resolveTaskSandboxPolicy(config, selected.require(), td.workspace,
				inherited, sandboxChanges, interactive, errorField);
			loosenedFields = policy.loosenedFields;
		}
		catch (Exception e)
			return e.msg;
	}
	auto error = privilegedTaskOverrideError(privilegedChanges, td.agentName, td.workspace,
		resolveAllowPrivilegedTaskOverrides(config, selected.require(), td.workspace), loosenedFields, errorField: errorField);
	if (error !is null)
		return error;

	try
		validateTaskReadOnly(inherited.read_only, sandboxChanges.read_only, td.hasWorktree, td.ownsWorktree());
	catch (Exception e)
		return reject("read_only", e.msg);

	static foreach (field; ["prompt_template", "system_prompt_template"])
		if (!__traits(getMember, privilegedChanges, field).isNull)
		{
			try
				validateTemplate(field);
			catch (Exception e)
				return reject(field, e.msg);
		}
	return null;
}

class App
{
	package(cydo.server) string configDir;
	package(cydo.server) LiveToolCalls liveToolCalls;

	private void abandonToolCalls(int tid)
	{
		if (!shuttingDown)
			liveToolCalls.abandonToolCalls(tid);
	}

	package(cydo.server) void closeToolCalls(int tid)
	{
		if (!shuttingDown)
			liveToolCalls.closeTask(tid);
	}

	package(cydo.server) void openToolCalls(int tid)
	{
		liveToolCalls.openTask(tid);
	}

	import cydo.workflow.history.jsonl_tracker : JsonlTracker;

	package(cydo.server) TransportAdapter transport;
	package(cydo.server) ControlServer controlServer;
	package(cydo.server) RuntimeDirBase runtimeBase;
	package(cydo.server) string sharedTmpBase;
	package(cydo.server) ClientHub clientHub;
	package(cydo.server) DraftSync draftSync;
	private bool[WebSocketAdapter][string][string] taskTypeSubscribers;
	private bool[int] pendingHistoryOperations;
	package(cydo.server) bool[int] liveModelWrites;
	package(cydo.server) TaskData[int] tasks;
	package(cydo.server) int[TaskResource][int] resourceTasks;
	package(cydo.server) Persistence persistence;
	package(cydo.server) TaskLifecycle taskLifecycle;
	package(cydo.server) CydoConfig config;
	package(cydo.server) PreparedNativeHistoryEnv nativeHistoryEnv;
	package(cydo.server) Nullable!AgentScopeHost agentScopeHost_;
	version (linux)
		private string pauseUnavailableReason_;
	else
		private enum pauseUnavailableReason_ =
			"Pausing a running agent needs Linux and CyDo running as a systemd user service";

	string pauseUnavailableReason() const
	{
		return pauseUnavailableReason_;
	}

	package(cydo.server) PromptTemplate taskDirTemplate;
	package(cydo.server) DiscoveryService discoveryService;
	package(cydo.server) ImportableScanRecord[int] importableScanRecords_;
	package(cydo.server) TaskList taskList;
	private bool[int] pendingPauseAvailability_;
	package(cydo.server) ulong importableScanGeneration_;
	package(cydo.server) ConfigWatcher configWatcher;
	package(cydo.server) Agent[string] agentsByName;
	package(cydo.server) TaskTypeCatalog taskTypeCatalog;
	private string webDistDir;
	package(cydo.server) HeicConverter heicConverter;
	private DraftImageService draftImages;
	// JSONL file tracking state
	package(cydo.server) JsonlTracker jsonlTracker;
	// HTTP authentication mode
	private bool authEnabled;
	// Active notices keyed by notice ID
	package(cydo.server) NoticeBoard notices;
	private PlanUsageService planUsageService;
	package(cydo.server) PoolAllocator poolAllocator;
	package(cydo.server) ArchiveManager archiveManager;
	private TreeTurns treeTurns;
	package(cydo.server) TaskPathResolver taskPathResolver;
	package(cydo.server) WorktreeAllocator worktreeAllocator;
	package(cydo.server) HistoryEventPipeline historyPipeline;
	package(cydo.server) TaskSessionRunner taskSessionRunner;
	package(cydo.server) DerivedTextJobs derivedTextJobs;
	package(cydo.server) TaskMutationService taskMutationService;
	package(cydo.server) SystemMessageNormalizer systemMessageNormalizer;
	package(cydo.server) WorkflowToolsBackend workflowTools;
	private void delegate(int tid, bool historyReset) taskWaitingPublisher;
	// Set during SIGTERM shutdown — suppress onExit status updates so tasks
	// stay "alive" in the DB and can be resumed after restart.
	package(cydo.server) bool shuttingDown;
	package(cydo.server) TimerTask shutdownLogTimer;
	this(string configDir)
	{
		this.configDir = configDir;
		clientHub = new ClientHub();
		taskList = new TaskList(TaskListHost(
			getTask: tid => tid in tasks,
			forEachTask: (scope void delegate(ref TaskData) visit) {
				foreach (ref td; tasks)
					visit(td);
			},
			taskAlive: &taskAlive,
			taskCanKill: (int tid, out string killScope) => taskSessionRunner.taskCanKill(tid, killScope),
			pauseUnavailable: td => taskSessionRunner.pauseUnavailable(td, pauseUnavailableReason),
			onTaskUpdatePublished: (int tid) { pendingPauseAvailability_.remove(tid); },
			tryEffectiveCwd: td => taskPathResolver.tryEffectiveCwd(td),
			capabilities: &currentTaskCapabilities,
			usageAgent: tid => taskSessionRunner.usageAgentForTask(tid),
			usageModel: tid => taskSessionRunner.usageModelForTask(tid),
			draftImageSequence: () => draftImageSequence(),
			snapshotImportOfferOwners: &snapshotImportOfferOwners,
			launchAvailability: (ref const TaskData td, scope const(NativeSessionOwners)* owners) =>
				taskLaunchAvailability(td, false, owners),
			broadcast: &clientHub.broadcast,
			broadcastExcept: &clientHub.broadcastExcept,
		));
		draftSync = new DraftSync(DraftSyncHost(
			lookupTask: tid => tid in tasks,
			persistDraft: (tid, draft) => persistence.setDraft(tid, draft),
			broadcastExcept: &clientHub.broadcastExcept,
			broadcast: &clientHub.broadcast,
			sendToSubscribedExcept: &clientHub.sendToSubscribedExcept,
			finishTaskWrite: (ws, json, error) => finishTaskWrite(ws, json, error),
			replaceAskUserDraft: (tid, id, draft) => workflowTools.replaceAskUserDraft(tid, id, draft),
			replacePermissionDraft: (tid, id, draft) => workflowTools.replacePermissionDraft(tid, id, draft),
		));
		notices = new NoticeBoard(NoticeBoardHost(&clientHub.broadcast));
		liveToolCalls = new LiveToolCalls(LiveToolCallsHost(
			appendTaskEvent: (int tid, TranslatedEvent ev) {
				historyPipeline.appendAndBroadcastTaskEvent(tid, ev);
			},
			historyGeneration: (int tid) => tasks[tid].history.generation,
		));
		import core.time : MonoTime;
		import std.datetime : Clock;
		import ae.sys.timing : Timer, TimerTask, mainTimer;

		planUsageService = new PlanUsageService(&clientHub.broadcast,
			(MonoTime when, void delegate() callback) {
				auto timer = new TimerTask((Timer, TimerTask) { callback(); });
				timer.daemon = true;
				mainTimer.add(timer, when);
				return &timer.cancel;
			}, () => MonoTime.currTime, () => Clock.currTime.toUnixTime);
	}

	void start(Durability durability, bool noResumeTasks)
	{
		import std.file : tempDir;
		import std.process : environment;

		// Consume server-only settings before anything can spawn a child.
		auto serverEnv = consumeServerEnvironment();
		initLogger();
		applyConfiguredLogLevel("info");

		import cydo.auth.credential : loadCredential, PasswordCredential;
		import cydo.web.auth_http : AuthGate;
		import cydo.web.content : parseContentHost;

		if (serverEnv.legacyAuthVariablesSet)
			fatalf("CYDO_AUTH_USER/CYDO_AUTH_PASS are no longer supported: CyDo now uses a "
				~ "login page with server-side sessions. Set a password with cydo passwd "
				~ "(or log in locally via cydo open); to disable authentication set CYDO_AUTH=disabled.");
		if (serverEnv.authMode !is null && serverEnv.authMode != "disabled")
			fatalf("Invalid CYDO_AUTH value '%s'. Use CYDO_AUTH=disabled or unset CYDO_AUTH.", serverEnv.authMode);
		authEnabled = serverEnv.authMode is null;
		if (serverEnv.contentHost !is null)
		{
			if (!parseContentHost(serverEnv.contentHost))
				fatalf("Invalid CYDO_CONTENT_HOST. Use a lowercase DNS hostname without a port.");
			if (!authEnabled)
				fatalf("CYDO_CONTENT_HOST cannot be set with CYDO_AUTH=disabled.");
		}

		auto listenAddrEnv = serverEnv.listenAddress is null ? "localhost" : serverEnv.listenAddress;
		if (!authEnabled && serverEnv.listenSocket is null && !isLoopbackListenAddress(listenAddrEnv))
			fatalf("Authentication is disabled (CYDO_AUTH=disabled) but CYDO_LISTEN_ADDRESS is '%s'. "
				~ "Without authentication CyDo only listens on localhost, 127.0.0.1 or ::1. "
				~ "Set a password with cydo passwd and unset CYDO_AUTH, or set CYDO_LISTEN_ADDRESS to a loopback address.",
				listenAddrEnv);

		Nullable!PasswordCredential credential;
		if (authEnabled)
		{
			credential = loadCredential();
			if (credential.isNull)
				warningf("No password is set. Run cydo passwd on the server, or open CyDo with cydo open.");
		}
		else
			notices.set("auth_disabled", Nullable!Notice(Notice(
				level: NoticeLevel.warning,
				description: "Authentication is disabled.",
				impact: "Any local user or process that can reach the server can view and control all sessions.",
				action_parts: [
					NoticePart(NoticePartKind.text, "Unset "),
					NoticePart(NoticePartKind.code, "CYDO_AUTH"),
					NoticePart(NoticePartKind.text, " and run "),
					NoticePart(NoticePartKind.code, "cydo passwd"),
					NoticePart(NoticePartKind.text, " to enable authentication."),
				])));

		config = loadRuntimeConfig(configDir);
		// Parse the template at startup. read_file runs on every render.
		taskDirTemplate = parsePromptTemplateText(config.task_dir.length > 0 ? config.task_dir : defaultTaskDirTemplate);
		auto pools = preparePools(config);
		poolAllocator.commit(pools);
		runtimeBase = selectRuntimeDirBase(environment.get("XDG_RUNTIME_DIR", ""));
		sharedTmpBase = tempDir();
		configureHeicConverter();
		version (linux)
		{
			import cydo.runtime.launch.memory_scope : probeAgentScopeHost;

			const requireHost = memoryLimitingInUse(config);
			auto probe = probeAgentScopeHost(configDir, config, requireHost);
			agentScopeHost_ = probe.host;
			pauseUnavailableReason_ = probe.reason;
			if (probe.host.isNull)
				infof("Agent scopes unavailable: %s", probe.reason);
			else if (!requireHost)
				infof("Agent scopes use %s (bound to %s)", probe.host.get.slice, probe.host.get.boundUnit);
		}
		planUsageService.configChanged(config);
		{
			import ae.utils.path : findProgramDirectory;
			import std.path : buildPath;
			auto baseDir = findProgramDirectory("defs/task-types.yaml");
			if (baseDir is null)
				throw new ConfigFileException(ConfigErrorKind.unreadable, "defs/task-types.yaml",
					"could not locate application directory");
			if (baseDir != "")
				infof("Application base directory: %s", baseDir);
			auto taskTypesDir = buildPath(baseDir, "defs");
			auto taskTypesPath = buildPath(baseDir, "defs/task-types.yaml");
			webDistDir = buildPath(baseDir, "web/dist/");
			taskTypeCatalog = new TaskTypeCatalog(configDir, taskTypesDir, taskTypesPath,
				(string name) => agentMembers(config, name), &notices.reportProjectTaskTypeLoad,
				projectPath => configWatcher.ensureProjectWatch(projectPath));
		}
		taskTypeCatalog.reloadGlobal();
		{
			persistence = openDatabase(durability);
			taskLifecycle = TaskLifecycle(
				getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
				persistStatus: &persistence.setLifecycleStatus,
				persistNeedsAttention: (int tid, bool needsAttention) =>
					persistence.setNeedsAttention(tid, needsAttention),
				publishSnapshot: &taskList.broadcastTaskUpdate,
				onTaskTerminal: (int tid) {
					if (workflowTools !is null) workflowTools.onTaskTerminal(tid);
				},
			);
			import std.path : dirName;
			createPidFile("cydo.pid", dirName(prepareControlDirectory(runtimeBase)));
		}
		auto auth = new AuthGate(authEnabled, &persistence, credential,
			lifetime: () => config.auth.lifetimeSeconds());
		persistence.normalizeProjectPaths(&bestEffortProjectPathIdentity);
		applyConfiguredLogLevel(config.log_level);
		taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			workspaces: () => config.workspaces,
			taskDirTemplate: () => taskDirTemplate,
			entryPointsForProject: (string projectPath) => taskTypeCatalog.getEntryPointsForProject(projectPath),
		));
		foreach (name, ref ac; config.agents)
			agentsByName[name] = createConfiguredAppAgent(config, name);
		nativeHistoryEnv = PreparedNativeHistoryEnv(config, agentsByName);
		initializeDraftImageService();
		transport = new TransportAdapter(
			webDistDir,
			WebSocketCallbacks(
				onAccepted: &onWebSocketAccepted,
				onMessage: &handleWsMessage,
				onDisconnected: &onWebSocketDisconnected,
			),
			&lookupRawSource,
			&lookupLiveFile,
			McpCallbacks(
				dispatchTool: &dispatchTool,
				interruptForPendingContinuation: &interruptForPendingContinuation,
				onDeliveryFailed: (string callerTid, McpResult result) {
					workflowTools.onMcpDeliveryFailed(callerTid, result);
				},
				onDelivered: (string callerTid, McpResult result) {
					workflowTools.onToolCallDelivered(callerTid, result);
				},
			),
			auth,
			ContentRoutes(serverEnv.contentHost, &unavailableShownTaskReason, &lookupContentFile),
			GitRoutes(&lookupGitCommit, &lookupGitCommitFile, &lookupGitCommitSubjects),
			&draftImages.load, &uploadDraftImage,
		);
		treeTurns = new TreeTurns;
		archiveManager = new ArchiveManager(ArchiveManagerHost(
			sharedTmpBase: sharedTmpBase,
			tryGetTask: &tryGetArchiveTask,
			snapshotTasks: &snapshotArchiveTasks,
			tryTaskDir: &taskPathResolver.tryResolveTaskDir,
			updateTaskState: &updateArchiveTaskState,
			persistArchived: (int tid, bool archived) {
				persistence.setArchived(tid, archived);
			},
			broadcastTaskUpdate: &taskList.broadcastTaskUpdate,
			sendError: (WebSocketAdapter ws, int tid, string message) {
				ws.send(Data(toJson(ErrorMessage("error", message, tid)).representation));
			},
			sendAsyncError: &sendAsyncArchiveError,
			markArchiveQueued: &markArchiveQueued,
			pendingBatchParent: (int childTid) => workflowTools.pendingBatchParent(childTid),
		), treeTurns);
		worktreeAllocator = new WorktreeAllocator(WorktreeAllocatorHost(
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			persistWorktreeTid: (int tid, int worktreeTid) {
				persistence.setWorktreeTid(tid, worktreeTid);
			},
			findRootTid: &findRootTid,
			taskDirFor: &taskPathResolver.resolveTaskDirForTask,
			worktreePath: &taskPathResolver.worktreePath,
		), treeTurns);
		discoveryService = new DiscoveryService(DiscoveryServiceHost(
			runtimeBase: runtimeBase,
			snapshotTasks: &snapshotDiscoveryTasks,
			snapshotNativeSessionOwners: &snapshotNativeSessionOwners,
			snapshotNativeHistoryContexts: &snapshotNativeHistoryContexts,
			tryConfiguredAgent: &tryCreateConfiguredAppAgent,
			resolveCurrentNativeHistoryContext: (Agent configured,
				const ref ConfiguredNativeHistoryContext context) {
				return resolveNativeHistoryContext(config, configured, context, agentScopeHost_, runtimeBase, &nativeHistoryEnv);
			},
			loadSessionMetaCache: () => persistence.loadSessionMetaCache(),
			withMutationTransaction: &withTaskMutationTransaction,
			reconcileImportableTasks: &reconcileImportableTasks,
			broadcastWorkspaces: &broadcastDiscoveryWorkspaces,
			workspacesDiscovered: &broadcastTaskTypeLists,
			broadcastScanStatus: &broadcastDiscoveryScanStatus,
			deleteSessionMetaCacheEntry: (string driverName, string profileRoot,
				string sessionId) {
				persistence.deleteSessionMetaCacheEntry(driverName, profileRoot, sessionId);
			},
			deleteSessionMetaCacheGroup: (string driverName, string profileRoot) {
				persistence.deleteSessionMetaCacheGroup(driverName, profileRoot);
			},
			upsertSessionMetaCache: (string driverName, string profileRoot,
				string sessionId, long mtime, string projectPath, string title,
				bool hasMessages, string ownerSessionId) {
				persistence.upsertSessionMetaCache(driverName, profileRoot, sessionId,
					mtime, projectPath, title, hasMessages, ownerSessionId);
			},
			reportDiscoveryFailures: &notices.reportDiscoveryFailures,
			reportImportFailures: &notices.reportImportFailures,
		));
		configWatcher = new ConfigWatcher(configDir, ConfigWatcherHost(
			onConfigChanged: &onConfigChanged,
			onProjectConfigChanged: &onProjectConfigChanged,
			onUserTaskTypesChanged: &onUserTaskTypesChanged,
		));
		systemMessageNormalizer = new SystemMessageNormalizer(
			SystemMessageNormalizerHost(
				systemKeyword: () => config.system_keyword,
				projectPathForTask: (int tid) {
					auto td = tid in tasks;
					return td !is null ? td.projectPath : null;
				},
				taskTypesForProject: (string projectPath) {
					return taskTypeCatalog.getTaskTypesForProject(projectPath);
				},
				entryPointsForProject: (string projectPath) {
					return taskTypeCatalog.getEntryPointsForProject(projectPath);
				},
				loadTemplateText: &loadTemplateText,
			));
		workflowTools = new WorkflowToolsBackend(WorkflowToolsHost(
			validateContinuationLaunch: &validateContinuationLaunch,
			validateNewTaskPoolModel: &validateNewTaskPoolModel,
			validateStoredTemplateOverrides: &validateStoredTemplateOverrides,
			getTask: (int tid) => (tid in tasks) ? &tasks[tid] : null,
			taskCreationRefusal: &taskCreationRefusal,
			unresolvedProjectRefusal: &unresolvedProjectRefusal,
			createTask: (string workspace, string projectPath, string agentName) {
				return createTask(workspace, projectPath, agentName);
			},
			reserveTask: (string workspace, string projectPath, string agentName) {
				return reserveTask(workspace, projectPath, agentName);
			},
			registerReservedTask: (int tid, string workspace, string projectPath, string agentName) {
				registerReservedTask(tid, workspace, projectPath, agentName);
			},
			prepareWorktreeForEdge: (int childTid, int parentTid, string workspace, string projectPath,
				WorktreeMode mode, bool captureHead) {
				return worktreeAllocator.prepare(
					worktreeAllocator.plan(parentTid, childTid, workspace, projectPath, mode), captureHead);
			},
			assignWorktree: &worktreeAllocator.assign,
			acquireTreeTurn: (int tid) => treeTurns.acquire(findRootTid(tid)),
			releaseTreeTurn: (int tid) => treeTurns.release(findRootTid(tid)),
			persistTaskType: &persistence.setAssignmentTaskType,
			settleFailedOutcome: (int tid, string reason, string fallback) {
				taskSessionRunner.settleFailedOutcome(tid, reason, fallback);
			},
			persistTaskOverrides: (int tid, TaskOverrides overrides) {
				persistence.setOverrides(tid, toJson(overrides));
			},
			persistWorkflowAssignment: (int tid, string description) {
				persistence.recordFirstSubmission(tid, description);
			},
			persistParentTid: (int tid, int parentTid) {
				persistence.setParentTid(tid, parentTid);
			},
			persistRelationType: (int tid, string relationType) {
				persistence.setRelationType(tid, relationType);
			},
			persistTitle: (int tid, string title) {
				persistence.setTitle(tid, title);
			},
			transitionTask: &transitionTask,
			transitionTaskFrom: &transitionTask,
			persistNeedsAttention: (int tid, bool needsAttention) {
				persistence.setNeedsAttention(tid, needsAttention);
			},
			persistLastActive: (int tid, long lastActive) {
				persistence.setLastActive(tid, lastActive);
			},
			persistResultText: (int tid, string resultText) {
				persistence.setResultText(tid, resultText);
			},
			persistTaskStartHead: (int tid, string taskStartHead) {
				persistence.setTaskStartHead(tid, taskStartHead);
			},
			touchTask: &touchTask,
			taskTypesForProject: (string projectPath) {
				return taskTypeCatalog.getTaskTypesForProject(projectPath);
			},
			entryPointsForProject: (string projectPath) {
				return taskTypeCatalog.getEntryPointsForProject(projectPath);
			},
			promptSearchPath: (string projectPath) {
				return taskTypeCatalog.promptSearchPath(projectPath);
			},
			treeReadOnlyForProject: (string projectPath) {
				return taskTypeCatalog.treeReadOnlyFor(projectPath);
			},
			resolveTaskAgent: (DjinjaTemplate requestedAgent, string parentAgent, string workspace) {
				return resolveAgent(requestedAgent, parentAgent, workspace);
			},
			resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) {
				return resolveTaskAgentPolicy(config, type, workspace).typeAgent(agent, check);
			},
			canReceiveAsk: (int tid) => currentTaskCapabilities(tasks[tid]).ask_target,
			taskSystemPromptForMessage: &taskSystemPromptForMessage,
			readPromptFile: &readPromptFile,
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind,
				string subject, string[string] vars, string bodyVar) {
				return systemMessageNormalizer.buildKnownSystemMessageMeta(
					kind, subject, vars, bodyVar);
			},
			systemKeyword: () => config.system_keyword,
			taskDir: &taskPathResolver.resolveTaskDirForTask,
			outputPath: &taskPathResolver.outputPath,
			worktreePath: &taskPathResolver.worktreePath,
			taskProducesCommitOutput: (string projectPath, string taskTypeName) {
				import std.algorithm : canFind;

				auto typeDef = taskTypeCatalog.getTaskTypesForProject(projectPath)
					.byName(taskTypeName);
				return typeDef !is null && typeDef.output_type.canFind(OutputType.commit);
			},
			setupWorktreeForEdge: &worktreeAllocator.setupForEdge,
			linkWorktreeFiles: (const TaskData* td) => taskSessionRunner.linkWorktreeFiles(td),
			shuttingDown: () => shuttingDown,
			correctAbortedToolCall: &correctAbortedToolCall,
			wakeSession: &wakeWorkflowTask,
			sessionForTask: &sessionForTask,
			canWrite: (int tid, AgentSession target) => taskSessionRunner.canWrite(tid, target),
			claimTurn: (int tid, TurnPurpose purpose) => taskSessionRunner.claimTurn(tid, purpose),
			settleClaim: (int tid, TurnClaim claim, SubmissionOutcome outcome) =>
				taskSessionRunner.settleClaim(tid, claim, outcome),
			resettleIdle: (int tid) => taskSessionRunner.resettleIdle(tid),
			appendTaskWaiting: (int tid, CydoTaskWaitingEvent event) {
				import std.datetime : Clock;
				import ae.utils.time.types : AbsTime;

				historyPipeline.appendAndBroadcastTaskEvent(tid,
					TranslatedEvent(toJson(event), null, AbsTime(Clock.currStdTime)));
			},
			sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
				const(ContentBlock)[] broadcastContent, string cydoMeta, string nonce, void delegate(TaskData*) commit) {
				return sendTaskMessage(tid, target, claim, content, broadcastContent, cydoMeta, nonce,
					acceptedSubmissionMutation: commit);
			},
			emitTaskReload: &emitTaskReload,
			appendTaskDiagnostic: (int tid, string subject, string body) {
				historyPipeline.appendTaskDiagnostic(tid, subject, body);
			},
			appendAndBroadcastRecoveryDeliveryDiagnostic: (int tid, string subject,
				string body) {
				historyPipeline.appendTaskDiagnostic(tid, subject, body);
				taskList.broadcastTaskUpdate(tid);
			},
			taskAlive: &taskAlive,
			findExistingSingleton: &findExistingSingleton,
			singletonForTask: &singletonForTask,
			afterWorkspacesSettled: &discoveryService.afterWorkspacesSettled!McpResult,
			workspacesWithProject: &workspacesWithProject,
			createUserTask: &createUserTask,
			startUserTask: &startUserTask,
			singletonsForProject: &taskTypeCatalog.singletonsForProject,
			workDirectory: &taskPathResolver.workDirectory,
			tasksShareWorkspace: (int aTid, int bTid) {
				auto aTd = aTid in tasks;
				auto bTd = bTid in tasks;
				assert(aTd !is null && bTd !is null,
					format!"WorkflowTools workspace lookup requires live tasks %d and %d"
						(aTid, bTid));
				return tasksShareWorkspace(*aTd, *bTd);
			},
			taskWorkspaceLabel: (int tid) {
				auto td = tid in tasks;
				assert(td !is null,
					format!"WorkflowTools workspace label requested for missing task %d"(tid));
				return taskWorkspaceLabel(*td);
			},

			sendKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind, string body) =>
				sendKnownSystemMessage(tid, target, claim, kind, body),
			sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
				string cydoMeta, string nonce, void delegate(TaskData*) commit) =>
				sendPreparedKnownSystemMessage(tid, target, claim, blocks, cydoMeta, nonce, commit: commit),
			persistAddTaskDep: &persistence.addTaskDep,
			persistReplaceTaskDepChild: &persistence.replaceTaskDepChild,
			persistTaskDepResult: &persistence.setTaskDepResult,
			persistRemoveTaskBatch: &persistence.removeTaskBatch,
			loadTaskDeps: &persistence.loadTaskDeps,
			loadQuestions: &persistence.loadQuestions,
			persistInsertQuestion: &persistence.insertQuestion,
			persistAnswerQuestion: &persistence.answerQuestion,
			persistCancelQuestion: &persistence.cancelQuestion,
			persistRemindQuestion: &persistence.remindQuestion,
			persistDeleteQuestion: &persistence.deleteQuestion,
			broadcastTaskUpdate: &taskList.broadcastTaskUpdate,
			broadcastFocusHint: &broadcastFocusHint,
			sendAskUserQuestionPrompt: (int tid, AskQuestion[] questions,
				string toolUseId, AskUserQuestionDraftAnswer[] draft) {
				clientHub.sendToSubscribed(tid, Data(toJson(
					AskUserQuestionMessage("ask_user_question", tid,
						toolUseId, questions, draft)).representation));
			},
			clearAskUserQuestionPrompt: (int tid) {
				clientHub.sendToSubscribed(tid, Data(toJson(
					AskUserQuestionMessage("ask_user_question", tid,
						"", [], [])).representation));
			},
			sendPermissionPrompt: (int tid, const PendingPermission pending) {
				clientHub.sendToSubscribed(tid, Data(toJson(
					permissionPromptMessage(tid, pending)).representation));
			},
			notifyPermissionPromptTimeoutCancelled: (int tid, string toolUseId) {
				clientHub.sendToSubscribed(tid, Data(toJson(PermissionPromptTimeoutCancelledMessage(
					"permission_prompt_timeout_cancelled", tid, toolUseId)).representation));
			},
			clearPermissionPrompt: (int tid) {
				clientHub.sendToSubscribed(tid, Data(toJson(
					PermissionPromptMessage("permission_prompt", tid,
						"", "", "", null, null, JSONFragment("{}"), draft: PermissionPromptDraft.init)).representation));
			},
			broadcastTaskCreated: &taskList.broadcastTaskCreated,
			permissionSettings: &permissionSettings,
			onNextTick: (void delegate() cb) {
				onNextTick(socketManager, cb);
			},
		));
		taskWaitingPublisher = &workflowTools.publishTaskWaiting;
		historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			liveToolStarted: &liveToolCalls.toolStarted,
			liveTurnEnded: &liveToolCalls.turnEnded,
			discoverResources: &discoverFileResources,
			resourceFeedActivity: &recordResourceFeedActivity,
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			resolveTaskHistory: &resolveTaskHistory,
			resourceHistoryInvalidated: &publishResourceHistoryReset,
			publishTaskSnapshot: &taskList.broadcastTaskUpdate,
			reportUnavailableHistory: &reportUnavailableHistory,
			injectAgentNameIntoSessionInit: &injectAgentNameIntoSessionInit,
			normalizeKnownSystemMessageMeta: (string translated, int tid) {
				return systemMessageNormalizer.normalizeKnownSystemMessageMeta(translated, tid);
			},
			configuredAgentNames: () {
				import std.array : array;
				return config.agents.byKey.array;
			},
			makeTaskDiagnosticEventJson: &makeTaskDiagnosticEventJson,
			latchClaudeHistoryRejection: &jsonlTracker.latchClaudeHistoryRejection,
			onHistoryQueueDrained: &scheduleIdleHistoryRelease,
			seedClaudePromptVerdict: &jsonlTracker.seedClaudePromptVerdict,
			sendToSubscribed: (int tid, Data data) {
				clientHub.sendToSubscribed(tid, data);
			},
			sendBrowserSubmissionReceipt: &sendBrowserSubmissionReceipt,
			isSubscribed: &clientHub.isSubscribed,
			subscribers: &clientHub.subscribers,
			sendBufferedHistory: &clientHub.sendToSubscribedExcept,
			subscribe: (WebSocketAdapter ws, int tid, Nullable!HistoryOperations operations) {
				clientHub.subscribe(ws, tid, operations);
			},
			lastHistoryDelivery: &clientHub.lastHistoryDelivery,
			recordHistoryDelivery: &clientHub.recordHistoryDelivery,
			historyOperations: (int tid, Agent) => historyOperationsForTask(tid),
			broadcastHistoryOperations: &scheduleHistoryOperations,
			noteLiveBoundaryCandidate: (int tid, size_t seq, string event, string raw, int sourceLine,
				LocalUserProvenance localUserProvenance) {
				// Boundaries of a driver-served history arrive with its events.
				if (!tasks[tid].history.isDriverServed
					&& HistoryAccess.driverServingHistory(taskSessionRunner.taskAgent(tid)) is null)
					jsonlTracker.noteLiveBoundaryCandidate(tid, seq, event, raw, sourceLine,
						localUserProvenance == LocalUserProvenance.registeredLocal);
			},
			sendReplaySupplementalState: &sendHistoryReplaySupplementalState,
			onHistorySubscribed: &onHistorySubscribed,
			planBroadcast: &planHistoryBroadcast,
			loadDriverHistory: (int tid, HistoryAccess access) =>
				taskSessionRunner.loadDriverHistory(tid, access),
			shuttingDown: () => shuttingDown,
		));
		derivedTextJobs = new DerivedTextJobs(DerivedTextJobsHost(
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			suggestionsEnabled: () => config.suggestions,
			snapshotTaskIds: &snapshotTaskIdsForResume,
			taskAgent: &agentForTask,
			hasSubscribers: (int tid) => clientHub.hasSubscribers(tid),
			whenHistoryLoaded: &historyPipeline.whenHistoryLoaded,
			loadPromptTemplate: (int tid, string relativePath) {
				auto td = tid in tasks;
				assert(td !is null,
					format!"Prompt read requested for missing task %d"(tid));
				return loadTemplateText(relativePath, td.projectPath);
			},
			persistTitle: (int tid, string title) {
				persistence.setTitle(tid, title);
			},
			broadcastTitleUpdate: &broadcastTitleUpdate,
			broadcastSuggestionsUpdate: &broadcastSuggestionsUpdate,
			reportUnavailableAgent: &reportUnavailableTaskAgent,
			emitTitleGenerationFailure: &emitTitleGenerationFailure,
			devMode: () => config.dev_mode,
			suggestionDebugRoot: () {
				import ae.sys.paths : getDataDir;
				import std.path : buildPath;
				return buildPath(getDataDir("cydo"), "suggestion-debug");
			},
		));
		taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
			pauseAvailabilityChanged: &schedulePauseAvailability,
			publishPauseChange: (int tid) {
				taskList.broadcastTaskUpdate(tid);
				scheduleHistoryOperations(tid);
				if (auto resources = tid in resourceTasks)
					broadcastTaskUpdates((*resources).values);
			},
			runtimeBase: runtimeBase,
			usageSessionStarted: &planUsageService.sessionStarted,
			usageSessionEnded: &planUsageService.sessionEnded,
			usageAgentForSession: &planUsageService.agentForSession,
			observeUsageEvent: &planUsageService.observeEvent,
			observeUsageReport: &planUsageService.observeReport,
			observeUsageRejection: &planUsageService.observeRejection,
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			taskDir: &taskPathResolver.taskDir,
			captureTaskDir: &taskPathResolver.captureTaskDir,
			outputPath: &taskPathResolver.outputPath,
			effectiveCwd: &taskPathResolver.effectiveCwd,
			worktreePath: &taskPathResolver.worktreePath,
			currentConfig: () => &config,
			currentNativeHistoryEnv: () => &nativeHistoryEnv,
			currentAgentScopeHost: () => agentScopeHost_,
			pauseUnavailableReason: &pauseUnavailableReason,
			persistTaskPaused: (int tid, bool paused) { persistence.setTaskPaused(tid, paused); },
			permissionSettings: &permissionSettings,
			taskCreationRefusal: (const TaskData* task) => taskLaunchRefusal(*task),
			reportMcpToolDescriptionLimit: &notices.reportMcpToolDescriptionLimit,
			resolveSharedTmpPath: &resolveSharedTmpPath,
			mcpSocketPath: () => transport.mcpSocketPath,
			agentForTask: &agentForTask,
			taskAgent: &taskAgent,
			allocatePoolMember: &allocatePoolMember,
			setAgentSessionId: (int tid, string agentSessionId) {
				persistence.setAgentSessionId(tid, agentSessionId);
			},
			nativeSessionOwnershipChanged: &publishImportOwnershipChange,
			broadcastTask: (int tid, TranslatedEvent ev) {
				historyPipeline.broadcastTask(tid, ev);
			},
			appendTaskEvent: &historyPipeline.appendTaskEvent,
			discoverResource: &discoverLiveResourceTask,
			codexRunResources: &codexRunResources,
			applyNativeRun: &applyNativeRun,
			resourceHistoryStale: &historyPipeline.resourceHistoryStale,
			appendResourceRows: &routeResourceMirrorRows,
			deliverResourceRuns: &deliverResourceRuns,
			releaseResourceRuns: &releaseResourceRuns,
			appendResourceEvent: &historyPipeline.appendLive,
			resourceOwnerBindingChanged: &refreshOwnerResourceHistory,
			appendTaskDiagnostic: (int tid, string subject, string body) {
				historyPipeline.appendTaskDiagnostic(tid, subject, body);
			},
			publishTaskSnapshot: &taskList.broadcastTaskUpdate,
			onTaskTurnCompletedAlive: &onTaskTurnCompletedAlive,
			sendBackgroundWorkReminder: &sendBackgroundWorkReminder,
			pump: &workflowTools.pump,
			unparkMailbox: &workflowTools.unparkMailbox,
			hasLiveBatchOwner: &workflowTools.hasLiveBatchOwner,
			hasPendingChildQuestion: &workflowTools.hasPendingChildQuestion,
			sendPendingChildAnswerReminder: &workflowTools.sendPendingChildAnswerReminder,
			failPresentedChildQuestions: &workflowTools.failPresentedChildQuestions,
			checkOutputGate: &checkOutputGate,
			checkWorktreeBranchGate: &checkWorktreeBranchGate,
			evaluateDiskUsage: (int tid) =>
				measureDiskUsageAsync(diskScanInput(tid, taskSessionRunner.sharedTmpBaseline(tid))),
			finalizeCompletedSubTask: &workflowTools.finalizeCompletedSubTask,
			recordChildTerminal: &workflowTools.recordChildTerminal,
			failSessionQuestionsOnExit: &workflowTools.failSessionQuestionsOnExit,
			failPendingPermissionPromptOnExit: &workflowTools.failPendingPermissionPromptOnExit,
			abandonToolCalls: &abandonToolCalls,
			closeToolCalls: &closeToolCalls,
			openToolCalls: &openToolCalls,
			decideToolPermission: &workflowTools.decideToolPermission,
			decidePreToolUse: &workflowTools.decidePreToolUse,
			withdrawToolPermissionPrompt: &workflowTools.withdrawToolPermissionPrompt,
			cancelExitBackgroundWork: &cancelExitBackgroundWork,
			resetHistoryWatermarkOnly: &resetHistoryWatermarkOnly,
			resetHistoryWatermarkAfterExit: &resetHistoryWatermarkAfterExit,
			forgetClaudePromptVerdict: &jsonlTracker.forgetClaudePromptVerdict,
			unsubscribeTaskHistorySubscribers: (int tid) {
				clientHub.unsubscribeAll(tid);
			},
			touchAndPersistLastActive: &touchAndPersistLastActive,
			transitionTask: &transitionTask,
			transitionTaskFrom: &transitionTask,
			applyTaskTransition: &taskLifecycle.applyTransition,
			persistYieldedOutcome: &persistence.setYieldedOutcome,
			persistResultText: (int tid, string resultText) {
				persistence.setResultText(tid, resultText);
			},
			markYieldGateNagged: &markYieldGateNagged,
			requestYieldGateRetry: &requestYieldGateRetry,
			spawnContinuation: &workflowTools.spawnContinuation,
			spawnOnYieldContinuation: &workflowTools.spawnOnYieldContinuation,
			emitTaskReload: (int tid) {
				emitTaskReload(tid);
			},
			ingestTranscriptRows: (tid, rows) => jsonlTracker.ingestMirrorRows(tid, rows),
			startJsonlWatch: (int tid) {
				jsonlTracker.startJsonlWatch(tid);
				scheduleHistoryOperations(tid);
			},
			ensureHistoryLoadedForExit: (int tid) => historyPipeline.ensureHistoryLoadedForExit(tid),
			finalReconcileJsonlIfPresent: (int tid, Nullable!TaskHistoryResolution resolution) {
				jsonlTracker.finalReconcileJsonlIfPresent(tid, resolution);
			},
			stopJsonlWatch: (int tid) {
				jsonlTracker.stopJsonlWatch(tid);
			},
			broadcastHistoryOperations: &scheduleHistoryOperations,
			publishUndoTurnChange: (int tid) => publishHistoryOperations(tid, false),
			sendSystemRestartNudge: &workflowTools.sendSystemRestartNudge,
			sendMemoryKillResume: &sendMemoryKillResume,
			snapshotTaskIds: &snapshotTaskIdsForResume,
			isSingletonTask: &isSingletonTask,
			hasOutstandingWork: &workflowTools.hasOutstandingWork,
			breakWaitCycles: &workflowTools.breakWaitCycles,
			shuttingDown: () => shuttingDown,
			taskTypeCatalog: taskTypeCatalog,
		));
		clientHub.onSubscriptionsEnded = &scheduleIdleHistoryRelease;
		taskMutationService = new TaskMutationService(TaskMutationServiceHost(
			taskCreationRefusal: (const TaskData* task) => taskLaunchRefusal(*task),
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			putTask: (int tid, TaskData td) {
				configureHistoryDriver(td);
				tasks[tid] = move(td);
				if (tasks[tid].agentSessionId.length > 0)
					publishImportOwnershipChange(tasks[tid].agentSessionId);
			},
			historySourceAgent: (const TaskData* task) => taskAgent(task, true),
			appendTaskDiagnostic: &historyPipeline.appendTaskDiagnostic,
			sessionForTask: &sessionForTask,
			writableSession: &taskSessionRunner.writableSession,
			historyOwner: &taskSessionRunner.historyOwner,
			resourceSessionForTask: &taskSessionRunner.resourceSessionForTask,
			beginHistoryOperation: &taskSessionRunner.beginHistoryOperation,
			taskTypeForProject: (string projectPath, string taskTypeName) {
				return taskTypeCatalog.getTaskTypesForProject(projectPath).byName(taskTypeName);
			},
			makeProcessQueueSF: &makeProcessQueueSF,
			requestTaskDead: (int tid, void delegate() granted, EndMode mode) => taskSessionRunner.requestDead(tid, granted, mode),
			waitForTaskExit: (int tid, void delegate() granted) => taskSessionRunner.waitForTaskExit(tid, granted),
			wakeSession: (int tid, TaskWakeWrite write) => taskSessionRunner.wakeSession(tid, write),
			persistence: () => &persistence,
			deleteTask: &deleteWorkflowTask,
			setAgentSessionId: (int tid, string agentSessionId) {
				persistence.setAgentSessionId(tid, agentSessionId);
				publishImportOwnershipChange(agentSessionId);
			},
			setRelationType: (int tid, string relationType) {
				persistence.setRelationType(tid, relationType);
			},
			setTitle: (int tid, string title) {
				persistence.setTitle(tid, title);
			},
			transitionTask: &transitionTask,
			transitionTaskFrom: &transitionTask,
			ensureHistoryLoaded: (int tid) {
				historyPipeline.ensureHistoryLoaded(tid);
			},
			whenHistoryLoaded: &historyPipeline.whenHistoryLoaded,
			servedHistoryMode: &servedHistoryMode,
			resolveTaskHistory: &resolveTaskHistory,
			reportUnavailableHistory: &reportUnavailableHistory,
			requireLiveHistoryLaunch: (int tid, const ref HistoryAccess access) {
				return taskSessionRunner.requireLiveHistoryLaunch(tid, access);
			},
			captureCodexHistorySource: &taskSessionRunner.captureCodexHistorySource,
			openCodexForkSourceOperation: &taskSessionRunner.openCodexForkSourceOperation,
			nativeSessionState: &nativeSessionState,
			historyOperationsChanged: (int tid) {
				scheduleHistoryOperations(tid);
				schedulePauseAvailability(tid);
			},
			readHistorySnapshot: (int tid, HistoryAccess access) =>
				historyPipeline.readHistorySnapshot(tid, access),
			validateHistorySnapshot: &historyPipeline.validateHistorySnapshot,
			attachClaudeRewindPrefix: &jsonlTracker.attachClaudeRewindPrefix,
			prepareHistoryForkDestination: &prepareHistoryForkDestination,
			admitTaskAction: &admitTaskAction,
			reportTaskRefusal: (MutationReplySocket reply, int tid, const ref TaskActionDecision decision) {
				string command;
				switch (decision.action)
				{
				case TaskAction.fork: command = "fork_task"; break;
				case TaskAction.undo: command = "undo_task"; break;
				case TaskAction.edit_message: command = "edit_message"; break;
				case TaskAction.edit_raw_event: command = "edit_raw_event"; break;
				default: assert(0);
				}
				reportTaskRefusal(reply, tid, decision, command);
			},
			captureHistoryOperationLaunch: &taskSessionRunner.captureHistoryOperationLaunch,
			prepareHistoryOperationLaunch: &taskSessionRunner.prepareHistoryOperationLaunch,
			invalidateJsonlLineage: (int tid) {
				auto td = tid in tasks;
				assert(td !is null,
					"History lineage invalidated for missing task");
				td.clearSubmissionCorrelationState();
				jsonlTracker.invalidateLineage(tid);
			},
			resetSubmissionLineage: &resetSubmissionLineage,
			stopJsonlWatch: (int tid) {
				jsonlTracker.stopJsonlWatch(tid);
			},
			generateSuggestions: (int tid) {
				derivedTextJobs.generateSuggestions(tid);
			},
			unsubscribeTaskHistorySubscribers: (int tid) {
				clientHub.unsubscribeAll(tid);
			},
			emitTaskReload: &emitTaskReload,
			broadcastTaskCreated: &taskList.broadcastTaskCreated,
			broadcastTaskUpdate: &taskList.broadcastTaskUpdate,
			broadcastFocusHint: &broadcastFocusHint,
		));
		bindJsonlTrackerToTasks();
		jsonlTracker.sendToSubscribed = (int tid, string msg) =>
			clientHub.sendToSubscribed(tid, Data(msg.representation));
		jsonlTracker.onHistoryError = (int tid, string body) {
			historyPipeline.appendTaskDiagnostic(tid, "Failed to load session history", body);
		};
		jsonlTracker.onBoundaryResolved = (int tid, size_t seq, HistoryBoundary boundary,
			bool publish, ulong generation) {
			auto td = tid in tasks;
			if (td is null || td.history.generation != generation)
				return;
			historyPipeline.backfillHistoryBoundary(tid, seq, boundary, publish);
		};
		jsonlTracker.onClaudePromptUuidsBecameAmbiguous = &historyPipeline.withholdAmbiguousClaudePrompts;
		jsonlTracker.onClaudePromptBoundaryWithheld = &historyPipeline.withholdClaudePromptBoundary;
		// Only Copilot's file shrink detection fires this hook.
		jsonlTracker.onLineageInvalidated = &handleHistoryLineageInvalidated;
		jsonlTracker.admitClaudeQueueRow = &admitClaudeQueueRow;
		jsonlTracker.onClaudeTranscriptRow = &onClaudeTranscriptRow;
		jsonlTracker.onUndoHistoryAppended = (int tid) => scheduleHistoryOperationsUpdate(tid, true);

		// Watch config file for hot-reload
		configWatcher.start(config.ui.custom_css.path);

		loadPersistedTasks();
		discoveryService.refresh(config);

		// Internal UNIX socket for MCP proxy calls (no auth required).
		// Must run before resumeInFlightTasks so mcpSocketPath is set
		// when generating MCP configs for auto-resumed sessions.
		transport.startMcpSocket(runtimeBase);

		recoverLastActive();

		resumeInFlightTasks(noResumeTasks);

		auto sslCert = serverEnv.tlsCert;
		auto sslKey = serverEnv.tlsKey;
		transport.startHttpServer(sslCert, sslKey);
		auto server = transport.server;

		auto listenSocket = serverEnv.listenSocket;
		ushort boundPort;
		if (listenSocket)
		{
			import std.file : remove;
			import std.path : absolutePath;
			import std.socket : AddressFamily, AddressInfo, ProtocolType, SocketType, UnixAddress;

			listenSocket = absolutePath(listenSocket);

			if (exists(listenSocket))
				remove(listenSocket);

			auto addr = new UnixAddress(listenSocket);
			server.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM, cast(ProtocolType) 0, addr, listenSocket)]);
			infof("CyDo server listening on unix:%s", listenSocket);
		}
		else
		{
			import std.conv : to;
			auto listenPort = to!ushort(serverEnv.listenPort is null ? "3940" : serverEnv.listenPort);
			auto listenAddr = listenAddrEnv == "*" ? null : listenAddrEnv;

			boundPort = server.listen(listenPort, listenAddr);
			auto proto = sslCert ? "https" : "http";
			auto addrStr = listenAddr ? listenAddr : "*";
			infof("CyDo server listening on %s://%s:%d", proto, addrStr, boundPort);
		}
		controlServer = new ControlServer(auth, listenSocket ? null : listenAddrEnv, boundPort,
			transport.tls, controlDirectory(runtimeBase));
	}

	/// Graceful shutdown: stop all agent sessions and close servers.
	/// Called from the self-pipe shutdown handler (runs in the event loop thread).
	void shutdown()
	{
		infof("shutdown() called, cleaning up resources");
		shuttingDown = true;
		discoveryService.close();
		derivedTextJobs.close();
		foreach (ref task; tasks)
			if (auto queue = task.processQueue)
				queue.refuseWakesOnShutdown();
		taskSessionRunner.shutdownSessions();
		{
			import cydo.agent.drivers.codex : CodexAgent;
			foreach (a; agentsByName)
				if (auto ca = cast(CodexAgent) a)
					ca.shutdownAllServers(EndMode.terminate);
		}
		{
			import ae.net.asockets : disconnectable;
			auto clientsSnapshot = clientHub.snapshotClients();
			foreach (ws; clientsSnapshot)
			{
				if (ws is null)
					continue;
				clientHub.remove(ws);
				if (ws.state.disconnectable)
					ws.disconnect("shutting down");
			}
		}
		auto server = transport is null ? null : transport.server;
		if (server)
		{
			transport.stopAuthSweep();
			server.close();
			// server.close() only disconnects idle connections; force-close in-flight requests so the loop can drain.
			{
				import std.array : array;
				import ae.net.asockets : disconnectable;
				foreach (c; server.connections.iterator.array)
					if (c.conn.state.disconnectable)
						c.conn.disconnect("shutting down");
			}
		}
		if (configWatcher !is null)
			configWatcher.stop();

		closeAgentProcesses()
			.then(&taskSessionRunner.whenSessionOwnersDrained)
			.then(&finishShutdown).except(&failFast).ignoreResult();
		shutdownLogTimer = setInterval(&logWaitingForAgents, 10.seconds);
		shutdownLogTimer.daemon = true;
	}

	package(cydo.server) void logWaitingForAgents()
	{
		auto live = liveAgentProcesses();
		infof("waiting for %s agent processes: %s; send SIGTERM/SIGINT again to kill them",
			live.length, describeAgentProcesses(live));
	}

	void forceKillAgents()
	{
		auto live = liveAgentProcesses();
		infof("forcing shutdown with SIGKILL for %s agent processes: %s",
			live.length, describeAgentProcesses(live));
		killAllAgentProcesses();
	}

	private static string describeAgentProcesses(LiveAgentProcess[] live)
	{
		import std.algorithm : map;
		import std.array : join;
		auto now = MonoTime.currTime;
		return live.map!(entry => entry.describe(now)).join(", ");
	}

	private void finishShutdown()
	{
		jsonlTracker.stopAllWatches();
		shutdownLogTimer.cancel();
		liveToolCalls.closeAll();
		workflowTools.killActiveTerminals();
		auto mcpServer = transport is null ? null : transport.mcpServer;
		if (mcpServer)
		{
			controlServer.close();
			mcpServer.close();
			// mcpServer.close() only disconnects idle connections; force-close any
			// remaining active ones (e.g. in-flight MCP tool calls) so the event
			// loop can drain.
			{
				import std.array : array;
				import ae.net.asockets : disconnectable;
				foreach (c; mcpServer.connections.iterator.array)
					if (c.conn.state.disconnectable)
						c.conn.disconnect("shutting down");
			}
		}
		infof("shutdown() complete");
	}

	package(cydo.server) void onWebSocketAccepted(WebSocketAdapter ws, string frontendBuildId = "")
	{
		draftSync.connectionOpened(ws, frontendBuildId);
		auto usageSnapshots = planUsageService.snapshotMessages();
		clientHub.add(ws);
		ws.send(Data(buildServerStatus(
			authEnabled,
			config.dev_mode,
			webDistDir,
			config.ui,
			heicConverter.status,
		).representation));
		ws.send(Data(buildWorkspacesList(discoveryService.workspacesInfo).representation));
		serveTaskTypes(ws, "", "");
		ws.send(Data(buildAgentsList(snapshotAgentEntries(), config.default_agent).representation));
		auto taskListPackets = taskList.buildCurrentTasksListPackets(ws);
		foreach (packet; taskListPackets)
			ws.send(Data(packet.representation));
		ws.send(Data(notices.listMessage().representation));
		if (discoveryService.scanInProgress)
			ws.send(Data(toJson(ScanStatusMessage("scan_status", true)).representation));
		foreach (payload; usageSnapshots)
			ws.send(Data(payload.representation));
	}

	package(cydo.server) void onWebSocketDisconnected(WebSocketAdapter ws, string reason, DisconnectType type)
	{
		draftSync.connectionClosed(ws, reason, type);
		clientHub.remove(ws);
		foreach (projectPath; taskTypeSubscribers.keys)
		{
			auto workspaces = &taskTypeSubscribers[projectPath];
			foreach (workspace; workspaces.keys)
			{
				auto subscribers = &(*workspaces)[workspace];
				(*subscribers).remove(ws);
				if (subscribers.length == 0)
				{
					(*workspaces).remove(workspace);
					notices.reportEntryAgentErrors(workspace, projectPath, null);
				}
			}
			if (workspaces.length == 0)
				taskTypeSubscribers.remove(projectPath);
		}
	}

	package(cydo.server) void loadPersistedTasks()
	{
		// Load persisted tasks (metadata only — history loaded on demand)
		auto imageMetadata = persistence.loadDraftImageMetadata();
		foreach (row; persistence.loadTasks())
		{
			auto td = TaskData(row.tid, row.workspace, row.projectPath);
			td.agentSessionId = row.agentSessionId;
			td.description = row.description;
			td.firstSubmissionAccepted = row.firstSubmissionAccepted;
			td.paused = row.paused;
			td.entryPoint = row.entryPoint;
			td.taskType = row.taskType;
			td.agentName = row.agentName;
			td.parentTid = row.parentTid;
			if (row.resourceKind.length)
			{
				import std.conv : to;
				td.resource = TaskResource(row.resourceKind.to!TaskResourceKind, row.resourceId);
				td.resourceToolUseId = row.resourceToolUseId;
			}
			td.relationType = row.relationType;
			td.creatorTid = row.creatorTid;
			td.worktreeTid = row.worktreeTid;
			td.taskStartHead = row.taskStartHead;
			td.title = row.title;
			td.overrides = jsonParse!TaskOverrides(row.overrides);
			td.status = parseTaskStatus(row.status);
			td.archived = row.archived;
			td.draft = row.draft;
			td.draftImages = imageMetadata.get(row.tid, null);
			td.resultText = row.resultText;
			td.createdAt = row.createdAt;
			td.lastActive = row.lastActive;
			td.naggedYieldGates = row.naggedYieldGates;
			if (row.yielded)
				td.turns.yield();
			td.needsAttention = row.needsAttention;
			td.titleGenDone = td.resource.isVirtual || row.title.length > 0;
			configureHistoryDriver(td);
			auto rowTid = row.tid;
			tasks[rowTid] = move(td);
			tasks[rowTid].processQueue = new TaskProcessQueue(
				makeProcessQueueSF(rowTid),
				ProcessState.Dead,
			);

			// Snapshot the JSONL byte size as the deferred-load watermark so that
			// live events arriving during resume are buffered rather than blocked
			// on a synchronous JSONL parse. Watermark.none() only for tasks with
			// no saved conversation; tasks with an agentSessionId stay deferred
			// so that ensureHistoryLoaded can run the full load path (including
			// orphan error synthesis for unconfigured agent types).
			{
				auto td2 = &tasks[rowTid];
				Watermark wm;
				if (td2.resource.isVirtual)
					continue;
				if (td2.agentSessionId.length > 0)
				{
					auto resolution = resolveTaskHistory(rowTid);
					if (resolution.kind == TaskHistoryResolutionKind.access)
						wm = historyWatermark(resolution.requireAccess());
					else
						wm = Watermark.unreadable();
				}
				td2.history.reset(wm);
			}
		}
		initializeLoadedResources();
	}

	package(cydo.server) void recoverLastActive()
	{
		import std.datetime.stopwatch : StopWatch;
		import ae.utils.time.types : AbsTime;
		import cydo.workflow.history.last_work : lastWorkRecordTime;

		// Recover rows from before last_active was persisted at work boundaries.
		StopWatch sw;
		sw.start();
		size_t recovered, scanned;
		foreach (ref td; tasks)
		{
			if (td.lastActive != 0)
				continue;

			++recovered;
			auto resolution = resolveTaskHistory(td.tid);
			auto lastActive = td.createdAt;
			final switch (resolution.kind)
			{
				case TaskHistoryResolutionKind.access:
					auto access = resolution.requireAccess();
					if (!access.isDriverServed)
					{
						auto path = access.path;
						++scanned;
						Nullable!AbsTime workTime;
						try
							workTime = lastWorkRecordTime(access.agent, path);
						catch (Exception e)
						{
							errorf("last_active recovery for task %d failed: %s", td.tid, e.msg);
							td.lastActive = td.createdAt;
							continue;
						}
						if (!workTime.isNull)
							lastActive = workTime.get.stdTime;
					}
					break;
				case TaskHistoryResolutionKind.noSession:
					break;
				case TaskHistoryResolutionKind.orphanAgent:
				case TaskHistoryResolutionKind.missingResource:
				case TaskHistoryResolutionKind.unavailable:
					td.lastActive = td.createdAt;
					continue;
			}
			persistence.setLastActive(td.tid, lastActive);
			td.lastActive = lastActive;
		}
		if (recovered != 0)
			infof("Recovered last_active for %d tasks (%d transcripts scanned) in %d ms",
				recovered, scanned, sw.peek.total!"msecs");
	}

	private string unavailableShownTaskReason(int tid)
	{
		auto task = tid in tasks;
		if (task is null)
			return "Task not found";
		if (task.status == TaskStatus.importable)
			return "The task is importable";
		if (task.archived || isArchiveTransitioning(tid))
			return "The task is archived";
		return null;
	}

	private void lookupContentFile(int tid, string root, string relative, ContentFileReady ready)
	{
		import cydo.workflow.show : readContentFileInSandbox;

		auto reason = unavailableShownTaskReason(tid);
		if (reason.length)
		{
			ready(ContentFileResult(reason: reason));
			return;
		}

		void unavailable(Exception e)
		{
			if (cast(TaskAgentUnavailable) e)
				reportUnavailableTaskAgent(tid, "Sandbox read unavailable", e.msg);
			ready(ContentFileResult(reason: e.msg));
		}
		Promise!(immutable(ubyte)[]) read;
		try
			read = readContentFileInSandbox(&taskSessionRunner.runInTaskSandbox, tid, root, relative);
		catch (Exception e)
		{
			unavailable(e);
			return;
		}
		read.then((immutable(ubyte)[] bytes) {
			ready(ContentFileResult(true, bytes));
		}, &unavailable).ignoreResult();
	}

	package(cydo.server) void lookupLiveFile(int tid, string path, SandboxReadReady ready)
	{
		import cydo.workflow.show : readShownFile, ShownFile;

		readInSandbox(tid, () => readShownFile(&taskSessionRunner.runInTaskSandbox, tid, path)
			.then((ShownFile file) => SandboxReadResult(SandboxReadStatus.ok, file.mediaType, file.bytes)), ready);
	}

	package(cydo.server) void lookupGitCommit(int tid, GitCommitQuery query, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommit(&taskSessionRunner.runInTaskSandbox, tid, query)
			.then((immutable(ubyte)[] bytes) => SandboxReadResult(SandboxReadStatus.ok, "application/json", bytes)),
			ready);
	}

	package(cydo.server) void lookupGitCommitFile(int tid, GitCommitFileQuery query, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommitFile(&taskSessionRunner.runInTaskSandbox, tid, query)
			.then((immutable(ubyte)[] bytes) => SandboxReadResult(SandboxReadStatus.ok, "application/json", bytes)),
			ready);
	}

	package(cydo.server) void lookupGitCommitSubjects(int tid, GitCommitSubjectsRequest request, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommitSubjects(&taskSessionRunner.runInTaskSandbox, tid, request)
			.then((immutable(ubyte)[] bytes) => SandboxReadResult(SandboxReadStatus.ok, "application/json", bytes)),
			ready);
	}

	private void readInSandbox(int tid, Promise!SandboxReadResult delegate() start, SandboxReadReady ready)
	{
		alias Status = SandboxReadStatus;
		auto reason = unavailableShownTaskReason(tid);
		if (reason.length)
		{
			ready(SandboxReadResult(status: tid in tasks ? Status.unavailable : Status.taskNotFound,
				reason: reason));
			return;
		}
		void unavailable(Exception e)
		{
			if (cast(TaskAgentUnavailable) e)
				reportUnavailableTaskAgent(tid, "Sandbox read unavailable", e.msg);
			ready(SandboxReadResult(status: Status.unavailable, reason: e.msg));
		}
		Promise!SandboxReadResult read;
		try
			read = start();
		catch (Exception e)
		{
			unavailable(e);
			return;
		}
		read.then(ready, &unavailable).ignoreResult();
	}

	package(cydo.server) void lookupRawSource(int tid, size_t seq, RawSourceReady ready)
	{
		auto task = tid in tasks;
		if (task !is null && task.status == TaskStatus.importable)
		{
			if (importOfferOwner(*task))
				ready(RawSourceLookupResult(RawSourceLookupStatus.importOfferOwned, null));
			else if (!task.history.isLoaded)
				ready(RawSourceLookupResult(RawSourceLookupStatus.historyNotLoaded, null));
			else if (seq >= task.history.length)
				ready(RawSourceLookupResult(RawSourceLookupStatus.seqOutOfRange, null));
			else
				ready(RawSourceLookupResult(RawSourceLookupStatus.ok, task.history.rawAt(seq)));
			return;
		}
		historyPipeline.whenHistoryLoaded(tid, () {
			auto td = tid in tasks;
			if (td is null)
				ready(RawSourceLookupResult(RawSourceLookupStatus.taskNotFound, null));
			else if (seq >= td.history.length)
				ready(RawSourceLookupResult(RawSourceLookupStatus.seqOutOfRange, null));
			else
				ready(RawSourceLookupResult(RawSourceLookupStatus.ok, td.history.rawAt(seq)));
		});
	}

	private bool interruptForPendingContinuation(string tidStr)
	{
		import std.conv : to;

		int parsedTid;
		try
			parsedTid = to!int(tidStr);
		catch (Exception)
			return false;

		auto tdp = parsedTid in tasks;
		if (tdp is null || tdp.pendingContinuation is null)
			return false;

		taskSessionRunner.interruptTask(parsedTid);
		return true;
	}

	/// Dispatch an MCP tool call. Returns a promise that resolves when the
	/// tool completes — immediately for sync tools, later for async tools
	/// (e.g. Task, which awaits the child task's completion in a fiber).
	package(cydo.server) Promise!McpResult dispatchTool(string tool, string tid, string itemId, JSONFragment args,
		ToolCallCancellation cancellation)
	{
		import ae.utils.promise.await : async;
		import cydo.mcp.binding : mcpToolDispatcher;
		import cydo.mcp.tools : CydoTools, CydoToolsImpl;
		import std.conv : to;

		// Reject tool calls after SwitchMode/Handoff — the agent must yield.
		int parsedTid;
		bool hasParsedTid = true;
		try
			parsedTid = to!int(tid);
		catch (Exception)
			hasParsedTid = false;

		if (hasParsedTid)
		{
			if (auto tdp = parsedTid in tasks)
			{
				if (tdp.pendingContinuation !is null)
					return resolve(McpResult(
						"Tool call rejected: you already called SwitchMode/Handoff. "
						~ "Yield your turn immediately — do not make any more tool calls.",
						true));
			}
		}

		import cydo.agent.contract : UncorrelatedMcpAgent;

		// Handlers reject an unparsable tid before attempting to enrich the call.
		auto call = hasParsedTid ? liveToolCalls.register(parsedTid, itemId, cancellation,
			itemId.length == 0 && parsedTid in tasks &&
			cast(UncorrelatedMcpAgent) taskAgent(parsedTid).agent !is null) : null;
		if (call !is null && call.admitted)
		{
			auto task = &tasks[parsedTid];
			// A pending submission already owns processing and supplies the
			// turn purpose on acceptance.
			bool observed = task.turns.quiescent && task.turns.observeTurn();
			touchAndPersistLastActive(parsedTid);
			bool activated = activateRunningTurn(parsedTid, false);
			if (activated || observed)
				taskList.broadcastTaskUpdate(parsedTid);
		}
		return async({
			scope (exit)
				if (call)
					liveToolCalls.settle(call);
			auto impl = new CydoToolsImpl(workflowTools, tid, call, cancellation);
			auto dispatcher = mcpToolDispatcher!CydoTools(impl);
			return dispatcher.dispatch(tool, args);
		});
	}

	private string taskWorkspaceLabel(ref TaskData td)
	{
		if (td.workspace.length > 0)
			return td.workspace;
		if (td.projectPath.length > 0)
			return td.projectPath;
		return "(none)";
	}

	private bool workspaceHasProjectPath(string workspaceName, string projectPath)
	{
		if (workspaceName.length == 0 || projectPath.length == 0)
			return false;
		foreach (ref wi; discoveryService.workspacesInfo)
		{
			if (wi.name != workspaceName)
				continue;
			foreach (ref project; wi.projects)
				if (project.path == projectPath)
					return true;
			break;
		}
		return false;
	}

	private void discoveredWorkspacesForProjectPath(string projectPath, ref bool[string] names)
	{
		if (projectPath.length == 0)
			return;
		foreach (ref wi; discoveryService.workspacesInfo)
		{
			foreach (ref project; wi.projects)
			{
				if (project.path == projectPath)
				{
					names[wi.name] = true;
					break;
				}
			}
		}
	}

	private string[] workspacesWithProject(string projectPath)
	{
		import std.algorithm : sort, uniq;
		import std.array : array;

		bool[string] names;
		discoveredWorkspacesForProjectPath(projectPath, names);
		return names.keys.sort.array;
	}

	private bool tasksShareWorkspace(ref TaskData a, ref TaskData b)
	{
		if (a.workspace.length > 0 && b.workspace.length > 0)
			return a.workspace == b.workspace;

		if (a.workspace.length > 0 || b.workspace.length > 0)
		{
			auto pinnedWorkspace = a.workspace.length > 0 ? a.workspace : b.workspace;
			auto unpinnedProjectPath = a.workspace.length == 0 ? a.projectPath : b.projectPath;
			return workspaceHasProjectPath(pinnedWorkspace, unpinnedProjectPath);
		}

		bool[string] aWorkspaces;
		bool[string] bWorkspaces;
		discoveredWorkspacesForProjectPath(a.projectPath, aWorkspaces);
		discoveredWorkspacesForProjectPath(b.projectPath, bWorkspaces);
		foreach (wsName, _; aWorkspaces)
			if (wsName in bWorkspaces)
				return true;

		// Legacy fallback for tasks created before workspace pinning.
		return a.projectPath.length > 0 && a.projectPath == b.projectPath;
	}

	package(cydo.server) static Nullable!TaskAction commandAction(string command)
	{
		switch (command)
		{
		case WsRequestType.message:
			return Nullable!TaskAction(TaskAction.send);
		case WsRequestType.interrupt:
			return Nullable!TaskAction(TaskAction.interrupt);
		case WsRequestType.kill, WsRequestType.close_stdin:
			return Nullable!TaskAction(TaskAction.stop);
		case WsRequestType.resume:
			return Nullable!TaskAction(TaskAction.resume);
		case WsRequestType.fork_task:
			return Nullable!TaskAction(TaskAction.fork);
		case WsRequestType.undo_task:
			return Nullable!TaskAction(TaskAction.undo);
		case WsRequestType.edit_message:
			return Nullable!TaskAction(TaskAction.edit_message);
		case WsRequestType.edit_raw_event:
			return Nullable!TaskAction(TaskAction.edit_raw_event);
		case WsRequestType.unsend_message:
			return Nullable!TaskAction(TaskAction.unsend);
		case WsRequestType.set_draft, WsRequestType.remove_draft_images:
			return Nullable!TaskAction(TaskAction.draft);
		case WsRequestType.set_task_type, WsRequestType.set_entry_point, WsRequestType.set_agent_name, WsRequestType.set_task_overrides, WsRequestType.set_draft_selection:
			return Nullable!TaskAction(TaskAction.configure);
		case WsRequestType.permission_prompt_response, WsRequestType.permission_prompt_cancel_timeout,
			WsRequestType.ask_user_response, WsRequestType.set_ask_user_draft, WsRequestType.set_permission_draft:
			return Nullable!TaskAction(TaskAction.respond);
		case WsRequestType.approve_retry:
			return Nullable!TaskAction(TaskAction.approve_retry);
		case WsRequestType.set_archived, WsRequestType.set_task_title, WsRequestType.dismiss_attention,
			WsRequestType.suggestion_feedback, WsRequestType.delete_task:
			return Nullable!TaskAction(TaskAction.manage);
		case WsRequestType.promote_task:
			return Nullable!TaskAction(TaskAction.promote);
		case WsRequestType.background_tool_call:
			return Nullable!TaskAction(TaskAction.background_tool_call);
		default:
			return Nullable!TaskAction.init;
		}
	}

	package(cydo.server) TaskActionDecision admitTaskAction(int tid, TaskAction action)
	{
		return taskSessionRunner.admitTask(tasks[tid]).decide(action);
	}

	private static string taskRefusalReason(const ref TaskActionDecision decision, string command)
	{
		auto refusal = decision.refusal.get;
		return refusal.kind == TaskRefusal.Kind.unsupported
			? "This task does not support " ~ command : refusal.reason;
	}

	package(cydo.server) void reportTaskRefusal(MutationReplySocket reply, int tid,
		const ref TaskActionDecision decision, string command)
	{
		auto reason = taskRefusalReason(decision, command);
		reply.sendError(tid, reason);
		if (decision.refusal.get.kind != TaskRefusal.Kind.unavailableAgent)
			return;
		string subject;
		switch (command)
		{
		case WsRequestType.permission_prompt_response, WsRequestType.permission_prompt_cancel_timeout:
			subject = "Permission denied";
			break;
		case WsRequestType.resume:
			subject = "Failed to resume session";
			break;
		case WsRequestType.fork_task:
			subject = "Fork failed";
			break;
		case WsRequestType.undo_task:
			subject = "Undo failed";
			break;
		default:
			return;
		}
		reportUnavailableTaskAgent(tid, subject, reason);
		taskList.broadcastTaskUpdate(tid);
	}

	version (unittest) package(cydo.server) bool delegate(string command, Nullable!TaskActionDecision) interceptTaskCommand;

	private bool effectivelyPaused(ref const TaskData task)
	{
		return task.resource.isVirtual ? tasks[ownerTid(task, &lookupTask)].paused : task.paused;
	}

	private alias PausedActions = AliasSeq!(TaskAction.send, TaskAction.interrupt,
		TaskAction.stop, TaskAction.resume, TaskAction.fork, TaskAction.undo,
		TaskAction.edit_message, TaskAction.edit_raw_event, TaskAction.unsend,
		TaskAction.background_tool_call, TaskAction.approve_retry);

	private static bool rejectsPausedCommand(string command)
	{
		import std.algorithm : canFind;
		if (command == WsRequestType.set_archived || command == WsRequestType.set_task_overrides || command == WsRequestType.compact_task)
			return true;
		auto action = commandAction(command);
		return command != WsRequestType.kill && !action.isNull && [PausedActions].canFind(action.get);
	}

	private bool rejectPausedTaskRequest(WebSocketAdapter ws, WsMessage json)
	{
		if (!rejectsPausedCommand(json.type))
			return false;
		enum reason = "Task is paused";
		switch (json.type)
		{
			case WsRequestType.undo_task:
				TaskMutationService.rejectUndoTask(ws, json, reason);
				return true;
			case WsRequestType.set_task_overrides:
				finishTaskWrite(ws, json, reason);
				return true;
			default:
				ws.send(Data(toJson(ErrorMessage("error", reason, json.tid)).representation));
				return true;
		}
	}

	package(cydo.server) void handleWsMessage(WebSocketAdapter ws, string text)
	{
		WsMessage json;
		RequestHistory historyRequest;
		try
		{
			json = jsonParse!WsMessage(text);
			if (json.type == WsRequestType.request_history)
				historyRequest = jsonParse!RequestHistory(text);
		}
		catch (Exception e)
		{
			import std.json : JSONType, JSONValue, parseJSON;

			JSONValue wire;
			try
				wire = parseJSON(text);
			catch (Exception)
				throw e;
			if (wire.type != JSONType.object)
				throw e;
			auto fields = wire.object;
			auto type = "type" in fields;
			auto tid = "tid" in fields;
			const hasTid = tid !is null && tid.type == JSONType.integer
				&& tid.integer >= int.min && tid.integer <= int.max;
			if (type !is null && type.type == JSONType.string && type.str == WsRequestType.request_history && hasTid)
			{
				historyPipeline.rejectHistoryRequest(ws, cast(int) tid.integer, "Invalid history request");
				return;
			}
			auto dryRun = "dry_run" in fields;
			auto id = "correlation_id" in fields;
			if (type is null || type.type != JSONType.string || type.str != WsRequestType.undo_task
				|| id is null || id.type != JSONType.string || id.str.length == 0)
				throw e;
			if (hasTid)
				json.tid = cast(int) tid.integer;
			json.dry_run = dryRun !is null && dryRun.type == JSONType.true_;
			json.correlation_id = id.str;
			TaskMutationService.rejectUndoTask(ws, json,
				json.dry_run ? "Invalid undo preview request" : "Invalid undo request");
			return;
		}

		const settingWrite = json.type == WsRequestType.set_entry_point || json.type == WsRequestType.set_agent_name
			|| json.type == WsRequestType.set_task_title || json.type == WsRequestType.set_task_overrides
			|| json.type == WsRequestType.set_task_type || json.type == WsRequestType.set_draft_selection;
		if (settingWrite && json.correlation_id.length == 0)
		{
			ws.send(Data(toJson(ErrorMessage("error", json.type ~ " requires correlation_id", json.tid)).representation));
			return;
		}

		version (unittest) Nullable!TaskActionDecision gateDecision;
		auto task = json.tid in tasks;
		if (task !is null && json.type != WsRequestType.message && effectivelyPaused(*task)
			&& rejectPausedTaskRequest(ws, json))
			return;

		// Browser submissions check send after nonce deduplication.
		if (task !is null && json.type != WsRequestType.message && json.type != WsRequestType.request_history
			&& !(task.paused && json.type == WsRequestType.kill))
		{
			auto action = commandAction(json.type);
			if (!action.isNull)
			{
				auto decision = admitTaskAction(json.tid, action.get);
				version (unittest) gateDecision = decision;
				if (!decision.admitted)
				{
					if (json.correlation_id.length &&
						(json.type == WsRequestType.set_draft || json.type == WsRequestType.remove_draft_images || settingWrite))
						return finishTaskWrite(ws, json, taskRefusalReason(decision, json.type));
					auto reply = json.type == WsRequestType.undo_task
						? MutationReplySocket.forUndo((Data data) => ws.send(data), json)
						: MutationReplySocket((Data data) => ws.send(data));
					return reportTaskRefusal(reply, json.tid, decision, json.type);
				}
			}
			else if (task.status == TaskStatus.importable)
			{
				ws.send(Data(toJson(ErrorMessage("error", "Import this session before using task commands", json.tid)).representation));
				return;
			}
		}

		version (unittest)
			if (json.type != WsRequestType.message && interceptTaskCommand !is null
				&& interceptTaskCommand(json.type, gateDecision))
				return;

		switch (json.type)
		{
			case WsRequestType.pause, WsRequestType.unpause:
				auto reason = task is null ? "Task does not exist"
					: json.type == WsRequestType.pause ? taskSessionRunner.pauseTask(json.tid)
					: taskSessionRunner.unpauseTask(json.tid);
				if (reason !is null)
					ws.send(Data(toJson(ErrorMessage("error", reason, json.tid)).representation));
				break;
			case WsRequestType.create_task:       handleCreateTaskMsg(ws, json); break;
			case WsRequestType.request_history:   handleRequestHistory(ws, historyRequest); break;
			case WsRequestType.message:           handleUserMessage(ws, json); break;
			case WsRequestType.resume:            handleResumeMsg(ws, json); break;
			case WsRequestType.interrupt:         handleInterruptMsg(ws, json); break;
			case WsRequestType.unsend_message:    handleUnsendMessage(ws, json); break;
			case WsRequestType.background_tool_call: handleBackgroundToolCallMsg(ws, json); break;
			case WsRequestType.compact_task:      handleCompactTaskMsg(ws, json); break;
			case WsRequestType.close_stdin:       handleCloseStdinMsg(json); break;
			case WsRequestType.kill:              handleKillMsg(ws, json); break;
			case WsRequestType.dismiss_attention: handleDismissAttention(json); break;
			case WsRequestType.fork_task:         handleForkTaskMsg(ws, json); break;
			case WsRequestType.undo_task:         handleUndoTaskMsg(ws, json); break;
			case WsRequestType.edit_message:      handleEditMessage(ws, json); break;
			case WsRequestType.edit_raw_event:    handleEditRawEvent(ws, json); break;
			case WsRequestType.set_archived:      handleSetArchivedMsg(ws, json); break;
			case WsRequestType.set_task_title:    handleSetTaskTitleMsg(ws, json); break;
			case WsRequestType.suggestion_feedback: handleSuggestionFeedbackMsg(ws, json); break;
			case WsRequestType.suggestion_outcome: handleSuggestionOutcomeMsg(ws, json); break;
			case WsRequestType.set_task_overrides: handleSetTaskOverridesMsg(ws, json); break;
			case WsRequestType.request_task_settings: handleRequestTaskSettingsMsg(ws, json); break;
			case WsRequestType.request_task_prompts: handleRequestTaskPromptsMsg(ws, json); break;
			case WsRequestType.set_draft:         draftSync.setDraft(ws, json); break;
			case WsRequestType.remove_draft_images: handleRemoveDraftImages(ws, json); break;
			case WsRequestType.delete_task:       handleDeleteTaskMsg(json); break;
			case WsRequestType.ask_user_response: workflowTools.handleAskUserResponse(json); break;
			case WsRequestType.set_ask_user_draft: draftSync.setAskUserDraft(ws, json); break;
			case WsRequestType.set_permission_draft: draftSync.setPermissionDraft(ws, json); break;
			case WsRequestType.permission_prompt_response: workflowTools.handlePermissionPromptResponse(json); break;
			case WsRequestType.permission_prompt_cancel_timeout: workflowTools.handlePermissionPromptTimeoutCancel(json); break;
			case WsRequestType.approve_retry:     handleApproveRetryMsg(ws, json); break;
			case WsRequestType.refresh_workspaces: handleRefreshWorkspacesMsg(); break;
			case WsRequestType.promote_task:     handlePromoteTaskMsg(ws, json); break;
			case WsRequestType.set_task_type:    handleSetTaskTypeMsg(ws, json); break;
			case WsRequestType.set_entry_point:  handleSetEntryPointMsg(ws, json); break;
			case WsRequestType.set_agent_name:   handleSetAgentNameMsg(ws, json); break;
			case WsRequestType.set_draft_selection: handleSetDraftSelectionMsg(ws, json); break;
			case WsRequestType.request_task_types: handleRequestTaskTypesMsg(ws, json); break;
			default: break;
		}
	}

	private static final class NativeUndoSubmissionRefusal : Exception
	{
		this(string reason)
		{
			super(reason);
		}
	}

	private void reportUnavailableTaskAgent(int tid, string subject, string reason)
	{
		warningf("Task %d: %s: %s", tid, subject, reason);
		historyPipeline.appendTaskDiagnostic(tid, subject, reason);
	}

	private void failFast(Exception e)
	{
		onNextTick(socketManager, { throw e; });
	}

	private static BrowserSubmissionRejectionKind submissionRejectionKind(Exception failure)
	{
		if (cast(SessionSubmissionCancelled) failure)
			return BrowserSubmissionRejectionKind.session_ended;
		if (cast(SubmissionHistoryCancelled) failure)
			return BrowserSubmissionRejectionKind.history_cancelled;
		if (cast(NativeUndoSubmissionRefusal) failure)
			return BrowserSubmissionRejectionKind.native_undo_refused;
		return BrowserSubmissionRejectionKind.delivery_failed;
	}

	private static string browserSubmissionRejectionReason(Exception failure)
	{
		return cast(SessionSubmissionCancelled) failure
			? "Session ended before the message was delivered" : failure.msg;
	}

	/// Send a terminal submission disposition to its originating browser.
	private void sendBrowserSubmissionRejected(WebSocketAdapter ws,
		string correlationId, int tid, BrowserSubmissionRejectionKind kind,
		string reason, int attachment = -1, string errorField = null, bool publish = true)
	{
		if (kind == BrowserSubmissionRejectionKind.native_undo_refused)
			clientHub.sendToSubscribed(tid,
				Data(toJson(ErrorMessage("error", reason, tid)).representation));
		// Malformed message requests can lack the very field being rejected.
		if (correlationId.length == 0 && kind != BrowserSubmissionRejectionKind.invalid_message_nonce)
			return;
		BrowserSubmissionRejectedEvent event;
		event.correlation_id = correlationId;
		if (tid >= 0)
			event.tid = tid;
		event.kind = kind;
		event.reason = reason;
		event.attachment = attachment;
		event.error_field = errorField;
		auto payload = Data(toJson(event).representation);
		clientHub.sendTo(ws, payload);
		if (publish)
			clientHub.sendToSubscribedExcept(tid, ws, payload);
	}

	private void sendBrowserSubmissionDuplicate(WebSocketAdapter ws, int tid, string nonce)
	{
		auto event = BrowserSubmissionDuplicateEvent(tid: tid, browser_nonce: nonce, correlation_id: nonce);
		clientHub.sendTo(ws, Data(toJson(event).representation));
	}

	private TaskTypeChangeChoice taskTypeChangeChoice(const TaskData* td)
	{
		TaskTypeChangeChoice choice;
		if (!td.firstSubmissionAccepted)
			return choice;
		auto types = taskTypeCatalog.getTaskTypesForProject(td.projectPath);
		auto entries = taskTypeCatalog.getEntryPointsForProject(td.projectPath);
		choice.options = taskTypeChangeDestinations(types, entries, td.taskType, td.hasWorktree);
		choice.refusal = taskTypeChangeAgentRefusal(td);
		return choice;
	}

	private string taskTypeChangeAgentRefusal(const TaskData* td)
	{
		auto members = agentMembers(config, td.agentName);
		if (members is null)
			return "Agent '" ~ td.agentName
				~ "' is no longer configured; CyDo can't tell whether it can take a new system prompt";
		auto selected = taskAgent(td);
		if (selected.name.state == TaskAgentState.boundPool)
			return selected.name.unavailable;
		foreach (member; members)
			if (!tryAgentByName(member).supportsDeveloperPrompt)
				return "Agent '" ~ member
					~ "' can't receive a new system prompt when its session resumes, so this task's type can't change.";
		return null;
	}

	private void handleSetTaskTypeMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = tid in tasks;
		auto destination = json.task_type;
		void reject(string error) { finishTaskWrite(ws, json, error, "task_type"); }

		if (tid < 0 || td is null)
			return reject("Task does not exist");
		if (destination.length == 0)
			return reject("Unknown task type: ");
		if (destination == td.taskType)
			return finishTaskWrite(ws, json);
		if (taskRunning(*td))
			return reject("End the task to change type");
		if (!td.firstSubmissionAccepted)
			return reject("Choose an entry point to change a draft's type");
		if (auto refusal = taskTypeLoadRefusal(td.projectPath))
			return reject(refusal);

		if (auto refusal = taskTypeChangeAgentRefusal(td))
			return reject(refusal);

		auto types = taskTypeCatalog.getTaskTypesForProject(td.projectPath);
		auto entries = taskTypeCatalog.getEntryPointsForProject(td.projectPath);
		auto interactive = taskTypeChangeInteractiveSet(types, entries);
		auto source = td.taskType;
		auto previous = types.byName(source);
		if (source !in interactive || previous is null)
			return reject("Only interactive tasks can change type; '" ~ source ~ "' is not one");

		if (auto refusal = taskTypeChangeDestinationRefusal(types, entries, interactive,
			destination, td.hasWorktree))
			return reject(refusal);

		TaskTypeChange change;
		try
		{
			auto nextType = types.byName(destination);
			resolveTaskAgentPolicy(config, nextType, td.workspace).requireAllowed(td.agentName, TaskAgentCheck.keep);
			change = workflowTools.prepareContinuationChange(td, *previous,
				*nextType, taskTypeCatalog.promptSearchPath(td.projectPath));
		}
		catch (Exception e)
			return reject(e.msg);

		change.commit(td, tid, &persistence.setTaskType,
			(int id, TaskOverrides overrides) { persistence.setOverrides(id, toJson(overrides)); },
			&taskList.broadcastTaskUpdate);
		auto reasons = taskTypeChangeResetReasons(change);
		infof("Type change: tid=%d %s → %s (user)%s", tid, source, destination,
			reasons.length ? " reset overrides: " ~ reasons : "");
		finishTaskWrite(ws, json);
	}

	private void reconcileDraftAgentOverrides(string agentName, ref TaskOverrideCarry carry)
	{
		if (!carry.kept.effort.isNull
			&& !driverSupportsEffort(resolveConfiguredAgent(config, viewAgentName(config, agentName)).driver))
		{
			carry.kept.effort.nullify();
			carry.dropped ~= TaskOverrideDrop("effort", "agent '" ~ agentName ~ "' does not support effort");
		}
	}

	private static string taskSelectionNotice(string agentNotice, const TaskOverrideDrop[] drops)
	{
		import std.algorithm : map;
		if (!drops.length)
			return agentNotice;
		auto reset = "Reset overrides: " ~ drops.map!(drop =>
			taskOverrideLabel(drop.field) ~ " (" ~ drop.reason ~ ")").join(", ");
		return agentNotice.length ? agentNotice ~ ". " ~ reset : reset;
	}

	package(cydo.server) void commitTaskSelection(TaskData* task, string taskType, string entryPoint,
		string agentName, TaskOverrides overrides)
	{
		auto agentChanged = task.agentName != agentName;
		persistence.setTaskSelection(task.tid, taskType, entryPoint, agentName, toJson(overrides));
		task.taskType = taskType;
		task.entryPoint = entryPoint;
		task.agentName = agentName;
		task.overrides = overrides;
		int[] updates = [task.tid];
		if (agentChanged)
		{
			if (auto resources = task.tid in resourceTasks)
				foreach (resourceTid; *resources)
				{
					tasks[resourceTid].agentName = agentName;
					historyPipeline.resolveResource(resourceTid);
					updates ~= resourceTid;
				}
			foreach (tid; updates)
			{
				configureHistoryDriver(tasks[tid]);
				scheduleHistoryOperations(tid);
			}
		}
		broadcastTaskUpdates(updates);
	}

	private bool isUnstartedDraft(TaskData* task)
	{
		return task !is null && !task.resource.isVirtual && !task.firstSubmissionAccepted
			&& task.status == TaskStatus.pending && !task.agentBound && !taskRunning(*task);
	}

	private struct DraftSelectionResult
	{
		string error;
		string errorField;
		string notice;
	}

	private DraftSelectionResult applyDraftSelection(TaskData* task, Nullable!string requestedEntry,
		string explicitAgent, Nullable!TaskOverrides overrides)
	{
		import std.algorithm : canFind;

		if (!isUnstartedDraft(task))
			return DraftSelectionResult("set_draft_selection requires an unstarted draft");

		string errorField;
		try
		{
			auto types = taskTypeCatalog.getTaskTypesForProject(task.projectPath);
			auto entries = taskTypeCatalog.getEntryPointsForProject(task.projectPath);
			auto entryPoint = requestedEntry.isNull ? task.entryPoint : requestedEntry.get;
			auto entry = requestedEntry.isNull ? null : entries.byName(entryPoint);
			if (!requestedEntry.isNull && entry is null)
				return DraftSelectionResult("Unknown entry point: " ~ entryPoint, "entry_point");

			auto typeName = entry is null ? task.taskType : entry.resolvedType;
			auto changesEntryOrType = entryPoint != task.entryPoint || typeName != task.taskType;
			auto type = types.byName(typeName);
			if (type is null)
				return DraftSelectionResult("Unknown task type: " ~ typeName, "entry_point");

			auto policy = resolveTaskAgentPolicy(config, type, task.workspace);
			auto nextAgent = task.agentName;
			string switchNotice;
			errorField = "agent";
			if (explicitAgent.length)
			{
				policy.requireAllowed(explicitAgent);
				nextAgent = explicitAgent;
			}
			else if (changesEntryOrType)
			{
				auto disallowed = !policy.allows(task.agentName);
				bool usedPreviousDefault;
				if (!disallowed)
				{
					if (auto previous = types.byName(task.taskType))
					{
						try
							usedPreviousDefault = renderEntryDefaultAgent(config, previous, task.workspace) == task.agentName;
						catch (Exception)
						{
							// A broken source default does not establish that the saved agent was defaulted.
						}
					}
				}
				if (disallowed || usedPreviousDefault)
				{
					nextAgent = policy.entryDefault(config, entryPoint);
					switchNotice = disallowed
						? format("Agent switched to %s: %s allows [%s]", nextAgent, entryPoint, policy.allowed.join(", "))
						: format("Agent switched to %s: %s is the default for %s", nextAgent, nextAgent, entryPoint);
				}
			}

			if (!changesEntryOrType
				&& nextAgent == task.agentName && overrides.isNull)
				return DraftSelectionResult.init;

			auto base = overrides.isNull ? task.overrides : overrides.get;
			auto usesPromptTemplate = !task.firstSubmissionAccepted;
			errorField = null;
			auto proposed = TaskData(task.tid, task.workspace, task.projectPath);
			proposed.worktreeTid = task.worktreeTid;
			proposed.overrides = task.overrides;
			proposed.firstSubmissionAccepted = task.firstSubmissionAccepted;
			proposed.taskType = typeName;
			proposed.entryPoint = entryPoint;
			proposed.agentName = nextAgent;
			auto carry = TaskOverrideCarry(base);
			if (changesEntryOrType)
			{
				auto previous = types.byName(task.taskType);
				auto previousEntry = entries.byName(task.entryPoint);
				carry = TaskTypeChange(base, previous is null ? TaskTypeDef.init : *previous,
					*type, taskTypeCatalog.promptSearchPath(task.projectPath),
					previousEntry is null ? null : previousEntry.prompt_template,
					entry is null ? null : entry.prompt_template, usesPromptTemplate).carry;
			}
			reconcileDraftAgentOverrides(nextAgent, carry);

			validateStoredTemplateOverrides(task, carry.kept, usesPromptTemplate, nextAgent, &errorField);
			resolveCheckedTaskSandboxPolicy(config, &proposed, taskAgent(&proposed).name, *type, carry.kept,
				types.isInteractive(entries, typeName), false, &errorField);
			if (overrides.isNull && isPoolName(config, nextAgent))
			{
				auto error = validateModelOverrides(proposed.workspace, nextAgent, *type, carry.kept, false, &errorField);
				if (error.length)
					return DraftSelectionResult(error, errorField);
			}
			if (!overrides.isNull)
			{
				auto error = validateOverridesForTask(&proposed, carry.kept, task.draft, &errorField);
				if (error.length)
					return DraftSelectionResult(error, errorField);
			}

			auto notice = taskSelectionNotice(task.agentName != nextAgent ? switchNotice : null, carry.dropped);
			if (task.taskType != typeName || task.entryPoint != entryPoint
				|| task.agentName != nextAgent || task.overrides != carry.kept)
				commitTaskSelection(task, typeName, entryPoint, nextAgent, carry.kept);
			return DraftSelectionResult(null, null, notice);
		}
		catch (Exception e)
			return DraftSelectionResult(e.msg, errorField);
	}

	private void handleSetDraftSelectionMsg(WebSocketAdapter ws, WsMessage json)
	{
		if (json.agent_name !is null && !json.agent_name.length)
			return finishTaskWrite(ws, json, "Unknown agent: ", "agent");
		if (json.entry_point !is null && !json.entry_point.length)
			return finishTaskWrite(ws, json, "Unknown entry point: ", "entry_point");
		if (json.entry_point is null && !json.agent_name.length && json.selection_overrides.isNull)
			return finishTaskWrite(ws, json, "set_draft_selection requires a selection change");
		auto entry = json.entry_point is null ? Nullable!string.init : Nullable!string(json.entry_point);
		auto result = applyDraftSelection(json.tid in tasks, entry, json.agent_name, json.selection_overrides);
		finishTaskWrite(ws, json, result.error, result.errorField, result.notice);
	}

	private void handleSetTaskOverridesMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = tid in tasks;
		if (td is null)
			return finishTaskWrite(ws, json, "Task does not exist");

		auto changed = changedTaskOverrides(td.overrides, json.overrides);
		if (tid in liveModelWrites)
			return finishTaskWrite(ws, json, "A model change is already in progress",
				changed.length == 1 ? changed[0] : null);
		if (changed.length == 0)
			return finishTaskWrite(ws, json);

		void persist()
		{
			tasks[tid].overrides = json.overrides;
			persistence.setOverrides(tid, toJson(json.overrides));
			taskList.broadcastTaskUpdate(tid);
			finishTaskWrite(ws, json);
		}

		auto session = sessionForTask(tid);
		auto alive = session !is null && session.alive;
		string errorField;
		ModelChange change;
		try
		{
			if (alive)
			{
				auto agent = agentForTask(tid);
				auto error = validateLiveOverrideChange(changed, agent.supportsLiveModelChange,
					td.browserSubmissionInFlight,
					displayNameForDriver(agent.driver), &errorField);
				if (error.length > 0)
					return finishTaskWrite(ws, json, error, errorField);
			}

			ModelSpec next;
			auto error = validateOverridesForTask(td, json.overrides, td.draft, &errorField, &next);
			if (error.length > 0)
				return finishTaskWrite(ws, json, error, errorField);
			if (td.agentSessionId.length)
			{
				import std.algorithm : filter, startsWith;
				import std.array : array;

				auto isolationFields = changed.filter!(field => field.startsWith("isolate_")).array;
				if (isolationFields.length)
				{
					// The isolation controls render their field errors together.
					errorField = isolationFields[0];
					auto context = taskSessionRunner.taskNativeHistoryContext(td);
					context.isolation = TaskIsolationOverrides(json.overrides);
					error = validateHistoryProfile(tid, context, isolationFields);
					if (error.length)
						return finishTaskWrite(ws, json, error, errorField);
				}
			}
			if (alive)
			{
				import std.algorithm : canFind;

				auto modelChanged = changed.canFind("model_class");
				if (modelChanged)
					change.model = next.model;
				if (modelChanged || changed.canFind("effort"))
					change.effort = next.effort;
				assert(!change.model.isNull || !change.effort.isNull);
			}
		}
		catch (Exception e)
			return finishTaskWrite(ws, json, e.msg, errorField);

		if (!alive)
			return persist();

		liveModelWrites[tid] = true;
		void rejectSwitch(Exception e)
		{
			liveModelWrites.remove(tid);
			finishTaskWrite(ws, json, e.msg, changed.length == 1 ? changed[0] : null);
		}
		Promise!void switched;
		try
			switched = session.setModel(change);
		catch (Exception e)
			return rejectSwitch(e);
		switched.then(() {
			liveModelWrites.remove(tid);
			persist();
		}, &rejectSwitch).except(&failFast).ignoreResult();
	}

	private void validateSettingsWorkspace(string workspace)
	{
		import std.algorithm : canFind;
		enforce(workspace.length == 0 || config.workspaces.canFind!(ws => ws.name == workspace),
			"Unknown workspace: " ~ workspace);
	}

	private string validateOverridesForTask(const TaskData* td, TaskOverrides replacement,
		string description, string* errorField, ModelSpec* resolvedModel = null)
	{
		validateSettingsWorkspace(td.workspace);
		auto entryPoints = taskTypeCatalog.getEntryPointsForProject(td.projectPath);
		auto types = taskTypeCatalog.getTaskTypesForProject(td.projectPath);
		auto typeDef = types.byName(td.taskType);
		auto def = typeDef is null ? TaskTypeDef(name: td.taskType) : *typeDef;
		auto ep = entryPoints.byName(td.entryPoint);
		auto dirs = taskTypeCatalog.promptSearchPath(td.projectPath);
		auto selected = taskAgent(td);
		auto driver = selected.require().driver;
		auto error = validateTaskOverrides(config, td, selected.name, def, replacement,
			types.isInteractive(entryPoints, td.taskType), driver, (string field) {
				auto output = taskPathResolver.outputPath(td);
				if (field == "prompt_template")
				{
					auto source = resolvePromptSource(def, dirs,
						ep is null ? null : ep.prompt_template, replacement.prompt_template);
					renderPromptSource(def, description, source, output);
				}
				else
				{
					auto singletons = singletonsOfferedTo(types, entryPoints,
						taskTypeCatalog.singletonsForProject(td.projectPath), td.taskType);
					loadTaskTypeSystemPrompt(def, types, td.taskType, dirs,
						isUserFacingTask(types, entryPoints, td.taskType, td.parentTid),
						config.suggestions, output,
						singletons: singletons, sourceOverride: replacement.system_prompt_template);
				}
			}, errorField);
		if (error.length)
			return error;
		auto effortChanged = td.overrides.effort != replacement.effort;
		auto modelChanged = td.overrides.model_class != replacement.model_class;
		if (!effortChanged && !modelChanged && selected.name.state != TaskAgentState.unallocatedPool)
			return null;

		return validateModelOverrides(td.workspace, selected.name.stored, def, replacement,
			effortChanged, errorField, resolvedModel);
	}

	private string validateModelOverrides(string workspace, string agentName, const TaskTypeDef def,
		const TaskOverrides overrides, bool effortChanged,
		string* errorField, ModelSpec* resolvedModel = null)
	{
		import std.algorithm : canFind;

		const pool = isPoolName(config, agentName);
		ModelSpec agreed;
		foreach (index, member; agentMembers(config, agentName))
		{
			auto agent = tryAgentByName(member);
			assert(agent !is null);
			ModelSpec spec;
			try
				spec = TaskSessionRunner.resolveTaskModel(workspace, member, agent, def, overrides);
			catch (Exception e)
			{
				if (!pool)
					throw e;
				*errorField = "model_class";
				return "Pool member '" ~ member ~ "': " ~ e.msg;
			}
			auto levels = agent.effortLevels;
			auto validationEffort = agent.driver == AgentDriver.claude ? normalizeClaudeEffort(spec.effort) : spec.effort;
			if (spec.effort.length && levels.length && !levels.canFind(validationEffort))
			{
				auto invalidEffort = "Invalid effort '" ~ spec.effort ~ "'. Choose " ~ levels.join(", ") ~ ".";
				if (pool)
				{
					*errorField = "model_class";
					return "Pool member '" ~ member ~ "': " ~ invalidEffort;
				}
				*errorField = effortChanged ? "effort" : "model_class";
				return invalidEffort;
			}
			if (index == 0)
				agreed = spec;
			else if (agreed != spec)
				agreed = ModelSpec.init;
		}
		if (resolvedModel !is null)
			*resolvedModel = agreed;
		return null;
	}

	package(cydo.server) TaskSettingsDefaultsScope resolveSnapshotSettings(string[] dirs)
	{
		return (TaskTypeDef def, string edgeTemplate, bool interactive, string workspace,
			string agentName, string modelClass) {
			return resolveTaskSettingsDefaults(def, edgeTemplate, interactive, workspace,
				agentName, tryAgentByName(viewAgentName(config, agentName)), modelClass, dirs);
		};
	}

	package(cydo.server) TaskSettingsDefaults resolveTaskSettingsDefaults(TaskTypeDef def, string edgeTemplate,
		bool interactive, string workspace, string agentName, Agent agent, string modelClass, string[] dirs)
	{
		auto prompt = resolvePromptSource(def, dirs, edgeTemplate).text;
		auto role = resolveSystemPromptSource(def, dirs).text;
		return taskSettingsDefaults(config, workspace, agentName, def, interactive, modelClass,
			describeModelClass(agentName, agent, modelClass), prompt, role);
	}

	private ModelSpec describeModelClass(string agentName, Agent view, string modelClass)
	{
		enforce(view !is null, "Unknown configured agent: " ~ agentName);
		if (!isPoolName(config, agentName))
			return view.resolveModelSpec(modelClass);

		ModelSpec agreed;
		try
		{
			foreach (index, member; agentMembers(config, agentName))
			{
				auto spec = tryAgentByName(member).resolveModelSpec(modelClass);
				if (index == 0)
					agreed = spec;
				else if (agreed != spec)
					return ModelSpec.init;
			}
		}
		catch (Exception)
			return ModelSpec.init;
		return agreed;
	}

	private static TaskSettingsDefaults taskSettingsDefaults(ref CydoConfig config, string workspace,
		string agentName, const TaskTypeDef def, bool interactive, string modelClass, ModelSpec spec,
		string prompt, string role)
	{
		import std.conv : to;

		TaskSettingsDefaults result;
		agentName = viewAgentName(config, agentName);
		auto configured = resolveConfiguredAgent(config, agentName);
		result.model_class = modelClass is null ? "" : modelClass;
		result.model = spec.model is null ? "" : spec.model;
		result.effort = spec.effort is null ? "" : spec.effort;
		result.supports_effort = driverSupportsEffort(configured.driver);
		auto policy = resolveTaskSandboxPolicy(config, agentName, workspace, def,
			TaskOverrides.init, interactive);
		result.read_only = policy.readOnly;
		result.allow_native_subagents = def.allow_native_subagents;
		result.native_subagents_permitted = def.creatable_tasks.length == 0;
		result.unsandboxed_command_execution = to!string(policy.verdict);
		result.allow_privileged_overrides = resolveAllowPrivilegedTaskOverrides(config, agentName, workspace);

		SandboxConfig workspaceSandbox;
		foreach (ref candidate; config.workspaces)
			if (candidate.name == workspace)
			{
				workspaceSandbox = candidate.sandbox;
				break;
			}
		ResolvedSandbox isolation;
		resolveIsolationFlags(isolation, config.sandbox, configured.config.sandbox,
			workspaceSandbox, TaskIsolationOverrides.init);
		result.isolate_filesystem = isolation.isolate_filesystem;
		result.isolate_processes = isolation.isolate_processes;
		result.isolate_environment = isolation.isolate_environment;
		result.prompt_template = prompt is null ? "" : prompt;
		if (role !is null)
			result.system_prompt_template = role;
		return result;
	}

	private void handleRequestTaskSettingsMsg(WebSocketAdapter ws, WsMessage json)
	{
		try
		{
			auto td = json.tid in tasks;
			enforce(td !is null, "Task does not exist");
			auto agent = taskAgent(td).require();
			auto entryPoints = taskTypeCatalog.getEntryPointsForProject(td.projectPath);
			auto types = taskTypeCatalog.getTaskTypesForProject(td.projectPath);
			auto typeDef = types.byName(td.taskType);
			auto def = typeDef is null ? TaskTypeDef(name: td.taskType) : *typeDef;
			auto ep = entryPoints.byName(td.entryPoint);
			auto modelClass = resolveModelClass(def.model_class, td.workspace, td.agentName);
			auto defaults = resolveTaskSettingsDefaults(def, ep is null ? null : ep.prompt_template,
				types.isInteractive(entryPoints, td.taskType), td.workspace, td.agentName, agent, modelClass,
				taskTypeCatalog.promptSearchPath(td.projectPath));
			ws.send(Data(toJson(TaskSettingsMessage(tid: json.tid, agent_name: td.agentName, task_type: td.taskType,
				task_types: taskTypeChangeChoice(td), defaults: defaults, overrides: td.overrides)).representation));
		}
		catch (Exception e)
			ws.send(Data(toJson(ErrorMessage("error", e.msg, json.tid)).representation));
	}

	private void handleRequestTaskPromptsMsg(WebSocketAdapter ws, WsMessage json)
	{
		TaskPromptsMessage result;
		result.tid = json.tid;
		try
		{
			auto td = json.tid in tasks;
			enforce(td !is null, "Task does not exist");
			validateSettingsWorkspace(td.workspace);
			auto entryPoints = taskTypeCatalog.getEntryPointsForProject(td.projectPath);
			auto ep = entryPoints.byName(td.entryPoint);
			auto description = jsonParse!string(json.content.json);
			auto agent = taskAgent(td).require();
			auto typeDef = taskTypeCatalog.getTaskTypesForProject(td.projectPath).byName(td.taskType);
			string role;
			try
			{
				TaskTemplateSource roleSource;
				role = renderTaskRolePrompt(td, typeDef, td.overrides.system_prompt_template, &roleSource);
				if (roleSource.text !is null || roleSource.overrideField.length > 0)
					result.system_prompt_template = roleSource.text;
				if (role !is null)
					result.system_prompt = TaskPromptPreview.rendered(role);
			}
			catch (PrivilegedTaskOverrideRefusal)
				result.system_prompt = TaskPromptPreview.refused();
			catch (Exception e)
				result.system_prompt = TaskPromptPreview.diagnostic(e.msg);

			try
			{
				auto rendered = renderFirstMessageTemplate(td, typeDef, description,
					ep is null ? null : ep.prompt_template, &result.first_message_template);
				const embedsRole = !agent.supportsDeveloperPrompt;
				if (embedsRole && (result.system_prompt.outcome == TaskPromptOutcome.refused
					|| result.system_prompt.outcome == TaskPromptOutcome.diagnostic))
					result.first_message = TaskPromptPreview.diagnostic("The embedded role is unavailable. See the System prompt tab.");
				else
				{
					ContentBlock[] firstMessage;
					string metadata;
					frameSessionStartMessage(td, typeDef, [ContentBlock("text", description)],
						description, rendered, embedsRole ? role : null, firstMessage, metadata, true);
					auto first = extractContentText(firstMessage);
					result.first_message = TaskPromptPreview.rendered(first is null ? "" : first);
				}
			}
			catch (PrivilegedTaskOverrideRefusal)
				result.first_message = TaskPromptPreview.refused();
			catch (Exception e)
				result.first_message = TaskPromptPreview.diagnostic(e.msg);
		}
		catch (Exception e)
		{
			auto failure = TaskPromptPreview.diagnostic(e.msg);
			result.first_message = failure;
			result.system_prompt = failure;
		}
		ws.send(Data(toJson(result).representation));
	}

	private void finishTaskWrite(WebSocketAdapter ws, WsMessage json, string error = null,
		string errorField = null, string notice = null)
	{
		if (json.correlation_id.length)
			clientHub.sendTo(ws, Data(toJson(TaskWriteResultMessage(
				"task_write_result", json.tid, json.correlation_id, error, errorField, notice)).representation));
	}

	private void handleSetEntryPointMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = tid in tasks;
		if (tid < 0 || td is null)
			return finishTaskWrite(ws, json, "Task does not exist");
		if (!isUnstartedDraft(td))
		{
			if (json.entry_point.length == 0)
				return finishTaskWrite(ws, json, "Unknown entry point: ");
			if (td.entryPoint == json.entry_point)
				return finishTaskWrite(ws, json);
			if (td.firstSubmissionAccepted)
				return finishTaskWrite(ws, json, "The entry point is fixed once the task has started; change its type instead");
			if (taskRunning(*td))
				return finishTaskWrite(ws, json, "End the task to change entry point");
		}
		auto result = applyDraftSelection(td, Nullable!string(json.entry_point), null, Nullable!TaskOverrides.init);
		finishTaskWrite(ws, json, result.error, result.errorField, result.notice);
	}

	package(cydo.server) void handleSetAgentNameMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = tid in tasks;
		if (tid < 0 || td is null)
			return finishTaskWrite(ws, json, "Task does not exist");
		if (json.agent_name.length == 0)
			return finishTaskWrite(ws, json, "Unknown agent: ");
		const pool = isPoolName(config, json.agent_name);
		if (pool && td.agentBound)
			return finishTaskWrite(ws, json,
				"Pick a concrete agent; this task's history lives in one profile.", "agent");
		if (td.agentName != json.agent_name && taskRunning(*td))
			return finishTaskWrite(ws, json, "End the task to change agent");
		if (!isSelectableAgentName(config, json.agent_name))
			return finishTaskWrite(ws, json, "Unknown agent: " ~ json.agent_name, "agent");
		if (isUnstartedDraft(td))
		{
			auto result = applyDraftSelection(td, Nullable!string.init, json.agent_name, Nullable!TaskOverrides.init);
			return finishTaskWrite(ws, json, result.error, result.errorField, result.notice);
		}
		try
		{
			auto type = taskTypeCatalog.getTaskTypesForProject(td.projectPath).byName(td.taskType);
			enforce(type !is null, "Unknown task type: " ~ td.taskType);
			resolveTaskAgentPolicy(config, type, td.workspace).requireAllowed(json.agent_name);
			if (td.agentName == json.agent_name)
				return finishTaskWrite(ws, json);
			auto error = validateAgentChange(td, json.agent_name);
			if (error.length)
				return finishTaskWrite(ws, json, error, "agent");
			validateStoredTemplateOverrides(td, td.overrides, !td.firstSubmissionAccepted, json.agent_name);
			if (pool)
			{
				string errorField;
				error = validateModelOverrides(td.workspace, json.agent_name, *type, td.overrides, false, &errorField);
				if (error.length)
					return finishTaskWrite(ws, json, error, errorField);
			}
		}
		catch (Exception e)
			return finishTaskWrite(ws, json, e.msg, "agent");
		commitTaskSelection(td, td.taskType, td.entryPoint, json.agent_name, td.overrides);
		finishTaskWrite(ws, json);
	}

	private string validateAgentChange(const TaskData* td, string newName)
	{
		auto selected = taskAgent(td);
		if (!td.agentBound && (td.status == TaskStatus.pending
			|| selected.name.state == TaskAgentState.unconfigured))
			return null;
		if (selected.agent is null)
			return "Agent '" ~ td.agentName
				~ "' is no longer configured; CyDo can't tell which driver this task's history needs";
		auto current = selected.require().driver;
		auto candidate = resolveConfiguredAgent(config, viewAgentName(config, newName)).driver;
		if (current != candidate)
			return format!"This task uses the %s driver; agent '%s' uses %s. A started task can only move to an agent with the same driver."(
				current, newName, candidate);
		if (td.agentSessionId.length == 0)
			return null;
		auto context = taskSessionRunner.taskNativeHistoryContext(td);
		context.agentName = newName;
		return validateHistoryProfile(td.tid, context);
	}

	private string validateHistoryProfile(int tid, ConfiguredNativeHistoryContext context,
		string[] isolationFields = null)
	{
		auto resolution = resolveTaskHistory(tid);
		if (resolution.kind == TaskHistoryResolutionKind.unavailable)
			return resolution.requireUnavailable().detail;
		auto access = resolution.requireAccess();
		auto candidate = tryAgentByName(context.agentName);
		assert(candidate !is null);
		auto resolved = resolveNativeHistoryContext(config, candidate, context, agentScopeHost_, runtimeBase, &nativeHistoryEnv);
		if (!resolved.profile.sameHistory(access.profile))
		{
			string explanation;
			if (isolationFields.length)
			{
				import std.algorithm : map;
				import std.range : take;
				import std.uni : toLower;

				auto labels = isolationFields.map!(field => taskOverrideLabel(field).toLower);
				auto settings = isolationFields.length == 1
					? labels.front
					: labels.take(isolationFields.length - 1).join(", ") ~ " and " ~ labels.back;
				explanation = "Changing " ~ settings ~ " would make the agent look for native history in a different location.";
			}
			else
				explanation = format!"Agent '%s' keeps native history in a different location."(context.agentName);
			return format!"%s\nProposed location: %s\nSession location: %s"(
				explanation, resolved.profile.root, access.profile.root);
		}
		if (!access.isDriverServed && candidate !is access.agent)
			candidate.registerHistoryPath(access.sessionId, access.path, resolved.profile);
		return null;
	}

	private string taskTypeLoadRefusal(string projectPath)
	{
		if (!taskTypeCatalog.hasTaskTypes(projectPath))
			return "Task types for this project failed to load: " ~ taskTypeCatalog.loadError(projectPath);
		return null;
	}

	// Correlated browser creates report validation through the submission receipt.
	private void rejectBrowserTaskCreation(WebSocketAdapter ws, string correlationId, string reason, string errorField = null)
	{
		if (correlationId.length == 0)
			clientHub.sendTo(ws, Data(toJson(ErrorMessage("error", reason)).representation));
		else
			sendBrowserSubmissionRejected(ws, correlationId, -1,
				BrowserSubmissionRejectionKind.validation, reason, errorField: errorField);
	}

	package(cydo.server) void handleCreateTaskMsg(WebSocketAdapter ws, WsMessage json)
	{
		string projectPath;
		if (json.project_path.length > 0)
		{
			try
				projectPath = canonicalProjectPath(json.project_path);
			catch (Exception)
			{
				auto reason = "Project path must be an existing directory";
				rejectBrowserTaskCreation(ws, json.correlation_id, reason);
				return;
			}
		}
		if (auto refusal = taskCreationRefusal(json.workspace, projectPath))
		{
			rejectBrowserTaskCreation(ws, json.correlation_id, refusal);
			return;
		}

		// Top-level user task creation must always come through a concrete entry point.
		// Internal tasks (subtasks, continuations, imports) are created through other paths.
		if (json.entry_point.length == 0)
		{
			auto reason = "Top-level task creation requires an entry point";
			rejectBrowserTaskCreation(ws, json.correlation_id, reason);
			return;
		}
		auto ep = validateBrowserEntryPoint(ws, projectPath, json.entry_point, json.correlation_id);
		if (ep is null)
			return;

		ContentBlock[] blocks;
		if (json.content.json !is null)
			blocks = jsonParse!(ContentBlock[])(json.content.json);
		if (blocks.length > 0 && !validateBrowserMessageNonce(ws, json.correlation_id, -1))
			return;
		foreach (ref block; blocks)
		{
			if (block.type != "image" && block.type != "draft_image")
				continue;
			auto reason = block.type == "image"
				? "inline images are not supported"
				: "draft images can only be sent in a message";
			sendBrowserSubmissionRejected(ws, json.correlation_id, -1,
				BrowserSubmissionRejectionKind.attachment_rejected, reason, 0);
			return;
		}
		createBrowserTask(ws, json, projectPath, ep, blocks);
	}

	private const(UserEntryPointDef)* validateBrowserEntryPoint(WebSocketAdapter ws,
		string projectPath, string entryPoint, string correlationId)
	{
		if (auto refusal = taskTypeLoadRefusal(projectPath))
		{
			rejectBrowserTaskCreation(ws, correlationId, refusal);
			return null;
		}
		auto ep = taskTypeCatalog.getEntryPointsForProject(projectPath).byName(entryPoint);
		if (ep !is null && !ep.system)
			return ep;

		auto reason = "Unknown entry point: " ~ entryPoint;
		rejectBrowserTaskCreation(ws, correlationId, reason);
		return null;
	}

	package(cydo.server) enum outsideWorkspaceReason =
		"Tasks cannot be started for projects outside their configured workspace. Add or update a workspace in config.yaml.";

	package(cydo.server) string taskCreationRefusal(string workspace, string projectPath)
	{
		foreach (ref configured; config.workspaces)
			if (configured.name == workspace && workspace.length > 0)
				return projectPath.length == 0 || TaskPathResolver.pathIsUnderRoot(projectPath, configured.root)
					? null : outsideWorkspaceReason;
		return outsideWorkspaceReason;
	}

	private string unresolvedProjectRefusal(string projectPath)
	{
		foreach (ref configured; config.workspaces)
			if (TaskPathResolver.pathIsUnderRoot(projectPath, configured.root))
				return null;
		return outsideWorkspaceReason;
	}

	/// Import offers gain a workspace on promotion; other tasks keep their stored workspace.
	package(cydo.server) string taskLaunchRefusal(ref const TaskData td)
	{
		if (td.status == TaskStatus.importable)
			return taskLaunchAvailability(td).importDestinations.get.length == 0 ? outsideWorkspaceReason : null;
		return taskCreationRefusal(td.workspace, td.projectPath);
	}

	package(cydo.server) TaskLaunchAvailability taskLaunchAvailability(ref const TaskData td, bool logRefusals = false,
		scope const(NativeSessionOwners)* owners = null)
	{
		if (td.status != TaskStatus.importable)
			return TaskLaunchAvailability(taskLaunchRefusal(td) !is null);
		if (importOfferOwner(td, owners))
			return TaskLaunchAvailability(false, Nullable!(string[])(null), ImportUnavailableReason.owned);
		string[] destinations;
		bool covered;
		bool onlyProfileMismatches = true;
		foreach (ref workspace; config.workspaces)
		{
			ImportPreparation prepared;
			if (auto refusal = importWorkspaceRefusal(td, workspace.name, 0, prepared))
			{
				if (logRefusals)
					tracef("Import offer %d is ineligible for workspace '%s': %s", td.tid, workspace.name, refusal);
				if (prepared.covered)
				{
					covered = true;
					onlyProfileMismatches &= prepared.profileMismatchOnly;
				}
			}
			else
				destinations ~= workspace.name;
		}
		ImportUnavailableReason reason;
		if (destinations.length == 0)
			reason = !covered ? ImportUnavailableReason.uncovered
				: onlyProfileMismatches ? ImportUnavailableReason.profile_mismatch_only : ImportUnavailableReason.other;
		return TaskLaunchAvailability(false, Nullable!(string[])(destinations), reason);
	}

	private void createBrowserTask(WebSocketAdapter ws, WsMessage json, string projectPath,
		const UserEntryPointDef* ep, ContentBlock[] blocks)
	{
		string agentName;
		string title;
		auto error = validateUserTitle(json.title, true, title);
		string errorField = error.length ? "title" : null;
		if (error.length == 0)
		{
			try
			{
				validateSettingsWorkspace(json.workspace);
				errorField = "agent";
				auto type = taskTypeCatalog.getTaskTypesForProject(projectPath).byName(ep.resolvedType);
				assert(type !is null);
				auto policy = resolveTaskAgentPolicy(config, type, json.workspace);
				if (json.agent_name !is null)
				{
					agentName = json.agent_name;
					enforce(isSelectableAgentName(config, agentName), "Unknown configured agent: " ~ agentName);
					policy.requireAllowed(agentName);
				}
				else
					agentName = policy.entryDefault(config, ep.name);
				errorField = null;
				if (json.overrides != TaskOverrides.init || isPoolName(config, agentName))
				{
					enum validationOnlyTid = 1;
					auto proposed = TaskData(validationOnlyTid, json.workspace, projectPath);
					proposed.agentName = agentName;
					proposed.entryPoint = ep.name;
					proposed.taskType = ep.resolvedType;
					error = validateOverridesForTask(&proposed, json.overrides, extractContentText(blocks), &errorField);
				}
			}
			catch (Exception e)
				error = e.msg;
		}
		if (error.length > 0)
		{
			rejectBrowserTaskCreation(ws, json.correlation_id, error, errorField);
			return;
		}

		auto tid = createEntryPointTask(json.workspace, projectPath, agentName, ep);
		auto td = &tasks[tid];
		td.title = title;
		td.overrides = json.overrides;
		if (title.length > 0)
			persistence.setTitle(tid, title);
		if (json.overrides != TaskOverrides.init)
			persistence.setOverrides(tid, toJson(json.overrides));
		const nonce = json.correlation_id;
		const lineage = td.history.lineage;
		if (blocks.length > 0)
			td.inFlightUiNonceLineage[nonce] = lineage;
		// Send task_created only to the requesting client (unicast) so that
		// parallel test workers don't steal each other's task IDs.
		clientHub.sendTo(ws, Data(taskList.encodeTaskCreated(TaskCreatedMessage("task_created", tid,
			json.workspace, projectPath, 0, "", json.correlation_id, td.agentName)).representation));
		unicastFocusHint(ws, 0, tid);
		// Broadcast updated task state so all other clients see the new task.
		taskList.broadcastTaskUpdate(tid);

		// The initial replay subscribes the origin before the atomic send.
		if (blocks.length > 0)
		{
			handleRequestHistory(ws, RequestHistory(tid: tid));
			if (!requireSubmissionSubscription(ws, &tasks[tid], nonce))
			{
				releaseUiNonceLease(&tasks[tid], nonce, lineage);
				return;
			}
			submitInitialMessage(tid, blocks, MessageSource.user, nonce, (Exception failure) {
				auto kind = submissionRejectionKind(failure);
				auto reason = browserSubmissionRejectionReason(failure);
				releaseUiNonceLease(&tasks[tid], nonce, lineage, kind, reason);
				sendBrowserSubmissionRejected(ws, nonce, tid, kind, reason);
			}, ws).then((SubmissionOutcome outcome) {
				if (outcome.rejection is null)
					releaseUiNonceLease(&tasks[tid], nonce, lineage);
			}).ignoreResult();
		}
	}

	/// Create a top-level task at an entry point. It has no session until it
	/// is sent its first message.
	package(cydo.server) int createEntryPointTask(string workspace, string projectPath, string agentName,
		const UserEntryPointDef* ep)
	{
		auto tid = createTask(workspace, projectPath, agentName, ep.name);
		// Call getTaskTypesForProject() after getEntryPointsForProject() so the cache is populated.
		auto taskTypes = taskTypeCatalog.getTaskTypesForProject(projectPath);
		persistence.setEntryPoint(tid, ep.name);
		tasks[tid].taskType = ep.resolvedType;
		if (taskTypes.byName(ep.resolvedType) !is null)
			persistence.setTaskType(tid, ep.resolvedType);
		return tid;
	}

	package(cydo.server) int createUserTask(UserTaskSpec spec)
	{
		auto ep = taskTypeCatalog.getEntryPointsForProject(spec.projectPath).byName(spec.entryPoint);
		assert(ep !is null && !ep.system, "CreateTask target must be a user entry point");

		auto type = taskTypeCatalog.getTaskTypesForProject(spec.projectPath).byName(ep.resolvedType);
		assert(type !is null);
		auto agent = resolveTaskAgentPolicy(config, type, spec.workspace).entryDefault(config, ep.name);
		validateNewTaskPoolModel(spec.workspace, agent, *type);
		auto tid = createEntryPointTask(spec.workspace, spec.projectPath, agent, ep);
		auto task = &tasks[tid];
		task.title = spec.title;
		task.creatorTid = spec.creatorTid;
		task.draft = spec.draft;
		persistence.setTitle(tid, spec.title);
		persistence.setCreatorTid(tid, spec.creatorTid);
		persistence.setDraft(tid, spec.draft);
		logDraftWrite(tid, task.status, "create-task-seed", "", spec.draft);
		taskList.broadcastTaskCreated(TaskCreatedMessage("task_created", tid, spec.workspace,
			spec.projectPath, 0, ""));
		taskList.broadcastTaskUpdate(tid);
		return tid;
	}

	package(cydo.server) Promise!SubmissionOutcome startUserTask(int tid, string prompt)
	{
		return submitInitialMessage(tid, [ContentBlock("text", prompt)], MessageSource.harness);
	}

	/// Find the newest available singleton in the caller's project and workspace.
	package(cydo.server) int findExistingSingleton(int callerTid, string name)
	{
		auto caller = &tasks[callerTid];
		int found;
		foreach (tid, ref td; tasks)
			if (tid > found && td.parentTid <= 0 && td.entryPoint == name
				&& td.projectPath == caller.projectPath && td.workspace == caller.workspace
				&& !td.archived && !td.archiving && td.status != TaskStatus.importable)
				found = tid;
		return found;
	}

	package(cydo.server) Promise!int singletonForTask(int callerTid, string name)
	{
		if (auto found = findExistingSingleton(callerTid, name))
			return resolve(found);
		auto caller = &tasks[callerTid];
		if (auto refusal = taskCreationRefusal(caller.workspace, caller.projectPath))
			return reject!int(new Exception(refusal));

		auto singleton = taskTypeCatalog.singletonsForProject(caller.projectPath).byName(name);
		assert(singleton !is null, "Request target must be an enabled singleton");
		auto ep = taskTypeCatalog.getEntryPointsForProject(caller.projectPath).byName(name);

		auto typeDef = taskTypeCatalog.getTaskTypesForProject(caller.projectPath)
			.byName(ep.resolvedType);
		if (typeDef is null)
			assert(false, "Singleton entry point '" ~ ep.name
				~ "' has unknown task type '" ~ ep.resolvedType ~ "'");
		auto workspace = caller.workspace;
		auto projectPath = caller.projectPath;
		// A singleton serves every task in its workspace, so it is nobody's
		// child: its `parent_agent_type` is the workspace's default agent.
		string agentName, prompt;
		try
		{
			agentName = resolveTaskAgentPolicy(config, typeDef, workspace).entryDefault(config, ep.name);
			validateNewTaskPoolModel(workspace, agentName, *typeDef);
			prompt = readPromptFile("prompts/singleton_started_by_request.md", projectPath, null);
		}
		catch (Exception e)
			return reject!int(e);
		// `caller` dangles from here on: creating a task grows `tasks`.
		auto tid = createEntryPointTask(workspace, projectPath, agentName, ep);
		tasks[tid].title = singleton.title;
		persistence.setTitle(tid, tasks[tid].title);
		taskList.broadcastTaskCreated(TaskCreatedMessage("task_created", tid, workspace,
			projectPath, 0, ""));
		taskList.broadcastTaskUpdate(tid);
		return submitInitialMessage(tid, [ContentBlock("text", prompt)],
			MessageSource.harness).then((SubmissionOutcome outcome) {
				enforce(outcome.rejection is null, format!"Could not start singleton %s (task %d): %s"(
					name, tid, tasks[tid].error));
				return tid;
			});
	}

	/// Start a new top-level task's session with its first message: `blocks`,
	/// wrapped in the prompt of the task's entry point. Record any failure
	/// on the task before propagating it to the caller.
	package(cydo.server) Promise!SubmissionOutcome submitInitialMessage(int tid, ContentBlock[] blocks, MessageSource source,
		string browserNonce = null, void delegate(Exception) onRejected = null,
		WebSocketAdapter submitter = null)
	{
		bool reported;
		void rejectInitialSubmission(Exception e)
		{
			reported = true;
			auto failed = tid in tasks;
			assert(failed !is null,
				"Initial message submission task disappeared");
			// TaskSessionRunner already owns a failed launch and its diagnostic.
			if (cast(TaskAgentUnavailable) e)
			{
				if (failed.agentBound || taskAlive(tid)
					|| (browserNonce.length > 0 && failed.status != TaskStatus.failed))
					reportUnavailableTaskAgent(tid, "Failed to submit initial message", e.msg);
			}
			else if (!cast(SessionSubmissionCancelled) e && failed.status != TaskStatus.failed
				&& !(source == MessageSource.user && cast(PrivilegedTaskOverrideRefusal) e))
			{
				assert(failed.status == TaskStatus.pending || failed.status == TaskStatus.active,
					"Initial message submission failed outside a pending or active task");
				failed.error = e.msg;
				failed.resultText = e.msg;
				transitionTask(tid, failed.status, TaskStatus.failed,
					TaskNotificationChange.preserve);
				historyPipeline.appendTaskDiagnostic(tid,
					"Failed to submit initial message", e.msg);
				workflowTools.recordChildTerminal(tid);
				taskList.broadcastTaskUpdate(tid);
			}
			if (onRejected !is null)
				onRejected(e);
		}

		auto td = &tasks[tid];
		auto textContent = extractContentText(blocks);
		ContentBlock[] messageToSend;
		string msgMeta;
		SubmissionOutcome preparation;
		try
			preparation = prepareTaskLaunchPrompt(tid, {
				if (source == MessageSource.user)
					taskSessionRunner.preflightRetryableTaskLaunch(tid);
				auto ep = taskTypeCatalog.getEntryPointsForProject(td.projectPath).byName(td.entryPoint);
				auto epTemplate = ep is null ? null : ep.prompt_template;
				renderSessionStartMessage(td, blocks, textContent, epTemplate, messageToSend, msgMeta);
			});
		catch (Exception e)
		{
			errorf("Failed to prepare prompt for task %d: %s", tid, e.toString());
			preparation = SubmissionOutcome(e);
		}
		if (preparation.rejection !is null)
		{
			rejectInitialSubmission(preparation.rejection);
			return resolve(preparation);
		}
		void commitAcceptedInitialSubmission(TaskData* accepted)
		{
			if (source == MessageSource.user || !accepted.firstSubmissionAccepted)
				recordAcceptedDescription(accepted, textContent);
			if (accepted.title.length == 0 && textContent.length > 0)
			{
				accepted.title = truncateTitle(textContent, 80);
				persistence.setTitle(tid, accepted.title);
				broadcastTitleUpdate(tid, accepted.title);
				derivedTextJobs.generateTitle(tid, textContent);
			}
		}
		try
			materializePendingTask(tid);
		catch (WorktreePreparationFailure e)
		{
			rejectInitialSubmission(e);
			return resolve(SubmissionOutcome(e));
		}
		auto claim = taskSessionRunner.claimTurn(tid, TurnPurpose.mainWork);
		return submitThroughWake((int wakeTid, TaskWakeWrite write) =>
			taskSessionRunner.wakeSession(wakeTid, write,
				onRejected: (Exception e) {
					if (cast(SessionSubmissionCancelled) e || cast(TaskWakeFailed) e)
						rejectInitialSubmission(e);
				}),
			tid, (AgentSession target) {
			return sendTaskMessage(tid, target, claim, messageToSend, blocks, msgMeta,
				browserNonce, true, &commitAcceptedInitialSubmission, source, browserNonce.length > 0, submitter);
		}).then((SubmissionOutcome outcome) {
			if (outcome.rejection !is null && !reported)
				rejectInitialSubmission(outcome.rejection);
			taskSessionRunner.settleClaim(tid, claim, outcome);
			return outcome;
		}).except((Exception e) {
			failFast(e);
			return new Promise!SubmissionOutcome;
		});
	}

	package(cydo.server) void validateNewTaskPoolModel(string workspace, string agentName, const TaskTypeDef destination)
	{
		if (isPoolName(config, agentName))
		{
			string errorField;
			auto error = validateModelOverrides(workspace, agentName, destination, TaskOverrides.init, false, &errorField);
			enforce(!error.length, error);
		}
	}

	package(cydo.server) void validateContinuationLaunch(const TaskData* task, const TaskTypeDef destination,
		const TaskOverrides overrides)
	{
		if (overrides != TaskOverrides.init)
		{
			auto types = taskTypeCatalog.getTaskTypesForProject(task.projectPath);
			auto entries = taskTypeCatalog.getEntryPointsForProject(task.projectPath);
			// Carry has already checked the stored template before parsing it.
			resolveCheckedTaskSandboxPolicy(config, task, taskAgent(task).name, destination, overrides,
				types.isInteractive(entries, destination.name), false);
		}
		if (isPoolName(config, task.agentName))
		{
			string errorField;
			auto error = validateModelOverrides(task.workspace, task.agentName, destination, overrides, false, &errorField);
			enforce(!error.length, error);
		}
	}

	package(cydo.server) void validateStoredTemplateOverrides(const TaskData* td, const TaskOverrides overrides, bool usesPromptTemplate)
	{
		validateStoredTemplateOverrides(td, overrides, usesPromptTemplate, taskAgent(td).name.require());
	}

	private void validateStoredTemplateOverrides(const TaskData* td, const TaskOverrides overrides,
		bool usesPromptTemplate, string candidate, string* errorField = null)
	{
		validateTemplateOverrides(overrides, usesPromptTemplate, candidate, td.workspace,
			resolveAllowPrivilegedTaskOverrides(config, viewAgentName(config, candidate), td.workspace), errorField);
	}

	private static void validateTemplateOverrides(const TaskOverrides overrides, bool usesPromptTemplate,
		string agentName, string workspace, lazy bool allowed, string* errorField = null)
	{
		auto error = privilegedTaskOverrideError(overrides, agentName, workspace, allowed,
			usesPromptTemplate: usesPromptTemplate, errorField: errorField);
		if (error !is null)
			throw new PrivilegedTaskOverrideRefusal(error);
	}

	private string renderFirstMessageTemplate(TaskData* td, TaskTypeDef* typeDef,
		string textContent, string epTemplate, string* templateText = null)
	{
		validateStoredTemplateOverrides(td, TaskOverrides(prompt_template: td.overrides.prompt_template), true);
		if (typeDef is null && td.overrides.prompt_template.isNull)
			return textContent;
		auto def = typeDef is null ? TaskTypeDef(name: td.taskType) : *typeDef;
		auto source = resolvePromptSource(def, taskTypeCatalog.promptSearchPath(td.projectPath),
			epTemplate, td.overrides.prompt_template);
		if (templateText !is null && source.text !is null)
			*templateText = source.text;
		return renderPromptSource(def, textContent, source, taskPathResolver.outputPath(td));
	}

	package(cydo.server) void renderSessionStartMessage(TaskData* td, ContentBlock[] blocks,
		string textContent, string epTemplate, out ContentBlock[] messageToSend,
		out string msgMeta)
	{
		auto typeDef = taskTypeCatalog.getTaskTypesForProject(td.projectPath).byName(td.taskType);
		auto rendered = renderFirstMessageTemplate(td, typeDef, textContent, epTemplate);
		auto role = taskSystemPromptForMessage(td, typeDef, td.overrides.system_prompt_template);
		frameSessionStartMessage(td, typeDef, blocks, textContent, rendered, role, messageToSend, msgMeta);
	}

	private void frameSessionStartMessage(TaskData* td, TaskTypeDef* typeDef,
		ContentBlock[] blocks, string textContent, string rendered, string rolePrompt,
		out ContentBlock[] messageToSend, out string msgMeta, bool preview = false)
	{
		import std.algorithm : filter;
		import std.array : array;

		messageToSend = blocks;
		if (typeDef is null && td.overrides.prompt_template.isNull && rolePrompt.length == 0)
			return;

		auto dirs = taskTypeCatalog.promptSearchPath(td.projectPath);
		auto memory = preview ? readProjectMemory(typeDef, td.repoPath, dirs)
			: loadProjectMemory(typeDef, td.repoPath, dirs);
		rendered = prependTaskFraming(rendered, rolePrompt, memory);
		auto sessionStartMsgName = td.entryPoint.length > 0 ? td.entryPoint : td.taskType;
		auto subject = sessionStartSubject(sessionStartMsgName);
		// Preserve image blocks alongside the rendered text prompt.
		messageToSend = ContentBlock("text", wrapKnownSystemMessage(config.system_keyword,
			KnownSystemMessageKind.sessionStart, rendered, subject))
			~ blocks.filter!(b => b.type == "image").array;
		msgMeta = systemMessageNormalizer.buildKnownSystemMessageMeta(
			KnownSystemMessageKind.sessionStart, subject,
			["task_description": textContent], "task_description");
	}

	package(cydo.server) void handleRequestHistory(WebSocketAdapter ws, RequestHistory json)
	{
		if (json.max_events < 0 || json.start_before < 0)
		{
			historyPipeline.rejectHistoryRequest(ws, json.tid,
				json.max_events < 0 ? "History max_events must be non-negative"
					: "History start_before must be non-negative");
			return;
		}

		historyPipeline.handleRequestHistory(ws, json.tid, cast(size_t) json.max_events, cast(size_t) json.start_before,
			(ref TaskData td) {
			if (td.history.isDriverServed)
				return Nullable!HistoryAccess(resolveImportPreview(td, json.workspace));
			requireUnownedImportPreview(td);
			return Nullable!HistoryAccess.init;
		});
	}

	package(cydo.server) void sendHistoryReplaySupplementalState(WebSocketAdapter ws, int tid)
	{
		import ae.utils.json : toJson;

		auto td = tid in tasks;
		assert(td !is null, format!"History replay tail requested for missing task %d"(tid));

		if (td.processing && td.hasLastSessionStatus)
		{
			ws.send(Data(toJson(TaskEventEnvelope(tid, td.lastSessionStatusTs,
				JSONFragment(td.lastSessionStatus))).representation));
		}

		if (td.turnWorkingTs != 0)
		{
			import cydo.protocol : TurnWorkingEvent;
			ws.send(Data(toJson(TaskEventEnvelope(tid, td.turnWorkingTs,
				JSONFragment(toJson(TurnWorkingEvent())))).representation));
		}

		if (td.lastSuggestions.items.length > 0)
			ws.send(Data(toJson(SuggestionsUpdateMessage("suggestions_update", tid,
				td.lastSuggestions.items, td.lastSuggestions.traceId)).representation));

		workflowTools.replayPendingClientPrompts(tid, (string payload) {
			ws.send(Data(payload.representation));
		});
	}

	package(cydo.server) void onHistorySubscribed(int tid)
	{
		if (tasks[tid].resource.isVirtual)
			return;
		try
			derivedTextJobs.onHistorySubscribed(tid);
		catch (Exception e)
			warningf("Error generating suggestions on subscribe: %s", e.msg);
	}

	@JSONPartial package(cydo.server) static struct HistoryBroadcastProbe
	{
		string type;
		@JSONOptional string item_type;
		@JSONOptional bool is_replay;
		@JSONOptional bool is_meta;
		mixin MessageTextFields;
		@JSONOptional string correlation_id;
		@JSONOptional string uuid;
		@JSONOptional string status;
		@JSONOptional string body;
	}

	package(cydo.server) HistoryBroadcastPlan planHistoryBroadcast(int tid, TranslatedEvent ev)
	{
		HistoryBroadcastPlan plan;
		plan.currentEvent = ev;

		auto td = tid in tasks;
		if (td is null)
			return plan;

		auto probe = translatedEventAs!HistoryBroadcastProbe(ev.translated);
		if (isCompactionReminderEchoEvent(probe))
			td.compactionReminderInFlight = true;
		auto shouldSendCompactionReminder =
			isCompactionReminderTriggerRaw(ev.raw)
			|| isCompactionReminderTriggerEvent(probe);
		if (shouldSendCompactionReminder)
			maybeSendCompactionReminderSteering(tid);

		// Queue-operation records live in the session file, not the agent's
		// stdout; any that appear in a translated event stream (pre-2.1.2xx
		// CLIs) are simply consumed.
		if (isQueueOperationType(probe.type))
		{
			plan.consumeCurrent = true;
			return plan;
		}

		if (isCompactionReminderSteerFailureEvent(probe))
			td.compactionReminderInFlight = false;

		if (probe.type == "item/started" && probe.item_type == "user_message"
			&& !probe.is_meta && !probe.pending)
		{
			NativeSubmissionObservation local;
			try
				local = td.observeNativeStdout(probe.uuid, td.history.generation);
			catch (SendOrderingViolation e)
			{
				local = e.observation;
				reportSendOrderingViolation(tid, e);
			}
			if (local.found)
			{
				plan.localUserProvenance = LocalUserProvenance.registeredLocal;
				if (local.correlationId.length > 0)
					plan.currentEvent.translated = plan.currentEvent.translated[0 .. $ - 1]
						~ `,"correlation_id":` ~ toJson(local.correlationId) ~ `}`;
			}
			string browserNonce;
			if (local.browserOriginated)
				browserNonce = local.correlationId;
			if (!probe.is_replay && probe.correlation_id.length > 0
				&& td.consumeAppServerAcceptedCorrelation(probe.correlation_id, td.history.generation))
				browserNonce = probe.correlation_id;
			if (browserNonce.length > 0)
				plan.currentEvent.translated = plan.currentEvent.translated[0 .. $ - 1]
					~ `,"browser_nonce":` ~ toJson(browserNonce) ~ `}`;
		}

		return plan;
	}

	private void reportSendOrderingViolation(int tid, SendOrderingViolation e)
	{
		errorf("Send ordering violation: %s", e.msg);
		historyPipeline.appendTaskDiagnostic(tid, "Send ordering violation", e.msg);
	}

	/// Refusal text for a task whose native undo forbids delivery, or
	/// null when delivery is allowed. Callers report it in their own idiom:
	/// the entry guard sends it to task subscribers, while the delivery funnel
	/// rejects the submission promise.
	private string nativeUndoDeliveryRefusal(TaskData* td)
	{
		if (!td.nativeUndoBlocksDelivery)
			return null;
		final switch (td.nativeUndoState)
		{
			case NativeUndoState.idle:
				assert(false, "idle native undo state cannot block delivery");
			case NativeUndoState.backingUp:
			case NativeUndoState.inFlight:
				return "Native undo is in progress and this message was not sent";
			case NativeUndoState.unverified:
				return "The agent may already have changed or lost history; sends are blocked only in this running CyDo process and this message was not sent";
		}
	}

	private void removeUnobservedNativeSubmissionReservation(TaskData* td,
		string nativeUuid, ulong generation)
	{
		td.cancelUnobservedNativeSubmission(nativeUuid, generation);
	}

	/// A person overrules the auto mode classifier's denial of a tool call:
	/// tell the agent it may retry exactly that call. `content` holds the
	/// call (`{"tool_name":…,"input":…}`).
	package(cydo.server) void handleApproveRetryMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		auto call = jsonParse!DeniedCall(json.content.json);
		auto command = jsonParse!RetryCommandInput(call.input.json).command;
		auto text = readPromptFile("prompts/approve_and_retry.md", tasks[tid].projectPath, [
			"tool_name": call.tool_name,
			"noun": command.length > 0 ? "command" : "call",
			"quoted": command.length > 0 ? toJson(command) : call.input.json,
		]);
		// The person's decision, worded by CyDo.
		auto target = taskSessionRunner.writableSession(tid);
		if (target is null)
			return;
		auto claim = taskSessionRunner.claimTurn(tid, TurnPurpose.mainWork);
		sendKnownSystemMessage(tid, target, claim, KnownSystemMessageKind.approveRetry, text,
			MessageSource.user).then((SubmissionOutcome outcome) {
			scope(success) taskSessionRunner.settleClaim(tid, claim, outcome);
			auto e = outcome.rejection;
			if (e is null || outcome.cancelled || cast(SubmissionHistoryCancelled) e)
				return;
			clientHub.sendToSubscribed(tid,
				Data(toJson(ErrorMessage("error", e.msg, tid)).representation));
		}).except(&failFast).ignoreResult();
	}

	private struct BrowserSubmissionRefusal
	{
		BrowserSubmissionRejectionKind kind;
		string reason;
		TaskAgentUnavailable unavailableAgent;
		bool workspaceUnavailable;
	}

	private BrowserSubmissionRefusal browserSubmissionRefusal(int tid, ulong lineage, Agent* probeAgent = null)
	{
		auto td = tid in tasks;
		if (td is null)
			return BrowserSubmissionRefusal(BrowserSubmissionRejectionKind.task_unavailable,
				"Task is no longer available");
		if (td.history.lineage != lineage)
			return BrowserSubmissionRefusal(BrowserSubmissionRejectionKind.history_cancelled,
				"Submission was cancelled because task history changed");
		if (auto refusal = nativeUndoDeliveryRefusal(td))
			return BrowserSubmissionRefusal(BrowserSubmissionRejectionKind.native_undo_refused,
				refusal);
		auto send = taskSessionRunner.admitTask(*td).decide(TaskAction.send);
		if (probeAgent !is null)
			*probeAgent = send.agent;
		if (!send.admitted)
		{
			auto reason = taskRefusalReason(send, "message");
			if (send.refusal.get.kind == TaskRefusal.Kind.launch)
				return BrowserSubmissionRefusal(BrowserSubmissionRejectionKind.validation, reason, null, true);
			auto unavailable = send.refusal.get.kind == TaskRefusal.Kind.unavailableAgent
				? new TaskAgentUnavailable(send.refusal.get.agentState, reason) : null;
			return BrowserSubmissionRefusal(BrowserSubmissionRejectionKind.delivery_failed, reason, unavailable);
		}
		if (isArchiveTransitioning(tid))
			return BrowserSubmissionRefusal(BrowserSubmissionRejectionKind.task_archiving,
				"Task is being archived");
		if (auto refusal = taskTypeLoadRefusal(td.projectPath))
			return BrowserSubmissionRefusal(BrowserSubmissionRejectionKind.validation, refusal);
		return BrowserSubmissionRefusal.init;
	}

	private void releaseUiNonceLease(TaskData* td, string nonce, ulong lineage,
		BrowserSubmissionRejectionKind kind = BrowserSubmissionRejectionKind.init, string reason = null)
	{
		if (nonce.length > 0)
			if (auto leasedLineage = nonce in td.inFlightUiNonceLineage)
				if (*leasedLineage == lineage)
				{
					if (kind == BrowserSubmissionRejectionKind.session_ended
						|| kind == BrowserSubmissionRejectionKind.history_cancelled)
						td.cancelledNonces[nonce] = BrowserSubmissionRejection(kind, reason);
					td.inFlightUiNonceLineage.remove(nonce);
				}
	}

	private static bool isValidBrowserMessageNonce(string nonce)
	{
		import std.uuid : UUIDParsingException, parseUUID;
		try
		{
			auto range = nonce;
			auto uuid = parseUUID(range);
			if (!uuid.empty && uuid.toString() == nonce)
				return true;
		}
		catch (UUIDParsingException)
		{
			// Report malformed input through the same rejection path.
		}
		return false;
	}

	private bool validateBrowserMessageNonce(WebSocketAdapter ws, string nonce, int tid)
	{
		if (isValidBrowserMessageNonce(nonce))
			return true;
		sendBrowserSubmissionRejected(ws, nonce, tid,
			BrowserSubmissionRejectionKind.invalid_message_nonce,
			"Message correlation id must be a canonical lowercase non-nil UUID");
		return false;
	}

	private enum submissionSubscriptionReason = "Request task history before sending a message";

	private bool requireSubmissionSubscription(WebSocketAdapter ws, TaskData* task, string nonce)
	{
		if (clientHub.isSubscribed(ws, task.tid))
			return true;
		task.cancelledNonces[nonce] = BrowserSubmissionRejection(
			BrowserSubmissionRejectionKind.validation, submissionSubscriptionReason);
		sendBrowserSubmissionRejected(ws, nonce, task.tid, BrowserSubmissionRejectionKind.validation,
			submissionSubscriptionReason, publish: false);
		return false;
	}

	package(cydo.server) void handleUserMessage(WebSocketAdapter ws, WsMessage json)
	{
		// Decide paused submissions now, even when a history reply is pending.
		// The same admission path checks again when an earlier send leaves that queue.
		auto task = json.tid in tasks;
		if ((task !is null && effectivelyPaused(*task))
			|| !historyPipeline.deferSubmission(json.tid, ws, () { admitUserMessage(ws, json); }))
			admitUserMessage(ws, json);
	}

	private void admitUserMessage(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto msgNonce = json.correlation_id;
		auto td = tid in tasks;
		if (tid < 0 || td is null)
		{
			sendBrowserSubmissionRejected(ws, msgNonce, tid,
				BrowserSubmissionRejectionKind.task_unavailable,
				"Task is no longer available");
			return;
		}
		if (auto cancellation = msgNonce in td.cancelledNonces)
		{
			sendBrowserSubmissionRejected(ws, msgNonce, tid, cancellation.kind, cancellation.reason);
			return;
		}
		if (msgNonce in td.recentNonces)
		{
			sendBrowserSubmissionDuplicate(ws, tid, msgNonce);
			return;
		}
		if (msgNonce in td.inFlightUiNonceLineage)
			return;
		const submissionLineage = td.history.lineage;
		const paused = effectivelyPaused(*td);
		Agent agent;
		BrowserSubmissionRefusal eligibility;
		if (paused)
		{
			if (!td.resource.isVirtual)
				agent = taskSessionRunner.taskAgent(tid);
		}
		else
			eligibility = browserSubmissionRefusal(tid, submissionLineage, &agent);
		if (eligibility.kind == BrowserSubmissionRejectionKind.delivery_failed && eligibility.reason.length)
		{
			if (isValidBrowserMessageNonce(msgNonce))
			{
				if (eligibility.unavailableAgent !is null)
					rejectUnavailableBrowserSubmission(ws, tid, msgNonce, eligibility.unavailableAgent);
				else
					sendBrowserSubmissionRejected(ws, msgNonce, tid, eligibility.kind, eligibility.reason);
			}
			else
				ws.send(Data(toJson(ErrorMessage("error", eligibility.reason, tid)).representation));
			return;
		}
		version (unittest)
			if (!paused && interceptTaskCommand !is null && interceptTaskCommand(json.type, Nullable!TaskActionDecision.init))
				return;
		if (!validateBrowserMessageNonce(ws, msgNonce, tid))
			return;
		auto workspaceRefusal = eligibility.workspaceUnavailable ? eligibility.reason : null;
		if (agent !is null && agent.driver == AgentDriver.claude)
		{
			bool delivered;
			auto failure = collectException!FileException({
				historyPipeline.ensureHistoryLoaded(tid);
				delivered = td.history.hasPersistedUserIdentity(msgNonce)
					&& !jsonlTracker.persistedClaudeUserUuids(tid).ambiguous(msgNonce);
			}());
			if (failure !is null && workspaceRefusal !is null)
				warningf("Could not check the persisted submission nonce for task %d: %s", tid, failure.msg);
			else if (!paused && failure !is null && td.history.lineage == submissionLineage)
			{
				rejectBrowserSubmission(ws, tid, msgNonce, failure);
				return;
			}
			if (td.history.lineage == submissionLineage && delivered)
			{
				sendBrowserSubmissionDuplicate(ws, tid, msgNonce);
				return;
			}
		}

		if (paused)
		{
			sendBrowserSubmissionRejected(ws, msgNonce, tid,
				BrowserSubmissionRejectionKind.validation, "Task is paused");
			return;
		}

		// Loading durable history can itself invalidate the submission lineage.
		if (td.history.lineage == submissionLineage && !requireSubmissionSubscription(ws, td, msgNonce))
			return;

		if (workspaceRefusal !is null)
		{
			sendBrowserSubmissionRejected(ws, msgNonce, tid,
				BrowserSubmissionRejectionKind.validation, workspaceRefusal);
			return;
		}

		auto refusal = browserSubmissionRefusal(tid, submissionLineage);
		if (refusal.reason.length)
		{
			if (refusal.kind == BrowserSubmissionRejectionKind.history_cancelled)
				td.cancelledNonces[msgNonce] = BrowserSubmissionRejection(refusal.kind, refusal.reason);
			sendBrowserSubmissionRejected(ws, msgNonce, tid, refusal.kind, refusal.reason);
			return;
		}
		assert(td.taskType.length > 0, "Task must have a task_type when receiving a message");

		ContentBlock[] blocks;
		if (json.content.json !is null)
			blocks = jsonParse!(ContentBlock[])(json.content.json);
		auto draftAtSubmission = td.draft;
		string[] draftImagesAtSubmission;
		int attachment = -1;
		foreach (ref block; blocks)
		{
			if (block.type != "image" && block.type != "draft_image")
				continue;
			attachment++;
			if (block.type == "image")
			{
				sendBrowserSubmissionRejected(ws, msgNonce, tid,
					BrowserSubmissionRejectionKind.attachment_rejected,
					"inline images are not supported", attachment);
				return;
			}

			auto stored = draftImages.load(tid, block.id);
			if (stored.isNull)
			{
				sendBrowserSubmissionRejected(ws, msgNonce, tid,
					BrowserSubmissionRejectionKind.attachment_rejected,
					"image is no longer in the draft", attachment);
				return;
			}
			draftImagesAtSubmission ~= block.id;
			block = draftImageSubmissionBlock(stored.get.meta, stored.get.data);
		}
		if (msgNonce.length > 0)
			td.inFlightUiNonceLineage[msgNonce] = submissionLineage;

		dispatchBrowserSubmission(ws, tid, msgNonce, submissionLineage, blocks,
			draftAtSubmission, draftImagesAtSubmission);
	}

	/// A user action on a finished non-interactive child takes ownership of the session.
	private bool reopensForUser(const TaskData* td)
	{
		return td.relationType == "subtask" && (td.status == TaskStatus.completed || td.status == TaskStatus.failed)
			&& !taskTypeCatalog.getTaskTypesForProject(td.projectPath).isInteractive(
				taskTypeCatalog.getEntryPointsForProject(td.projectPath), td.taskType);
	}

	package(cydo.server) void dispatchBrowserSubmission(WebSocketAdapter ws, int tid, string msgNonce,
		ulong submissionLineage, ContentBlock[] blocks,
		string draftAtSubmission, const string[] draftImagesAtSubmission)
	{
		auto td = tid in tasks;
		auto refusal = browserSubmissionRefusal(tid, submissionLineage);
		if (refusal.reason.length)
		{
			if (td !is null)
				releaseUiNonceLease(td, msgNonce, submissionLineage, refusal.kind, refusal.reason);
			if (refusal.unavailableAgent !is null)
				rejectUnavailableBrowserSubmission(ws, tid, msgNonce, refusal.unavailableAgent);
			else
				sendBrowserSubmissionRejected(ws, msgNonce, tid, refusal.kind, refusal.reason);
			return;
		}
		scope (failure) releaseUiNonceLease(td, msgNonce, submissionLineage);
		auto prepared = prepareBrowserSubmission(td, tid, blocks, draftAtSubmission, draftImagesAtSubmission);
		auto processQueue = td.processQueue;
		bool startedDispatch, reported;
		void rejectSubmission(Exception e)
		{
			reported = true;
			if (processQueue.taskDeleted)
				return;
			auto rejected = tid in tasks;
			assert(rejected !is null,
				"User message submission task disappeared");
			if (!startedDispatch && rejected.history.lineage != submissionLineage)
				e = new SubmissionHistoryCancelled("Submission was cancelled because task history changed");
			auto kind = submissionRejectionKind(e);
			auto reason = browserSubmissionRejectionReason(e);
			releaseUiNonceLease(rejected, msgNonce, submissionLineage, kind, reason);
			rejectBrowserSubmission(ws, tid, msgNonce, e);
		}
		if (prepared.preparation.rejection !is null)
		{
			rejectSubmission(prepared.preparation.rejection);
			return;
		}
		auto claim = taskSessionRunner.claimTurn(tid, TurnPurpose.mainWork);
		submitThroughWake((int wakeTid, TaskWakeWrite write) =>
			taskSessionRunner.wakeSession(wakeTid, write, onRejected: (Exception e) {
				if (cast(SessionSubmissionCancelled) e || cast(TaskWakeFailed) e)
					rejectSubmission(e);
			}),
			tid, (AgentSession target) {
			auto queued = tid in tasks;
			assert(queued !is null, "User message submission task disappeared before dispatch");
			if (msgNonce.length > 0)
			{
				auto owner = msgNonce in queued.inFlightUiNonceLineage;
				assert(owner !is null && *owner == submissionLineage,
					"Browser submission lost its nonce before dispatch");
				if (msgNonce in queued.recentNonces)
				{
					queued.inFlightUiNonceLineage.remove(msgNonce);
					sendBrowserSubmissionDuplicate(ws, tid, msgNonce);
					return resolve(SubmissionOutcome());
				}
			}
			Agent agent;
			try
				agent = agentForTask(tid);
			catch (TaskAgentUnavailable e)
				return resolve(SubmissionOutcome(e));
			if (agent.driver == AgentDriver.claude)
			{
				assert(!queued.history.isDriverServed);
				historyPipeline.ensureHistoryLoaded(tid);
			}
			if (queued.history.lineage != submissionLineage)
				return resolve(SubmissionOutcome(new SubmissionHistoryCancelled(
					"Submission was cancelled because task history changed")));
			claim.bindPurpose(reopensForUser(queued) ? TurnPurpose.userWork : TurnPurpose.mainWork);
			startedDispatch = true;
			return sendTaskMessage(tid, target, claim, prepared.message, blocks, prepared.meta, msgNonce,
				prepared.meta.length > 0, prepared.commit, MessageSource.user, true, ws);
		}).then((SubmissionOutcome outcome) {
			if (outcome.rejection !is null)
			{
				if (!reported)
					rejectSubmission(outcome.rejection);
			}
			else if (startedDispatch && msgNonce.length > 0)
				releaseUiNonceLease(&tasks[tid], msgNonce, submissionLineage);
			taskSessionRunner.settleClaim(tid, claim, outcome);
		}).except(&failFast).ignoreResult();
	}

	private void rejectUnavailableBrowserSubmission(WebSocketAdapter ws, int tid, string msgNonce,
		TaskAgentUnavailable failure)
	{
		reportUnavailableTaskLaunch(tid, failure);
		rejectBrowserSubmission(ws, tid, msgNonce, failure);
	}

	private void rejectBrowserSubmission(WebSocketAdapter ws, int tid, string msgNonce, Exception e)
	{
		auto task = tid in tasks;
		assert(task !is null, "User message submission task disappeared");
		auto kind = submissionRejectionKind(e);
		const unavailable = cast(TaskAgentUnavailable) e !is null;
		if (kind != BrowserSubmissionRejectionKind.session_ended
			&& kind != BrowserSubmissionRejectionKind.history_cancelled
			&& (task.status != TaskStatus.failed || (unavailable && taskAlive(tid))))
		{
			if (unavailable)
				reportUnavailableTaskAgent(tid, "Failed to submit message", e.msg);
			else
				historyPipeline.appendTaskDiagnostic(tid, "Failed to submit message", e.msg);
			taskList.broadcastTaskUpdate(tid);
		}
		sendBrowserSubmissionRejected(ws, msgNonce, tid, kind, browserSubmissionRejectionReason(e));
	}

	private struct PreparedBrowserSubmission
	{
		ContentBlock[] message;
		string meta;
		void delegate(TaskData*) commit;
		SubmissionOutcome preparation;
	}

	private PreparedBrowserSubmission prepareBrowserSubmission(TaskData* td, int tid,
		ContentBlock[] blocks,
		string draftAtSubmission, const string[] draftImagesAtSubmission)
	{
		auto textContent = extractContentText(blocks);

		auto messageToSend = blocks;
		string userMsgMeta;
		auto firstSubmission = !td.firstSubmissionAccepted;
		if (firstSubmission)
		{
			SubmissionOutcome preparation;
			try
				preparation = prepareTaskLaunchPrompt(tid, {
					taskSessionRunner.preflightRetryableTaskLaunch(tid);
					string entryPointTemplate;
					if (td.entryPoint.length > 0)
					{
						auto ep = taskTypeCatalog.getEntryPointsForProject(td.projectPath).byName(td.entryPoint);
						if (ep !is null)
							entryPointTemplate = ep.prompt_template;
					}
					renderSessionStartMessage(td, blocks, textContent, entryPointTemplate,
						messageToSend, userMsgMeta);
				});
			catch (Exception e)
			{
				errorf("Failed to prepare prompt for task %d: %s", tid, e.toString());
				preparation = SubmissionOutcome(e);
			}
			if (preparation.rejection !is null)
				return PreparedBrowserSubmission(preparation: preparation);
			try
				materializePendingTask(tid);
			catch (WorktreePreparationFailure e)
				return PreparedBrowserSubmission(preparation: SubmissionOutcome(e));
		}
		void commitAcceptedBrowserSubmission(TaskData* accepted)
		{
			recordAcceptedDescription(accepted, textContent);
			// A waiting task resumes when a tool result is delivered or
			// assistant work is observed.
			activateRunningTurn(tid, false);
			if (accepted.title.length == 0 && textContent.length > 0)
			{
				accepted.title = truncateTitle(textContent, 80);
				persistence.setTitle(tid, accepted.title);
				broadcastTitleUpdate(tid, accepted.title);
				derivedTextJobs.generateTitle(tid, textContent);
			}
			draftSync.clearOnAcceptance(*accepted, draftAtSubmission);
			if (draftImagesAtSubmission.length > 0)
				draftImages.remove(*accepted, draftImagesAtSubmission);
		}
		return PreparedBrowserSubmission(messageToSend, userMsgMeta, &commitAcceptedBrowserSubmission);
	}

	package(cydo.server) void handleResumeMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		auto td = &tasks[tid];
		void refuse(string reason)
		{
			ws.send(Data(toJson(ErrorMessage("error", reason, tid)).representation));
		}
		if (td.archived || isArchiveTransitioning(tid))
			return refuse("Unarchive this task before resuming it");
		if (td.agentSessionId.length == 0)
			return refuse("This task has no saved session to resume");
		if (!td.ending && !td.processQueue.deadPending
			&& (taskAlive(tid) || td.processQueue.alivePending))
			return refuse("This session is already running or starting");
		if (taskSessionRunner.forkSourceOperationInProgress(tid))
			return refuse("Wait for the history operation before resuming this session");

		try
			taskSessionRunner.preflightRetryableTaskLaunch(tid);
		catch (PrivilegedTaskOverrideRefusal e)
		{
			historyPipeline.appendTaskDiagnostic(tid, "Failed to resume session", e.msg);
			return refuse(e.msg);
		}
		bool reopensChild = reopensForUser(td);
		void markAlive()
		{
			if (tasks[tid].status != TaskStatus.alive)
				transitionTask(tid, [TaskStatus.pending, TaskStatus.active,
					TaskStatus.waiting, TaskStatus.completed, TaskStatus.failed],
					TaskStatus.alive, TaskNotificationChange.clearAttention);
		}
		if (!td.processQueue.deadPending)
			markAlive();
		taskSessionRunner.wakeSession(tid, (AgentSession target) {
			markAlive();
			if (reopensChild) tasks[tid].turns.reopenForUser();
			try
				derivedTextJobs.generateSuggestions(tid);
			catch (Exception e)
				warningf("Error generating suggestions: %s", e.msg);
			workflowTools.pump(tid);
			return resolve();
		}).except((Exception e) {
			if (cast(SessionSubmissionCancelled) e)
				return;
			if (!cast(TaskWakeFailed) e)
				throw e;
			auto current = tid in tasks;
			assert(current !is null, "Manual recovery delivery rejected after task deletion");
			if (current.status == TaskStatus.alive)
				transitionTask(tid, TaskStatus.alive, TaskStatus.waiting,
					TaskNotificationChange.preserve);
		}).ignoreResult();
	}

	private void handleInterruptMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto task = tid in tasks;
		if (tid < 0 || task is null)
			return;
		void reportError(Exception e)
		{
			ws.send(Data(toJson(ErrorMessage("error", e.msg, tid)).representation));
		}

		if (task.resource.kind == TaskResourceKind.codex_thread)
		{
			taskSessionRunner.interruptResource(tid).then(() {}, &reportError).ignoreResult();
		}
		else if (task.resource.isVirtual)
		{
			assert(task.resource.kind == TaskResourceKind.claude_subagent);
			auto owner = ownerTid(*task, &lookupTask);
			auto claude = cast(ClaudeCodeSession) sessionForTask(owner);
			assert(claude !is null, "Subagent interrupt requires the live Claude owner");
			claude.stopSubagent(task.resource.id).then(() {}, &reportError).ignoreResult();
		}
		else
			taskSessionRunner.interruptTask(tid);
	}

	/// Withdraw a user message the agent has queued but not yet consumed.
	/// On success every client drops the message (a "cancelled" queue
	/// confirmation); the requesting client returns its text to the composer.
	package(cydo.server) void handleUnsendMessage(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = tid in tasks;
		if (td is null)
			return;
		void refuse(string message)
		{
			clientHub.sendTo(ws, Data(toJson(ErrorMessage("error", message, tid)).representation));
		}
		auto claude = cast(ClaudeCodeSession) taskSessionRunner.writableSession(tid);
		if (claude is null)
			return ws.send(Data(toJson(ErrorMessage("error",
				"Only messages queued in a running Claude session can be un-sent", tid)).representation));
		auto nonce = json.correlation_id;
		auto uuid = td.unconsumedBrowserNativeSubmission(nonce);
		if (uuid.length == 0)
			return ws.send(Data(toJson(ErrorMessage("error",
				"The message was already delivered", tid)).representation));
		auto generation = td.history.generation;
		claude.withdrawQueuedMessage(uuid).then((bool withdrawn) {
			import std.datetime : Clock;
			import ae.utils.time.types : AbsTime;

			auto current = tid in tasks;
			// A reload can reuse the UUID before the withdrawal settles.
			if (current is null || current.history.generation != generation)
				return;
			if (!withdrawn)
				return refuse("The message was already delivered");
			if (current.nativeSubmission(uuid).found)
				current.withdrawNativeSubmission(uuid, generation);
			auto translated = toJson(UserMessageConsumedEvent(uuid: uuid,
				consumed_as: "cancelled", correlation_id: nonce));
			historyPipeline.appendAndBroadcastTaskEvent(tid,
				TranslatedEvent(translated, null, AbsTime(Clock.currStdTime)));
		}, (Exception e) {
			// Errors from a previous lineage cannot settle the current attempt.
			if (auto current = tid in tasks)
				if (current.history.generation == generation)
					refuse("Un-send failed: " ~ e.msg);
		}).ignoreResult();
	}

	private void handleBackgroundToolCallMsg(WebSocketAdapter ws, WsMessage json)
	{
		enforce(json.tool_use_id.length > 0, "background_tool_call requires tool_use_id");
		auto tid = json.tid;
		if (tid !in tasks)
			return;
		void refuse(string message)
		{
			clientHub.sendTo(ws, Data(toJson(ErrorMessage("error", message, tid)).representation));
		}
		auto claude = cast(ClaudeCodeSession) sessionForTask(tid);
		if (claude is null)
			return ws.send(Data(toJson(ErrorMessage("error",
				"Only tool calls in a running Claude session can be moved to the background", tid)).representation));
		claude.backgroundToolCall(json.tool_use_id).then((bool backgrounded) {
			if (!backgrounded)
				refuse("The tool call is no longer running in the foreground");
		}, (Exception e) {
			refuse("Could not move the tool call to the background: " ~ e.msg);
		}).ignoreResult();
	}

	package(cydo.server) void handleCompactTaskMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		void refuse(string reason)
		{
			ws.send(Data(toJson(ErrorMessage("error", reason, tid)).representation));
		}
		if (tid !in tasks)
			return refuse("Task is no longer available");
		auto target = sessionForTask(tid);
		auto binding = taskSessionRunner.liveHistoryBinding(tid, target);
		// Compact resolves only the live session's history. A startup or stopped
		// task can still have history resolved through its configured agent.
		auto resolution = binding is null ? TaskHistoryResolution.noSession() : resolveTaskHistory(tid);
		auto operation = resolvedHistoryOperationsForTask(tid, resolution).compact;
		if (!operation.ready)
		{
			if (resolution.kind == TaskHistoryResolutionKind.access
				&& operation == CompactOperation.init)
				return refuse("This agent can't compact its context");
			return refuse("Context can only be compacted while the agent is running and idle");
		}
		if (json.instructions.length > 0 && !operation.instructions)
			return refuse("This agent can't compact with focus instructions");

		auto claim = taskSessionRunner.claimTurn(tid, TurnPurpose.aside);
		if (auto claude = cast(ClaudeCodeSession) target)
		{
			assert(operation.mechanism == CompactionMechanism.claude_command);
			binding.manualClaudeCompaction = true;
			auto text = ClaudeCodeSession.compactCommand(json.instructions);
			sendPreparedTaskMessage(tid, claude, claim, [ContentBlock("text", text)],
				acceptedSubmissionMutation: (TaskData*) { activateRunningTurn(tid, false); },
				source: MessageSource.user, compactAgent: binding.agent, manualClaudeCompact: true)
				.then((SubmissionOutcome outcome) {
					taskSessionRunner.settleClaim(tid, claim, outcome);
					if (outcome.rejection !is null)
					{
						if (auto current = taskSessionRunner.liveHistoryBinding(tid, claude))
							current.manualClaudeCompaction = false;
						scheduleHistoryOperations(tid);
						refuse(outcome.rejection.msg);
					}
				}).except(&failFast).ignoreResult();
		}
		else if (auto pi = cast(PiSession) target)
		{
			assert(operation.mechanism == CompactionMechanism.pi_native);
			acceptNativeCompaction(tid, pi, claim, pi.compact(json.instructions), &refuse);
		}
		else
		{
			auto codex = cast(CodexSession) target;
			assert(codex !is null && operation.mechanism == CompactionMechanism.codex_native);
			startCodexCompaction(tid, codex, claim, &refuse);
		}
	}

	package(cydo.server) void startCodexCompaction(int tid, CodexSession codex, TurnClaim claim,
		void delegate(string) refuse)
	{
		acceptNativeCompaction(tid, codex, claim, codex.compactThread(), refuse);
	}

	private void acceptNativeCompaction(int tid, AgentSession session, TurnClaim claim,
		Promise!void acceptance, void delegate(string) refuse)
	{
		acceptance.then(() {
			// The output barrier keeps exit and unmapping behind acceptance.
			assert(sessionForTask(tid) is session, "Compact acceptance lost its mapped session");
			tasks[tid].turns.accept(claim);
			if (!taskSessionRunner.sessionEnding(tid))
				activateRunningTurn(tid, false);
			taskList.broadcastTaskUpdate(tid);
		}, (Exception error) {
			taskSessionRunner.settleClaim(tid, claim, SubmissionOutcome(error));
			refuse(error.msg);
		}).except(&failFast).ignoreResult();
	}

	package(cydo.server) void handleCloseStdinMsg(WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		taskSessionRunner.requestTaskEnd(tid);
	}

	package(cydo.server) void handleKillMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		if (auto reason = taskSessionRunner.killTask(tid))
			ws.send(Data(toJson(ErrorMessage("error", reason, tid)).representation));
	}

	private void handleDismissAttention(WsMessage json)
	{
		auto tid = json.tid;
		if (tid >= 0 && tid in tasks)
		{
			tasks[tid].needsAttention = false;
			persistence.setNeedsAttention(tid, false);
			tasks[tid].notificationBody = "";
			taskList.broadcastTaskUpdate(tid);
		}
	}

	private bool isArchiveTransitioning(int tid)
	{
		return archiveManager.isTransitioning(tid);
	}

	private void handleSetArchivedMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto content = json.content.json;
		bool archived = content.length && content[0] == '"' && jsonParse!string(content) == "true";
		archiveManager.handleSetArchived(ws, json.tid, archived);
	}

	package(cydo.server) static string validateUserTitle(string title, bool isDraft, out string trimmed) pure
	{
		import std.algorithm : any;
		import std.range : walkLength;
		import std.utf : byDchar;

		// Unicode Cc (C0 and C1), Zl (line separator), and Zp (paragraph separator).
		if (title.byDchar.any!(c => c <= 0x1F || (c >= 0x7F && c <= 0x9F)
			|| c == '\u2028' || c == '\u2029'))
			return "Title must be a single line without control characters";
		trimmed = title.strip();
		if (!isDraft && trimmed.length == 0)
			return "Title cannot be empty after a task has started";
		if (trimmed.byDchar.walkLength >= 200)
			return "Title must be under 200 characters";
		return null;
	}

	package(cydo.server) void handleSetTaskTitleMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = tid in tasks;
		if (td is null)
			return finishTaskWrite(ws, json, "Task does not exist");

		const isDraft = td.status == TaskStatus.pending;
		string title;
		if (auto error = validateUserTitle(json.title, isDraft, title))
			return finishTaskWrite(ws, json, error, "title");

		if (title == td.title)
			return finishTaskWrite(ws, json);

		derivedTextJobs.cancelTitleGeneration(tid);
		if (isDraft && title.length == 0)
			td.titleGenDone = false;
		td.title = title;
		persistence.setTitle(tid, title);
		broadcastTitleUpdate(tid, title);
		finishTaskWrite(ws, json);
	}

	private void handleSuggestionFeedbackMsg(WebSocketAdapter ws, WsMessage json)
	{
		if (auto error = derivedTextJobs.recordSuggestionFeedback(json.tid, json.trace_id, json.note))
			ws.send(Data(toJson(ErrorMessage("error", error, json.tid)).representation));
	}

	package(cydo.server) void initializeDraftImageService()
	{
		draftImages = new DraftImageService(&persistence, (int tid) => tid in tasks,
			(ref TaskData task) => currentTaskCapabilities(task).draft, &clientHub.broadcast);
	}

	private long draftImageSequence()
	{
		enforce(draftImages !is null, "Draft image service is not initialized");
		return draftImages.sequence;
	}

	package(cydo.server) void uploadDraftImage(int tid, string id, string name, string mediaType,
		immutable(ubyte)[] bytes, DraftImageUploadReady ready)
	{
		draftImages.upload(tid, id, name, mediaType, bytes, heicConverter, ready);
	}

	private void handleRemoveDraftImages(WebSocketAdapter ws, WsMessage json)
	{
		auto task = json.tid in tasks;
		if (task is null)
			return finishTaskWrite(ws, json, "Task does not exist");

		draftImages.remove(*task, json.ids);
		finishTaskWrite(ws, json);
	}

	private void handleSuggestionOutcomeMsg(WebSocketAdapter ws, WsMessage json)
	{
		if (auto error = derivedTextJobs.recordSuggestionOutcome(
			json.tid, json.trace_id, json.chip_index,
			json.action.isNull ? "" : cast(string) json.action.get, json.note))
			ws.send(Data(toJson(ErrorMessage("error", error, json.tid)).representation));
	}

	package(cydo.server) void handleDeleteTaskMsg(WsMessage json)
	{
		import ae.utils.json : toJson;
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		if (!isUnstartedDraft(&tasks[tid]))
			return;
		deleteWorkflowTask(tid);
		// Broadcast deletion to all clients
		publishTaskDeletion(tid);
	}

	package(cydo.server) void deleteWorkflowTask(int tid)
	{
		enforce(tid !in resourceTasks, "Task has virtual children");
		clientHub.unsubscribeAll(tid);
		workflowTools.onTaskTerminal(tid, true);
		auto deleted = persistence.deleteTask(tid);
		if (!deleted.isNull)
			logDraftWrite(tid, deleted.get.status, "task-delete", deleted.get.draft, "");
		draftSync.forgetTask(tid);
		taskSessionRunner.discardPendingExit(tid);
		if (auto task = tid in tasks)
		{
			const sessionId = taskSessionRunner.nativeSessionIdForOwnership(*task);
			taskSessionRunner.taskDeleted(*task);
			if (auto queue = task.processQueue)
				queue.markTaskDeleted();
			clientHub.forgetTask(tid);
			jsonlTracker.forgetClaudePromptVerdict(tid);
			tasks.remove(tid);
			if (sessionId.length > 0)
				publishImportOwnershipChange(sessionId);
		}
		workflowTools.removeDeletedBatchChild(tid);
	}

	private void publishTaskDeletion(int tid)
	{
		pendingPauseAvailability_.remove(tid);
		taskList.publishTaskDeleted(tid);
		historyPipeline.taskDeleted(tid);
	}

	private void handleForkTaskMsg(WebSocketAdapter ws, WsMessage json)
	{
		historyPipeline.prepareRewindView(json.tid);
		taskMutationService.handleForkTaskMsg((Data data) => clientHub.sendTo(ws, data), json);
	}

	package(cydo.server) void handleUndoTaskMsg(WebSocketAdapter ws, WsMessage json)
	{
		taskMutationService.handleUndoTaskMsg((Data data) => clientHub.sendTo(ws, data), json);
	}

	package(cydo.server) void handleEditMessage(WebSocketAdapter ws, WsMessage json)
	{
		taskMutationService.handleEditMessage(ws, json);
	}

	package(cydo.server) void handleEditRawEvent(WebSocketAdapter ws, WsMessage json)
	{
		taskMutationService.handleEditRawEvent(ws, json);
	}

	/// Send a user message to a task's agent session.
	///
	/// This is the sole entry point for delivering messages to an agent. It
	/// writes the message to the agent's stdin and flips the task into the
	/// "processing" state (yellow dot in the UI), which is later cleared when
	/// the agent emits a `result` event or the process exits.
	/// Broadcast an unconfirmed user message to subscribed clients and send it to the
	/// agent.  Every code path that delivers a message must use this method so
	/// that (a) the UI sees a pending bubble immediately and (b) processing
	/// state stays consistent.
	///
	/// `broadcastContent` — if non-null, broadcast this to the UI instead of
	/// `content`.  Use this when the agent receives a rendered prompt template
	/// but the UI should display the user's original text.
	package(cydo.server) Promise!SubmissionOutcome sendTaskMessage(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
		const(ContentBlock)[] broadcastContent = null, string cydoMeta = null,
		string nonce = null, bool isContextBootstrap = false,
		void delegate(TaskData*) acceptedSubmissionMutation = null,
		MessageSource source = MessageSource.harness, bool browserOriginated = false,
		WebSocketAdapter submitter = null)
	{
		return sendPreparedTaskMessage(tid, target, claim, content, broadcastContent, cydoMeta, nonce,
			isContextBootstrap, acceptedSubmissionMutation, source, browserOriginated, submitter);
	}

	private void recordAcceptedDescription(TaskData* task, string text)
	{
		if (!task.firstSubmissionAccepted)
			recordFirstSubmission(task, task.description.length == 0 ? text : task.description);
		else if (task.description.length == 0 && text.length > 0)
		{
			persistence.setDescription(task.tid, text);
			task.description = text;
		}
	}

	private void recordFirstSubmission(TaskData* task, string description)
	{
		persistence.recordFirstSubmission(task.tid, description);
		task.description = description;
		task.firstSubmissionAccepted = true;
	}

	/// Send a prepared message to the agent and emit the matching pending UI echo.
	///
	/// System messages are ordinary prepared messages with a stable wrapper format
	/// and CyDo metadata for collapsed rendering.
	package(cydo.server) Promise!SubmissionOutcome sendPreparedTaskMessage(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
		const(ContentBlock)[] broadcastContent = null, string cydoMeta = null,
		string nonce = null,
		bool isContextBootstrap = false,
		void delegate(TaskData*) acceptedSubmissionMutation = null,
		MessageSource source = MessageSource.harness, bool browserOriginated = false,
		WebSocketAdapter submitter = null, Agent compactAgent = null, bool manualCodexReminder = false,
		bool manualClaudeCompact = false)
	{
		import std.algorithm : min, filter;
		import std.array : array;

		if (!taskSessionRunner.canWrite(tid, target))
			return resolve(SubmissionOutcome(new SessionSubmissionCancelled("agent input is closed")));

		auto td = tid in tasks;
		assert(td !is null, "Task must exist when sending a message");
		assert(td.taskType.length > 0, "Task must have a task_type when sending a message");
		// Backstop for internal and already-scheduled sends.
		if (auto refusal = nativeUndoDeliveryRefusal(td))
			return resolve(SubmissionOutcome(new NativeUndoSubmissionRefusal(refusal)));

		Agent agent;
		try
			agent = compactAgent is null ? agentForTask(tid) : compactAgent;
		catch (TaskAgentUnavailable e)
		{
			if (!browserOriginated)
				reportUnavailableTaskAgent(tid, "Failed to send task message", e.msg);
			return resolve(SubmissionOutcome(e));
		}

		auto binding = taskSessionRunner.sessionBinding(tid);
		assert(binding !is null && binding.session is target,
			"Message target must be the task's mapped session");
		const claude = agent.driver == AgentDriver.claude;
		if (claude)
		{
			assert(!td.history.isDriverServed);
			const lineage = td.history.lineage;
			historyPipeline.ensureHistoryLoaded(tid);
			if (source == MessageSource.user && td.history.lineage != lineage)
				return resolve(SubmissionOutcome(new SubmissionHistoryCancelled(
					"Submission was cancelled because task history changed")));
		}

		// --- send to agent ---
		const(ContentBlock)[] toSend = target.supportsImages
			? content
			: content.filter!(b => b.type != "image").array;
		auto submissionGeneration = td.history.generation;
		import std.uuid : randomUUID;
		string nativeSubmissionUuid;
		if (claude && browserOriginated)
		{
			nativeSubmissionUuid = nonce;
			auto uuids = jsonlTracker.persistedClaudeUserUuids(tid);
			// A remapped send's correlation is scoped to this process. Claude
			// persists the native UUID alone, so a restart before ack loses it.
			while (uuids.containsUser(nativeSubmissionUuid) || td.nativeSubmission(nativeSubmissionUuid).found)
				nativeSubmissionUuid = randomUUID().toString();
		}
		else if (claude)
			nativeSubmissionUuid = randomUUID().toString();
		if (nativeSubmissionUuid.length > 0)
			td.reserveNativeSubmission(nativeSubmissionUuid, browserOriginated, submissionGeneration, nonce);
		void releaseReservation()
		{
			auto current = tid in tasks;
			// A new lineage may have reserved the same browser UUID while
			// this submission's receipt was pending.
			if (current !is null && current.history.generation == submissionGeneration)
				removeUnobservedNativeSubmissionReservation(current, nativeSubmissionUuid,
					submissionGeneration);
		}
		Promise!AgentSubmissionReceipt submission;
		try
			if (manualClaudeCompact)
			{
				auto claudeSession = cast(ClaudeCodeSession) target;
				assert(claudeSession !is null);
				submission = claudeSession.sendCompactCommand(toSend, nativeSubmissionUuid);
			}
			else if (manualCodexReminder)
			{
				auto codex = cast(CodexSession) target;
				assert(codex !is null && compactAgent !is null);
				submission = codex.sendCompactionReminder(toSend);
			}
			else
				submission = target.sendMessage(toSend, nonce, isContextBootstrap,
					nativeSubmissionUuid, source);
		catch (Exception e)
		{
			releaseReservation();
			return resolve(SubmissionOutcome(e));
		}

		if (nativeSubmissionUuid.length > 0)
			td.recordNativeStdinEnqueueRequested(nativeSubmissionUuid, submissionGeneration);

		return submission.then((AgentSubmissionReceipt receipt) {
			// A detached or ending session no longer owns acceptance, even after a late success.
			if (sessionForTask(tid) !is target || taskSessionRunner.sessionEnding(tid))
			{
				releaseReservation();
				return SubmissionOutcome(new SessionSubmissionCancelled("session ended before acceptance"));
			}
			auto accepted = &tasks[tid];

			final switch (receipt)
			{
			case AgentSubmissionReceipt.localEnqueued:
				break;
			case AgentSubmissionReceipt.appServerAccepted:
				if (nonce.length > 0)
					accepted.reserveAppServerAcceptedCorrelation(nonce, accepted.history.generation, browserOriginated);
				break;
			}

			if (source == MessageSource.user)
			{
				accepted.memoryKillResumes = 0;
				if (accepted.naggedYieldGates.bits != 0)
				{
					persistence.setYieldGatesNagged(tid, NaggedYieldGates.init);
					accepted.naggedYieldGates = NaggedYieldGates.init;
				}
			}
			if (acceptedSubmissionMutation !is null)
				acceptedSubmissionMutation(accepted);
			accepted.turns.accept(claim);
			if (!accepted.firstSubmissionAccepted)
				recordFirstSubmission(accepted, accepted.description);
			historyPipeline.appendUnconfirmedUserMessage(tid, content,
				broadcastContent, cydoMeta, nonce,
				accepted.history.generation == submissionGeneration ? nativeSubmissionUuid : null,
				browserOriginated ? nonce : null,
				receipt == AgentSubmissionReceipt.appServerAccepted,
				browserOriginated ? submitter : null);
			if (browserOriginated)
				accepted.recentNonces[nonce] = true;
			touchAndPersistLastActive(tid);
			accepted.needsAttention = false;
			persistence.setNeedsAttention(tid, false);
			accepted.notificationBody = "";
			derivedTextJobs.clearSuggestions(tid);
			derivedTextJobs.discardInFlightSuggestions(tid);
			taskList.broadcastTaskUpdate(tid);
			return SubmissionOutcome();
		}, (Exception e) {
			releaseReservation();
			if (!cast(SubmissionHistoryCancelled) e && !taskSessionRunner.canWrite(tid, target))
				return SubmissionOutcome(new SessionSubmissionCancelled("agent input is closed", e));
			return SubmissionOutcome(e);
		}).except(delegate SubmissionOutcome(Exception e) {
			releaseReservation();
			throw e;
		});
	}

	private SubmissionOutcome prepareTaskLaunchPrompt(int tid, scope void delegate() prepare)
	{
		auto outcome = preparePrompt(prepare);
		if (auto failure = cast(TaskAgentUnavailable) outcome.rejection)
			reportUnavailableTaskLaunch(tid, failure);
		return outcome;
	}

	private void reportUnavailableTaskLaunch(int tid, TaskAgentUnavailable failure)
	{
		if (!taskAlive(tid))
			taskSessionRunner.reportLaunchFailure(tid, failure);
	}

	package(cydo.server) string taskSystemPromptForMessage(const TaskData* td, TaskTypeDef* typeDef,
		Nullable!string sourceOverride)
	{
		if (typeDef is null && sourceOverride.isNull)
			return null;
		auto selected = taskAgent(td);
		auto configured = selected.require();
		auto binding = taskSessionRunner.sessionBinding(td.tid);
		auto agent = binding is null ? configured : cast(Agent) binding.agent;
		auto embedsRole = !agent.supportsDeveloperPrompt;
		auto role = renderTaskRolePrompt(td, typeDef, sourceOverride);
		return embedsRole ? role : null;
	}

	package(cydo.server) string renderTaskRolePrompt(const TaskData* td, TaskTypeDef* typeDef,
		Nullable!string sourceOverride, TaskTemplateSource* sourceUsed = null,
		const(LiveHistoryBinding)* live = null)
	{
		if (typeDef is null && sourceOverride.isNull)
			return null;

		auto overrides = TaskOverrides(system_prompt_template: sourceOverride);
		if (live is null)
			validateStoredTemplateOverrides(td, overrides, false);
		else
			validateTemplateOverrides(overrides, false, live.agentName, td.workspace,
				live.allowPrivilegedTaskOverrides);
		auto def = typeDef is null ? TaskTypeDef(name: td.taskType) : *typeDef;
		auto taskTypes = taskTypeCatalog.getTaskTypesForProject(td.projectPath);
		auto entryPoints = taskTypeCatalog.getEntryPointsForProject(td.projectPath);
		auto singletons = singletonsOfferedTo(taskTypes, entryPoints,
			taskTypeCatalog.singletonsForProject(td.projectPath), def.name);
		return loadTaskTypeSystemPrompt(def, taskTypes, def.name,
			taskTypeCatalog.promptSearchPath(td.projectPath),
			isUserFacingTask(taskTypes, entryPoints, def.name, td.parentTid),
			config.suggestions, taskPathResolver.outputPath(*td),
			singletons: singletons, sourceOverride: sourceOverride,
			sourceUsed: sourceUsed);
	}

	/// Run a prompt preparation step, which persists and publishes nothing.
	/// Broken prompt configuration and file errors refuse the submission.
	private static SubmissionOutcome preparePrompt(scope void delegate() prepare)
	{
		import djinja.exception : JinjaException;

		try
			prepare();
		catch (TaskAgentUnavailable e)
			return SubmissionOutcome(e);
		catch (PrivilegedTaskOverrideRefusal e)
			return SubmissionOutcome(e);
		catch (PromptConfigException e)
			return SubmissionOutcome(e);
		catch (ConfigFileException e)
			return SubmissionOutcome(e);
		catch (JinjaException e)
			return SubmissionOutcome(e);
		catch (FileException e)
			return SubmissionOutcome(e);
		return SubmissionOutcome();
	}

	/// Inject agent_name into session/init events whose translation pipeline
	/// didn't have per-task agent name (history replay paths).
	package(cydo.server) string injectAgentNameIntoSessionInit(string translated, string agentName)
	{
		if (agentName.length == 0)
			return translated;
		@JSONPartial static struct InitHead { string type; @JSONOptional string agent_name; }
		auto head = translatedEventAs!InitHead(translated);
		if (head.type != "session/init" || head.agent_name.length > 0)
			return translated;
		return translated[0 .. $ - 1] ~ `,"agent_name":` ~ toJson(agentName) ~ `}`;
	}


	package(cydo.server) string buildPostCompactionReminder(string taskType, string systemPrompt)
	{
		auto body = "[CYDO TASK MODE REMINDER]\n\n"
			~ "This is CyDo task metadata, not project or user content.\n\n"
			~ "Active task mode: " ~ taskType
			~ "\n\n[TASK DESCRIPTION]\n" ~ systemPrompt
			~ "\n[END TASK DESCRIPTION]\n\n"
			~ "Use this as the active CyDo task mode metadata for interpreting what kind of work to do next.\n\n";
		return wrapKnownSystemMessage(config.system_keyword,
			KnownSystemMessageKind.postCompactionTaskModeReminder, body);
	}

	package(cydo.server) static bool isCompactionReminderTriggerEvent(const ref HistoryBroadcastProbe probe)
	{
		import std.algorithm : canFind;

		return probe.type == "session/compacted"
			|| (probe.type == "session/status" && probe.status.canFind("Compacting context"));
	}

	package(cydo.server) static bool isCompactionReminderTriggerRaw(string raw)
	{
		@JSONPartial static struct Item { string type; }
		@JSONPartial static struct Params { Item item; }
		@JSONPartial static struct RpcProbe { string method; Params params; }

		if (raw is null)
			return false;
		try
		{
			auto probe = jsonParse!RpcProbe(raw);
			return probe.method == "item/started" && probe.params.item.type == "contextCompaction";
		}
		catch (Exception)
			return false;
	}

	private bool isCompactionReminderEchoEvent(const ref HistoryBroadcastProbe probe)
	{
		import std.algorithm : startsWith;

		if (probe.type != "item/started" || probe.item_type != "user_message")
			return false;
		auto text = messageText(probe);
		return text.startsWith(systemMessagePrefix(config.system_keyword,
			KnownSystemMessageKind.postCompactionTaskModeReminder));
	}

	private string toJsonWithSyntheticUserMeta(string text, ItemStartedEvent ev, int tid = -1)
	{
		auto translated = toJson(ev);
		return isSystemFramed(config.system_keyword, text)
			? systemMessageNormalizer.normalizeKnownSystemMessageMeta(translated, tid)
			: translated;
	}

	private static bool isCompactionReminderSteerFailureEvent(const ref HistoryBroadcastProbe probe)
	{
		import std.algorithm : canFind;

		return probe.type == "cydo/task_diagnostic"
			&& probe.body.canFind("no active turn to steer");
	}

	/// Send post-compaction reminder as an in-flight steering message when possible.
	/// Returns true if reminder was queued to the agent.
	package(cydo.server) bool maybeSendCompactionReminderSteering(int tid)
	{
		if (tid !in tasks)
			return false;

		auto td = &tasks[tid];
		if (taskSessionRunner.sessionEnding(tid) || td.compactionReminderInFlight)
			return false;
		if (!taskAlive(tid))
			return false;

		auto target = sessionForTask(tid);
		auto codex = cast(CodexSession) target;
		auto pi = cast(PiSession) target;
		auto binding = taskSessionRunner.liveHistoryBinding(tid, target);
		const manual = (binding !is null && binding.manualClaudeCompaction)
			|| (codex !is null && codex.manualCompactionInProgress)
			|| (pi !is null && pi.manualCompactionInProgress);
		Agent compactAgent;
		if (manual)
		{
			assert(binding !is null);
			compactAgent = binding.agent;
			if (compactAgent.supportsDeveloperPrompt)
				return false;
		}

		string systemPrompt;
		SubmissionOutcome preparation;
		try
			preparation = preparePrompt({
				auto typeDef = taskTypeCatalog.getTaskTypesForProject(td.projectPath).byName(td.taskType);
				if (compactAgent is null)
					systemPrompt = taskSystemPromptForMessage(td, typeDef, td.overrides.system_prompt_template);
				else
					systemPrompt = renderTaskRolePrompt(td, typeDef, td.overrides.system_prompt_template, live: binding);
			});
		catch (Exception e)
		{
			errorf("Failed to prepare prompt for task %d: %s", tid, e.toString());
			preparation = SubmissionOutcome(e);
		}
		if (preparation.rejection !is null)
		{
			auto reason = preparation.rejection.msg;
			// Publish after the compaction event reaches history and clients.
			onNextTick(socketManager, {
				historyPipeline.appendTaskDiagnostic(tid,
					"Failed to deliver post-compaction reminder", reason);
				taskList.broadcastTaskUpdate(tid);
			});
			return false;
		}
		if (systemPrompt.length == 0)
			return false;

		auto claim = taskSessionRunner.claimTurn(tid, TurnPurpose.aside);
		td.compactionReminderInFlight = true;
		auto reminder = buildPostCompactionReminder(td.taskType, systemPrompt);
		auto reminderMeta = systemMessageNormalizer.buildKnownSystemMessageMeta(
			KnownSystemMessageKind.postCompactionTaskModeReminder);
		auto submission = sendPreparedTaskMessage(tid, target, claim, [ContentBlock("text", reminder)],
			null, reminderMeta, compactAgent: compactAgent,
			manualCodexReminder: manual && codex !is null);
		submission.then((SubmissionOutcome outcome) {
				scope(success) taskSessionRunner.settleClaim(tid, claim, outcome);
				auto e = outcome.rejection;
				if (e is null || outcome.cancelled)
					return;
				auto rejected = tid in tasks;
				assert(rejected !is null,
					"Compaction reminder task disappeared during submission");
				rejected.compactionReminderInFlight = false;
				reportUnavailableTaskAgent(tid, "Failed to deliver post-compaction reminder", e.msg);
				taskList.broadcastTaskUpdate(tid);
			}).except(&failFast).ignoreResult();
		return true;
	}

	package(cydo.server) bool tryGetArchiveTask(int tid, out ArchiveTaskSnapshot task)
	{
		auto td = tid in tasks;
		if (td is null)
			return false;
		task = ArchiveTaskSnapshot(td.tid, td.parentTid, td.archived, td.archiving,
			taskRunning(*td), td.workspace, td.projectPath, td.resource.isVirtual, td.worktreeTid);
		return true;
	}

	package(cydo.server) ArchiveTaskSnapshot[int] snapshotArchiveTasks()
	{
		ArchiveTaskSnapshot[int] snapshot;
		foreach (tid, ref td; tasks)
			snapshot[tid] = ArchiveTaskSnapshot(td.tid, td.parentTid, td.archived,
				td.archiving, taskRunning(td), td.workspace, td.projectPath, td.resource.isVirtual, td.worktreeTid);
		return snapshot;
	}

	package(cydo.server) void markArchiveQueued(int tid, bool archived)
	{
		auto td = tid in tasks;
		assert(td !is null);
		td.archiving = true;
		td.archivingTo = archived;
	}

	package(cydo.server) bool updateArchiveTaskState(int tid, bool archived, bool archiving)
	{
		auto td = tid in tasks;
		if (td is null)
			return false;
		if (archived && archiving)
		{
			taskSessionRunner.settlePendingExit(tid);
			td = tid in tasks;
			if (td is null)
				return false;
		}
		td.archived = archived;
		td.archiving = archiving;
		td.archivingTo = archived;
		return true;
	}

	package(cydo.server) void sendAsyncArchiveError(WebSocketAdapter ws, int tid, string message)
	{
		clientHub.sendTo(ws, Data(toJson(ErrorMessage("error", message, tid)).representation));
	}

	private Nullable!NativeSessionKey ownedNativeSessionKey(ref const TaskData td,
		scope bool delegate(AgentDriver) matchesDriver = null)
	{
		if (td.status == TaskStatus.importable)
			return Nullable!NativeSessionKey.init;
		auto owned = taskSessionRunner.ownedNativeSession(td.tid, matchesDriver);
		if (owned.isNull)
			return Nullable!NativeSessionKey.init;
		auto session = owned.get;
		return Nullable!NativeSessionKey(NativeSessionKey(session.profile.driver,
			session.profile.root, session.sessionId));
	}

	package(cydo.server) DiscoveryTaskSnapshot[int] snapshotDiscoveryTasks()
	{
		DiscoveryTaskSnapshot[int] snapshot;
		foreach (tid, ref td; tasks)
			snapshot[tid] = DiscoveryTaskSnapshot(tid, td.parentTid, td.projectPath);
		return snapshot;
	}

	private int nativeSessionOwner(const ref NativeSessionKey key)
	{
		const driver = key.driver;
		foreach (tid, ref td; tasks)
		{
			if (td.status == TaskStatus.importable
				|| taskSessionRunner.nativeSessionIdForOwnership(td) != key.sessionId)
				continue;
			auto owned = ownedNativeSessionKey(td, candidate => candidate == driver);
			if (!owned.isNull && owned.get == key)
				return tid;
		}
		return 0;
	}

	/// Batch availability resolves only candidate owners, once per task.
	private NativeSessionOwners snapshotImportOfferOwners()
	{
		NativeSessionCandidates candidates;
		foreach (ref record; importableScanRecords_)
			candidates.sessions[record.key.sessionId][record.key.driver] = true;
		return snapshotNativeSessionOwners(candidates);
	}

	package(cydo.server) NativeSessionOwners snapshotNativeSessionOwners(const ref NativeSessionCandidates candidates)
	{
		NativeSessionOwners owners;
		if (candidates.sessions.length == 0 && candidates.drivers.length == 0)
			return owners;
		foreach (tid, ref td; tasks)
		{
			if (td.status == TaskStatus.importable)
				continue;
			auto id = taskSessionRunner.nativeSessionIdForOwnership(td);
			if (id.length == 0)
				continue;
			auto drivers = candidates.drivers.length > 0
				? &candidates.drivers : id in candidates.sessions;
			if (drivers is null)
				continue;
			auto owned = ownedNativeSessionKey(td, driver => (driver in *drivers) !is null);
			if (!owned.isNull && owned.get !in owners)
				owners[owned.get] = tid;
		}
		return owners;
	}

	private ConfiguredNativeHistoryContext[] snapshotNativeHistoryContexts()
	{
		import std.algorithm : sort, uniq;
		import std.array : array;

		auto agentNames = config.agents.byKey.array;
		agentNames.sort();
		auto workspaceNames = config.workspaces.dup;
		workspaceNames.sort!((a, b) => a.name < b.name);
		ConfiguredNativeHistoryContext[] contexts;
		foreach (agentName; agentNames)
		{
			contexts ~= ConfiguredNativeHistoryContext(agentName, "", "", false);
			foreach (ref workspace; workspaceNames)
				contexts ~= ConfiguredNativeHistoryContext(agentName, workspace.name,
					"", false);
		}
		return contexts;
	}

	package(cydo.server) void withTaskMutationTransaction(scope void delegate() work)
	{
		persistence.db.db.exec("BEGIN TRANSACTION;");
		scope (failure) persistence.db.db.exec("ROLLBACK TRANSACTION;");
		work();
		persistence.db.db.exec("COMMIT TRANSACTION;");
	}


	package(cydo.server) ImportableReconciliationCommit reconcileImportableTasks(
		ulong scanGeneration, ImportableTaskSpec[] desired)
	{
		import std.conv : to;
		import std.datetime : Clock;

		if (scanGeneration < importableScanGeneration_)
			return null;

		ImportableTaskSpec[] accepted;
		HistoryAccess[] acceptedAccess;
		foreach (ref spec; desired)
		{
			auto resolution = resolveImportableScanRecord(spec.scanRecord);
			if (resolution.kind != TaskHistoryResolutionKind.access)
				continue;
			auto scannedPath = spec.scanRecord.discovered.exactHistoryPath;
			enforce(exists(scannedPath) && isFile(scannedPath),
				"Validated importable history locator disappeared before reconciliation");
			accepted ~= spec;
			acceptedAccess ~= resolution.requireAccess();
		}

		int[string] existingByKey;
		foreach (ref identity; persistence.loadImportableIdentities())
		{
			auto task = identity.tid in tasks;
			assert(task !is null && task.status == TaskStatus.importable,
				"Persisted importable identity must belong to an in-memory importable task");
			auto key = DiscoveryService.sessionKey(identity.driver, identity.profileRoot, identity.sessionId);
			assert(key !in existingByKey, "Persisted importable session identities must be unique");
			existingByKey[key] = identity.tid;
		}
		size_t importableCount;
		foreach (ref td; tasks)
			importableCount += td.status == TaskStatus.importable;
		enforce(existingByKey.length == importableCount,
			"Persisted and in-memory importable task counts must match");

		struct KeptImportable
		{
			int tid;
			ImportableTaskSpec spec;
			bool metadataChanged;
			bool historyChanged;
			Watermark watermark;
		}

		TaskData[int] stagedTasks;
		ImportableScanRecord[int] stagedRecords;
		KeptImportable[] kept;
		int[] created;
		foreach (i, ref spec; accepted)
		{
			auto nativeKey = spec.scanRecord.key;
			auto key = DiscoveryService.sessionKey(nativeKey);
			auto access = acceptedAccess[i];
			if (auto matchedTid = key in existingByKey)
			{
				auto tid = *matchedTid;
				auto td = &tasks[tid];
				auto metadataChanged = td.title != spec.title || td.lastActive != spec.lastActive
					|| td.projectPath != spec.projectPath || td.agentName != spec.agentName;
				if (metadataChanged)
					persistence.updateImportableTask(tid, spec.projectPath, spec.agentName,
						spec.title, spec.lastActive);
				auto previous = tid in importableScanRecords_;
				auto historyChanged = previous is null || previous.discovered != spec.scanRecord.discovered;
				kept ~= KeptImportable(tid, spec, metadataChanged, historyChanged,
					historyChanged ? historyWatermark(access) : Watermark.init);
				stagedRecords[tid] = spec.scanRecord;
				existingByKey.remove(key);
				continue;
			}

			auto createdAt = Clock.currStdTime;
			auto tid = persistence.createImportableTask(spec.projectPath, spec.agentName,
				to!string(nativeKey.driver), nativeKey.profileRoot, nativeKey.sessionId,
				spec.title, createdAt, spec.lastActive);
			auto td = TaskData(tid, "", spec.projectPath);
			td.status = TaskStatus.importable;
			td.agentName = spec.agentName;
			td.agentSessionId = spec.scanRecord.key.sessionId;
			td.title = spec.title;
			td.createdAt = createdAt;
			td.lastActive = spec.lastActive;
			configureHistoryDriver(td);
			td.history.reset(historyWatermark(access));
			td.processQueue = new TaskProcessQueue(
				makeProcessQueueSF(tid),
				ProcessState.Dead,
			);
			stagedTasks[tid] = move(td);
			stagedRecords[tid] = spec.scanRecord;
			created ~= tid;
		}

		auto removed = existingByKey.values;
		Persistence.DeletedTaskDraft[int] deletedDrafts;
		foreach (tid; removed)
		{
			auto deleted = persistence.deleteTask(tid);
			if (!deleted.isNull)
				deletedDrafts[tid] = deleted.get;
		}

		return () {
			enforce(scanGeneration >= importableScanGeneration_,
				"A stale discovery generation cannot replace importable session records");
			foreach (tid; removed)
			{
				if (auto deleted = tid in deletedDrafts)
					logDraftWrite(tid, deleted.status, "importable-refresh-delete", deleted.draft, "");
				taskSessionRunner.discardPendingExit(tid);
				clientHub.forgetTask(tid);
				jsonlTracker.forgetClaudePromptVerdict(tid);
				tasks.remove(tid);
			}
			foreach (tid, ref td; stagedTasks)
				tasks[tid] = move(td);
			foreach (ref entry; kept)
			{
				if (!entry.metadataChanged)
					continue;
				auto td = &tasks[entry.tid];
				td.projectPath = entry.spec.projectPath;
				td.agentName = entry.spec.agentName;
				configureHistoryDriver(*td);
				td.title = entry.spec.title;
				td.lastActive = entry.spec.lastActive;
			}
			importableScanGeneration_ = scanGeneration;
			importableScanRecords_ = move(stagedRecords);
			foreach (ref entry; kept)
			{
				if (!entry.historyChanged)
					continue;
				jsonlTracker.invalidateLineage(entry.tid);
				resetSubmissionLineage(entry.tid, entry.watermark);
				emitTaskReload(entry.tid, TaskReloadReason.history_lineage);
			}
			foreach (tid; removed)
				publishTaskDeletion(tid);
			auto owners = snapshotImportOfferOwners();
			foreach (tid; created)
			{
				auto td = tid in tasks;
				assert(td !is null,
					"Committed importable task is missing before its broadcast");
				logDraftWrite(tid, TaskStatus.importable, "importable-create", "", "");
				taskList.broadcastTaskCreated(TaskCreatedMessage("task_created", tid, "",
					(*td).projectPath, 0, ""));
				taskList.sendTaskUpdate(*td, taskLaunchAvailability(*td, false, &owners));
			}
			foreach (ref entry; kept)
				if (entry.metadataChanged)
				{
					auto td = &tasks[entry.tid];
					taskList.sendTaskUpdate(*td, taskLaunchAvailability(*td, false, &owners));
				}
		};
	}

	package(cydo.server) void broadcastDiscoveryWorkspaces(WorkspaceInfo[] workspaces)
	{
		clientHub.broadcast(buildWorkspacesList(workspaces));
		// Diagnose eligibility on discovery publications, without repeating the
		// reasons on every task snapshot or client connection.
		auto owners = snapshotImportOfferOwners();
		foreach (ref task; tasks)
			if (task.status == TaskStatus.importable)
				taskList.publishAvailabilityChange(task, taskLaunchAvailability(task, true, &owners));
	}

	package(cydo.server) void broadcastDiscoveryScanStatus(bool active)
	{
		clientHub.broadcast(toJson(ScanStatusMessage("scan_status", active)));
	}

	package(cydo.server) int createTask(string workspace = "", string projectPath = "", string agentName = "",
		string entryPoint = "")
	{
		assert(taskCreationRefusal(workspace, projectPath) is null,
			"Callers must refuse task creation outside configured workspaces before creating the task");
		auto tid = reserveTask(workspace, projectPath, agentName, entryPoint);
		registerReservedTask(tid, workspace, projectPath, agentName, entryPoint);
		return tid;
	}

	package(cydo.server) int reserveTask(string workspace, string projectPath, string agentName, string entryPoint = "")
	{
		return persistence.createTask(workspace, projectPath, agentName, entryPoint);
	}

	package(cydo.server) void registerReservedTask(int tid, string workspace, string projectPath, string agentName,
		string entryPoint = "")
	{
		auto td = TaskData(tid, workspace, projectPath);
		td.agentName = agentName;
		td.entryPoint = entryPoint;
		configureHistoryDriver(td);
		td.history.reset(Watermark.none()); // New tasks have no JSONL to load
		import std.datetime : Clock;
		td.createdAt = Clock.currStdTime;
		td.lastActive = td.createdAt;
		logDraftWrite(tid, td.status, "task-create", "", "");
		tasks[tid] = move(td);
		tasks[tid].processQueue = new TaskProcessQueue(
			makeProcessQueueSF(tid),
			ProcessState.Dead,
		);
	}

	package(cydo.server) TaskData* lookupTask(int tid)
	{
		return tid in tasks;
	}

	package(cydo.server) void initializeLoadedResources()
	{
		indexLoadedResources();
		foreach (resources; resourceTasks)
			foreach (tid; resources)
				if (!tasks[tid].needsRewindDiscovery())
					historyPipeline.resolveResource(tid);
	}

	package(cydo.server) void indexLoadedResources()
	{
		foreach (tid, ref task; tasks)
		{
			if (!task.resource.isVirtual)
				continue;
			enforce(task.agentSessionId.length == 0 && task.worktreeTid == 0,
				"Virtual task must not own a session or use a worktree");
			enforce(task.status == TaskStatus.completed || task.status == TaskStatus.failed,
				"Virtual task requires a terminal persisted status");
			enforce(task.resource.id.length != 0, "Virtual task requires a native resource id");
			enforce(task.resource.kind != TaskResourceKind.claude_subagent || task.resourceToolUseId.length > 0,
				"Claude subagent requires its launch tool-use ID");
			auto owner = ownerTid(task, &lookupTask);
			auto resources = &resourceTasks.require(owner);
			enforce(task.resource !in *resources, "Duplicate virtual task resource");
			(*resources)[task.resource] = tid;
			task.agentName = tasks[owner].agentName;
		}
	}

	package(cydo.server) enum ResourceDiscoveryOrigin { historyReplay, live }

	package(cydo.server) void discoverFileResources(int owner, ResourceDiscovery[] discoveries)
	{
		auto accepted = discoverResourceTasks(owner, discoveries, ResourceDiscoveryOrigin.historyReplay);
		auto resources = owner in resourceTasks;
		if (resources is null)
			return;
		auto agent = taskSessionRunner.taskAgent(owner);
		if (agent is null || agent.driver != AgentDriver.claude)
			return;
		foreach (resource, tid; *resources)
			if (resource.kind == TaskResourceKind.claude_pre_undo && resource !in accepted)
			{
				tasks[tid].resourceHistoryByteLimit.nullify();
				tasks[tid].resourceMarkerAbsent = true;
				historyPipeline.resolveResource(tid);
			}
	}

	package(cydo.server) bool discoverLiveResourceTask(int owner, ref ResourceDiscovery discovery)
	{
		auto accepted = discoverResourceTasks(owner, [discovery], ResourceDiscoveryOrigin.live);
		auto resolved = discovery.resource in accepted;
		if (resolved is null)
			return false;
		discovery = *resolved;
		return true;
	}

	package(cydo.server) ResourceDiscovery[TaskResource] discoverResourceTasks(int owner, ResourceDiscovery[] discoveries,
		ResourceDiscoveryOrigin origin)
	{
		import std.algorithm : canFind;
		import std.traits : EnumMembers;

		auto indexed = owner in resourceTasks;
		ResourceDiscovery[TaskResource] candidates;
		foreach (discovery; discoveries)
			candidates[discovery.resource] = discovery;

		string checkIdentity(ResourceDiscovery discovery)
		{
			auto resource = discovery.resource;
			if (!resource.isVirtual || !resource.id.length || ![EnumMembers!TaskResourceKind].canFind(resource.kind)
				|| !discovery.title.length || (resource.kind == TaskResourceKind.claude_subagent && !discovery.toolUseId.length))
				return "Invalid launch identity.";
			if (indexed !is null)
				if (auto tid = resource in *indexed)
				{
					auto task = &tasks[*tid];
					auto identity = resourceIdentity(*task, owner, &lookupTask);
					if (discovery.parentId != identity.parentId || discovery.toolUseId != identity.toolUseId)
						return "Launch identity changed.";
				}
			return null;
		}

		bool scanned;
		string scanError;
		void scanSidecars()
		{
			scanned = true;
			try
			{
				auto resolution = resolveTaskHistory(owner);
				if (resolution.kind == TaskHistoryResolutionKind.access)
				{
					auto access = resolution.requireAccess();
					foreach (ancestor; access.agent.discoverResources(access, null))
						if (ancestor.resource !in candidates || !candidates[ancestor.resource].toolUseId.length)
							candidates[ancestor.resource] = ancestor;
				}
			}
			catch (Exception failure)
				scanError = failure.msg;
		}

		ResourceDiscovery[] batch;
		ResourceDiscovery[TaskResource] accepted;
		foreach (discovery; discoveries)
		{
			if (discovery.resource in accepted)
				continue;
			auto current = discovery;
			auto scanClaudeSidecars = origin == ResourceDiscoveryOrigin.live
				&& current.resource.kind == TaskResourceKind.claude_subagent;
			if (scanClaudeSidecars && !current.toolUseId.length)
			{
				if (!scanned)
					scanSidecars();
				auto identity = candidates[current.resource];
				if (!identity.toolUseId.length)
				{
					reportResourceDiscoveryFailure(owner, discovery,
						scanError is null ? "Could not resolve launch metadata." : scanError, origin);
					continue;
				}
				current.title = identity.title;
				current.parentId = identity.parentId;
				current.toolUseId = identity.toolUseId;
				candidates[current.resource] = current;
			}
			ResourceDiscovery[] chain;
			bool[TaskResource] seen;
			string error;
			while (true)
			{
				if ((error = checkIdentity(current)) !is null)
					break;
				chain ~= current;
				if (current.parentId is null)
					break;
				seen[current.resource] = true;
				auto parent = TaskResource(current.resource.kind, current.parentId);
				if ((indexed !is null && parent in *indexed) || parent in accepted)
					break;
				if (parent in seen)
				{
					error = "Cycle in resource discoveries.";
					break;
				}
				if (scanClaudeSidecars && parent !in candidates && !scanned)
					scanSidecars();
				auto ancestor = parent in candidates;
				if (ancestor is null)
				{
					error = scanClaudeSidecars && scanError !is null
						? scanError : "Could not resolve ancestor " ~ parent.id ~ ".";
					break;
				}
				current = *ancestor;
			}
			if (error !is null)
			{
				reportResourceDiscoveryFailure(owner, discovery, error, origin);
				continue;
			}
			foreach (entry; chain)
			{
				accepted[entry.resource] = entry;
				batch ~= entry;
			}
		}
		if (batch.length)
			allocateResourceTasks(owner, batch);
		return accepted;
	}

	private void reportResourceDiscoveryFailure(int owner, ResourceDiscovery discovery, string detail,
		ResourceDiscoveryOrigin origin)
	{
		auto subject = TaskSessionRunner.resourceKindSubject(discovery.resource.kind);
		auto message = makeTaskDiagnosticEventJson(subject ~ " discovery failed",
			discovery.resource.id ~ ": " ~ detail);
		auto retention = origin == ResourceDiscoveryOrigin.live
			? HistoryEventRetention.task : HistoryEventRetention.generation;
		reportResourceDiagnostic(owner, discovery.resource, TranslatedEvent(message, discovery.discoverySource), retention);
	}

	private void reportResourceDiagnostic(int owner, TaskResource resource, TranslatedEvent event,
		HistoryEventRetention retention)
	{
		auto resources = owner in resourceTasks;
		auto tid = resources is null ? null : resource in *resources;
		if (tid is null)
		{
			if (taskSessionRunner.noteUnmappedResourceViolation(owner, resource))
				historyPipeline.appendAndBroadcastTaskEvent(owner, event, retention: retention);
		}
		else if (auto scopeToken = taskSessionRunner.resourceDiagnosticScope(owner, resource))
			historyPipeline.retainResourceDiagnostic(*tid, scopeToken, event);
	}

	package(cydo.server) int[] allocateResourceTasks(int owner, ResourceDiscovery[] batch)
	{
		import std.datetime : Clock;
		import std.traits : EnumMembers;
		import std.algorithm : canFind;

		auto ownerTask = enforce(owner in tasks, "Resource owner does not exist");
		enforce(!ownerTask.resource.isVirtual && ownerTask.status != TaskStatus.importable,
			"Resource owner must be a durable whole-session task");
		enforce(taskSessionRunner.nativeSessionIdForOwnership(*ownerTask).length > 0,
			"Resource owner must have a native session ID");
		ResourceDiscovery[TaskResource] discoveries;
		foreach (ref discovery; batch)
		{
			enforce(discovery.resource.isVirtual && discovery.resource.id.length != 0
				&& [EnumMembers!TaskResourceKind].canFind(discovery.resource.kind),
				"Discovery requires a kind and durable native id");
			enforce(discovery.title.length > 0, "Resource discovery requires a title");
			enforce(discovery.resource.kind != TaskResourceKind.claude_subagent || discovery.toolUseId.length > 0,
				"Claude subagent requires its launch tool-use ID");
			enforce(discovery.resource !in discoveries, "Duplicate resource discovery in batch");
			discoveries[discovery.resource] = discovery;
		}

		auto indexedResources = owner in resourceTasks;
		int* indexed(TaskResource resource)
		{
			return indexedResources is null ? null : resource in *indexedResources;
		}

		bool[TaskResource] visiting;
		bool[TaskResource] validated;
		TaskResource[] ordered;
		void validate(TaskResource resource)
		{
			if (resource in validated)
				return;
			enforce(resource !in visiting, "Cycle in resource discoveries");
			visiting[resource] = true;
			auto discovery = discoveries[resource];
			int parent = owner;
			if (discovery.parentId !is null)
			{
				auto parentResource = TaskResource(resource.kind, discovery.parentId);
				if (auto parentTid = indexed(parentResource))
					parent = *parentTid;
				else
				{
					enforce(parentResource in discoveries, "Missing parent resource discovery");
					validate(parentResource);
					parent = 0;
				}
			}
			if (auto resourceTid = indexed(resource))
			{
				auto existing = &tasks[*resourceTid];
				enforce(parent != 0 && existing.parentTid == parent, "Virtual task parent changed");
				enforce(existing.resourceToolUseId == discovery.toolUseId, "Virtual task launch tool-use ID changed");
			}
			visiting.remove(resource);
			validated[resource] = true;
			ordered ~= resource;
		}
		foreach (ref discovery; batch)
			validate(discovery.resource);
		if (!ordered.length)
			return null;

		struct AppliedResource
		{
			int tid;
			int parent;
			TaskStatus status;
			string relation;
			bool created;
			HistoryEventPipeline.ResourceRunUpdate run;
		}

		AppliedResource[TaskResource] applied;
		withTaskMutationTransaction({
			foreach (resource; ordered)
			{
				auto discovery = discoveries[resource];
				int parent = owner;
				if (discovery.parentId !is null)
				{
					auto parentResource = TaskResource(resource.kind, discovery.parentId);
					if (auto parentTid = indexed(parentResource))
						parent = *parentTid;
					else
						parent = applied[parentResource].tid;
				}
				auto existingTid = indexed(resource);
				HistoryEventPipeline.ResourceRunUpdate run;
				if (resource.kind == TaskResourceKind.codex_thread)
					assert(discovery.runState == ResourceRunState.unknown);
				else
					run = historyPipeline.prepareResourceRun(
						existingTid is null ? null : &tasks[*existingTid], discovery);
				auto status = run.state == ResourceRunState.failed
					? TaskStatus.failed : TaskStatus.completed;
				if (existingTid !is null)
				{
					auto existingStatus = tasks[*existingTid].status;
					if (run.state != ResourceRunState.finished
						&& run.state != ResourceRunState.failed)
						status = existingStatus;
					if (existingStatus != status)
						persistence.setStatus(*existingTid, status);
					applied[resource] = AppliedResource(*existingTid, parent, status, run: run);
				}
				else
				{
					auto relation = resource.kind == TaskResourceKind.claude_pre_undo
						? "undo-backup" : "native-subagent";
					auto tid = persistence.allocateResourceTask(owner, parent, resource.kind, resource.id,
						relation, discovery.title, status, discovery.toolUseId);
					applied[resource] = AppliedResource(tid, parent, status, relation, true, run);
				}
			}
		});

		auto resources = &resourceTasks.require(owner);
		int[] updates;
		foreach (resource; ordered)
		{
			auto discovery = discoveries[resource];
			auto row = applied[resource];
			auto tid = row.tid;
			if (row.created)
			{
				auto task = TaskData(tid, ownerTask.workspace, ownerTask.projectPath);
				task.agentName = ownerTask.agentName;
				task.parentTid = row.parent;
				task.resource = resource;
				task.resourceToolUseId = discovery.toolUseId;
				task.relationType = row.relation;
				task.title = discovery.title;
				task.titleGenDone = true;
				task.createdAt = task.lastActive = Clock.currStdTime;
				task.processQueue = new TaskProcessQueue(makeProcessQueueSF(tid), ProcessState.Dead);
				tasks[tid] = move(task);
				(*resources)[resource] = tid;
			}

			auto task = &tasks[tid];
			task.status = row.status;
			task.resourceDirectInput = discovery.directInput;
			task.resourceHistoryByteLimit = discovery.historyByteLimit;
			task.resourceMarkerAbsent = false;
			if (resource.kind != TaskResourceKind.codex_thread)
				historyPipeline.applyResourceRun(tid, row.run);
			else if (row.created)
				taskSessionRunner.associateResource(owner, tid);

			updates ~= tid;
		}

		int[] tids;
		foreach (ref discovery; batch)
			tids ~= (*resources)[discovery.resource];
		foreach (tid; updates)
			if (taskSessionRunner.attachResourceRoute(owner, tid))
				historyPipeline.resourceRouteAttached(tid);
		foreach (tid; updates)
			historyPipeline.resolveResource(tid);
		broadcastTaskUpdates(updates);
		return tids;
	}

	package(cydo.server) int[] codexRunResources(int owner)
	{
		int[] tids;
		if (auto resources = owner in resourceTasks)
			foreach (resource, tid; *resources)
				if (resource.kind == TaskResourceKind.codex_thread)
					tids ~= tid;
		return tids;
	}

	package(cydo.server) void applyNativeRun(int tid, NativeRunView view)
	{
		auto task = &tasks[tid];
		assert(task.resource.kind == TaskResourceKind.codex_thread);
		if (task.resourceNativeRun == view)
			return;
		task.resourceNativeRun = view;
		if (!view.running && view.outcome != NativeRunOutcome.none)
		{
			auto status = view.outcome == NativeRunOutcome.failed ? TaskStatus.failed : TaskStatus.completed;
			if (task.status != status)
			{
				persistence.setStatus(tid, status);
				task.status = status;
			}
		}
		taskList.broadcastTaskUpdate(tid);
	}

	package(cydo.server) void routeResourceMirrorRows(int owner, TaskResource resource, string[] rows)
	{
		if (!rows.length)
			return;
		auto resources = owner in resourceTasks;
		auto tid = resources is null ? null : resource in *resources;
		if (tid !is null)
		{
			assert(tasks[*tid].resource == resource);
			if (historyPipeline.appendResourceRows(*tid, rows))
				return;
		}
		auto message = makeTaskDiagnosticEventJson("Claude subagent mirror rows dropped",
			"Subagent " ~ resource.id ~ " sent transcript rows outside a live run.");
		reportResourceDiagnostic(owner, resource, TranslatedEvent(message, rows[0]), HistoryEventRetention.task);
	}

	package(cydo.server) void deliverResourceRuns(int owner)
	{
		if (auto resources = owner in resourceTasks)
			foreach (resource, tid; *resources)
				if (resource.kind != TaskResourceKind.codex_thread)
					historyPipeline.deliverResourceRun(tid);
	}

	package(cydo.server) void releaseResourceRuns(int owner)
	{
		if (auto resources = owner in resourceTasks)
			foreach (resource, tid; *resources)
				if (resource.kind != TaskResourceKind.codex_thread)
					historyPipeline.releaseResourceRun(tid);
	}

	package(cydo.server) void refreshOwnerResourceHistory(int owner)
	{
		if (auto resources = owner in resourceTasks)
		{
			auto tids = (*resources).values;
			foreach (tid; tids)
				historyPipeline.resolveResource(tid);
			broadcastTaskUpdates(tids);
		}
	}

	package(cydo.server) void recordResourceFeedActivity(int tid)
	{
		assert(tasks[tid].resource.isVirtual);
		touchAndPersistLastActive(tid);
		taskList.broadcastTaskUpdate(tid);
	}

	package(cydo.server) TaskHistoryResolution resolveTaskHistory(int tid)
	{
		auto td = tid in tasks;
		assert(td !is null, format!"History requested for missing task %d"(tid));
		if (td.status != TaskStatus.importable)
			return taskSessionRunner.resolveTaskHistory(tid);
		auto record = tid in importableScanRecords_;
		auto resolution = record is null || (*record).scanGeneration != importableScanGeneration_
			? TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.context, td.agentName, td.agentSessionId,
				"The importable session offer is no longer part of the current scan",
				NativeHistoryRule.init, NativeHistoryProfile.init))
			: resolveImportableScanRecord(*record);
		if (resolution.kind == TaskHistoryResolutionKind.unavailable)
			taskList.publishAvailabilityChange(*td, taskLaunchAvailability(*td));
		return resolution;
	}

	private void requireUnownedImportPreview(ref TaskData task)
	{
		if (auto owner = importOfferOwner(task))
		{
			taskList.publishAvailabilityChange(task, TaskLaunchAvailability(false, Nullable!(string[])(null), ImportUnavailableReason.owned));
			throw new Exception(format!"This conversation is already open in task %d"(owner));
		}
	}

	package(cydo.server) void publishResourceHistoryReset(int tid)
	{
		emitTaskReload(tid, TaskReloadReason.history_lineage);
		taskList.broadcastTaskUpdate(tid);
	}

	package(cydo.server) HistoryAccess resolveImportPreview(ref TaskData task, string workspace)
	{
		import std.algorithm : canFind;

		requireUnownedImportPreview(task);
		if (workspace.length > 0)
		{
			ImportPreparation prepared;
			if (auto refusal = importWorkspaceRefusal(task, workspace, 0, prepared, true))
			{
				taskList.publishAvailabilityChange(task, taskLaunchAvailability(task));
				throw new Exception(refusal);
			}
			if (auto published = taskList.publishedAvailability(task.tid))
				if (!published.importDestinations.get.canFind(workspace))
					taskList.publishAvailabilityChange(task, taskLaunchAvailability(task));
			prepared.access.previewWorkspace = Nullable!string(workspace);
			return prepared.access;
		}
		auto resolution = resolveTaskHistory(task.tid);
		enforce(resolution.kind == TaskHistoryResolutionKind.access,
			resolution.kind == TaskHistoryResolutionKind.unavailable
				? resolution.requireUnavailable().detail : "Import preview history is unavailable");
		auto access = resolution.requireAccess();
		auto context = ConfiguredNativeHistoryContext(task.agentName, workspace, task.repoPath, false,
			TaskIsolationOverrides(task.overrides));
		auto resolved = resolveNativeHistoryContext(config, access.agent, context, agentScopeHost_, runtimeBase, &nativeHistoryEnv);
		enforce(resolved.profile.sameHistory(access.profile) && task.agentSessionId == access.sessionId,
			"Import preview for session " ~ access.sessionId ~ " belongs to " ~ access.profile.root
				~ " but the selected checkout resolves to " ~ resolved.profile.root);
		access.previewWorkspace = Nullable!string(workspace);
		return access;
	}

	private TaskHistoryResolution resolveImportableScanRecord(
		const ref ImportableScanRecord record)
	{
		string failure = "No current configured profile produces this importable session";
		foreach (ref context; record.producingContexts)
		{
			auto agent = tryCreateConfiguredAppAgent(context.agentName);
			if (agent is null)
				continue;
			ResolvedNativeHistoryContext resolved;
			try
				resolved = resolveNativeHistoryContext(config, agent, context, agentScopeHost_, runtimeBase, &nativeHistoryEnv);
			catch (Exception e)
			{
				failure = e.msg;
				continue;
			}
			if (resolved.profile.driver != record.key.driver
				|| resolved.profile.root != record.key.profileRoot)
				continue;
			if (!exists(record.discovered.exactHistoryPath)
				|| !isFile(record.discovered.exactHistoryPath))
				return TaskHistoryResolution.unavailable(UnavailableHistory(
					UnavailableHistoryKind.profilePath, record.agentName,
					record.key.sessionId,
					"The importable session locator is unavailable", resolved.rule,
					resolved.profile));
			try
			{
				auto file = File(record.discovered.exactHistoryPath, "r");
			}
			catch (Exception e)
				return TaskHistoryResolution.unavailable(UnavailableHistory(
					UnavailableHistoryKind.profilePath, record.agentName,
					record.key.sessionId, e.msg, resolved.rule, resolved.profile));
			if (auto driver = HistoryAccess.driverServingHistory(resolved.agent))
			{
				if (context.agentName != record.agentName)
					continue;
				return TaskHistoryResolution.access(HistoryAccess.driverServed(driver,
					resolved.profile, record.key.sessionId));
			}
			return TaskHistoryResolution.access(HistoryAccess(resolved.agent,
				resolved.profile, record.key.sessionId,
				record.discovered.exactHistoryPath));
		}
		return TaskHistoryResolution.unavailable(UnavailableHistory(
			UnavailableHistoryKind.context, record.agentName, record.key.sessionId,
			failure, NativeHistoryRule.init, NativeHistoryProfile.init));
	}

	package(cydo.server) void bindJsonlTrackerToTasks()
	{
		jsonlTracker.getTask = (int tid) => tid in tasks ? &tasks[tid] : null;
		jsonlTracker.resolveTaskHistory = &resolveTaskHistory;
		jsonlTracker.resolveLiveHistoryWatch = &resolveLiveHistoryWatch;
		jsonlTracker.onPersistedHistoryPrompt = &taskSessionRunner.confirmNativeSessionFromHistory;
		jsonlTracker.historyGeneration = (int tid) {
			auto td = tid in tasks;
			assert(td !is null, "history generation requested for missing task");
			return td.history.generation;
		};
	}

	private LiveHistoryWatchResolution resolveLiveHistoryWatch(int tid)
	{
		return taskSessionRunner.resolveLiveHistoryWatch(tid);
	}

	package(cydo.server) void reportUnavailableHistory(int tid,
		const ref TaskHistoryResolution resolution)
	{
		reportUnavailableHistory(tid, resolution, false);
	}

	private void reportUnavailableHistory(int tid,
		const ref TaskHistoryResolution resolution, bool reload)
	{
		assert(resolution.kind == TaskHistoryResolutionKind.unavailable,
			"Only unavailable history resolutions may be reported");
		auto td = tid in tasks;
		assert(td !is null, "Unavailable history report requires an existing task");
		assert(!td.resource.isVirtual, "The pipeline installs virtual history diagnostics");
		auto unavailable = resolution.requireUnavailable();
		auto body = unavailableHistoryBody(unavailable);
		if (unavailable.kind == UnavailableHistoryKind.driverRead)
		{
			historyPipeline.appendLoadDiagnostic(tid, "Failed to load session history", body);
			return;
		}
		if (reload)
			td.history.reload(Watermark.unreadable());
		else
			resetSubmissionLineage(tid, Watermark.unreadable());
		td.history.load((ulong) => LoadedHistory.init);
		emitTaskReload(tid, TaskReloadReason.history_unavailable);
		historyPipeline.appendTaskDiagnostic(tid, "Failed to load session history", body);
	}

	package(cydo.server) HistoryForkDestination prepareHistoryForkDestination(int tid, const ref HistoryAccess access,
		const ref HistoryOperationLaunchContext destination)
	{
		import std.uuid : randomUUID;

		auto agent = cast(Agent) destination.history.agent;
		auto sessionId = randomUUID().toString();
		return HistoryForkDestination(sessionId, agent.createHistoryForkDestination(
			sessionId, access.path, destination.history.profile));
	}


	package(cydo.server) TaskAgent taskAgent(const TaskData* task)
	{
		return taskAgent(task, task.agentBound);
	}

	package(cydo.server) TaskAgent taskAgent(const TaskData* task, bool bound)
	{
		auto name = resolveTaskAgentName(config, task.tid, task.agentName, bound);
		return TaskAgent(name, name.configured is null ? null : tryAgentByName(name.configured));
	}

	package(cydo.server) TaskAgent taskAgent(int tid)
	{
		return taskAgent(&tasks[tid]);
	}

	package(cydo.server) void allocatePoolMember(int tid)
	{
		import std.algorithm : canFind;
		import std.conv : to;
		import std.datetime : Clock;
		import std.algorithm : filter;
		import std.array : array;
		import cydo.domain.usage.model_keys : appliesTo, usageModelKey;
		import cydo.protocol : PoolStrategy;

		auto td = &tasks[tid];
		const nowUnix = Clock.currTime.toUnixTime;
		assert(taskAgent(td).name.state == TaskAgentState.unallocatedPool);
		auto pool = config.agents.pools[td.agentName].pool;
		Nullable!long[string] lastUsedStdTime;
		if (pool.strategy != PoolStrategy.round_robin)
			foreach (ref task; tasks)
			{
				auto previous = &lastUsedStdTime.require(task.agentName);
				if (previous.isNull || previous.get < task.lastActive)
					*previous = task.lastActive;
			}
		auto member = poolAllocator.allocate(td.agentName, (string name) {
			MemberFacts facts;
			facts.member = name;
			facts.lastUsedStdTime = lastUsedStdTime.get(name, Nullable!long.init);
			if (pool.strategy == PoolStrategy.score)
			{
				auto agent = tryAgentByName(name);
				facts.driver = agent.driver.to!string;
				auto def = taskTypeCatalog.getTaskTypesForProject(td.projectPath).byName(td.taskType);
				auto definition = def is null ? TaskTypeDef.init : *def;
				facts.modelClass = td.overrides.model_class.isNull
					? resolveModelClass(definition.model_class, td.workspace, name)
					: td.overrides.model_class.get;
				facts.model = TaskSessionRunner.launchModelSpec(td.workspace, name, agent, def, td.overrides).model;
				auto modelKey = usageModelKey(agent.driver, facts.model);
				facts.rows = planUsageService.rowsFor(name, nowUnix)
					.filter!(usage => appliesTo(usage.row, modelKey)).array;
			}
			return facts;
		}, nowUnix);
		persistence.setAgentName(tid, member);
		td.agentName = member;
		configureHistoryDriver(*td);
		touchAndPersistLastActive(tid);
		taskList.broadcastTaskUpdate(tid);
	}

	package(cydo.server) Agent tryAgentByName(string name)
	{
		if (auto p = name in agentsByName)
			return *p;
		auto a = tryCreateConfiguredAppAgent(name);
		if (!a)
			return null;
		agentsByName[name] = a;
		return a;
	}

	package(cydo.server) Agent agentForTask(int tid)
	{
		auto selected = taskAgent(tid);
		assert(selected.name.state != TaskAgentState.unallocatedPool);
		auto configured = selected.require();
		auto binding = taskSessionRunner.sessionBinding(tid);
		return binding is null ? configured : cast(Agent) binding.agent;
	}

	private Agent decorateConfiguredAgent(Agent a, ref AgentConfig ac)
	{
		a.setModelAliases(ac.model_aliases);
		{
			import cydo.agent.drivers.copilot : CopilotAgent;
			if (auto ca = cast(CopilotAgent) a)
			{
				ca.toolDispatch_ = (string tool, string callerTid, string itemId, JSONFragment args, ToolCallCancellation cancellation) =>
					dispatchTool(tool, callerTid, itemId, args, cancellation);
				ca.onToolResultDelivered_ = (string callerTid, McpResult result) =>
					workflowTools.onToolCallDelivered(callerTid, result);
				ca.onToolResultDeliveryFailed_ = (string callerTid, McpResult result) =>
					workflowTools.onMcpDeliveryFailed(callerTid, result);
			}
		}
		return a;
	}

	package(cydo.server) Agent createConfiguredAppAgent(ref CydoConfig config, string agentName)
	{
		auto ac = agentName in config.agents;
		assert(ac !is null);
		return decorateConfiguredAgent(createConfiguredAgent(config, agentName), *ac);
	}

	/// Create an Agent by user-chosen agent name (config.agents key).
	/// Returns null if the name isn't in config.agents.
	package(cydo.server) Agent tryCreateConfiguredAppAgent(string agentName)
	{
		auto ac = agentName in config.agents;
		if (!ac)
			return null;
		return decorateConfiguredAgent(tryCreateConfiguredAgent(config, agentName), *ac);
	}

	/// Finalize pending task runtime state right before the first message starts it.
	/// This keeps draft tasks cheap and defers worktree creation until the task
	/// is actually materialized by the first send.
	private void materializePendingTask(int tid)
	{
		auto td = &tasks[tid];
		if (taskAlive(tid) || td.firstSubmissionAccepted || td.agentBound
			|| (td.status != TaskStatus.pending && td.status != TaskStatus.failed))
			return;

		if (td.entryPoint.length == 0)
			return;

		auto ep = taskTypeCatalog.getEntryPointsForProject(td.projectPath).byName(td.entryPoint);
		if (ep is null)
			return;
		if (td.worktreeTid > 0 || ep.worktree == WorktreeMode.inherit)
			return;
		worktreeAllocator.setupForEdge(tid, td.parentTid, ep.worktree);
	}

	/// Returns a stateFunc delegate bound to a specific tid.
	/// Using a helper function (rather than an inline lambda in a foreach) avoids
	/// the D closure-capture bug where all loop iterations share the same `rowTid`.
	package(cydo.server) Promise!void correctAbortedToolCall(int tid, AgentSession target, string correction)
	{
		if (!taskSessionRunner.canWrite(tid, target))
			return reject!(void, Exception)(new SessionSubmissionCancelled("agent input is closed"));
		auto session = cast(AbortedToolCallCorrection) target;
		if (session is null)
			return resolve();
		return session.correctAbortedToolCall(correction).except((Exception e) {
			if (!taskSessionRunner.canWrite(tid, target))
				throw new SessionSubmissionCancelled("agent input is closed", e);
			throw e;
		});
	}

	package(cydo.server) Promise!void wakeWorkflowTask(int tid, TaskWakeWrite write)
	{
		assert((tid in tasks) !is null,
			format!"Process queue requested for missing task %d"(tid));
		if (tasks[tid].status == TaskStatus.pending)
			transitionTask(tid, TaskStatus.pending, TaskStatus.active,
				TaskNotificationChange.preserve);
		return taskSessionRunner.wakeSession(tid, write);
	}

	package(cydo.server) Promise!ProcessState delegate(ProcessState) makeProcessQueueSF(int tid)
	{
		return taskSessionRunner.makeProcessQueueSF(tid);
	}

	package(cydo.server) void sendBrowserSubmissionReceipt(WebSocketAdapter submitter, int tid,
		Data payload, bool publishLive)
	{
		if (submitter !is null && clientHub.isSubscribed(submitter, tid))
			clientHub.sendTo(submitter, payload);
		if (publishLive)
			clientHub.sendToSubscribedExcept(tid, submitter, payload);
	}

	/// Publish context already translated by the feed.
	package(cydo.server) void onClaudeTranscriptRow(int tid, string, TranslatedEvent[] events)
	{
		if (tid !in tasks)
			return;
		foreach (event; events)
			historyPipeline.appendAndBroadcastTaskEvent(tid, event);
	}

	/// PR #28 hook for the single lineage-scoped stream of persisted Claude
	/// main-transcript rows from the attach catch-up (a file read at attach),
	/// live mirror frames, and the exit catch-up. Within a generation,
	/// UUID-bearing rows are delivered exactly once in file order. UUID-less
	/// rows are delivered at most once and in file order. Consumers must not
	/// depend on their delivery.
	/// This runs synchronously within td.history.generation. The generation
	/// ends at invalidateLineage and td.clearSubmissionCorrelationState().
	/// An invalid row rejects boundary publication for that generation.
	package(cydo.server) bool admitClaudeQueueRow(int tid, string row, int physicalLine, bool identityOnly, string promptUuid)
	{
		auto td = tid in tasks;
		if (td is null)
			return true;

		import cydo.agent.drivers.claude_history_user :
			ClaudeHistoryError, claudeQueueObject, claudeQueueString, partialClaudeQueueString,
			requireClaudeQueueUuid, isClaudeRootUser;

		@JSONPartial static struct Header { @JSONOptional JSONFragment type, uuid, attachment, parent_tool_use_id, isSidechain; }
		@JSONPartial static struct Attachment { @JSONOptional JSONFragment type, source_uuid; }
		Header header;
		string canonical, rowUuid;
		bool isAttachment;
		auto generation = td.history.generation;
		try
		{
			try jsonParse(row, header);
			catch (Exception error)
			{
				// Partial fields only route or attribute the malformed-row diagnostic.
				const uuid = partialClaudeQueueString(header.uuid);
				const registered = uuid.length && td.nativeSubmission(uuid).found;
				isAttachment = partialClaudeQueueString(header.type) == "attachment";
				if (!registered && !isAttachment)
					return true; // Structural errors outside the mirror queue path belong to generic replay.
				if (registered)
					rowUuid = uuid;
				throw new ClaudeHistoryError(error.msg, physicalLine, "record");
			}

			auto rowType = header.type.json.length && header.type.json[0] == '"'
				? claudeQueueString(header.type, physicalLine, "type") : null;
			isAttachment = rowType == "attachment";
			if (header.uuid.json.length && header.uuid.json[0] == '"')
				rowUuid = claudeQueueString(header.uuid, physicalLine, "uuid");
			if (isAttachment && header.attachment.json.length
				&& header.attachment.json[0] != 'n')
			{
				auto attachment = claudeQueueObject!Attachment(header.attachment, physicalLine, "attachment");
				auto type = claudeQueueString(attachment.type, physicalLine, "attachment.type");
				if (type == "queued_command")
				{
					auto uuid = claudeQueueString(attachment.source_uuid, physicalLine, "attachment.source_uuid", false);
					if (attachment.source_uuid.json.length)
						requireClaudeQueueUuid(uuid, physicalLine, "attachment.source_uuid");
					if (identityOnly || !uuid.length || !td.nativeSubmission(uuid).found)
						return true;
					if (!td.canObserveNativeTail(uuid, SubmissionTailState.absorbed, generation)
						|| !jsonlTracker.canObserveClaudeQueueIdentity(tid, uuid, SubmissionTailState.absorbed))
						throw new ClaudeHistoryError("Conflicting absorbed Claude submission " ~ uuid,
							physicalLine, "attachment.source_uuid");
					td.observeNativeTail(uuid, SubmissionTailState.absorbed, generation);
					jsonlTracker.noteNonCanonicalLocalUser(tid, uuid, generation);
				}
				return true;
			}
			if (rowType != "user" || !rowUuid.length
				|| !isClaudeRootUser(header.parent_tool_use_id, header.isSidechain))
				return true;
			if (identityOnly || !promptUuid.length || !td.nativeSubmission(rowUuid).found)
				return true;
			canonical = rowUuid;
			if (!td.canObserveNativeTail(canonical, SubmissionTailState.canonical, generation)
				|| !jsonlTracker.canObserveClaudeQueueIdentity(tid, canonical, SubmissionTailState.canonical))
				throw new ClaudeHistoryError("Conflicting canonical Claude submission " ~ canonical,
					physicalLine, "uuid");
		}
		catch (ClaudeHistoryError error)
		{
			auto location = rowUuid.length ? "Live mirror row " ~ rowUuid
				: isAttachment ? "UUID-less attachment row" : "Live mirror row";
			jsonlTracker.rejectClaudeHistory(tid, location ~ ": " ~ error.msg);
			return false;
		}
		td.observeNativeTail(canonical, SubmissionTailState.canonical, generation);
		jsonlTracker.noteQueueCanonicalIdentity(tid, canonical, row, generation);

		return true;
	}

	package(cydo.server) void appendClaudeMirrorEvent(int tid, string translated)
	{
		import std.datetime : Clock;
		import ae.utils.time.types : AbsTime;

		historyPipeline.appendAndBroadcastTaskEvent(tid,
			TranslatedEvent(translated, null, AbsTime(Clock.currStdTime)));
	}

	package(cydo.server) void touchAndPersistLastActive(int tid)
	{
		if (tid !in tasks)
			return;
		touchTask(tid);
		persistence.setLastActive(tid, tasks[tid].lastActive);
	}

	private bool isSingletonTask(const TaskData* td)
	{
		return td.parentTid <= 0 && td.entryPoint.length > 0
			&& taskTypeCatalog.singletonsForProject(td.projectPath).byName(td.entryPoint) !is null;
	}

	package(cydo.server) void onTaskTurnCompletedAlive(int tid)
	{
		if (tid !in tasks)
			return;
		auto td = &tasks[tid];
		if (!isSingletonTask(td))
		{
			td.needsAttention = true;
			persistence.setNeedsAttention(tid, true);
			if (td.resultText.length > 0)
				td.notificationBody = truncateTitle(td.resultText, 200);
			else
			{
				// Only the text waits for history. It belongs to the notification
				// this turn raises, on the history lineage the turn ran on.
				td.notificationBody = "";
				auto lineage = td.history.lineage;
				bool announced;
				historyPipeline.whenHistoryLoaded(tid, () {
					auto current = tid in tasks;
					if (current is null || current.history.lineage != lineage
						|| !current.needsAttention || current.notificationBody.length > 0)
						return;
					current.notificationBody = extractLastAssistantText(tid);
					if (announced)
						taskList.broadcastTaskUpdate(tid);
				});
				announced = true;
			}
		}
		if (td.status != TaskStatus.alive)
				transitionTask(tid, [TaskStatus.active, TaskStatus.waiting, TaskStatus.completed,
					TaskStatus.failed], TaskStatus.alive,
				TaskNotificationChange.preserve);
		else
			taskList.broadcastTaskUpdate(tid);
		try
			derivedTextJobs.generateSuggestions(tid);
		catch (Exception e)
			warningf("Error generating suggestions: %s", e.msg);
	}

	/// Ask an agent that ended its turn with background work running whether
	/// it is waiting for that work or forgot about it.
	package(cydo.server) void sendBackgroundWorkReminder(int tid, AgentSession target, const(BackgroundWork)[] running)
	{
		import std.algorithm : map;
		import std.array : join;

		auto text = readPromptFile("prompts/background_work_reminder.md", tasks[tid].projectPath, [
			"background_work": running
				.map!(work => "- " ~ work.description ~ " (task ID: " ~ work.id ~ ")")
				.join("\n"),
		]);
		auto claim = taskSessionRunner.claimTurn(tid, TurnPurpose.aside);
		sendKnownSystemMessage(tid, target, claim, KnownSystemMessageKind.backgroundWorkReminder, text)
			.then((SubmissionOutcome outcome) {
				scope(success) taskSessionRunner.settleClaim(tid, claim, outcome);
				auto e = outcome.rejection;
				if (e is null || outcome.cancelled)
					return;
				// The session is gone, and with it the work and the question.
				warningf("Could not send background work reminder to tid=%d: %s", tid, e.msg);
			}).except(&failFast).ignoreResult();
	}

	package(cydo.server) Promise!SubmissionOutcome sendMemoryKillResume(int tid, AgentSession target,
		TurnClaim claim, MemoryKillNotice notice)
	{
		import std.conv : to;

		return workflowTools.sendMemoryKillResume(tid, target, claim, () {
			auto totalMax = config.total_agent_memory.max;
			auto killer = notice.attribution.killer;
			return readPromptFile("prompts/memory_kill_resume.md", tasks[tid].projectPath, [
				"killer": killer == MemoryKiller.oomd ? "oomd" : "kernel",
				"limit": killer == MemoryKiller.kernelTaskLimit ? "task" : "shared",
				"task_memory_max": notice.taskMemoryMax,
				"total_agent_memory_max": totalMax.set ? totalMax.value.toDisplay() : "",
				"oom_kills": notice.attribution.oomKills.to!string,
				"attempt": notice.attempt.to!string,
				"max_attempts": maxMemoryKillResumes.to!string,
				"retries_left": (maxMemoryKillResumes - notice.attempt).to!string,
			]);
		});
	}

	private void cancelExitBackgroundWork(int tid)
	{
		derivedTextJobs.discardInFlightSuggestions(tid);
	}

	package(cydo.server) static Watermark historyWatermark(HistoryAccess access)
	{
		return access.isDriverServed ? Watermark.driverServed() : watermarkFromPath(access.path);
	}

	/// Returns true when the reset already emitted a task reload (unavailable
	/// history), so the caller must not emit a redundant one.
	package(cydo.server) bool resetHistoryWatermarkAfterExit(int tid)
	{
		return resetHistoryWatermark(tid, true);
	}

	package(cydo.server) bool resetHistoryWatermarkOnly(int tid)
	{
		return resetHistoryWatermark(tid, false);
	}

	package(cydo.server) void handleHistoryLineageInvalidated(int tid)
	{
		auto td = tid in tasks;
		assert(td !is null, "history lineage invalidated for missing task");
		jsonlTracker.invalidateLineage(tid);
		auto resolution = resolveTaskHistory(tid);
		if (resolution.kind == TaskHistoryResolutionKind.access)
			resetSubmissionLineage(tid, historyWatermark(resolution.requireAccess()));
		else if (resolution.kind == TaskHistoryResolutionKind.unavailable)
		{
			reportUnavailableHistory(tid, resolution);
			return;
		}
		else
			resetSubmissionLineage(tid, Watermark.none());
		emitTaskReload(tid, TaskReloadReason.history_lineage);
		jsonlTracker.startJsonlWatch(tid);
	}

	package(cydo.server) void resetSubmissionLineage(int tid, Watermark wm)
	{
		if (auto session = sessionForTask(tid))
			session.invalidatePendingSubmittedMessages();
		auto task = &tasks[tid];
		task.clearSubmissionCorrelationState();
		task.history.reset(wm);
	}

	private void scheduleIdleHistoryRelease(int tid)
	{
		onNextTick(socketManager, () { releaseIdleHistory(tid); });
	}

	private void releaseIdleHistory(int tid)
	{
		if (shuttingDown)
			return;
		auto task = tid in tasks;
		if (task is null || task.resource.isVirtual || clientHub.hasSubscribers(tid)
			|| taskSessionRunner.historyOwner(tid) != HistoryOwner.none
			|| !task.history.isLoaded || historyPipeline.hasPendingHistory(tid))
			return;
		auto resolution = resolveTaskHistory(tid);
		if (resolution.kind != TaskHistoryResolutionKind.access)
			return;
		auto watermark = historyWatermark(resolution.requireAccess());
		if (!watermark.isDeferred)
			return;
		jsonlTracker.invalidateLineage(tid);
		deferLoadedHistory(task, watermark);
		infof("Released history for task %d", tid);
	}

	private static void deferLoadedHistory(TaskData* task, Watermark watermark)
	{
		task.clearSubmissionCorrelationState();
		task.history.reload(watermark);
	}

	private bool resetHistoryWatermark(int tid, bool continuingLineage)
	{
		auto task = tid in tasks;
		if (task is null)
			return false;
		assert(!tasks[tid].resource.isVirtual, "The pipeline owns virtual history invalidation");
		auto previousHistoryMode = servedHistoryMode(tid);
		jsonlTracker.invalidateLineage(tid);
		auto resolution = resolveTaskHistory(tid);
		bool reloadEmitted = resolution.kind == TaskHistoryResolutionKind.unavailable;
		if (reloadEmitted)
		{
			if (continuingLineage)
				task.clearSubmissionCorrelationState();
			reportUnavailableHistory(tid, resolution, continuingLineage);
		}
		else
		{
			Watermark wm;
			if (resolution.kind == TaskHistoryResolutionKind.access)
				wm = historyWatermark(resolution.requireAccess());
			else if (resolution.kind == TaskHistoryResolutionKind.orphanAgent)
				wm = Watermark.unreadable();
			if (continuingLineage)
				deferLoadedHistory(task, wm);
			else
				resetSubmissionLineage(tid, wm);
		}
		if (continuingLineage)
			clientHub.unsubscribeAll(tid);
		else if (previousHistoryMode != servedHistoryMode(tid))
			scheduleHistoryOperations(tid);
		return reloadEmitted;
	}

	package(cydo.server) void markYieldGateNagged(int tid, YieldGate gate)
	{
		auto nagged = tasks[tid].naggedYieldGates;
		nagged.mark(gate);
		persistence.setYieldGatesNagged(tid, nagged);
		tasks[tid].naggedYieldGates = nagged;
	}

	package(cydo.server) void requestYieldGateRetry(int tid, YieldGateFinding finding)
	{
		if (tid !in tasks)
			return;
		KnownSystemMessageKind kind;
		string templatePath;
		string failureDiagnostic;
		final switch (finding.gate)
		{
		case YieldGate.outputs:
			kind = KnownSystemMessageKind.missingRequiredOutputs;
			templatePath = "gates/missing_outputs.md";
			failureDiagnostic = "Failed to request missing outputs";
			break;
		case YieldGate.diskCleanup:
			kind = KnownSystemMessageKind.diskCleanupRequest;
			templatePath = "gates/disk_cleanup.md";
			failureDiagnostic = "Failed to request disk cleanup";
			break;
		case YieldGate.worktreeBranch:
			kind = KnownSystemMessageKind.worktreeBranchRequest;
			templatePath = "gates/worktree_branch.md";
			failureDiagnostic = "Failed to request worktree branch switch";
			break;
		}
		auto vars = finding.vars;
		if (finding.gate == YieldGate.outputs)
			vars["missing_outputs"] = finding.detail;
		auto owner = tasks[tid].turns.endRequested ? sessionForTask(tid) : null;
		auto claim = taskSessionRunner.claimTurn(tid, TurnPurpose.gate, owner !is null);
		submitThroughWake((int wakeTid, TaskWakeWrite write) =>
			taskSessionRunner.wakeSession(wakeTid, write, owner: owner),
			tid, (AgentSession target) {
			string body;
			try
				body = readPromptFile(templatePath, tasks[tid].projectPath, vars);
			catch (Exception e)
				return resolve(SubmissionOutcome(e));
			auto msg = wrapKnownSystemMessage(config.system_keyword, kind, body);
			auto outputsMeta = systemMessageNormalizer.buildKnownSystemMessageMeta(
				kind);
			return sendTaskMessage(tid, target, claim, [ContentBlock("text", msg)], null,
				outputsMeta);
		}).then((SubmissionOutcome outcome) {
			scope(success)
				if (owner is null || sessionForTask(tid) is owner)
					taskSessionRunner.settleClaim(tid, claim, outcome);
			auto e = outcome.rejection;
			bool canCloseOwner = owner !is null && !shuttingDown && taskSessionRunner.canWrite(tid, owner);
			scope(success)
				if (canCloseOwner && e !is null)
					taskSessionRunner.endTask(tid);
			if (e is null || outcome.cancelled || (owner !is null
				&& (!canCloseOwner || submissionRejectionKind(e) != BrowserSubmissionRejectionKind.delivery_failed)))
				return;
			auto failed = enforce(tid in tasks, "Gate retry task disappeared during submission");
			if (failed.status == TaskStatus.failed)
				return;
			assert(failed.status == TaskStatus.active || failed.status == TaskStatus.alive
				|| failed.status == TaskStatus.waiting);
			assert((failed.turns.yielded && workflowTools.hasLiveBatchOwner(tid))
				|| owner !is null);
			failed.error = failureNote(e.msg, failureDiagnostic);
			taskSessionRunner.settleFailedOutcome(tid, e.msg, failureDiagnostic);
			historyPipeline.appendTaskDiagnostic(tid, failureDiagnostic, failed.error);
			taskList.broadcastTaskUpdate(tid);
		}).except(&failFast).ignoreResult();
	}

	package(cydo.server) Promise!SubmissionOutcome sendKnownSystemMessage(int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind,
		string body, MessageSource source = MessageSource.harness)
	{
		auto msg = wrapKnownSystemMessage(config.system_keyword, kind, body);
		auto meta = systemMessageNormalizer.buildKnownSystemMessageMeta(kind);
		return sendPreparedKnownSystemMessage(tid, target, claim, [ContentBlock("text", msg)],
			meta, null, source);
	}

	private bool activateRunningTurn(int tid, bool resumeWait)
	{
		auto status = tasks[tid].status;
		if (status == TaskStatus.active || (status == TaskStatus.waiting && !resumeWait))
			return false;
		taskLifecycle.applyTransition(tid, [TaskStatus.pending, TaskStatus.alive,
			TaskStatus.waiting, TaskStatus.completed, TaskStatus.failed],
			TaskStatus.active, TaskNotificationChange.preserve);
		return true;
	}

	package(cydo.server) Promise!SubmissionOutcome sendPreparedKnownSystemMessage(int tid, AgentSession target, TurnClaim claim,
		const(ContentBlock)[] blocks, string cydoMeta, string nonce,
		MessageSource source = MessageSource.harness, void delegate(TaskData*) commit = null)
	{
		return sendTaskMessage(tid, target, claim, blocks, null, cydoMeta, nonce, false, (TaskData* accepted) {
			activateRunningTurn(tid, true);
			if (commit !is null)
				commit(accepted);
		}, source);
	}

	private int[] snapshotTaskIdsForResume()
	{
		int[] tids;
		foreach (tid, ref td; tasks)
			tids ~= tid;
		return tids;
	}

	package(cydo.server) string defaultAgentName(string workspaceName)
	{
		return effectiveDefaultAgentName(config, workspaceName);
	}

	private string defaultTaskType(string workspaceName)
	{
		foreach (ref ws; config.workspaces)
			if (ws.name == workspaceName && ws.default_task_type.length > 0)
				return ws.default_task_type;
		return config.default_task_type;
	}

	package(cydo.server) PermissionSettings permissionSettings(const TaskData* task)
	{
		auto name = taskAgent(task).name.require();
		if (auto binding = taskSessionRunner.sessionBinding(task.tid))
			return binding.sessionConfig.permissions;
		return resolvePermissionSettings(config, name, task.workspace);
	}

	/// Returns the HEAD SHA of the worktree (or main checkout) that the
	/// caller's worktree was forked from, by walking up `td`'s parent chain
	/// past any ancestors that share the same `worktreeTid`. Returns "" if
	/// no suitable ancestor is found or git fails.
	private string getWorktreeForkBaseHead(ref TaskData td)
	{
		import cydo.foundation.process : executeDetached;
		import std.string : strip;

		string forkPath;
		int current = td.parentTid;
		while (current > 0 && current in tasks)
		{
			auto ancestor = &tasks[current];
			if (td.worktreeTid > 0 && ancestor.worktreeTid == td.worktreeTid)
			{
				current = ancestor.parentTid;
				continue;
			}
			if (ancestor.hasWorktree && ancestor.worktreeTid != td.worktreeTid)
				forkPath = taskPathResolver.worktreePath(ancestor);
			else
				forkPath = ancestor.projectPath;
			break;
		}
		if (forkPath.length == 0)
			forkPath = td.projectPath;
		if (forkPath.length == 0)
			return "";

		auto result = executeDetached(["git", "-C", forkPath, "rev-parse", "HEAD"]);
		if (result.status != 0)
		{
			warningf("getWorktreeForkBaseHead: git rev-parse HEAD failed in %s: %s", forkPath, result.output);
			return "";
		}
		return result.output.strip;
	}

	package(cydo.server) DiskScanInput diskScanInput(int tid, immutable(SharedTmpBaseline) baseline)
	{
		import std.algorithm : any;

		auto taskDir = taskPathResolver.taskDir(tasks[tid]);
		auto worktreePath = worktreePathForTaskDir(taskDir);
		bool hostsWorktree = (tasks[tid].ownsWorktree
			|| (tasks[tid].parentTid == 0 && tasks.byValue.any!((ref task) => task.worktreeTid == tid)))
			&& exists(worktreePath);
		return buildDiskScanInput(tid, DiskUsageHost(
			taskDir: (int taskTid) => taskDir,
			sharedTmpPath: &resolveSharedTmpPath,
			sharedTmpBaseline: (int taskTid) => baseline,
			hostsWorktree: (int taskTid) => hostsWorktree,
			worktreePath: (int taskTid) => worktreePath,
			forkBaseSha: (int taskTid) => getWorktreeForkBaseHead(tasks[taskTid]),
			forkRepository: (int taskTid) => tasks[taskTid].repoPath,
		));
	}

	private YieldGateFinding checkOutputGate(int tid)
	{
		return YieldGateFinding(YieldGate.outputs, checkDeclaredOutputs(tid));
	}

	package(cydo.server) YieldGateFinding checkWorktreeBranchGate(int tid)
	{
		auto td = &tasks[tid];
		if (!td.hasWorktree)
			return YieldGateFinding(YieldGate.worktreeBranch);
		if (taskSessionRunner.taskReadOnly(td))
			return YieldGateFinding(YieldGate.worktreeBranch);

		auto wtPath = taskPathResolver.worktreePath(td);
		return evaluateWorktreeBranchGate(worktreeHeadStatus(wtPath, td.worktreeTid),
			wtPath, td.worktreeTid);
	}

	/// Check whether a completing task has produced all declared outputs.
	/// Returns null if all outputs are present, or a message describing what's missing.
	private string checkDeclaredOutputs(int tid)
	{
		import std.algorithm : min;
		import std.file : exists;
		import cydo.foundation.process : executeDetached;
		import std.string : strip;

		auto td = &tasks[tid];
		auto typeDef = taskTypeCatalog.getTaskTypesForProject(td.projectPath).byName(td.taskType);
		if (typeDef is null || typeDef.output_type.length == 0)
			return null;

		string[] missing;

		foreach (ot; typeDef.output_type)
		{
			final switch (ot)
			{
			case OutputType.report:
				auto tdOut = taskPathResolver.outputPath(*td);
				if (tdOut.length == 0 || !exists(tdOut))
					missing ~= "report (expected at " ~ tdOut ~ ")";
				break;

			case OutputType.worktree:
				if (!td.hasWorktree)
				{
					missing ~= "worktree (no worktree)";
					break;
				}
				{
					auto wtPath = taskPathResolver.worktreePath(td);
					auto parentHead = getWorktreeForkBaseHead(*td);
					bool hasCommits;
					if (parentHead.length > 0)
					{
						auto logResult = executeDetached(["git", "-C", wtPath, "log",
							"--oneline", parentHead ~ "..HEAD"]);
						hasCommits = logResult.status == 0 && logResult.output.strip.length > 0;
					}
					auto statusResult = executeDetached(["git", "-C", wtPath, "status", "--porcelain"]);
					bool hasDirtyChanges = statusResult.status != 0
						|| statusResult.output.strip.length > 0;
					if (!hasCommits && !hasDirtyChanges)
						missing ~= "worktree (no changes — commit or leave uncommitted changes)";
				}
				break;

			case OutputType.commit:
				if (!td.hasWorktree)
				{
					missing ~= "commit (no worktree)";
					break;
				}
				{
					auto wtPath = taskPathResolver.worktreePath(td);
					auto statusResult = executeDetached(["git", "-C", wtPath, "status", "--porcelain"]);
					if (statusResult.status == 0 && statusResult.output.strip.length > 0)
					{
						missing ~= "commit (worktree has uncommitted changes"
							~ " — commit all changes before finishing)\n"
							~ "git status:\n" ~ statusResult.output.strip;
						break;
					}
					auto parentHead = getWorktreeForkBaseHead(*td);
					if (parentHead.length == 0)
					{
						missing ~= "commit (could not determine parent HEAD)";
						break;
					}
					auto logResult = executeDetached(["git", "-C", wtPath, "log",
						"--oneline", parentHead ~ "..HEAD"]);
					if (logResult.status != 0 || logResult.output.strip.length == 0)
						missing ~= "commit (no commits in this worktree that aren't already in "
							~ "the parent worktree at " ~ parentHead[0 .. min(8, $)]
							~ " — make at least one commit)";
				}
				break;
			}
		}

		if (missing.length == 0)
			return null;

		import std.array : join;
		return "Missing declared outputs: " ~ missing.join(", ");
	}

	package(cydo.server) void resumeInFlightTasks(bool noResumeTasks = false)
	{
		workflowTools.rebuildWaits();
		taskSessionRunner.resumeInFlightTasks(noResumeTasks);
		workflowTools.pumpRestoredMailboxes();
	}

	private Promise!void resumeTask(int tid)
	{
		return taskSessionRunner.resumeTask(tid);
	}

	package(cydo.server) int findRootTid(int tid)
	{
		return archiveManager.findRootTid(tid);
	}

	/// Resolve the shared /tmp host path for a task.
	/// All tasks in a tree share the same directory, keyed by root task ID.
	/// Creates the directory on first access.
	private string resolveSharedTmpPath(int tid)
	{
		import std.conv : to;
		import std.file : mkdirRecurse, exists;
		import std.path : buildPath;

		int rootTid = findRootTid(tid);
		auto path = buildPath(sharedTmpBaseDir(sharedTmpBase), "tmp-" ~ rootTid.to!string);
		if (!exists(path))
			mkdirRecurse(path);
		return path;
	}

	/// Broadcast a task reload boundary and invalidate in-flight derived work.
	/// task_reload is a hard history-lineage boundary on the wire: clients are
	/// unsubscribed before it is sent, must discard pre-reload live assumptions,
	/// and must call request_history to subscribe to the new replayed lineage.
	package(cydo.server) void emitTaskReload(int tid)
	{
		emitTaskReload(tid, TaskReloadReason.exit);
	}

	package(cydo.server) void emitTaskReload(int tid, TaskReloadReason reason)
	{
		emitTaskReload(tid, reason, null);
	}

	package(cydo.server) void emitTaskReload(int tid, TaskReloadReason reason, string undoAnchor)
	{
		import ae.utils.json : toJson;

		if (tid !in tasks)
			return;
		jsonlTracker.invalidateLineage(tid);
		tasks[tid].clearSubmissionCorrelationState();
		clientHub.unsubscribeAll(tid);
		derivedTextJobs.invalidateSuggestions(tid);
		clientHub.broadcast(toJson(TaskReloadMessage("task_reload", tid, reason,
			undoAnchor)));
		if (auto resources = tid in resourceTasks)
			foreach (resource, child; *resources)
				if (resource.kind == TaskResourceKind.claude_pre_undo)
					historyPipeline.resolveResource(child, invalidate: true);
	}

	package(cydo.server) string makeTaskDiagnosticEventJson(string subject, string body)
	{
		TaskDiagnosticEvent event;
		event.severity = TaskDiagnosticSeverity.error;
		event.subject = subject;
		event.body = body;
		return toJson(event);
	}

	package(cydo.server) void emitTitleGenerationFailure(int tid, string text)
	{
		import ae.utils.json : toJson;
		import cydo.protocol : ProcessStderrEvent;

		ProcessStderrEvent ev;
		ev.text = text;
		historyPipeline.appendTaskEvent(tid, TranslatedEvent(toJson(ev), null));
	}

	private void broadcastTitleUpdate(int tid, string title)
	{
		import ae.utils.json : toJson;
		clientHub.broadcast(toJson(TitleUpdateMessage("title_update", tid, title)));
	}

	private void broadcastSuggestionsUpdate(int tid, GeneratedSuggestions suggestions)
	{
		import ae.utils.json : toJson;
		clientHub.sendToSubscribed(tid, Data(toJson(
			SuggestionsUpdateMessage("suggestions_update", tid, suggestions.items,
				suggestions.traceId)).representation));
	}

	private struct ImportPreparation
	{
		HistoryAccess access;
		NativeHistoryProfile profile;
		Agent taskAgent;
		bool covered;
		bool profileMismatchOnly;
	}

	private int importOfferOwner(ref const TaskData task, scope const(NativeSessionOwners)* owners = null)
	{
		auto record = task.tid in importableScanRecords_;
		if (record is null || record.scanGeneration != importableScanGeneration_
			|| record.key.sessionId != task.agentSessionId)
			return 0;
		return owners is null ? nativeSessionOwner(record.key) : (*owners).get(record.key, 0);
	}

	/// The advertised destinations cover read-only checks. Registration and persistence
	/// happen only when committing a promotion.
	private string importWorkspaceRefusal(ref const TaskData task, string workspace,
		int owner, out ImportPreparation prepared, bool preview = false)
	{
		enum missingCheckout = "The selected workspace does not contain the import preview checkout";
		if (auto refusal = taskCreationRefusal(workspace, task.projectPath))
			return preview ? missingCheckout : refusal;
		prepared.covered = task.projectPath.length > 0;
		auto record = task.tid in importableScanRecords_;
		if (record is null || record.scanGeneration != importableScanGeneration_)
			return "This importable session offer is no longer current";
		if (task.agentSessionId != record.key.sessionId)
			return "This importable session offer no longer matches its session ID";
		if (owner)
			return format!"This conversation is already open in task %d"(owner);
		if (!workspaceHasProjectPath(workspace, task.projectPath))
			return preview ? missingCheckout
				: "Select a configured workspace containing this project before importing";
		enum agentUnavailable = "The agent configured for this imported session is unavailable";
		auto selectedAgent = tryCreateConfiguredAppAgent(record.agentName);
		if (selectedAgent is null)
			return agentUnavailable;
		ResolvedNativeHistoryContext selectedContext;
		try
		{
			auto context = ConfiguredNativeHistoryContext(record.agentName,
				workspace, task.repoPath, false, TaskIsolationOverrides(task.overrides));
			selectedContext = resolveNativeHistoryContext(config, selectedAgent, context, agentScopeHost_, runtimeBase, &nativeHistoryEnv);
		}
		catch (Exception e)
			return e.msg;
		string profileRefusal;
		if (selectedContext.profile.driver != record.key.driver
			|| selectedContext.profile.root != record.key.profileRoot)
			profileRefusal = preview
				? "Import preview for session " ~ record.key.sessionId ~ " belongs to " ~ record.key.profileRoot
					~ " but the selected checkout resolves to " ~ selectedContext.profile.root
				: "Cannot import session " ~ record.key.sessionId
					~ " into workspace '" ~ workspace ~ "': it resolves to "
					~ selectedContext.profile.root ~ " but the scanned session belongs to "
					~ record.key.profileRoot;
		auto history = resolveImportableScanRecord(*record);
		if (history.kind != TaskHistoryResolutionKind.access)
		{
			auto unavailable = history.requireUnavailable();
			if (profileRefusal !is null)
				return profileRefusal;
			if (preview)
				return unavailable.detail;
			return unavailable.kind == UnavailableHistoryKind.context
				? "This importable session offer is no longer produced by current configuration"
				: "The imported session history is no longer available";
		}
		auto taskAgent = agentsByName.get(task.agentName, null);
		if (taskAgent is null)
			taskAgent = tryCreateConfiguredAppAgent(task.agentName);
		if (taskAgent is null)
			return profileRefusal is null ? agentUnavailable : profileRefusal;
		if (profileRefusal !is null)
		{
			prepared.profileMismatchOnly = true;
			return profileRefusal;
		}
		prepared.access = history.requireAccess();
		prepared.profile = selectedContext.profile;
		prepared.taskAgent = taskAgent;
		return null;
	}

	package(cydo.server) void handlePromoteTaskMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto rejectPromotion = (string message) {
			ws.send(Data(toJson(ErrorMessage("error", message, tid)).representation));
		};
		if (tid < 0 || tid !in tasks)
			return;
		auto td = &tasks[tid];
		if (td.status != "importable")
			return;
		ImportPreparation prepared;
		if (auto refusal = importWorkspaceRefusal(*td, json.workspace, importOfferOwner(*td), prepared))
		{
			rejectPromotion(refusal);
			taskList.publishAvailabilityChange(*td, taskLaunchAvailability(*td));
			return;
		}
		agentsByName[td.agentName] = prepared.taskAgent;
		auto access = prepared.access;
		if (!access.isDriverServed)
		{
			try
				// Teach the persistent agent the path found by discovery.
				prepared.taskAgent.registerHistoryPath(access.sessionId, access.path, prepared.profile);
			catch (Exception e)
			{
				rejectPromotion(e.msg);
				return;
			}
		}
		persistence.promoteImportableTask(tid, json.workspace);
		enforce(persistence.db.db.changes == 1,
			"Importable task promotion must update exactly one task row");
		td.workspace = json.workspace;
		td.firstSubmissionAccepted = true;
		td.status = TaskStatus.completed;
		importableScanRecords_.remove(tid);
		taskList.broadcastTaskUpdate(tid);
		scheduleHistoryOperations(tid);
	}

	private void configureHeicConverter()
	{
		HeicConverter converter;
		converter = createHeicConverter(globalUsesBwrap(config.sandbox), runtimeBase, {
			if (heicConverter is converter)
				broadcastServerStatus();
		});
		auto previous = heicConverter;
		heicConverter = converter;
		if (previous !is null)
			previous.retire();
	}

	package(cydo.server) PoolAllocator.PreparedConfig preparePools(ref CydoConfig candidate)
	{
		import std.datetime : Clock;

		if (poolAllocator is null)
			poolAllocator = new PoolAllocator;
		try
			return poolAllocator.prepare(candidate.agents, Clock.currTime.toUnixTime);
		catch (Exception e)
			throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir), e.msg);
	}

	package(cydo.server) bool tryApplyRuntimeConfig()
	{
		CydoConfig candidate;
		Nullable!AgentScopeHost candidateHost;
		version (linux)
			string candidatePauseUnavailableReason;
		Agent[string] planned;
		string[] reused;
		PoolAllocator.PreparedConfig pools;
		try
		{
			candidate = loadRuntimeConfig(configDir, &configWatcher.watchCustomCss);
			taskTypeCatalog.checkAgents(name => agentMembers(candidate, name),
				name => isConfiguredAgentName(config, name) == isConfiguredAgentName(candidate, name)
					&& isPoolName(config, name) == isPoolName(candidate, name));
			pools = preparePools(candidate);
			foreach (name, ref ac; candidate.agents)
			{
				auto existing = name in agentsByName;
				auto old = name in config.agents;
				if (existing && old && old.driver.value == ac.driver.value
					&& old.sandbox.env == ac.sandbox.env)
				{
					planned[name] = *existing;
					reused ~= name;
				}
				else
					planned[name] = createConfiguredAppAgent(candidate, name);
			}
			version (linux)
			{
				import cydo.runtime.launch.memory_scope : probeAgentScopeHost;
				try
				{
					const requireHost = memoryLimitingInUse(candidate);
					auto probe = probeAgentScopeHost(configDir, candidate, requireHost);
					candidateHost = probe.host;
					candidatePauseUnavailableReason = probe.reason;
				}
				catch (Exception e)
					throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir), e.msg);
			}
		}
		catch (ConfigFileException e)
		{
			warningf("Config reload rejected; keeping the current config: %s", e.msg);
			notices.reportLoadFailure("config", "config.yaml was not reloaded", e.msg, true);
			return false;
		}

		auto jailChanged = globalUsesBwrap(config.sandbox) != globalUsesBwrap(candidate.sandbox);
		const authLifetimeChanged = candidate.auth.lifetimeSeconds() != config.auth.lifetimeSeconds();
		auto historyEnv = PreparedNativeHistoryEnv(candidate, planned);
		config = candidate;
		nativeHistoryEnv = historyEnv;
		poolAllocator.commit(pools);
		if (jailChanged)
			configureHeicConverter();
		agentScopeHost_ = candidateHost;
		version (linux)
		{
			if (candidatePauseUnavailableReason != pauseUnavailableReason_)
			{
				pauseUnavailableReason_ = candidatePauseUnavailableReason;
				if (pauseUnavailableReason_.length)
					infof("Agent scopes unavailable: %s", pauseUnavailableReason_);
				foreach (tid; tasks.byKey)
					if (taskSessionRunner.sessionForTask(tid) !is null)
						schedulePauseAvailability(tid);
			}
		}
		if (authLifetimeChanged)
			transport.sweepAuthSessions();
		planUsageService.configChanged(config);
		applyConfiguredLogLevel(config.log_level);
		auto reloadedTaskDirTemplate = config.task_dir.length > 0
			? config.task_dir : defaultTaskDirTemplate;
		if (reloadedTaskDirTemplate != taskDirTemplate.text)
			warningf("Config task_dir changed; restart CyDo for the new task directory template to take effect");

		foreach (name; reused)
		{
			planned[name].setModelAliases(config.agents[name].model_aliases);
			planned[name].setSystemKeyword(config.system_keyword);
		}
		agentsByName = planned;
		foreach (ref task; tasks)
			configureHistoryDriver(task);
		notices.set("config", Nullable!Notice.init);
		return true;
	}

	package(cydo.server) struct PublishedTaskConfig
	{
		TaskLaunchAvailability availability;
		string usageModel;
		string usageAgent;
		string cwd;
		TaskCapabilities capabilities;
		Agent displayAgent;
	}

	package(cydo.server) PublishedTaskConfig[int] capturePublishedTaskConfig()
	{
		PublishedTaskConfig[int] snapshot;
		auto owners = snapshotImportOfferOwners();
		foreach (tid, ref task; tasks)
			if (task.status != TaskStatus.importable || taskList.publishedAvailability(tid) !is null)
			{
				Agent displayAgent;
				auto capabilities = currentTaskCapabilities(task, &displayAgent);
				snapshot[tid] = PublishedTaskConfig(taskLaunchAvailability(task, false, &owners),
					taskSessionRunner.usageModelForTask(tid),
					taskSessionRunner.usageAgentForTask(tid),
					task.hasWorktree || task.resource.isVirtual ? taskPathResolver.tryEffectiveCwd(&task) : null,
					capabilities, displayAgent);
			}
		return snapshot;
	}

	package(cydo.server) void publishTaskConfigChanges(PublishedTaskConfig[int] before, bool[int] snapshots = null)
	{
		auto after = capturePublishedTaskConfig();
		TaskLaunchAvailability[int] updates;
		foreach (tid, ref task; tasks)
		{
			auto current = tid in after;
			if (current is null)
				continue;
			auto previous = tid in before;
			if (tid in snapshots || (previous !is null && *current != *previous))
				updates[tid] = current.availability;
		}
		taskList.sendTaskUpdates(updates);
	}

	package(cydo.server) void onConfigChanged()
	{
		infof("Config file changed, reloading...");
		auto before = capturePublishedTaskConfig();
		if (!tryApplyRuntimeConfig())
			return;

		taskTypeCatalog.reloadProjects();
		auto snapshots = taskList.collectTaskUpdates(&refreshConfiguredTaskHistory);
		discoveryService.discoverWorkspaces(config);
		clientHub.broadcast(buildWorkspacesList(discoveryService.workspacesInfo));
		clientHub.broadcast(buildAgentsList(snapshotAgentEntries(), config.default_agent));
		publishTaskConfigChanges(before, snapshots);
		broadcastTaskTypeLists();
		broadcastServerStatus();
		infof("Config reloaded successfully");
	}

	private void refreshConfiguredTaskHistory()
	{
		foreach (tid, ref task; tasks)
		{
			if (task.resource.isVirtual)
				historyPipeline.resolveResource(tid);
			scheduleHistoryOperations(tid);
		}
	}

	package(cydo.server) void broadcastServerStatus()
	{
		clientHub.broadcast(buildServerStatus(
			authEnabled,
			config.dev_mode,
			webDistDir,
			config.ui,
			heicConverter.status,
		));
	}

	package(cydo.server) void onProjectConfigChanged(string projectPath)
	{
		infof("Project config changed for %s, reloading task types...", projectPath);
		auto before = capturePublishedTaskConfig();
		taskTypeCatalog.reloadProject(projectPath);
		publishTaskConfigChanges(before);
		broadcastTaskTypesForPath(projectPath);
	}

	package(cydo.server) void onUserTaskTypesChanged()
	{
		infof("User task types file changed, reloading task types...");
		auto before = capturePublishedTaskConfig();
		if (tryReloadGlobalTaskTypes())
		{
			taskTypeCatalog.reloadProjects();
			publishTaskConfigChanges(before);
			broadcastTaskTypeLists();
		}
	}

	private bool tryReloadGlobalTaskTypes()
	{
		try
			taskTypeCatalog.reloadGlobal();
		catch (ConfigFileException e)
		{
			warningf("Global task types rejected; keeping the previous version: %s", e.msg);
			notices.reportLoadFailure("task-types", "Global task types were not reloaded", e.msg, true);
			return false;
		}
		notices.set("task-types", Nullable!Notice.init);
		return true;
	}

	package(cydo.server) string taskTypesSnapshot(string workspace, string projectPath)
	{
		auto types = taskTypeCatalog.getTaskTypesForProject(projectPath);
		auto entryPoints = taskTypeCatalog.getEntryPointsForProject(projectPath);
		auto settings = resolveSnapshotSettings(taskTypeCatalog.promptSearchPath(projectPath));
		string[] errors;
		auto snapshot = projectPath.length
			? buildTaskTypesListForProject(projectPath, types, entryPoints, workspace, config, errors, settings)
			: buildTaskTypesList(types, entryPoints, config.default_task_type, workspace, config, errors, settings);
		notices.reportEntryAgentErrors(workspace, projectPath, errors);
		return snapshot;
	}

	private void serveTaskTypes(WebSocketAdapter ws, string workspace, string projectPath)
	{
		taskTypeSubscribers[projectPath][workspace][ws] = true;
		clientHub.sendTo(ws, Data(taskTypesSnapshot(workspace, projectPath).representation));
	}

	private void broadcastTaskTypesForPath(string projectPath)
	{
		foreach (workspace, subscribers; taskTypeSubscribers.get(projectPath, null))
		{
			auto payload = Data(taskTypesSnapshot(workspace, projectPath).representation);
			foreach (ws; subscribers.keys)
				clientHub.sendTo(ws, payload);
		}
	}

	package(cydo.server) void broadcastTaskTypeLists()
	{
		foreach (projectPath; taskTypeSubscribers.keys)
			broadcastTaskTypesForPath(projectPath);
	}

	private void handleRefreshWorkspacesMsg()
	{
		auto before = capturePublishedTaskConfig();
		tryReloadGlobalTaskTypes();
		taskTypeCatalog.reloadProjects();
		discoveryService.refresh(config);
		publishTaskConfigChanges(before);
		broadcastTaskTypeLists();
	}

	/// Read a prompt template file from the prompt search path and substitute variables.
	package(cydo.server) string readPromptFile(string relativePath, string projectPath, string[string] vars)
	{
		auto source = loadTemplateText(relativePath, projectPath);
		enforce(source !is null, "Prompt file not found: " ~ relativePath);
		auto prompt = substituteVars(source, vars);
		return prompt.strip.length == 0 ? "" : prompt;
	}

	/// Read a prompt template file from the search path without variable substitution.
	private string loadTemplateText(string templateName, string projectPath)
	{
		return promptTemplateSource(taskTypeCatalog.promptSearchPath(projectPath), templateName);
	}

	private void touchTask(int tid)
	{
		import std.datetime : Clock;
		tasks[tid].lastActive = Clock.currStdTime;
	}

	package(cydo.server) AgentSession sessionForTask(int tid)
	{
		return taskSessionRunner.sessionForTask(tid);
	}

	package(cydo.server) NativeSessionState nativeSessionState(int tid)
	{
		auto task = &tasks[tid];
		if (task.resource.kind == TaskResourceKind.codex_thread)
			return taskSessionRunner.taskAlive(ownerTid(*task, &lookupTask))
				&& !task.isRunning(false) && taskSessionRunner.resourceSessionForTask(*task) !is null
				? NativeSessionState.liveReady : NativeSessionState.liveBusy;
		auto session = taskSessionRunner.writableSession(tid);
		auto claude = cast(ClaudeCodeSession) session;
		if (claude !is null)
			return claude.canRewindConversation
				? NativeSessionState.liveReady
				: NativeSessionState.liveBusy;
		if (tasks[tid].nativeUndoBlocksDelivery
			|| taskSessionRunner.forkSourceOperationInProgress(tid))
			return NativeSessionState.liveBusy;
		if (auto codex = cast(CodexSession) session)
			return codex.threadIdle
				? NativeSessionState.liveReady
				: NativeSessionState.liveBusy;
		return NativeSessionState.dead;
	}

	private CompactOperation liveCompactOperation(int tid, AgentSession session, const(LiveHistoryBinding)* binding)
	{
		auto canCompact = binding !is null && !binding.manualClaudeCompaction
			&& taskSessionRunner.canWrite(tid, session)
			&& !tasks[tid].paused && !tasks[tid].nativeUndoBlocksDelivery
			&& !taskSessionRunner.forkSourceOperationInProgress(tid);
		if (auto claude = cast(ClaudeCodeSession) session)
			return CompactOperation(CompactionMechanism.claude_command, true, canCompact && claude.idle);
		if (auto codex = cast(CodexSession) session)
			return CompactOperation(CompactionMechanism.codex_native, false, canCompact && codex.threadIdle);
		if (auto pi = cast(PiSession) session)
			return CompactOperation(CompactionMechanism.pi_native, true, canCompact && pi.idle);
		return CompactOperation.init;
	}

	package(cydo.server) TaskCapabilities currentTaskCapabilities(ref TaskData task, Agent* resolved = null, Agent* runtime = null)
	{
		auto admission = taskSessionRunner.admitTask(task);
		if (resolved !is null)
			*resolved = admission.displayAgent;
		if (runtime !is null)
			*runtime = admission.runtimeAgent;
		auto capabilities = admission.capabilities;
		if (effectivelyPaused(task))
		{
			capabilities.actions_paused = true;
			capabilities.file_revert = false;
			import std.conv : to;
			static foreach (action; PausedActions)
				__traits(getMember, capabilities, action.to!string) = false;
		}
		return capabilities;
	}

	package(cydo.server) HistoryOperations historyOperationsForTask(int tid)
	{
		if (tasks[tid].status == TaskStatus.importable)
			return HistoryOperations.init;
		auto admission = taskSessionRunner.admitTask(tasks[tid]);
		auto fork = admission.decide(TaskAction.fork);
		auto undo = admission.decide(TaskAction.undo);
		auto editMessage = admission.decide(TaskAction.edit_message);
		auto editRawEvent = admission.decide(TaskAction.edit_raw_event);
		auto runtime = admission.runtimeAgent;
		auto operations = runtime is null ? HistoryOperations.init : selectHistoryOperations(runtime.driver,
			nativeSessionState(tid), servedHistoryMode(tid));
		const paused = effectivelyPaused(tasks[tid]);
		if (paused || !fork.admitted)
			operations.fork = operations.fork.init;
		if (paused || !undo.admitted)
			operations.undo = operations.undo.init;
		operations.edit_message = !paused && editMessage.admitted;
		operations.edit_raw_event = !paused && editRawEvent.admitted;
		auto session = sessionForTask(tid);
		if (session !is null)
			operations.compact = liveCompactOperation(tid, session, taskSessionRunner.liveHistoryBinding(tid, session));
		else
		{
			auto configured = admission.displayAgent;
			if (configured !is null)
			{
				auto mechanism = compactionMechanism(configured.driver);
				if (!mechanism.isNull)
					operations.compact = CompactOperation(mechanism.get,
						mechanism.get == CompactionMechanism.claude_command || mechanism.get == CompactionMechanism.pi_native, false);
			}
		}
		if (auto codex = cast(CodexSession) session)
		{
			string turn;
			if (!codex.openNativeTurn(turn))
				operations.codex_undo_state = "unbound";
			else
				operations.codex_undo_state = turn.length ? "turn:" ~ turn : "idle";
		}
		if (paused)
			operations.compact.ready = false;
		return operations;
	}

	private HistoryOperations resolvedHistoryOperationsForTask(int tid, const ref TaskHistoryResolution resolution)
	{
		return resolution.kind == TaskHistoryResolutionKind.access
			? historyOperationsForTask(tid)
			: HistoryOperations.init;
	}

	/// Drivers, the runner and history loads can all signal in one transition.
	/// Read the matrix once those synchronous changes have finished.
	package(cydo.server) void scheduleHistoryOperations(int tid)
	{
		scheduleHistoryOperationsUpdate(tid, false);
	}

	package(cydo.server) void scheduleHistoryOperationsUpdate(int tid, bool undoHistoryAppended)
	{
		if (shuttingDown || !clientHub.hasSubscribers(tid))
			return;
		if (auto pending = tid in pendingHistoryOperations)
		{
			*pending |= undoHistoryAppended;
			return;
		}
		pendingHistoryOperations[tid] = undoHistoryAppended;
		onNextTick(socketManager, () {
			auto appended = pendingHistoryOperations[tid];
			pendingHistoryOperations.remove(tid);
			publishHistoryOperations(tid, appended);
		});
	}

	/// Publish Undo turn changes immediately so a preview taken while output
	/// is held still receives the transition when that same turn can be named again.
	private void publishHistoryOperations(int tid, bool undoHistoryAppended)
	{
		if (shuttingDown || tid !in tasks || !clientHub.hasSubscribers(tid))
			return;
		auto resolution = tasks[tid].resource.isVirtual
			? historyPipeline.resolveResource(tid) : resolveTaskHistory(tid);
		if (!clientHub.hasSubscribers(tid))
			return;
		auto operations = resolvedHistoryOperationsForTask(tid, resolution);
		clientHub.sendHistoryOperations(tid, operations, undoHistoryAppended);
	}

	/// What the driver said of the history it served for the task: 0 when
	/// it has served none.
	package(cydo.server) ubyte servedHistoryMode(int tid)
	{
		auto history = &tasks[tid].history;
		return history.isLoaded && history.isDriverServed ? history.historyMode : 0;
	}

	package(cydo.server) bool taskAlive(int tid)
	{
		return taskSessionRunner.taskAlive(tid);
	}

	private void configureHistoryDriver(ref TaskData task)
	{
		import std.conv : to;

		auto configured = task.agentName in config.agents;
		task.history.configureDriver(configured is null ? null : to!string(configured.driver.value));
		if (taskWaitingPublisher && !task.resource.isVirtual)
		{
			const tid = task.tid;
			task.history.onHistoryReset = () => taskWaitingPublisher(tid, true);
			task.turns.onIdleWaitChanged = () => taskWaitingPublisher(tid, false);
		}
	}

	/// Resolved runtime driver for a task's configured agent, or "" if orphaned.
	package(cydo.server) string driverForTask(int tid)
	{
		import std.conv : to;

		auto a = taskAgent(tid).agent;
		return a is null ? "" : to!string(a.driver);
	}

	private bool taskRunning(ref const TaskData td)
	{
		return td.isRunning(taskAlive(td.tid));
	}

	package(cydo.server) void schedulePauseAvailability(int tid)
	{
		if (shuttingDown || tid in pendingPauseAvailability_)
			return;
		// Publish after the queue or registry update is complete, unless a task
		// snapshot already published the new state during the transition.
		pendingPauseAvailability_[tid] = true;
		onNextTick(socketManager, () {
			if (pendingPauseAvailability_.remove(tid) && !shuttingDown && tid in tasks)
				taskList.broadcastTaskUpdate(tid);
		});
	}

	package(cydo.server) void publishImportOwnershipChange(string sessionId)
	{
		if (shuttingDown)
			return;
		NativeSessionCandidates candidates;
		int[] affected;
		foreach (tid, ref record; importableScanRecords_)
			if (record.key.sessionId == sessionId && taskList.publishedAvailability(tid) !is null)
			{
				candidates.sessions[sessionId][record.key.driver] = true;
				affected ~= tid;
			}
		auto owners = snapshotNativeSessionOwners(candidates);
		foreach (tid; affected)
		{
			auto td = &tasks[tid];
			taskList.publishAvailabilityChange(*td, taskLaunchAvailability(*td, false, &owners));
		}
	}

	private void broadcastTaskUpdates(scope const(int)[] tids)
	{
		taskList.broadcastTaskUpdates(tids);
		foreach (tid; tids)
			if (tasks[tid].resource.isVirtual)
				scheduleHistoryOperations(tid);
	}

	package(cydo.server) void transitionTask(int tid, TaskStatus expectedFrom, TaskStatus to,
		TaskNotificationChange notification = TaskNotificationChange.preserve)
	{
		taskLifecycle.transitionTask(tid, expectedFrom, to, notification);
	}

	private void transitionTask(int tid, TaskStatus[] expectedFrom, TaskStatus to,
		TaskNotificationChange notification = TaskNotificationChange.preserve)
	{
		taskLifecycle.transitionTask(tid, expectedFrom, to, notification);
	}

	private void broadcastFocusHint(int fromTid, int toTid)
	{
		import ae.utils.json : toJson;
		clientHub.broadcast(toJson(FocusHintMessage("focus_hint", fromTid, toTid)));
	}

	private void unicastFocusHint(WebSocketAdapter ws, int fromTid, int toTid)
	{
		import ae.utils.json : toJson;
		clientHub.sendTo(ws, Data(toJson(FocusHintMessage("focus_hint", fromTid, toTid)).representation));
	}

	package(cydo.server) void handleRequestTaskTypesMsg(WebSocketAdapter ws, WsMessage json)
	{
		string projectPath;
		if (json.project_path.length)
		{
			try
				projectPath = canonicalProjectPath(json.project_path);
			catch (Exception)
			{
				ws.send(Data(toJson(ErrorMessage("error",
					"Project path must be an existing directory")).representation));
				return;
			}
		}
		serveTaskTypes(ws, json.workspace, projectPath);
	}

	package(cydo.server) AgentInfoEntry[] snapshotAgentEntries()
	{
		import std.conv : to;
		import std.algorithm : find;

		AgentInfoEntry[] entries;
		size_t[string] memberIndices;
		foreach (name, ref ac; config.agents)
		{
			// Build merged env: global sandbox.env → per-agent sandbox.env
			// (per-agent layered on top, matching resolveSandbox launch logic).
			ResolvedSandbox sandbox;
			foreach (k, v; config.sandbox.env)
				sandbox.env[k] = v;
			foreach (k, v; ac.sandbox.env)
				sandbox.env[k] = v;

			auto driver = ac.driver.value;  // SetInfo: post-overlay always set
			auto a = agentsByName.get(name, null);
			if (a is null)
				a = createConfiguredAppAgent(config, name);

			auto availability = AgentAvailability.unavailable;
			string reason;
			try
				renderResolvedEnv(sandbox.env);
			catch (Exception e)
				reason = e.msg;
			if (reason is null)
			{
				resolveIsolationFlags(sandbox, config.sandbox, ac.sandbox,
					SandboxConfig.init, TaskIsolationOverrides.init);
				reason = a.unavailableReason(sandbox);
				if (reason is null)
				{
					auto executable = a.executableName(sandbox.env);
					if (resolveExecutablePath(executable, sandbox.env).length)
						availability = AgentAvailability.available;
					else
					{
						availability = AgentAvailability.not_installed;
						reason = executable ~ " was not found";
					}
				}
			}

			// Display name resolution priority:
			//   1. ac.display_name (user-configured override)
			//   2. driver registry's display name (e.g. "Claude Code")
			string displayName = displayNameForDriver(driver);
			if (ac.display_name.length > 0)
				displayName = ac.display_name;

			ModelChoice[] models;
			foreach (modelName; sort(["small", "medium", "large"] ~ ac.model_aliases.keys).uniq)
			{
				auto model = a.resolveModelSpec(modelName);
				models ~= ModelChoice(modelName, model.model is null ? "" : model.model,
					model.effort is null ? "" : model.effort);
			}

			memberIndices[name] = entries.length;
			entries ~= AgentInfoEntry(
				name,
				to!string(driver),
				displayName,
				availability,
				reason,
				driverSupportsEffort(driver),
				a.supportsLiveModelChange,
				models,
			);
		}
		foreach (name, ref pool; config.agents.pools)
		{
			auto members = pool.pool.members;
			auto unavailable = members.find!(member =>
				entries[memberIndices[member]].availability != AgentAvailability.available);
			auto availability = AgentAvailability.available;
			string reason;
			if (unavailable.length)
			{
				auto member = entries[memberIndices[unavailable[0]]];
				availability = member.availability;
				reason = member.name ~ ": " ~ member.unavailable_reason;
			}
			auto agent = tryAgentByName(members[0]);
			string[] classes = ["small", "medium", "large"];
			foreach (member; members)
				classes ~= config.agents[member].model_aliases.keys;
			ModelChoice[] models;
			foreach (modelClass; classes.sort.uniq)
			{
				auto spec = describeModelClass(name, agent, modelClass);
				models ~= ModelChoice(modelClass, spec.model is null ? "" : spec.model,
					spec.effort is null ? "" : spec.effort);
			}
			entries ~= AgentInfoEntry(
				name,
				agent.driver.to!string,
				pool.display_name.length ? pool.display_name : name,
				availability,
				reason,
				driverSupportsEffort(agent.driver),
				agent.supportsLiveModelChange,
				models,
				members,
				Nullable!PoolStrategy(pool.pool.strategy),
			);
		}

		return entries;
	}

	/// Extract the last assistant text from a task's history, truncated.
	/// Used for notification body when a task needs attention.
	package(cydo.server) string extractLastAssistantText(int tid)
	{
		auto selected = taskAgent(tid);
		if (selected.agent is null)
		{
			reportUnavailableTaskAgent(tid, "Could not read the last assistant response", selected.name.unavailable);
			return null;
		}
		foreach_reverse (ref const(Data) d; tasks[tid].history)
		{
			auto view = parseRawTaskEnvelope(cast(string) d.toGC());
			if (view.isUnconfirmed)
				continue;
			import cydo.workflow.history.abbrev : extractTranslatedAssistantText;
			auto text = extractTranslatedAssistantText(view.event);
			if (text.length > 0)
				return truncateTitle(text, 200);
		}
		return "";
	}

}

/// Install robust logger implementation once.
package(cydo) void initLogger()
{
	installRobustLogger();
}

/// Apply the validated log level.
package(cydo) void applyConfiguredLogLevel(string level)
{
	import std.logger : sharedLog, LogLevel;
	switch (level)
	{
		case "trace":    (cast()sharedLog).logLevel = LogLevel.trace; break;
		case "info":     (cast()sharedLog).logLevel = LogLevel.info; break;
		case "warning":  (cast()sharedLog).logLevel = LogLevel.warning; break;
		case "error":    (cast()sharedLog).logLevel = LogLevel.error; break;
		default: assert(false);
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

version (unittest)
{
	import cydo.agent.contract : DriverHistory;
	import cydo.foundation.testing : TestDir, drainNextTicks;
	import cydo.server.app_test_support : GatedSubmissionFixture, GatedSubmissionRunner;

	private final class IdleHistoryTest
	{
		GatedSubmissionFixture fixture;
		App app;
		int tid;
		TaskData* task;
		TestWebSocket socket;
		Agent fileAgent;
		NativeHistoryProfile fileProfile;
		string path;
		TaskHistoryResolution resolution;
		Promise!DriverHistory read;

		this(string root)
		{
			import std.file : write;
			import std.path : buildPath;

			fixture = new GatedSubmissionFixture(":memory:", root);
			app = fixture.app;
			tid = fixture.tid;
			task = tid in app.tasks;
			socket = fixture.socket;
			auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
			runner.binding = typeof(runner.binding).init;

			task.agentName = "claude";
			task.agentSessionId = "idle-history";
			fileAgent = app.agentsByName["claude"];
			fileProfile = NativeHistoryProfile(fileAgent.driver, root);
			path = buildPath(root, "history.jsonl");
			write(path, `{"type":"user","uuid":"prompt","timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"hello"}}` ~ "\n");
			auto access = HistoryAccess(fileAgent, fileProfile, task.agentSessionId, path);
			resolution = TaskHistoryResolution.access(access);
			fixture.resolveHistoryWith((int) => resolution);
			task.history.reset(App.historyWatermark(access));

			app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
				getTask: &app.lookupTask,
				resolveTaskHistory: &app.resolveTaskHistory,
				reportUnavailableHistory: &app.reportUnavailableHistory,
				makeTaskDiagnosticEventJson: &app.makeTaskDiagnosticEventJson,
				injectAgentNameIntoSessionInit: (string event, string) => event,
				normalizeKnownSystemMessageMeta: (string event, int) => event,
				planBroadcast: (int, TranslatedEvent event) => HistoryBroadcastPlan(currentEvent: event),
				historyOperations: (int, Agent) => HistoryOperations.init,
				broadcastHistoryOperations: (int) {},
				sendToSubscribed: &app.clientHub.sendToSubscribed,
				subscribe: &app.clientHub.subscribe,
				onHistorySubscribed: (int) {},
				sendReplaySupplementalState: (WebSocketAdapter, int) {},
				loadDriverHistory: (int, HistoryAccess) => read,
				onHistoryQueueDrained: &app.scheduleIdleHistoryRelease,
			));
			app.clientHub.onSubscriptionsEnded = &app.scheduleIdleHistoryRelease;
		}

		void request(TestWebSocket requester)
		{
			app.handleRequestHistory(requester, RequestHistory(tid: tid));
		}

		void disconnect(TestWebSocket requester)
		{
			requester.disconnect("test complete", DisconnectType.requested);
		}

		void loadFile()
		{
			request(socket);
			drainNextTicks();
			assert(task.history.isLoaded && task.history.length > 0);
			assert(app.clientHub.isSubscribed(socket, tid));
		}
	}
}

@("The last disconnect defers file history and a new socket replays it on demand")
unittest
{
	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	auto generation = test.task.history.generation;
	auto lineage = test.task.history.lineage;
	auto replay = test.socket.sent.dup;
	assert(replay.length > 2);

	test.disconnect(test.socket);
	assert(test.task.history.isLoaded, "release must wait until the next tick");
	drainNextTicks();
	assert(!test.task.history.isLoaded && !test.task.history.isLoading);
	assert(test.task.history.generation == generation + 1);
	assert(test.task.history.lineage == lineage);

	auto fresh = new TestWebSocket;
	registerTestWebSocket(test.app, fresh);
	test.request(fresh);
	drainNextTicks();
	assert(test.task.history.isLoaded);
	assert(fresh.sent == replay);
	test.disconnect(fresh);
	drainNextTicks();
}

@("A title generation failure is replayed once after idle history release")
unittest
{
	import cydo.domain.tasks.model : extractEventFromEnvelope;
	import cydo.protocol : ProcessStderrEvent, TranslatedEventHead;

	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	enum message = "failed to generate title: test";
	test.app.emitTitleGenerationFailure(test.tid, message);

	test.disconnect(test.socket);
	drainNextTicks();
	assert(!test.task.history.isLoaded && !test.task.history.isLoading);

	auto fresh = new TestWebSocket;
	registerTestWebSocket(test.app, fresh);
	scope (exit)
	{
		test.disconnect(fresh);
		drainNextTicks();
	}
	test.request(fresh);
	drainNextTicks();
	assert(test.task.history.isLoaded && test.app.clientHub.isSubscribed(fresh, test.tid));
	size_t failures;
	foreach (frame; fresh.sent)
	{
		auto event = extractEventFromEnvelope(frame);
		if (event.length && jsonParse!TranslatedEventHead(event).type == "process/stderr"
			&& jsonParse!ProcessStderrEvent(event).text == message)
			failures++;
	}
	assert(failures == 1);
}

@("A remaining subscriber keeps file history loaded")
unittest
{
	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	auto remaining = new TestWebSocket;
	registerTestWebSocket(test.app, remaining);
	test.request(remaining);
	assert(test.app.clientHub.isSubscribed(remaining, test.tid));

	test.disconnect(test.socket);
	drainNextTicks();
	assert(test.task.history.isLoaded);

	test.disconnect(remaining);
	drainNextTicks();
}

@("A mapped session keeps file history loaded after the last disconnect")
unittest
{
	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	auto runner = cast(GatedSubmissionRunner) test.app.taskSessionRunner;
	runner.binding = TaskSessionRunner.SessionBinding(test.fixture.session, test.fileAgent, test.fileProfile);
	assert(runner.historyOwner(test.tid) == HistoryOwner.unbound);

	test.disconnect(test.socket);
	drainNextTicks();
	assert(test.task.history.isLoaded);
}

@("A driver read outlives its requester and releases history once it settles")
unittest
{
	import cydo.workflow.history.native_history : DriverHistoryTestAgent;

	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	auto agent = new DriverHistoryTestAgent;
	test.resolution = TaskHistoryResolution.access(HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, scratch.path), test.task.agentSessionId));
	test.task.history.reset(Watermark.driverServed());
	test.read = new Promise!DriverHistory;
	auto generation = test.task.history.generation;
	test.request(test.socket);
	assert(test.task.history.isLoading);

	test.disconnect(test.socket);
	drainNextTicks();
	assert(test.task.history.isLoading && test.task.history.generation == generation);

	test.read.fulfill(DriverHistory([TranslatedEvent(`{"type":"turn/stop"}`, null)], 0));
	drainNextTicks();
	assert(!test.task.history.isLoaded && !test.task.history.isLoading && test.task.history.generation == generation + 1);
}

@("A vanished history file leaves live events in the loaded store")
unittest
{
	import std.file : remove;

	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	enum event = `{"type":"item/started","item_type":"text","item_id":"live-only"}`;
	test.app.historyPipeline.appendAndBroadcastTaskEvent(test.tid, TranslatedEvent(event, null));
	auto length = test.task.history.length;
	remove(test.path);

	test.disconnect(test.socket);
	drainNextTicks();
	assert(test.task.history.isLoaded && test.task.history.length == length);
	assert(jsonParse!TaskEventEnvelope(test.task.history.lastEventContents()).event.json == event);
}

@("Virtual and orphan-agent histories remain loaded after disconnect")
unittest
{
	foreach (virtualTask; [true, false])
	{
		auto scratch = TestDir("idle-history");
		auto test = new IdleHistoryTest(scratch.path);
		if (virtualTask)
		{
			test.task.resource = TaskResource(TaskResourceKind.claude_subagent, "child");
			test.task.history = typeof(test.task.history).init;
			test.task.history.resetResource(TaskHistoryResolution.unavailableResourceLookup("test resource"));
			LoadedHistory loaded, feeds;
			assert(test.task.history.installResource(test.task.history.generation, loaded,
				null, 0, false, feeds));
		}
		else
		{
			test.resolution = TaskHistoryResolution.orphanAgent("orphan", test.task.agentSessionId);
			test.task.agentName = "orphan";
			test.task.history.reset(Watermark.unreadable());
			test.request(test.socket);
		}
		assert(test.task.history.isLoaded && test.app.clientHub.isSubscribed(test.socket, test.tid));
		auto generation = test.task.history.generation;

		test.disconnect(test.socket);
		drainNextTicks();
		assert(test.task.history.isLoaded && test.task.history.generation == generation);
	}
}

@("A task reload finishes before the scheduled release inspects the exit watermark")
unittest
{
	auto scratch = TestDir("idle-history");
	auto test = new IdleHistoryTest(scratch.path);
	test.loadFile();
	test.socket.sent.length = 0;
	auto generation = test.task.history.generation;

	test.app.emitTaskReload(test.tid);
	assert(!test.app.clientHub.isSubscribed(test.socket, test.tid));
	assert(test.task.history.isLoaded && test.task.history.generation == generation);
	assert(test.socket.sent.length == 1);
	auto message = jsonParse!TaskReloadMessage(test.socket.sent[0]);
	assert(message.type == "task_reload" && message.tid == test.tid);

	test.app.resetHistoryWatermarkAfterExit(test.tid);
	drainNextTicks();
	assert(!test.task.history.isLoaded && !test.task.history.isLoading && test.task.history.generation == generation + 1);
	test.disconnect(test.socket);
}
