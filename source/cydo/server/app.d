module cydo.server.app;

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

mixin SSLUseLib;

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
import cydo.runtime.storage.disk_usage : DiskScanInput;
import cydo.workflow.workspace.worktree_allocator : WorktreeAllocator, WorktreeAllocatorHost,
	WorktreePreparationFailure;
import cydo.web.client_hub : ClientHub;
import cydo.runtime.launch.control_directory : controlDirectory, prepareControlDirectory;
import cydo.web.control : ControlServer;
import cydo.runtime.config.watcher : ConfigWatcher, ConfigWatcherHost;
import cydo.workflow.discovery.service : DiscoveryService, DiscoveryServiceHost,
	DiscoveryTaskSnapshot, ImportableReconciliationCommit, ImportableScanRecord,
	ImportableTaskSpec;
import cydo.web.request_policy : isLoopbackListenAddress;
import cydo.web.snapshots : buildAgentsList, buildNoticesList,
	buildServerStatus, buildTaskEntry, buildTasksListPackets, buildTaskTypesList,
	buildTaskTypesListForProject, buildWorkspacesList, TaskSettingsDefaultsScope;
import cydo.workflow.tools.live_calls : LiveToolCalls, LiveToolCallsHost;
import cydo.workflow.history.pipeline : HistoryBroadcastPlan, HistoryEventPipeline,
	HistoryEventPipelineHost, LocalUserProvenance;
import cydo.workflow.history.native_history : ConfiguredNativeHistoryContext,
	HistoryAccess, LiveHistoryWatchResolution, LiveHistoryWatchResolutionKind,
	LiveHistoryWatchTarget, ResolvedNativeHistoryContext,
	TaskHistoryResolution, TaskHistoryResolutionKind, UnavailableHistory,
	UnavailableHistoryKind, resolveNativeHistoryContext;
import cydo.workflow.history.abbrev : MessageTextFields, messageText;
import cydo.domain.tasks.history_operations : HistoryOperations, NativeSessionState;
import cydo.workflow.history.operations : selectHistoryOperations, supportsMessageEditing, supportsRawEventEditing;
import cydo.runtime.logging : installRobustLogger;
import cydo.workflow.system_message_normalizer : SystemMessageNormalizer,
	SystemMessageNormalizerHost;
import cydo.workflow.tasks.derived_text : DerivedTextJobs, DerivedTextJobsHost;
import cydo.workflow.tasks.mutations : TaskMutationService, TaskMutationServiceHost;
import cydo.workflow.tools.backend : taskTypeChangeResetReasons, UserTaskSpec, WorkflowToolsBackend, WorkflowToolsHost;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt,
	PermissionSettings, ToolCallRuling;
import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.domain.tasks.yield_gate : NaggedYieldGates, YieldGate;
import cydo.workflow.sessions.yield_gates : YieldGateFinding, failureNote, evaluateWorktreeBranchGate;
import cydo.workflow.sessions.task_runner : HistoryOwner, MemoryKillNotice, maxMemoryKillResumes, TaskSessionLaunch, TaskSessionRunner,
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
	TaskAgent, TaskAgentName, TaskAgentState, TaskAgentUnavailable, resolveTaskAgentName, effectiveDefaultAgentName, isConfiguredAgentName, PrivilegedTaskOverrideRefusal, privilegedTaskOverrideError, taskOverrideLabel,
	renderEntryDefaultAgent, resolveAllowPrivilegedTaskOverrides, resolveConfiguredAgent, resolveTaskAgentPolicy, resolvePermissionSettings, tryCreateConfiguredAgent;
import cydo.agent.contract : Agent;
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope,
	BrowserSubmissionDuplicateEvent, BrowserSubmissionRejectedEvent, BrowserSubmissionRejectionKind, ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskDiagnosticEvent,
	TaskDiagnosticSeverity, TaskEventEnvelope, TaskEventSeqEnvelope,
	TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage, TaskSettingsDefaults, TaskSettingsMessage, TranslatedEvent, UnconfirmedUserEventEnvelope, UserMessageConsumedEvent, UserMessageMergedEvent,
	extractContentText, translatedEventAs;
import cydo.agent.process : ExecFailure, SandboxInitLaunch;
import cydo.agent.session : AbortedToolCallCorrection, AgentSession, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
	MessageSource, ModelChange, SessionSubmissionCancelled, SubmissionHistoryCancelled, SubmissionOutcome, TaskWakeFailed, betweenTurnsRejection;
import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, normalizeClaudeEffort;
import cydo.agent.drivers.codex : CodexSession;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, ModelSpec, PathMode, SandboxConfig, WorkspaceConfig, driverSupportsEffort, memoryLimitingInUse;
import cydo.runtime.config.paths : configPath;
import cydo.domain.storage.persistence : Durability, LoadedHistory, Persistence, draftHash, logDraftWrite, openDatabase;
import cydo.server.config_resolution : loadRuntimeConfig;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
import cydo.runtime.image.converter : HeicConverter, createHeicConverter;
import cydo.runtime.launch.sandbox_resolver : globalUsesBwrap, resolveIsolationFlags;
version (unittest) import cydo.workflow.tools.backend : RecordingEnricher, awaitTestMailboxEvent, makeTestWorkflowToolsBackend;

import cydo.server.draft_images : DraftImageService, draftImageSubmissionBlock;
import cydo.server.environment : consumeServerEnvironment;
import cydo.runtime.launch.sandbox : cleanup, resolveExecutablePath, sharedTmpBaseDir, selectRuntimeDirBase;
import cydo.runtime.launch.types : RuntimeDirBase, AgentScopeHost, NativeHistoryProfile, NativeHistoryRule, ResolvedSandbox, TaskIsolationOverrides;
import cydo.domain.task_types.definition : DjinjaTemplate, TaskOverrideCarry, TaskOverrideDrop, TaskTemplateSource, TaskTypeDef, UserEntryPointDef, OutputType, WorktreeMode, byName, loadTaskTypes,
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
import cydo.domain.tasks.model;
import cydo.domain.tasks.lifecycle : TaskLifecycle, TaskNotificationChange, TaskTypeChange;
import cydo.foundation.text.title : truncateTitle;
import cydo.workflow.history.jsonl_store : findNextUserUuid,
	HistoryForkDestination;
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

private string validateLiveOverrideChange(string[] changed, bool supportsLive, bool submissionInFlight,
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

private string validateTaskOverrides(ref CydoConfig config, const TaskData* td, TaskAgentName selected,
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

private enum maxToolDescriptionNoticeViolations = 3;

private struct TaskListScope
{
	int tid;
	int parentTid;
	string workspace;
	string projectPath;
}

private bool countsAsTaskListChild(TaskListScope parent, TaskListScope child)
{
	return child.parentTid == parent.tid
		&& parent.projectPath.length > 0
		&& child.workspace == parent.workspace
		&& child.projectPath == parent.projectPath;
}

private size_t[int] countTaskListChildren(TaskListScope[] scopes)
{
	size_t[int] indexByTid;
	size_t[int] childCounts;
	foreach (index, taskScope; scopes)
	{
		enforce(taskScope.tid > 0, "Task list scope tid must be positive");
		enforce((taskScope.tid in indexByTid) is null,
			"Task list scopes must not contain duplicate tids");
		indexByTid[taskScope.tid] = index;
		childCounts[taskScope.tid] = 0;
	}

	foreach (child; scopes)
	{
		auto parentIndex = child.parentTid in indexByTid;
		if (parentIndex is null)
			continue;
		auto parent = scopes[*parentIndex];
		if (countsAsTaskListChild(parent, child))
			childCounts[parent.tid]++;
	}
	return childCounts;
}

private string encodeNoticeProjectPath(string projectPath)
{
	auto encodedPath = appender!string();
	foreach (immutable ubyte b; cast(const(ubyte)[]) projectPath)
		encodedPath.put(format!"%02x"(b));
	return encodedPath.data;
}

private string mcpToolDescriptionLimitNoticeId(string projectPath, string taskType)
{
	return "mcp-tool-description-limit:" ~ encodeNoticeProjectPath(projectPath) ~ ":" ~ taskType;
}

private Notice buildMcpToolDescriptionLimitNotice(
	ToolDescriptionViolation[] violations)
{
	auto sortedViolations = violations.dup;
	sortedViolations.sort!((a, b) {
		if (a.actualChars != b.actualChars)
			return a.actualChars > b.actualChars;
		if (a.taskType != b.taskType)
			return a.taskType < b.taskType;
		return a.toolName < b.toolName;
	});

	string impact = "Largest violations: ";
	foreach (i, ref violation; sortedViolations[0 .. maxToolDescriptionNoticeViolations <
			sortedViolations.length ? maxToolDescriptionNoticeViolations :
			sortedViolations.length])
	{
		if (i > 0)
			impact ~= "; ";
		impact ~= format("%s/%s %s > %s", violation.taskType, violation.toolName,
			violation.actualChars, violation.maxChars);
	}

	return Notice(
		NoticeLevel.warning,
		format("Current task-type configuration renders oversized MCP tool descriptions over the %s-character limit.",
			mcpToolDescriptionMaxChars),
		impact,
		"Shorten user/project task-type guidance or move verbose guidance into system prompts.",
		"",
	);
}

class App
{
	private string configDir;
	private LiveToolCalls liveToolCalls;

	private void abandonToolCalls(int tid)
	{
		if (!shuttingDown)
			liveToolCalls.abandonToolCalls(tid);
	}

	private void closeToolCalls(int tid)
	{
		if (!shuttingDown)
			liveToolCalls.closeTask(tid);
	}

	private void openToolCalls(int tid)
	{
		liveToolCalls.openTask(tid);
	}

	import cydo.workflow.history.jsonl_tracker : JsonlTracker;

	private TransportAdapter transport;
	private ControlServer controlServer;
	private RuntimeDirBase runtimeBase;
	private string sharedTmpBase;
	private ClientHub clientHub;
	private struct DraftConnection
	{
		ulong id;
		string buildId;
	}
	private ulong nextDraftConnectionId;
	private DraftConnection[WebSocketAdapter] draftConnections;
	private bool[WebSocketAdapter][string][string] taskTypeSubscribers;
	private ubyte[32][int] acceptanceClearedDrafts;
	private bool[int] pendingHistoryOperations;
	private bool[int] liveModelWrites;
	private TaskData[int] tasks;
	private Persistence persistence;
	private TaskLifecycle taskLifecycle;
	private CydoConfig config;
	private Nullable!AgentScopeHost agentScopeHost_;
	private string taskDirTemplate;
	private DiscoveryService discoveryService;
	private ImportableScanRecord[int] importableScanRecords_;
	private TaskLaunchAvailability[int] publishedImportAvailability_;
	private ulong importableScanGeneration_;
	private ConfigWatcher configWatcher;
	private Agent agent; // default agent
	private Agent[string] agentsByName;
	private TaskTypeCatalog taskTypeCatalog;
	private string webDistDir;
	private HeicConverter heicConverter;
	private DraftImageService draftImages;
	// JSONL file tracking state
	private JsonlTracker jsonlTracker;
	// HTTP authentication mode
	private bool authEnabled;
	// Active notices keyed by notice ID
	private Notice[string] activeNotices;
	private PlanUsageService planUsageService;
	private ArchiveManager archiveManager;
	private TreeTurns treeTurns;
	private TaskPathResolver taskPathResolver;
	private WorktreeAllocator worktreeAllocator;
	private HistoryEventPipeline historyPipeline;
	private TaskSessionRunner taskSessionRunner;
	private DerivedTextJobs derivedTextJobs;
	private TaskMutationService taskMutationService;
	private SystemMessageNormalizer systemMessageNormalizer;
	private WorkflowToolsBackend workflowTools;
	// Set during SIGTERM shutdown — suppress onExit status updates so tasks
	// stay "alive" in the DB and can be resumed after restart.
	private bool shuttingDown;
	private TimerTask shutdownLogTimer;
	this(string configDir)
	{
		this.configDir = configDir;
		clientHub = new ClientHub();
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

	void start(Durability durability)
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
			setNotice("auth_disabled", Nullable!Notice(Notice(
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
		runtimeBase = selectRuntimeDirBase(environment.get("XDG_RUNTIME_DIR", ""));
		sharedTmpBase = tempDir();
		configureHeicConverter();
		version (linux)
			if (memoryLimitingInUse(config))
			{
				import cydo.runtime.launch.memory_scope : establishAgentScopeHost;
				agentScopeHost_ = establishAgentScopeHost(configDir, config);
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
				(string name) => isConfiguredAgentName(config, name), &reportProjectTaskTypeLoad,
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
				publishSnapshot: &broadcastTaskUpdate,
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
		taskDirTemplate = config.task_dir.length > 0 ? config.task_dir : defaultTaskDirTemplate;
		applyConfiguredLogLevel(config.log_level);
		taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			workspaces: () => config.workspaces,
			taskDirTemplate: () => taskDirTemplate,
		));
		foreach (name, ref ac; config.agents)
			agentsByName[name] = createConfiguredAppAgent(config, name);
		auto defaultName = defaultAgentName("");
		agent = agentsByName[defaultName];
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
			broadcastTaskUpdate: &broadcastTaskUpdate,
			sendError: &sendArchiveError,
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
			snapshotNativeHistoryContexts: &snapshotNativeHistoryContexts,
			tryConfiguredAgent: &tryCreateConfiguredAppAgent,
			resolveCurrentNativeHistoryContext: (Agent configured,
				const ref ConfiguredNativeHistoryContext context) {
				return resolveNativeHistoryContext(config, configured, context, agentScopeHost_, runtimeBase);
			},
			loadSessionMetaCache: () => persistence.loadSessionMetaCache(),
			withMutationTransaction: &withDiscoveryMutationTransaction,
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
				bool hasMessages) {
				persistence.upsertSessionMetaCache(driverName, profileRoot, sessionId,
					mtime, projectPath, title, hasMessages);
			},
			reportDiscoveryFailures: &reportDiscoveryFailures,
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
			resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent) {
				return resolveTaskAgentPolicy(config, type, workspace).typeAgent(agent);
			},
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
				broadcastTaskUpdate(tid);
			},
			taskAlive: &taskAlive,
			findExistingSingleton: &findExistingSingleton,
			singletonForTask: &singletonForTask,
			afterWorkspacesSettled: &discoveryService.afterWorkspacesSettled!McpResult,
			workspacesWithProject: &workspacesWithProject,
			createUserTask: &createUserTask,
			startUserTask: &startUserTask,
			singletonsForProject: &taskTypeCatalog.singletonsForProject,
			effectiveCwd: &taskPathResolver.effectiveCwd,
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
			broadcastTaskUpdate: &broadcastTaskUpdate,
			broadcastFocusHint: &broadcastFocusHint,
			sendAskUserQuestionPrompt: (int tid, JSONFragment questions,
				string toolUseId, AskUserQuestionDraftAnswer[] draft) {
				clientHub.sendToSubscribed(tid, Data(toJson(
					AskUserQuestionMessage("ask_user_question", tid,
						toolUseId, questions, draft)).representation));
			},
			clearAskUserQuestionPrompt: (int tid) {
				clientHub.sendToSubscribed(tid, Data(toJson(
					AskUserQuestionMessage("ask_user_question", tid,
						"", JSONFragment("[]"), [])).representation));
			},
			sendPermissionPrompt: (int tid, const PendingPermission pending) {
				clientHub.sendToSubscribed(tid, Data(toJson(
					PermissionPromptMessage.of(tid, pending)).representation));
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
			broadcastTaskCreated: (TaskCreatedMessage message) {
				clientHub.broadcast(toJson(message));
			},
			permissionSettings: &permissionSettings,
			onNextTick: (void delegate() cb) {
				onNextTick(socketManager, cb);
			},
		));
		historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			liveToolStarted: &liveToolCalls.toolStarted,
			liveTurnEnded: &liveToolCalls.turnEnded,
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			resolveTaskHistory: &resolveTaskHistory,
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
			sendToSubscribed: (int tid, Data data) {
				clientHub.sendToSubscribed(tid, data);
			},
			sendBrowserSubmissionReceipt: &sendBrowserSubmissionReceipt,
			isSubscribed: &clientHub.isSubscribed,
			sendBufferedHistory: &clientHub.sendToSubscribedExcept,
			subscribe: (WebSocketAdapter ws, int tid, Nullable!HistoryOperations operations) {
				clientHub.subscribe(ws, tid, operations);
			},
			lastHistoryDelivery: &clientHub.lastHistoryDelivery,
			recordHistoryDelivery: &clientHub.recordHistoryDelivery,
			historyOperations: &historyOperationsForTask,
			broadcastHistoryOperations: &scheduleHistoryOperations,
			noteLiveBoundaryCandidate: (int tid, size_t seq, string event, string raw, int sourceLine,
				LocalUserProvenance localUserProvenance) {
				// Boundaries of a driver-served history arrive with its events.
				if (!tasks[tid].history.isDriverServed
					&& HistoryAccess.driverServingHistory(taskAgent(tid).agent) is null)
					jsonlTracker.noteLiveBoundaryCandidate(tid, seq, event, raw, sourceLine,
						localUserProvenance == LocalUserProvenance.registeredLocal);
			},
			sendReplaySupplementalState: &sendHistoryReplaySupplementalState,
			onHistorySubscribed: &onHistorySubscribed,
			planBroadcast: &planHistoryBroadcast,
			loadDriverHistory: (int tid, HistoryAccess access) =>
				taskSessionRunner.loadDriverHistory(tid, access),
		));
		derivedTextJobs = new DerivedTextJobs(DerivedTextJobsHost(
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			suggestionsEnabled: () => config.suggestions,
			snapshotTaskIds: &snapshotTaskIdsForResume,
			agentForTask: &agentForTask,
			hasSubscribers: (int tid) => clientHub.hasSubscribers(tid),
			whenHistoryLoaded: &historyPipeline.whenHistoryLoaded,
			readPromptFile: (int tid, string relativePath, string[string] vars) {
				auto td = tid in tasks;
				assert(td !is null,
					format!"Prompt read requested for missing task %d"(tid));
				return readPromptFile(relativePath, td.projectPath, vars);
			},
			persistTitle: (int tid, string title) {
				persistence.setTitle(tid, title);
			},
			broadcastTitleUpdate: &broadcastTitleUpdate,
			broadcastSuggestionsUpdate: &broadcastSuggestionsUpdate,
			reportUnavailableAgent: &reportUnavailableTaskAgent,
			emitTitleGenerationFailure: (int tid, string text) {
				import ae.utils.json : toJson;
				import cydo.protocol : ProcessStderrEvent;

				ProcessStderrEvent ev;
				ev.text = text;
				historyPipeline.broadcastTask(tid, TranslatedEvent(toJson(ev), null));
			},
			devMode: () => config.dev_mode,
			suggestionDebugRoot: () {
				import ae.sys.paths : getDataDir;
				import std.path : buildPath;
				return buildPath(getDataDir("cydo"), "suggestion-debug");
			},
		));
		taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
			runtimeBase: runtimeBase,
			usageSessionStarted: &planUsageService.sessionStarted,
			usageSessionEnded: &planUsageService.sessionEnded,
			usageProfileForSession: &planUsageService.profileForSession,
			observeUsageEvent: &planUsageService.observeEvent,
			observeUsageReport: &planUsageService.observeReport,
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			taskDir: &taskPathResolver.taskDir,
			outputPath: &taskPathResolver.outputPath,
			effectiveCwd: &taskPathResolver.effectiveCwd,
			worktreePath: &taskPathResolver.worktreePath,
			currentConfig: () => &config,
			currentAgentScopeHost: () => agentScopeHost_,
			permissionSettings: &permissionSettings,
			reportMcpToolDescriptionLimit: &reportMcpToolDescriptionLimit,
			resolveSharedTmpPath: &resolveSharedTmpPath,
			mcpSocketPath: () => transport.mcpSocketPath,
			agentForTask: &agentForTask,
			taskAgent: &taskAgent,
			setAgentSessionId: (int tid, string agentSessionId) {
				persistence.setAgentSessionId(tid, agentSessionId);
			},
			broadcastTask: (int tid, TranslatedEvent ev) {
				historyPipeline.broadcastTask(tid, ev);
			},
			appendTaskDiagnostic: (int tid, string subject, string body) {
				historyPipeline.appendTaskDiagnostic(tid, subject, body);
			},
			publishTaskSnapshot: &broadcastTaskUpdate,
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
			evaluateDiskUsage: (int tid) => measureDiskUsageAsync(diskScanInput(tid)),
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
			sendSystemRestartNudge: &workflowTools.sendSystemRestartNudge,
			sendMemoryKillResume: &sendMemoryKillResume,
			snapshotTaskIds: &snapshotTaskIdsForResume,
			isSingletonTask: &isSingletonTask,
			hasRestoredWork: &workflowTools.hasRestoredWork,
			shuttingDown: () => shuttingDown,
			taskTypeCatalog: taskTypeCatalog,
		));
		taskMutationService = new TaskMutationService(TaskMutationServiceHost(
			taskCreationRefusal: (const TaskData* task) => taskLaunchRefusal(*task),
			getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
			putTask: (int tid, TaskData td) {
				tasks[tid] = move(td);
			},
			historySourceAgent: (const TaskData* task) => taskAgent(task, true),
			appendTaskDiagnostic: &historyPipeline.appendTaskDiagnostic,
			sessionForTask: &sessionForTask,
			writableSession: &taskSessionRunner.writableSession,
			historyOwner: &taskSessionRunner.historyOwner,
			prepareOperationSessionLaunch: (int tid, TaskAgent taskAgent,
				TaskTypeDef* typeDef) {
				return taskSessionRunner.prepareOperationSessionLaunch(tid,
					taskAgent, typeDef);
			},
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
			openCodexForkSourceOperation: (int tid,
				const ref HistoryAccess access) {
				return taskSessionRunner.openCodexForkSourceOperation(tid, access);
			},
			nativeSessionState: &nativeSessionState,
			historyOperationsChanged: &scheduleHistoryOperations,
			readHistorySnapshot: (int tid, HistoryAccess access) =>
				historyPipeline.readHistorySnapshot(tid, access),
			validateHistorySnapshot: &historyPipeline.validateHistorySnapshot,
			attachClaudeRewindPrefix: &jsonlTracker.attachClaudeRewindPrefix,
			prepareHistoryForkDestination: &prepareHistoryForkDestination,
			validateForkDestination: (const TaskData* td) { taskSessionRunner.forkDestinationReadOnly(td); },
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
			broadcastTaskCreated: (TaskCreatedMessage message) {
				import ae.utils.json : toJson;
				clientHub.broadcast(toJson(message));
			},
			broadcastTaskUpdate: &broadcastTaskUpdate,
			broadcastFocusHint: &broadcastFocusHint,
		));
		jsonlTracker.getTask = (int tid) => tid in tasks ? &tasks[tid] : null;
		jsonlTracker.resolveTaskHistory = &resolveTaskHistory;
		jsonlTracker.resolveLiveHistoryWatch = &resolveLiveHistoryWatch;
		jsonlTracker.historyGeneration = (int tid) {
			auto td = tid in tasks;
			assert(td !is null, "history generation requested for missing task");
			return td.history.generation;
		};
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

		// Watch config file for hot-reload
		configWatcher.start(config.ui.custom_css.path);

		loadPersistedTasks();
		discoveryService.refresh(config);

		// Internal UNIX socket for MCP proxy calls (no auth required).
		// Must run before resumeInFlightTasks so mcpSocketPath is set
		// when generating MCP configs for auto-resumed sessions.
		transport.startMcpSocket(runtimeBase);

		recoverLastActive();

		resumeInFlightTasks();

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
		jsonlTracker.stopAllWatches();
		if (configWatcher !is null)
			configWatcher.stop();

		closeAgentProcesses().then(&finishShutdown).ignoreResult();
		shutdownLogTimer = setInterval(&logWaitingForAgents, 10.seconds);
		shutdownLogTimer.daemon = true;
	}

	private void logWaitingForAgents()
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

	private void onWebSocketAccepted(WebSocketAdapter ws, string frontendBuildId = "")
	{
		auto connection = DraftConnection(++nextDraftConnectionId,
			frontendBuildId.length ? frontendBuildId : "-");
		draftConnections[ws] = connection;
		infof("draft-connection event=open conn=%d build=%s", connection.id, connection.buildId);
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
		auto taskListPackets = buildCurrentTasksListPackets(ws);
		foreach (packet; taskListPackets)
			ws.send(Data(packet.representation));
		ws.send(Data(buildNoticesList(activeNotices).representation));
		if (discoveryService.scanInProgress)
			ws.send(Data(toJson(ScanStatusMessage("scan_status", true)).representation));
		foreach (payload; usageSnapshots)
			ws.send(Data(payload.representation));
	}

	private void onWebSocketDisconnected(WebSocketAdapter ws, string reason, DisconnectType type)
	{
		if (auto connection = ws in draftConnections)
		{
			infof("draft-connection event=close conn=%d build=%s type=%s reason=%s",
				connection.id, connection.buildId, type, reason);
			draftConnections.remove(ws);
		}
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
					reportEntryAgentErrors(workspace, projectPath, null);
				}
			}
			if (workspaces.length == 0)
				taskTypeSubscribers.remove(projectPath);
		}
	}

	private void loadPersistedTasks()
	{
		// Load persisted tasks (metadata only — history loaded on demand)
		auto imageMetadata = persistence.loadDraftImageMetadata();
		foreach (row; persistence.loadTasks())
		{
			auto td = TaskData(row.tid, row.workspace, row.projectPath);
			td.agentSessionId = row.agentSessionId;
			td.description = row.description;
			td.firstSubmissionAccepted = row.firstSubmissionAccepted;
			td.entryPoint = row.entryPoint;
			td.taskType = row.taskType;
			td.agentName = row.agentName;
			td.parentTid = row.parentTid;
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
			td.titleGenDone = row.title.length > 0;
			auto rowTid = row.tid;
			tasks[rowTid] = move(td);
			tasks[rowTid].processQueue = new TaskProcessQueue(
				makeProcessQueueSF(rowTid),
				ProcessState.Dead,
			);

			// Snapshot the JSONL byte size as the deferred-load watermark so that
			// live events arriving during resume are buffered rather than blocked
			// on a synchronous JSONL parse. Watermark.none() only for tasks with
			// no agent session at all; tasks with an agentSessionId stay deferred
			// so that ensureHistoryLoaded can run the full load path (including
			// orphan error synthesis for unconfigured agent types).
			{
				auto td2 = &tasks[rowTid];
				Watermark wm;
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
	}

	private void recoverLastActive()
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

	private void lookupLiveFile(int tid, string path, SandboxReadReady ready)
	{
		import cydo.workflow.show : readShownFile, ShownFile;

		readInSandbox(tid, () => readShownFile(&taskSessionRunner.runInTaskSandbox, tid, path)
			.then((ShownFile file) => SandboxReadResult(SandboxReadStatus.ok, file.mediaType, file.bytes)), ready);
	}

	private void lookupGitCommit(int tid, GitCommitQuery query, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommit(&taskSessionRunner.runInTaskSandbox, tid, query)
			.then((immutable(ubyte)[] bytes) => SandboxReadResult(SandboxReadStatus.ok, "application/json", bytes)),
			ready);
	}

	private void lookupGitCommitFile(int tid, GitCommitFileQuery query, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommitFile(&taskSessionRunner.runInTaskSandbox, tid, query)
			.then((immutable(ubyte)[] bytes) => SandboxReadResult(SandboxReadStatus.ok, "application/json", bytes)),
			ready);
	}

	private void lookupGitCommitSubjects(int tid, GitCommitSubjectsRequest request, SandboxReadReady ready)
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

	private void lookupRawSource(int tid, size_t seq, RawSourceReady ready)
	{
		auto task = tid in tasks;
		if (task !is null && task.status == TaskStatus.importable)
		{
			if (!task.history.isLoaded)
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
	private Promise!McpResult dispatchTool(string tool, string tid, string itemId, JSONFragment args,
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

		// Handlers reject an unparsable tid before attempting to enrich the call.
		auto call = hasParsedTid ? liveToolCalls.register(parsedTid, itemId, cancellation) : null;
		if (call !is null && call.admitted)
		{
			auto task = &tasks[parsedTid];
			// A pending submission already owns processing and supplies the
			// turn purpose on acceptance.
			bool observed = task.turns.quiescent && task.turns.observeTurn();
			touchAndPersistLastActive(parsedTid);
			bool activated = activateRunningTurn(parsedTid, false);
			if (activated || observed)
				broadcastTaskUpdate(parsedTid);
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

	private void handleWsMessage(WebSocketAdapter ws, string text)
	{
		WsMessage json;
		RequestHistory historyRequest;
		try
		{
			json = jsonParse!WsMessage(text);
			if (json.type == "request_history")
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
			if (type !is null && type.type == JSONType.string && type.str == "request_history" && hasTid)
			{
				historyPipeline.rejectHistoryRequest(ws, cast(int) tid.integer, "Invalid history request");
				return;
			}
			auto dryRun = "dry_run" in fields;
			auto id = "correlation_id" in fields;
			if (type is null || type.type != JSONType.string || type.str != "undo_task"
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

		const settingWrite = json.type == "set_entry_point" || json.type == "set_agent_name"
			|| json.type == "set_task_title" || json.type == "set_task_overrides"
			|| json.type == "set_task_type" || json.type == "set_draft_selection";
		if (settingWrite && json.correlation_id.length == 0)
		{
			ws.send(Data(toJson(ErrorMessage("error", json.type ~ " requires correlation_id", json.tid)).representation));
			return;
		}

		auto task = json.tid in tasks;
		if (task !is null && task.status == TaskStatus.importable
			&& json.type != "request_history" && json.type != "promote_task")
		{
			enum reason = "Import this session before using task commands";
			if (json.correlation_id.length &&
				(json.type == "set_draft" || json.type == "remove_draft_images" || settingWrite))
				return finishTaskWrite(ws, json, reason);
			if (json.type == "undo_task")
				TaskMutationService.rejectUndoTask(ws, json, reason);
			else
				ws.send(Data(toJson(ErrorMessage("error", reason, json.tid)).representation));
			return;
		}

		switch (json.type)
		{
			case "create_task":       handleCreateTaskMsg(ws, json); break;
			case "request_history":   handleRequestHistory(ws, historyRequest); break;
			case "message":           handleUserMessage(ws, json); break;
			case "resume":            handleResumeMsg(ws, json); break;
			case "interrupt":         handleInterruptMsg(json); break;
			case "unsend_message":    handleUnsendMessage(ws, json); break;
			case "background_tool_call": handleBackgroundToolCallMsg(ws, json); break;
			case "close_stdin":       handleCloseStdinMsg(json); break;
			case "kill":              handleKillMsg(json); break;
			case "dismiss_attention": handleDismissAttention(json); break;
			case "fork_task":         handleForkTaskMsg(ws, json); break;
			case "undo_task":         handleUndoTaskMsg(ws, json); break;
			case "edit_message":      handleEditMessage(ws, json); break;
			case "edit_raw_event":    handleEditRawEvent(ws, json); break;
			case "set_archived":      handleSetArchivedMsg(ws, json); break;
			case "set_task_title":    handleSetTaskTitleMsg(ws, json); break;
			case "suggestion_feedback": handleSuggestionFeedbackMsg(ws, json); break;
			case "set_task_overrides": handleSetTaskOverridesMsg(ws, json); break;
			case "request_task_settings": handleRequestTaskSettingsMsg(ws, json); break;
			case "request_task_prompts": handleRequestTaskPromptsMsg(ws, json); break;
			case "set_draft":         handleSetDraftMsg(ws, json); break;
			case "remove_draft_images": handleRemoveDraftImages(ws, json); break;
			case "delete_task":       handleDeleteTaskMsg(json); break;
			case "ask_user_response": workflowTools.handleAskUserResponse(json); break;
			case "set_ask_user_draft": handleSetAskUserDraftMsg(ws, json); break;
			case "set_permission_draft": handleSetPermissionDraftMsg(ws, json); break;
			case "permission_prompt_response": workflowTools.handlePermissionPromptResponse(json); break;
			case "permission_prompt_cancel_timeout": workflowTools.handlePermissionPromptTimeoutCancel(json); break;
			case "approve_retry":     handleApproveRetryMsg(ws, json); break;
			case "refresh_workspaces": handleRefreshWorkspacesMsg(); break;
			case "promote_task":     handlePromoteTaskMsg(ws, json); break;
			case "set_task_type":    handleSetTaskTypeMsg(ws, json); break;
			case "set_entry_point":  handleSetEntryPointMsg(ws, json); break;
			case "set_agent_name":   handleSetAgentNameMsg(ws, json); break;
			case "set_draft_selection": handleSetDraftSelectionMsg(ws, json); break;
			case "request_task_types": handleRequestTaskTypesMsg(ws, json); break;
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
		string reason, int attachment = -1, string errorField = null)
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
		sendBrowserSubmissionReceipt(ws, tid, Data(toJson(event).representation), true);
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
		if (!isConfiguredAgentName(config, td.agentName))
			return "Agent '" ~ td.agentName
				~ "' is no longer configured; CyDo can't tell whether it can take a new system prompt";
		if (!agentForTask(td.tid).supportsDeveloperPrompt)
			return "Agent '" ~ td.agentName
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
		if (taskAlive(tid))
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
			resolveTaskAgentPolicy(config, nextType, td.workspace).requireAllowed(td.agentName);
			change = workflowTools.prepareContinuationChange(td, *previous,
				*nextType, taskTypeCatalog.promptSearchPath(td.projectPath));
		}
		catch (Exception e)
			return reject(e.msg);

		change.commit(td, tid, &persistence.setTaskType,
			(int id, TaskOverrides overrides) { persistence.setOverrides(id, toJson(overrides)); },
			&broadcastTaskUpdate);
		auto reasons = taskTypeChangeResetReasons(change);
		infof("Type change: tid=%d %s → %s (user)%s", tid, source, destination,
			reasons.length ? " reset overrides: " ~ reasons : "");
		finishTaskWrite(ws, json);
	}

	private void reconcileDraftAgentOverrides(string agentName, ref TaskOverrideCarry carry)
	{
		if (!carry.kept.effort.isNull
			&& !driverSupportsEffort(resolveConfiguredAgent(config, agentName).driver))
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

	private void commitTaskSelection(TaskData* task, string taskType, string entryPoint,
		string agentName, TaskOverrides overrides)
	{
		auto agentChanged = task.agentName != agentName;
		persistence.setTaskSelection(task.tid, taskType, entryPoint, agentName, toJson(overrides));
		task.taskType = taskType;
		task.entryPoint = entryPoint;
		task.agentName = agentName;
		task.overrides = overrides;
		if (agentChanged)
			scheduleHistoryOperations(task.tid);
		broadcastTaskUpdate(task.tid);
	}

	private bool isUnstartedDraft(TaskData* task)
	{
		return task !is null && !task.firstSubmissionAccepted && task.status == TaskStatus.pending
			&& task.agentSessionId.length == 0 && !taskAlive(task.tid);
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
				auto disallowed = !policy.allowed.canFind(task.agentName);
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
			broadcastTaskUpdate(tid);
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
		import std.algorithm : canFind;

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
					loadTaskTypeSystemPrompt(def, types, td.taskType, dirs, output,
						singletons: singletons, sourceOverride: replacement.system_prompt_template);
				}
			}, errorField);
		if (error.length)
			return error;
		auto effortChanged = td.overrides.effort != replacement.effort;
		auto modelChanged = td.overrides.model_class != replacement.model_class;
		if (!effortChanged && !modelChanged)
			return null;

		auto agent = tryAgentByName(td.agentName);
		assert(agent !is null);
		auto spec = TaskSessionRunner.resolveTaskModel(td, agent, def, replacement);
		auto levels = agent.effortLevels;
		auto validationEffort = driver == AgentDriver.claude ? normalizeClaudeEffort(spec.effort) : spec.effort;
		if (spec.effort.length && levels.length && !levels.canFind(validationEffort))
		{
			*errorField = effortChanged ? "effort" : "model_class";
			return "Invalid effort '" ~ spec.effort ~ "'. Choose " ~ levels.join(", ") ~ ".";
		}
		if (resolvedModel !is null)
			*resolvedModel = spec;
		return null;
	}

	private TaskSettingsDefaultsScope resolveSnapshotSettings(string[] dirs)
	{
		return (TaskTypeDef def, string edgeTemplate, bool interactive, string workspace,
			string agentName, string modelClass) {
			auto agent = agentsByName.get(agentName, null);
			if (agent is null)
				agent = tryCreateConfiguredAppAgent(agentName);
			enforce(agent !is null, "Unknown configured agent: " ~ agentName);
			return resolveTaskSettingsDefaults(def, edgeTemplate, interactive, workspace,
				agentName, agent, modelClass, dirs);
		};
	}

	private TaskSettingsDefaults resolveTaskSettingsDefaults(TaskTypeDef def, string edgeTemplate,
		bool interactive, string workspace, string agentName, Agent agent, string modelClass, string[] dirs)
	{
		auto prompt = resolvePromptSource(def, dirs, edgeTemplate).text;
		auto role = resolveSystemPromptSource(def, dirs).text;
		return taskSettingsDefaults(config, workspace, agentName, def, interactive, modelClass,
			agent.resolveModelSpec(modelClass), prompt, role);
	}

	private static TaskSettingsDefaults taskSettingsDefaults(ref CydoConfig config, string workspace,
		string agentName, const TaskTypeDef def, bool interactive, string modelClass, ModelSpec spec,
		string prompt, string role)
	{
		import std.conv : to;

		TaskSettingsDefaults result;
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
			if (taskAlive(tid))
				return finishTaskWrite(ws, json, "End the task to change entry point");
		}
		auto result = applyDraftSelection(td, Nullable!string(json.entry_point), null, Nullable!TaskOverrides.init);
		finishTaskWrite(ws, json, result.error, result.errorField, result.notice);
	}

	private void handleSetAgentNameMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = tid in tasks;
		if (tid < 0 || td is null)
			return finishTaskWrite(ws, json, "Task does not exist");
		if (json.agent_name.length == 0)
			return finishTaskWrite(ws, json, "Unknown agent: ");
		if (td.agentName != json.agent_name && taskAlive(tid))
			return finishTaskWrite(ws, json, "End the task to change agent");
		if (!isConfiguredAgentName(config, json.agent_name))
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
		auto candidate = resolveConfiguredAgent(config, newName).driver;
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
		auto resolved = resolveNativeHistoryContext(config, candidate, context, agentScopeHost_, runtimeBase);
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

	private void handleCreateTaskMsg(WebSocketAdapter ws, WsMessage json)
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

	private enum outsideWorkspaceReason =
		"Tasks cannot be started for projects outside their configured workspace. Add or update a workspace in config.yaml.";

	private string taskCreationRefusal(string workspace, string projectPath)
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
	private string taskLaunchRefusal(ref const TaskData td)
	{
		if (td.status == TaskStatus.importable)
			return taskLaunchAvailability(td).importDestinations.get.length == 0 ? outsideWorkspaceReason : null;
		return taskCreationRefusal(td.workspace, td.projectPath);
	}

	private struct TaskLaunchAvailability
	{
		bool nonOfferBrowseOnly;
		Nullable!(string[]) importDestinations;
		string importUnavailableReason;
	}

	private TaskLaunchAvailability taskLaunchAvailability(ref const TaskData td, bool logRefusals = false)
	{
		if (td.status != TaskStatus.importable)
			return TaskLaunchAvailability(taskLaunchRefusal(td) !is null);
		string[] destinations;
		bool covered;
		bool onlyProfileMismatches = true;
		foreach (ref workspace; config.workspaces)
		{
			ImportPreparation prepared;
			if (auto refusal = importWorkspaceRefusal(td, workspace.name, prepared))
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
		string reason;
		if (destinations.length == 0)
			reason = !covered ? "uncovered" : onlyProfileMismatches ? "profile-mismatch-only" : "other";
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
					resolveConfiguredAgent(config, agentName);
					policy.requireAllowed(agentName);
				}
				else
					agentName = policy.entryDefault(config, ep.name);
				errorField = null;
				if (json.overrides != TaskOverrides.init)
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
		// Send task_created only to the requesting client (unicast) so that
		// parallel test workers don't steal each other's task IDs.
		clientHub.sendTo(ws, Data(toJson(TaskCreatedMessage("task_created", tid, json.workspace, projectPath, 0, "", json.correlation_id, td.agentName)).representation));
		unicastFocusHint(ws, 0, tid);
		// Broadcast updated task state so all other clients see the new task.
		broadcastTaskUpdate(tid);

		// If content is provided, send it as the first message atomically
		if (blocks.length > 0)
			submitInitialMessage(tid, blocks, MessageSource.user, json.correlation_id, (Exception failure) {
				sendBrowserSubmissionRejected(ws, json.correlation_id, tid,
					submissionRejectionKind(failure), browserSubmissionRejectionReason(failure));
			}, ws).ignoreResult();
	}

	/// Create a top-level task at an entry point. It has no session until it
	/// is sent its first message.
	private int createEntryPointTask(string workspace, string projectPath, string agentName,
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

	private int createUserTask(UserTaskSpec spec)
	{
		auto ep = taskTypeCatalog.getEntryPointsForProject(spec.projectPath).byName(spec.entryPoint);
		assert(ep !is null && !ep.system, "CreateTask target must be a user entry point");

		auto type = taskTypeCatalog.getTaskTypesForProject(spec.projectPath).byName(ep.resolvedType);
		assert(type !is null);
		auto agent = resolveTaskAgentPolicy(config, type, spec.workspace).entryDefault(config, ep.name);
		auto tid = createEntryPointTask(spec.workspace, spec.projectPath, agent, ep);
		auto task = &tasks[tid];
		task.title = spec.title;
		task.creatorTid = spec.creatorTid;
		task.draft = spec.draft;
		persistence.setTitle(tid, spec.title);
		persistence.setCreatorTid(tid, spec.creatorTid);
		persistence.setDraft(tid, spec.draft);
		logDraftWrite(tid, task.status, "create-task-seed", "", spec.draft);
		clientHub.broadcast(toJson(TaskCreatedMessage("task_created", tid, spec.workspace,
			spec.projectPath, 0, "")));
		broadcastTaskUpdate(tid);
		return tid;
	}

	private Promise!SubmissionOutcome startUserTask(int tid, string prompt)
	{
		return submitInitialMessage(tid, [ContentBlock("text", prompt)], MessageSource.harness);
	}

	/// Find the newest available singleton in the caller's project and workspace.
	private int findExistingSingleton(int callerTid, string name)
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

	private Promise!int singletonForTask(int callerTid, string name)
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
			prompt = readPromptFile("prompts/singleton_started_by_request.md", projectPath, null);
		}
		catch (Exception e)
			return reject!int(e);
		// `caller` dangles from here on: creating a task grows `tasks`.
		auto tid = createEntryPointTask(workspace, projectPath, agentName, ep);
		tasks[tid].title = singleton.title;
		persistence.setTitle(tid, tasks[tid].title);
		clientHub.broadcast(toJson(TaskCreatedMessage("task_created", tid, workspace,
			projectPath, 0, "")));
		broadcastTaskUpdate(tid);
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
	private Promise!SubmissionOutcome submitInitialMessage(int tid, ContentBlock[] blocks, MessageSource source,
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
				broadcastTaskUpdate(tid);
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

	private void validateContinuationLaunch(const TaskData* task, const TaskTypeDef destination,
		const TaskOverrides overrides)
	{
		auto types = taskTypeCatalog.getTaskTypesForProject(task.projectPath);
		auto entries = taskTypeCatalog.getEntryPointsForProject(task.projectPath);
		// Carry has already checked the stored template before parsing it.
		resolveCheckedTaskSandboxPolicy(config, task, taskAgent(task).name, destination, overrides,
			types.isInteractive(entries, destination.name), false);
	}

	private void validateStoredTemplateOverrides(const TaskData* td, const TaskOverrides overrides, bool usesPromptTemplate)
	{
		validateStoredTemplateOverrides(td, overrides, usesPromptTemplate, taskAgent(td).name.require());
	}

	private void validateStoredTemplateOverrides(const TaskData* td, const TaskOverrides overrides,
		bool usesPromptTemplate, string candidate, string* errorField = null)
	{
		auto error = privilegedTaskOverrideError(overrides, candidate, td.workspace,
			resolveAllowPrivilegedTaskOverrides(config, candidate, td.workspace),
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

	private void renderSessionStartMessage(TaskData* td, ContentBlock[] blocks,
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

	private void handleRequestHistory(WebSocketAdapter ws, RequestHistory json)
	{
		import ae.net.asockets : ConnectionState;
		if (json.max_events < 0 || json.start_before < 0)
		{
			historyPipeline.rejectHistoryRequest(ws, json.tid,
				json.max_events < 0 ? "History max_events must be non-negative"
					: "History start_before must be non-negative");
			return;
		}

		historyPipeline.handleRequestHistory(ws, json.tid, cast(size_t) json.max_events, cast(size_t) json.start_before,
			(ref TaskData td) {
			try
				return Nullable!HistoryAccess(resolveImportPreview(td, json.workspace));
			catch (Exception e)
			{
				if (ws.state == ConnectionState.connected)
					ws.send(Data(toJson(ErrorMessage("error", e.msg, json.tid, "request_history")).representation));
				return Nullable!HistoryAccess.init;
			}
		});
	}

	private void sendHistoryReplaySupplementalState(WebSocketAdapter ws, int tid)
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

	private void onHistorySubscribed(int tid)
	{
		try
			derivedTextJobs.onHistorySubscribed(tid);
		catch (Exception e)
			warningf("Error generating suggestions on subscribe: %s", e.msg);
	}

	@JSONPartial private static struct HistoryBroadcastProbe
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

	private HistoryBroadcastPlan planHistoryBroadcast(int tid, TranslatedEvent ev)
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
	private void handleApproveRetryMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		auto task = &tasks[tid];
		if (auto refusal = taskLaunchRefusal(*task))
		{
			ws.send(Data(toJson(ErrorMessage("error", refusal, tid)).representation));
			return;
		}
		@JSONPartial static struct DeniedCall
		{
			string tool_name;
			JSONFragment input;
		}
		auto call = jsonParse!DeniedCall(json.content.json);
		@JSONPartial static struct CommandInput { @JSONOptional string command; }
		auto command = jsonParse!CommandInput(call.input.json).command;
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
	}

	private string browserLaunchRefusal(ref const TaskData td)
	{
		if (!taskAlive(td.tid) || taskSessionRunner.sessionEnding(td.tid))
			return taskLaunchRefusal(td);
		return null;
	}

	private BrowserSubmissionRefusal browserSubmissionRefusal(int tid, ulong lineage)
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
		if (isArchiveTransitioning(tid))
			return BrowserSubmissionRefusal(BrowserSubmissionRejectionKind.task_archiving,
				"Task is being archived");
		if (auto refusal = browserLaunchRefusal(*td))
			return BrowserSubmissionRefusal(BrowserSubmissionRejectionKind.validation, refusal);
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

	private bool validateBrowserMessageNonce(WebSocketAdapter ws, string nonce, int tid)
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
		sendBrowserSubmissionRejected(ws, nonce, tid,
			BrowserSubmissionRejectionKind.invalid_message_nonce,
			"Message correlation id must be a canonical lowercase non-nil UUID");
		return false;
	}

	private void handleUserMessage(WebSocketAdapter ws, WsMessage json)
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
		if (!validateBrowserMessageNonce(ws, msgNonce, tid))
			return;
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
		auto workspaceRefusal = browserLaunchRefusal(*td);
		auto agent = taskAgent(td).agent;
		if (agent !is null && agent.driver == AgentDriver.claude)
		{
			bool delivered;
			auto failure = collectException!FileException({
				historyPipeline.ensureHistoryLoaded(tid);
				delivered = historyPipeline.hasPersistedUserIdentity(tid, msgNonce)
					&& !jsonlTracker.persistedClaudeUserUuids(tid).ambiguous(msgNonce);
			}());
			if (failure !is null && workspaceRefusal !is null)
				warningf("Could not check the persisted submission nonce for task %d: %s", tid, failure.msg);
			else if (failure !is null && td.history.lineage == submissionLineage)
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

	private void dispatchBrowserSubmission(WebSocketAdapter ws, int tid, string msgNonce,
		ulong submissionLineage, ContentBlock[] blocks,
		string draftAtSubmission, const string[] draftImagesAtSubmission)
	{
		auto td = tid in tasks;
		auto refusal = browserSubmissionRefusal(tid, submissionLineage);
		if (refusal.reason.length)
		{
			if (td !is null)
				releaseUiNonceLease(td, msgNonce, submissionLineage, refusal.kind, refusal.reason);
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

	private void rejectBrowserSubmission(WebSocketAdapter ws, int tid, string msgNonce, Exception e)
	{
		auto task = tid in tasks;
		assert(task !is null, "User message submission task disappeared");
		auto kind = submissionRejectionKind(e);
		const unavailable = cast(TaskAgentUnavailable) e !is null;
		if (kind != BrowserSubmissionRejectionKind.session_ended
			&& kind != BrowserSubmissionRejectionKind.history_cancelled
			&& (task.status != TaskStatus.failed || (unavailable && (task.agentBound || taskAlive(tid)))))
		{
			if (unavailable)
				reportUnavailableTaskAgent(tid, "Failed to submit message", e.msg);
			else
				historyPipeline.appendTaskDiagnostic(tid, "Failed to submit message", e.msg);
			broadcastTaskUpdate(tid);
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
		}
		if (firstSubmission)
			materializePendingTask(tid);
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
			if (draftAtSubmission.length > 0 && accepted.draft == draftAtSubmission)
			{
				auto oldDraft = accepted.draft;
				accepted.draft = "";
				persistence.setDraft(tid, "");
				acceptanceClearedDrafts[tid] = draftHash(oldDraft);
				logDraftWrite(tid, accepted.status, "acceptance-clear", oldDraft, "");
				clientHub.broadcast(toJson(DraftUpdatedMessage("draft_updated", tid, oldDraft, "")));
			}
			if (draftImagesAtSubmission.length > 0)
				draftImages.remove(*accepted, draftImagesAtSubmission);
		}
		return PreparedBrowserSubmission(messageToSend, userMsgMeta, &commitAcceptedBrowserSubmission);
	}

	private void handleResumeMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		auto td = &tasks[tid];
		if (auto refusal = taskLaunchRefusal(*td))
		{
			ws.send(Data(toJson(ErrorMessage("error", refusal, tid)).representation));
			return;
		}
		if (td.archived)
			return;
		if (isArchiveTransitioning(tid))
			return;
		// Only resume if we have an agent session ID and no running process
		if (td.agentSessionId.length == 0)
			return;
		if (taskAlive(tid) || (td.processQueue.alivePending && !td.processQueue.deadPending))
			return;
		if (taskSessionRunner.forkSourceOperationInProgress(tid))
			return;

		try
			taskSessionRunner.preflightRetryableTaskLaunch(tid);
		catch (PrivilegedTaskOverrideRefusal e)
		{
			historyPipeline.appendTaskDiagnostic(tid, "Failed to resume session", e.msg);
			return;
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

	private void handleInterruptMsg(WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		taskSessionRunner.interruptTask(tid);
	}

	/// Withdraw a user message the agent has queued but not yet consumed.
	/// On success every client drops the message (a "cancelled" queue
	/// confirmation); the requesting client returns its text to the composer.
	private void handleUnsendMessage(WebSocketAdapter ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = tid in tasks;
		if (td is null)
			return;
		void refuse(string message)
		{
			ws.send(Data(toJson(ErrorMessage("error", message, tid)).representation));
		}
		auto claude = cast(ClaudeCodeSession) taskSessionRunner.writableSession(tid);
		if (claude is null)
			return refuse("Only messages queued in a running Claude session can be un-sent");
		auto nonce = json.correlation_id;
		auto uuid = td.unconsumedBrowserNativeSubmission(nonce);
		if (uuid.length == 0)
			return refuse("The message was already delivered");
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
			ws.send(Data(toJson(ErrorMessage("error", message, tid)).representation));
		}
		auto claude = cast(ClaudeCodeSession) sessionForTask(tid);
		if (claude is null)
			return refuse("Only tool calls in a running Claude session can be moved to the background");
		claude.backgroundToolCall(json.tool_use_id).then((bool backgrounded) {
			if (!backgrounded)
				refuse("The tool call is no longer running in the foreground");
		}, (Exception e) {
			refuse("Could not move the tool call to the background: " ~ e.msg);
		}).ignoreResult();
	}

	private void handleCloseStdinMsg(WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		taskSessionRunner.requestTaskEnd(tid);
	}

	private void handleKillMsg(WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		taskSessionRunner.killTask(tid);
	}

	private void handleDismissAttention(WsMessage json)
	{
		auto tid = json.tid;
		if (tid >= 0 && tid in tasks)
		{
			tasks[tid].needsAttention = false;
			persistence.setNeedsAttention(tid, false);
			tasks[tid].notificationBody = "";
			broadcastTaskUpdate(tid);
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

	private static string validateUserTitle(string title, bool isDraft, out string trimmed) pure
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

	unittest
	{
		import std.array : replicate;
		import std.conv : to;

		string trimmed;
		assert(validateUserTitle("  ", true, trimmed) is null && trimmed.length == 0);
		assert(validateUserTitle("  ", false, trimmed) == "Title cannot be empty after a task has started");
		foreach (c; 0 .. 0xA0)
			if (c <= 0x1F || c >= 0x7F)
			{
				auto control = (cast(dchar) c).to!string;
				assert(validateUserTitle(control ~ "title", true, trimmed)
					== "Title must be a single line without control characters");
				assert(validateUserTitle("first" ~ control ~ "second", false, trimmed)
					== "Title must be a single line without control characters");
			}
		foreach (separator; ["\u2028", "\u2029"])
			assert(validateUserTitle("first" ~ separator ~ "second", false, trimmed)
				== "Title must be a single line without control characters");
		auto valid = "é".replicate(199);
		assert(validateUserTitle(" " ~ valid ~ " ", false, trimmed) is null && trimmed == valid);
		foreach (length; [200, 201])
			assert(validateUserTitle("é".replicate(length), false, trimmed) == "Title must be under 200 characters");
	}

	private void handleSetTaskTitleMsg(WebSocketAdapter ws, WsMessage json)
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

	unittest // Saving the unchanged title leaves an in-flight generation alone.
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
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

	private void handleSuggestionFeedbackMsg(WebSocketAdapter ws, WsMessage json)
	{
		if (auto error = derivedTextJobs.recordSuggestionFeedback(json.tid, json.trace_id, json.note))
			ws.send(Data(toJson(ErrorMessage("error", error, json.tid)).representation));
	}

	private void initializeDraftImageService()
	{
		draftImages = new DraftImageService(&persistence, (int tid) => tid in tasks,
			&clientHub.broadcast);
	}

	private long draftImageSequence()
	{
		enforce(draftImages !is null, "Draft image service is not initialized");
		return draftImages.sequence;
	}

	private void uploadDraftImage(int tid, string id, string name, string mediaType,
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

	private void handleSetDraftMsg(WebSocketAdapter senderWs, WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return finishTaskWrite(senderWs, json, "Task does not exist");
		auto td = &tasks[tid];
		string draft = json.content.json !is null ? jsonParse!string(json.content.json) : "";
		auto oldDraft = td.draft;
		td.draft = draft;
		persistence.setDraft(tid, draft);
		auto connection = draftConnections.get(senderWs, DraftConnection(0, "-"));
		// Diagnostic metadata never needs to deserialize an arbitrary JSON value.
		auto rawTrigger = json.trigger.json;
		string trigger;
		switch (rawTrigger)
		{
			case `"mount"`: case `"registration"`: case `"edit"`: case `"blur"`: case `"pagehide"`:
			case `"unmount"`: case `"submit-clear"`: case `"controlled-edit"`:
			case `"controlled-task-created"`: case `"controlled-pagehide"`: case `"controlled-teardown"`:
			case `"controlled-clear"`: case `"recovery"`: case `"recovery-replay"`:
			case `"submission-flush"`: case `"restore-started-draft"`:
				trigger = rawTrigger[1 .. $ - 1];
				break;
			default:
				trigger = rawTrigger.length ? "unknown" : "-";
				break;
		}
		auto browser = format!" conn=%d build=%s trigger=%s"(connection.id, connection.buildId, trigger);
		logDraftWrite(tid, td.status, "browser", oldDraft, draft, browser);
		if (auto clearedHash = tid in acceptanceClearedDrafts)
			if (td.status != TaskStatus.pending && *clearedHash == draftHash(draft))
				warningf("draft-writeback tid=%d status=%s%s", tid, td.status, browser);
		// Broadcast to every other client (not the sender): draft text is task metadata,
		// not history-subscription-only state.
		auto data = Data(toJson(DraftUpdatedMessage("draft_updated", tid, oldDraft, draft)).representation);
		clientHub.broadcastExcept(senderWs, data);
		finishTaskWrite(senderWs, json);
	}

	// The pinned decoder supplies defaults for omitted struct fields.
	private static T parsePromptDraft(T)(JSONFragment draft)
	{
		import ae.utils.serialization.serialization : getSerializedName;
		import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
		import std.traits : FieldNameTuple;

		static void enforceShape(Shape)(ref const JSONValue value)
		{
			static if (is(Shape == string))
				enforce(value.type == JSONType.string, "Expected a string in prompt draft");
			else static if (is(Shape == bool))
				enforce(value.type == JSONType.true_ || value.type == JSONType.false_,
					"Expected a boolean in prompt draft");
			else static if (is(Shape == Element[], Element))
			{
				enforce(value.type == JSONType.array, "Expected an array in prompt draft");
				foreach (ref const element; value.array)
					enforceShape!Element(element);
			}
			else static if (is(Shape == struct))
			{
				enforce(value.type == JSONType.object, "Expected an object in prompt draft");
				auto fields = value.objectNoRef;
				foreach (field; FieldNameTuple!Shape)
				{
					enum name = getSerializedName!(Shape, field);
					auto member = name in fields;
					enforce(member !is null, "Missing prompt draft member: " ~ name);
					enforceShape!(typeof(__traits(getMember, Shape.init, field)))(*member);
				}
				enforce(value.orderedObject.length == FieldNameTuple!Shape.length,
					"Unexpected or duplicate member in prompt draft");
			}
			else
				static assert(false, "Unsupported prompt draft type: " ~ Shape.stringof);
		}

		auto value = parseJSON(draft.json, JSONOptions.strictParsing | JSONOptions.preserveObjectOrder);
		enforceShape!T(value);
		return jsonParse!T(draft.json);
	}

	private void handleSetAskUserDraftMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto draft = parsePromptDraft!(AskUserQuestionDraftAnswer[])(json.draft);
		auto oldDraft = workflowTools.replaceAskUserDraft(json.tid, json.tool_use_id, draft);
		if (!oldDraft.isNull)
			clientHub.sendToSubscribedExcept(json.tid, ws, Data(toJson(AskUserDraftUpdatedMessage(
				"ask_user_draft_updated", json.tid, json.tool_use_id, oldDraft.get, draft)).representation));
	}

	private void handleSetPermissionDraftMsg(WebSocketAdapter ws, WsMessage json)
	{
		auto draft = parsePromptDraft!PermissionPromptDraft(json.draft);
		auto oldDraft = workflowTools.replacePermissionDraft(json.tid, json.tool_use_id, draft);
		if (!oldDraft.isNull)
			clientHub.sendToSubscribedExcept(json.tid, ws, Data(toJson(PermissionDraftUpdatedMessage(
				"permission_draft_updated", json.tid, json.tool_use_id, oldDraft.get, draft)).representation));
	}

	private void handleDeleteTaskMsg(WsMessage json)
	{
		import ae.utils.json : toJson;
		auto tid = json.tid;
		if (tid < 0 || tid !in tasks)
			return;
		auto td = &tasks[tid];
		// Only allow deletion of empty pending tasks (no agent has run)
		if (td.agentSessionId.length > 0 || taskAlive(tid) || td.status != "pending")
			return;
		deleteWorkflowTask(tid);
		// Broadcast deletion to all clients
		publishTaskDeletion(tid);
	}

	private void deleteWorkflowTask(int tid)
	{
		workflowTools.onTaskTerminal(tid, true);
		auto deleted = persistence.deleteTask(tid);
		if (!deleted.isNull)
			logDraftWrite(tid, deleted.get.status, "task-delete", deleted.get.draft, "");
		acceptanceClearedDrafts.remove(tid);
		taskSessionRunner.discardPendingExit(tid);
		if (auto task = tid in tasks)
			if (auto queue = task.processQueue)
				queue.markTaskDeleted();
		if (tid in tasks)
			clientHub.forgetTask(tid);
		tasks.remove(tid);
		workflowTools.removeDeletedBatchChild(tid);
	}

	private void publishTaskDeletion(int tid)
	{
		publishedImportAvailability_.remove(tid);
		clientHub.broadcast(toJson(TaskDeletedMessage("task_deleted", tid)));
		historyPipeline.taskDeleted(tid);
	}

	private void handleForkTaskMsg(WebSocketAdapter ws, WsMessage json)
	{
		taskMutationService.handleForkTaskMsg((Data data) => clientHub.sendTo(ws, data), json);
	}

	private void handleUndoTaskMsg(WebSocketAdapter ws, WsMessage json)
	{
		taskMutationService.handleUndoTaskMsg((Data data) => clientHub.sendTo(ws, data), json);
	}

	private void handleEditMessage(WebSocketAdapter ws, WsMessage json)
	{
		taskMutationService.handleEditMessage(ws, json);
	}

	private void handleEditRawEvent(WebSocketAdapter ws, WsMessage json)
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
	private Promise!SubmissionOutcome sendTaskMessage(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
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
	private Promise!SubmissionOutcome sendPreparedTaskMessage(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
		const(ContentBlock)[] broadcastContent = null, string cydoMeta = null,
		string nonce = null,
		bool isContextBootstrap = false,
		void delegate(TaskData*) acceptedSubmissionMutation = null,
		MessageSource source = MessageSource.harness, bool browserOriginated = false,
		WebSocketAdapter submitter = null)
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
			agent = agentForTask(tid);
		catch (TaskAgentUnavailable e)
		{
			if (!browserOriginated)
				reportUnavailableTaskAgent(tid, "Failed to send task message", e.msg);
			return resolve(SubmissionOutcome(e));
		}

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
		// Only browser correlation IDs are native Claude send identities.
		if (claude)
		{
			nativeSubmissionUuid = browserOriginated ? nonce : randomUUID().toString();
			ClaudeCodeAgent.HistoryPromptUuids uuids;
			if (td.agentSessionId.length)
				uuids = jsonlTracker.persistedClaudeUserUuids(tid);
			// A remapped send's correlation is scoped to this process. Claude
			// persists the native UUID alone, so a restart before ack loses it.
			while (uuids.containsUser(nativeSubmissionUuid) || td.nativeSubmission(nativeSubmissionUuid).found)
				nativeSubmissionUuid = randomUUID().toString();
		}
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
			broadcastTaskUpdate(tid);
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
			if (!tasks[tid].agentBound && !taskAlive(tid))
				taskSessionRunner.reportLaunchFailure(tid, failure);
		return outcome;
	}

	private string taskSystemPromptForMessage(const TaskData* td, TaskTypeDef* typeDef,
		Nullable!string sourceOverride)
	{
		if (typeDef is null && sourceOverride.isNull)
			return null;
		auto agent = taskAgent(td).require();
		auto embedsRole = !agent.supportsDeveloperPrompt;
		auto role = renderTaskRolePrompt(td, typeDef, sourceOverride);
		return embedsRole ? role : null;
	}

	private string renderTaskRolePrompt(const TaskData* td, TaskTypeDef* typeDef,
		Nullable!string sourceOverride, TaskTemplateSource* sourceUsed = null)
	{
		if (typeDef is null && sourceOverride.isNull)
			return null;

		validateStoredTemplateOverrides(td, TaskOverrides(system_prompt_template: sourceOverride), false);
		auto def = typeDef is null ? TaskTypeDef(name: td.taskType) : *typeDef;
		auto taskTypes = taskTypeCatalog.getTaskTypesForProject(td.projectPath);
		auto singletons = singletonsOfferedTo(taskTypes,
			taskTypeCatalog.getEntryPointsForProject(td.projectPath),
			taskTypeCatalog.singletonsForProject(td.projectPath), def.name);
		return loadTaskTypeSystemPrompt(def, taskTypes, def.name,
			taskTypeCatalog.promptSearchPath(td.projectPath), taskPathResolver.outputPath(*td),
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
	private string injectAgentNameIntoSessionInit(string translated, string agentName)
	{
		if (agentName.length == 0)
			return translated;
		@JSONPartial static struct InitHead { string type; @JSONOptional string agent_name; }
		auto head = translatedEventAs!InitHead(translated);
		if (head.type != "session/init" || head.agent_name.length > 0)
			return translated;
		return translated[0 .. $ - 1] ~ `,"agent_name":` ~ toJson(agentName) ~ `}`;
	}


	private string buildPostCompactionReminder(string taskType, string systemPrompt)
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

	private static bool isCompactionReminderTriggerEvent(const ref HistoryBroadcastProbe probe)
	{
		import std.algorithm : canFind;

		return probe.type == "session/compacted"
			|| (probe.type == "session/status" && probe.status.canFind("Compacting context"));
	}

	private static bool isCompactionReminderTriggerRaw(string raw)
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
	private bool maybeSendCompactionReminderSteering(int tid)
	{
		if (tid !in tasks)
			return false;

		auto td = &tasks[tid];
		if (taskSessionRunner.sessionEnding(tid) || td.compactionReminderInFlight)
			return false;
		if (!taskAlive(tid))
			return false;

		string systemPrompt;
		SubmissionOutcome preparation;
		try
			preparation = preparePrompt({
				auto typeDef = taskTypeCatalog.getTaskTypesForProject(td.projectPath).byName(td.taskType);
				systemPrompt = taskSystemPromptForMessage(td, typeDef, td.overrides.system_prompt_template);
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
				broadcastTaskUpdate(tid);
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
		auto submission = sendPreparedTaskMessage(tid, sessionForTask(tid), claim, [ContentBlock("text", reminder)],
			null, reminderMeta);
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
				broadcastTaskUpdate(tid);
			}).except(&failFast).ignoreResult();
		return true;
	}

	private bool tryGetArchiveTask(int tid, out ArchiveTaskSnapshot task)
	{
		auto td = tid in tasks;
		if (td is null)
			return false;
		task = ArchiveTaskSnapshot(td.tid, td.parentTid, td.archived, td.archiving,
			taskAlive(tid), td.workspace, td.projectPath);
		return true;
	}

	private ArchiveTaskSnapshot[int] snapshotArchiveTasks()
	{
		ArchiveTaskSnapshot[int] snapshot;
		foreach (tid, ref td; tasks)
			snapshot[tid] = ArchiveTaskSnapshot(td.tid, td.parentTid, td.archived,
				td.archiving, taskAlive(tid), td.workspace, td.projectPath);
		return snapshot;
	}

	private void markArchiveQueued(int tid, bool archived)
	{
		auto td = tid in tasks;
		assert(td !is null);
		td.archiving = true;
		td.archivingTo = archived;
	}

	private bool updateArchiveTaskState(int tid, bool archived, bool archiving)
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

	private void sendArchiveError(WebSocketAdapter ws, int tid, string message)
	{
		ws.send(Data(toJson(ErrorMessage("error", message, tid)).representation));
	}

	private DiscoveryTaskSnapshot[int] snapshotDiscoveryTasks()
	{
		DiscoveryTaskSnapshot[int] snapshot;
		foreach (tid, ref td; tasks)
			snapshot[tid] = DiscoveryTaskSnapshot(
				tid,
				td.parentTid,
				td.status,
				td.agentSessionId,
				td.agentName,
				td.workspace,
				td.projectPath,
				TaskIsolationOverrides(td.overrides),
			);
		return snapshot;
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

	private void withDiscoveryMutationTransaction(scope void delegate() work)
	{
		persistence.db.db.exec("BEGIN TRANSACTION;");
		scope(success) persistence.db.db.exec("COMMIT TRANSACTION;");
		scope(failure) persistence.db.db.exec("ROLLBACK TRANSACTION;");
		work();
	}


	private ImportableReconciliationCommit reconcileImportableTasks(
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
			foreach (tid; created)
			{
				auto td = tid in tasks;
				assert(td !is null,
					"Committed importable task is missing before its broadcast");
				logDraftWrite(tid, TaskStatus.importable, "importable-create", "", "");
				clientHub.broadcast(toJson(TaskCreatedMessage("task_created", tid, "",
					(*td).projectPath, 0, "")));
				broadcastTaskUpdate(tid);
			}
			foreach (ref entry; kept)
				if (entry.metadataChanged)
					broadcastTaskUpdate(entry.tid);
		};
	}

	private void broadcastDiscoveryWorkspaces(WorkspaceInfo[] workspaces)
	{
		clientHub.broadcast(buildWorkspacesList(workspaces));
		// Diagnose eligibility on discovery publications, without repeating the
		// reasons on every task snapshot or client connection.
		foreach (ref task; tasks)
			if (task.status == TaskStatus.importable)
				publishAvailabilityChange(task, taskLaunchAvailability(task, true));
	}

	private void broadcastDiscoveryScanStatus(bool active)
	{
		clientHub.broadcast(toJson(ScanStatusMessage("scan_status", active)));
	}

	private int createTask(string workspace = "", string projectPath = "", string agentName = "",
		string entryPoint = "")
	{
		assert(taskCreationRefusal(workspace, projectPath) is null,
			"Callers must refuse task creation outside configured workspaces before creating the task");
		auto tid = reserveTask(workspace, projectPath, agentName, entryPoint);
		registerReservedTask(tid, workspace, projectPath, agentName, entryPoint);
		return tid;
	}

	private int reserveTask(string workspace, string projectPath, string agentName, string entryPoint = "")
	{
		return persistence.createTask(workspace, projectPath, agentName, entryPoint);
	}

	private void registerReservedTask(int tid, string workspace, string projectPath, string agentName,
		string entryPoint = "")
	{
		auto td = TaskData(tid, workspace, projectPath);
		td.agentName = agentName;
		td.entryPoint = entryPoint;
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

	private TaskHistoryResolution resolveTaskHistory(int tid)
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
			publishAvailabilityChange(*td, taskLaunchAvailability(*td));
		return resolution;
	}

	private HistoryAccess resolveImportPreview(ref TaskData task, string workspace)
	{
		import std.algorithm : canFind;

		if (workspace.length > 0)
		{
			ImportPreparation prepared;
			if (auto refusal = importWorkspaceRefusal(task, workspace, prepared, true))
			{
				publishAvailabilityChange(task, taskLaunchAvailability(task));
				throw new Exception(refusal);
			}
			if (auto published = task.tid in publishedImportAvailability_)
				if (!published.importDestinations.get.canFind(workspace))
					publishAvailabilityChange(task, taskLaunchAvailability(task));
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
		auto resolved = resolveNativeHistoryContext(config, access.agent, context, agentScopeHost_, runtimeBase);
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
				resolved = resolveNativeHistoryContext(config, agent, context, agentScopeHost_, runtimeBase);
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

	private LiveHistoryWatchResolution resolveLiveHistoryWatch(int tid)
	{
		return taskSessionRunner.resolveLiveHistoryWatch(tid);
	}

	private void reportUnavailableHistory(int tid,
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
		auto unavailable = resolution.requireUnavailable();
		auto location = "session " ~ unavailable.sessionId ~ " under "
			~ unavailable.profile.root ~ " (agent '" ~ unavailable.agentName ~ "').\n\nCheck "
			~ unavailable.rule.profileEnvName
			~ " and the configured profile location, then reload the task.";
		if (unavailable.kind == UnavailableHistoryKind.driverRead)
		{
			// The read was made for clients that asked for the history, and
			// leaves it loaded: they are about to be given it, diagnostic
			// included.
			historyPipeline.appendTaskDiagnostic(tid, "Failed to load session history",
				unavailable.detail ~ "\n\nThe agent was asked for " ~ location);
			return;
		}
		auto body = unavailable.kind == UnavailableHistoryKind.profilePath
			? "No history for " ~ location : unavailable.detail;
		if (reload)
			td.history.reload(Watermark.unreadable());
		else
			resetSubmissionLineage(tid, Watermark.unreadable());
		td.history.load((ulong) => LoadedHistory.init);
		emitTaskReload(tid, TaskReloadReason.history_unavailable);
		historyPipeline.appendTaskDiagnostic(tid, "Failed to load session history", body);
	}

	private HistoryForkDestination prepareHistoryForkDestination(int sourceTid)
	{
		import std.exception : enforce;
		import std.uuid : randomUUID;

		auto td = sourceTid in tasks;
		assert(td !is null, "History fork destination requires an existing source task");
		auto context = taskSessionRunner.forkDestinationHistoryContext(td);
		auto source = resolveTaskHistory(sourceTid);
		enforce(source.kind == TaskHistoryResolutionKind.access,
			"History fork destination requires readable source history");
		auto sourceAccess = source.requireAccess();
		auto agent = taskAgent(sourceTid).agent;
		enforce(agent !is null, "History fork destination requires a configured agent");
		enforce(agent.driver == sourceAccess.agent.driver,
			"Generic history forks cannot convert between native history drivers");
		auto resolved = resolveNativeHistoryContext(config, agent, context, agentScopeHost_, runtimeBase);
		enforce(resolved.profile.root == sourceAccess.profile.root,
			"Generic history forks cannot move between native history profiles");
		auto sessionId = randomUUID().toString();
		return HistoryForkDestination(sessionId,
			agent.createHistoryForkDestination(sessionId, sourceAccess.path,
				resolved.profile));
	}

	private TaskAgent taskAgent(const TaskData* task)
	{
		return taskAgent(task, task.agentBound);
	}

	private TaskAgent taskAgent(const TaskData* task, bool bound)
	{
		auto name = resolveTaskAgentName(config, task.tid, task.agentName, bound);
		return TaskAgent(name, name.configured is null ? null : tryAgentByName(name.configured));
	}

	private TaskAgent taskAgent(int tid)
	{
		return taskAgent(&tasks[tid]);
	}

	private Agent tryAgentByName(string name)
	{
		if (auto p = name in agentsByName)
			return *p;
		auto a = tryCreateConfiguredAppAgent(name);
		if (!a)
			return null;
		agentsByName[name] = a;
		return a;
	}

	private Agent agentForTask(int tid)
	{
		auto selected = taskAgent(tid);
		return selected.require();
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

	private Agent createConfiguredAppAgent(ref CydoConfig config, string agentName)
	{
		auto ac = agentName in config.agents;
		assert(ac !is null);
		return decorateConfiguredAgent(createConfiguredAgent(config, agentName), *ac);
	}

	/// Create an Agent by user-chosen agent name (config.agents key).
	/// Returns null if the name isn't in config.agents.
	private Agent tryCreateConfiguredAppAgent(string agentName)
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
		if (taskAlive(tid) || td.firstSubmissionAccepted || td.agentSessionId.length > 0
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
	private Promise!void correctAbortedToolCall(int tid, AgentSession target, string correction)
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

	private Promise!void wakeWorkflowTask(int tid, TaskWakeWrite write)
	{
		assert((tid in tasks) !is null,
			format!"Process queue requested for missing task %d"(tid));
		if (tasks[tid].status == TaskStatus.pending)
			transitionTask(tid, TaskStatus.pending, TaskStatus.active,
				TaskNotificationChange.preserve);
		return taskSessionRunner.wakeSession(tid, write);
	}

	private Promise!ProcessState delegate(ProcessState) makeProcessQueueSF(int tid)
	{
		return taskSessionRunner.makeProcessQueueSF(tid);
	}

	private void sendBrowserSubmissionReceipt(WebSocketAdapter submitter, int tid,
		Data payload, bool publishLive)
	{
		if (submitter !is null)
			clientHub.sendTo(submitter, payload);
		if (publishLive)
			clientHub.sendToSubscribedExcept(tid, submitter, payload);
	}

	/// Publish context already translated by the feed.
	private void onClaudeTranscriptRow(int tid, string, TranslatedEvent[] events)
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
	private bool admitClaudeQueueRow(int tid, string row, int physicalLine, bool identityOnly, string promptUuid)
	{
		auto td = tid in tasks;
		if (td is null)
			return true;

		import cydo.agent.drivers.claude_history_user :
			ClaudeHistoryError, claudeQueueObject, claudeQueueString, partialClaudeQueueString,
			requireClaudeQueueUuid, isClaudeRootUser;
		import cydo.agent.drivers.claude_queue : decodeClaudeQueueUser;

		@JSONPartial static struct Header { @JSONOptional JSONFragment type, uuid, attachment, mergedSendUuids,
				parent_tool_use_id, isSidechain, operation, reason, commandUuid; }
		@JSONPartial static struct Attachment { @JSONOptional JSONFragment type, source_uuid; }
		Header header;
		string canonical, rowUuid;
		bool isAttachment;
		string[] members;
		auto generation = td.history.generation;
		auto identities = &jsonlTracker.claudeSendIdentities(tid);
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
			if ((rowType == "queue-operation" || rowType == "queue/operation")
				&& claudeQueueString(header.operation, physicalLine, "operation") == "remove"
				&& claudeQueueString(header.reason, physicalLine, "reason") == "absorbed_mid_turn")
			{
				auto uuid = claudeQueueString(header.commandUuid, physicalLine, "commandUuid", false);
				if (uuid.length)
					requireClaudeQueueUuid(uuid, physicalLine, "commandUuid");
				identities.check(uuid, null, physicalLine, "commandUuid");
				identities.record(uuid, null);
				return true;
			}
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
			const bool registered = !identityOnly && td.nativeSubmission(rowUuid).found;
			// Historical non-merge metadata remains on the ordinary rendering path.
			auto rawMembers = header.mergedSendUuids.json;
			if (rawMembers.length && (registered || (rawMembers[0] == '[' && jsonParse!(JSONFragment[])(rawMembers).length)))
			{
				auto merge = decodeClaudeQueueUser(row, physicalLine);
				canonical = merge.uuid;
				members = merge.members;
			}
			identities.check(rowUuid, members, physicalLine);
			if (!registered || (!members.length && !promptUuid.length))
			{
				identities.record(rowUuid, members);
				return true;
			}
			canonical = rowUuid;
			if (!td.canObserveNativeTail(canonical, SubmissionTailState.canonical, generation)
				|| !jsonlTracker.canObserveClaudeQueueIdentity(tid, canonical, SubmissionTailState.canonical))
				throw new ClaudeHistoryError("Conflicting canonical Claude submission " ~ canonical,
					physicalLine, "uuid");
			foreach (member; members)
			{
				auto previous = td.nativeSubmission(member);
				if ((previous.found && previous.tailState != SubmissionTailState.pending)
					|| !td.canObserveNativeTail(member, SubmissionTailState.merged, generation)
					|| !jsonlTracker.canObserveClaudeQueueIdentity(tid, member, SubmissionTailState.merged))
					throw new ClaudeHistoryError("Conflicting Claude merge member " ~ member,
						physicalLine, "mergedSendUuids");
			}
		}
		catch (ClaudeHistoryError error)
		{
			auto location = rowUuid.length ? "Live mirror row " ~ rowUuid
				: isAttachment ? "UUID-less attachment row" : "Live mirror row";
			jsonlTracker.rejectClaudeHistory(tid, location ~ ": " ~ error.msg);
			return false;
		}
		identities.record(canonical, members);
		foreach (member; members)
		{
			auto merged = td.observeNativeTail(member, SubmissionTailState.merged, generation);
			// Reserve membership even when there is no local echo to retire.
			jsonlTracker.noteNonCanonicalLocalUser(tid, member, generation, merged.found);
		}
		td.observeNativeTail(canonical, SubmissionTailState.canonical, generation);
		jsonlTracker.noteQueueCanonicalIdentity(tid, canonical, row, generation);

		if (members.length > 0)
		{
			import std.datetime : Clock;
			import ae.utils.time.types : AbsTime;

			auto link = toJson(UserMessageMergedEvent(uuid: canonical, merged_uuids: members));
			historyPipeline.appendClaudeMerge(tid, canonical,
				TranslatedEvent(link, null, AbsTime(Clock.currStdTime)));
		}
		return true;
	}

	private void appendClaudeMirrorEvent(int tid, string translated)
	{
		import std.datetime : Clock;
		import ae.utils.time.types : AbsTime;

		historyPipeline.appendAndBroadcastTaskEvent(tid,
			TranslatedEvent(translated, null, AbsTime(Clock.currStdTime)));
	}

	private void touchAndPersistLastActive(int tid)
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

	private void onTaskTurnCompletedAlive(int tid)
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
				auto lineage = td.history.generation;
				bool announced;
				historyPipeline.whenHistoryLoaded(tid, () {
					auto current = tid in tasks;
					if (current is null || current.history.generation != lineage
						|| !current.needsAttention || current.notificationBody.length > 0)
						return;
					current.notificationBody = extractLastAssistantText(tid);
					if (announced)
						broadcastTaskUpdate(tid);
				});
				announced = true;
			}
		}
		if (td.status != TaskStatus.alive)
				transitionTask(tid, [TaskStatus.active, TaskStatus.waiting, TaskStatus.completed,
					TaskStatus.failed], TaskStatus.alive,
				TaskNotificationChange.preserve);
		else
			broadcastTaskUpdate(tid);
		try
			derivedTextJobs.generateSuggestions(tid);
		catch (Exception e)
			warningf("Error generating suggestions: %s", e.msg);
	}

	/// Ask an agent that ended its turn with background work running whether
	/// it is waiting for that work or forgot about it.
	private void sendBackgroundWorkReminder(int tid, AgentSession target, const(BackgroundWork)[] running)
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

	private Promise!SubmissionOutcome sendMemoryKillResume(int tid, AgentSession target,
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

	private static Watermark historyWatermark(HistoryAccess access)
	{
		return access.isDriverServed ? Watermark.driverServed() : watermarkFromPath(access.path);
	}

	/// Returns true when the reset already emitted a task reload (unavailable
	/// history), so the caller must not emit a redundant one.
	private bool resetHistoryWatermarkAfterExit(int tid)
	{
		return resetHistoryWatermark(tid, true);
	}

	private bool resetHistoryWatermarkOnly(int tid)
	{
		return resetHistoryWatermark(tid, false);
	}

	private void handleHistoryLineageInvalidated(int tid)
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

	private void resetSubmissionLineage(int tid, Watermark wm)
	{
		if (auto session = sessionForTask(tid))
			session.invalidatePendingSubmittedMessages();
		auto task = &tasks[tid];
		task.clearSubmissionCorrelationState();
		task.history.reset(wm);
	}

	private bool resetHistoryWatermark(int tid, bool continuingLineage)
	{
		auto task = tid in tasks;
		if (task is null)
			return false;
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
			{
				task.clearSubmissionCorrelationState();
				task.history.reload(wm);
			}
			else
				resetSubmissionLineage(tid, wm);
		}
		if (continuingLineage)
			clientHub.unsubscribeAll(tid);
		else if (previousHistoryMode != servedHistoryMode(tid))
			scheduleHistoryOperations(tid);
		return reloadEmitted;
	}

	private void markYieldGateNagged(int tid, YieldGate gate)
	{
		auto nagged = tasks[tid].naggedYieldGates;
		nagged.mark(gate);
		persistence.setYieldGatesNagged(tid, nagged);
		tasks[tid].naggedYieldGates = nagged;
	}

	private void requestYieldGateRetry(int tid, YieldGateFinding finding)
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
			broadcastTaskUpdate(tid);
		}).except(&failFast).ignoreResult();
	}

	private Promise!SubmissionOutcome sendKnownSystemMessage(int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind,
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

	private Promise!SubmissionOutcome sendPreparedKnownSystemMessage(int tid, AgentSession target, TurnClaim claim,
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

	private string defaultAgentName(string workspaceName)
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

	private PermissionSettings permissionSettings(const TaskData* task)
	{
		return resolvePermissionSettings(config, taskAgent(task).name.require(), task.workspace);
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

	private DiskScanInput diskScanInput(int tid)
	{
		return buildDiskScanInput(tid, DiskUsageHost(
			taskDir: (int taskTid) => taskPathResolver.taskDir(tasks[taskTid]),
			sharedTmpPath: &resolveSharedTmpPath,
			sharedTmpBaseline: &taskSessionRunner.sharedTmpBaseline,
			ownsWorktree: (int taskTid) => tasks[taskTid].ownsWorktree,
			worktreePath: (int taskTid) => taskPathResolver.worktreePath(&tasks[taskTid]),
			forkBaseSha: (int taskTid) => getWorktreeForkBaseHead(tasks[taskTid]),
			forkRepository: (int taskTid) => tasks[taskTid].repoPath,
		));
	}

	private YieldGateFinding checkOutputGate(int tid)
	{
		return YieldGateFinding(YieldGate.outputs, checkDeclaredOutputs(tid));
	}

	private YieldGateFinding checkWorktreeBranchGate(int tid)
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

	private void resumeInFlightTasks()
	{
		workflowTools.rebuildWaits();
		taskSessionRunner.resumeInFlightTasks();
		workflowTools.pumpRestoredMailboxes();
	}

	private Promise!void resumeTask(int tid)
	{
		return taskSessionRunner.resumeTask(tid);
	}

	private int findRootTid(int tid)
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
	private void emitTaskReload(int tid)
	{
		emitTaskReload(tid, TaskReloadReason.exit);
	}

	private void emitTaskReload(int tid, TaskReloadReason reason)
	{
		emitTaskReload(tid, reason, null);
	}

	private void emitTaskReload(int tid, TaskReloadReason reason, string undoAnchor)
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
	}

	private string makeTaskDiagnosticEventJson(string subject, string body)
	{
		TaskDiagnosticEvent event;
		event.severity = TaskDiagnosticSeverity.error;
		event.subject = subject;
		event.body = body;
		return toJson(event);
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

	/// The advertised destinations cover read-only checks. Registration and persistence
	/// happen only when committing a promotion.
	private string importWorkspaceRefusal(ref const TaskData task, string workspace,
		out ImportPreparation prepared, bool preview = false)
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
			selectedContext = resolveNativeHistoryContext(config, selectedAgent, context, agentScopeHost_, runtimeBase);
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

	private void handlePromoteTaskMsg(WebSocketAdapter ws, WsMessage json)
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
		if (auto refusal = importWorkspaceRefusal(*td, json.workspace, prepared))
		{
			rejectPromotion(refusal);
			publishAvailabilityChange(*td, taskLaunchAvailability(*td));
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
		broadcastTaskUpdate(tid);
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

	private bool tryApplyRuntimeConfig()
	{
		CydoConfig candidate;
		Nullable!AgentScopeHost candidateHost;
		Agent[string] planned;
		string[] reused;
		string newDefault;
		try
		{
			candidate = loadRuntimeConfig(configDir, &configWatcher.watchCustomCss);
			taskTypeCatalog.checkAgents(name => isConfiguredAgentName(candidate, name));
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
			newDefault = effectiveDefaultAgentName(candidate);
			version (linux)
			{
				import cydo.runtime.launch.memory_scope : establishAgentScopeHost, resetAgentSlice;
				try
				{
					if (memoryLimitingInUse(candidate))
						candidateHost = establishAgentScopeHost(configDir, candidate);
					else if (!agentScopeHost_.isNull)
						resetAgentSlice(agentScopeHost_.get.slice);
				}
				catch (Exception e)
					throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir), e.msg);
			}
		}
		catch (ConfigFileException e)
		{
			warningf("Config reload rejected; keeping the current config: %s", e.msg);
			reportLoadFailure("config", "config.yaml was not reloaded", e.msg, true);
			return false;
		}

		auto jailChanged = globalUsesBwrap(config.sandbox) != globalUsesBwrap(candidate.sandbox);
		const authLifetimeChanged = candidate.auth.lifetimeSeconds() != config.auth.lifetimeSeconds();
		config = candidate;
		if (jailChanged)
			configureHeicConverter();
		agentScopeHost_ = candidateHost;
		if (authLifetimeChanged)
			transport.sweepAuthSessions();
		planUsageService.configChanged(config);
		applyConfiguredLogLevel(config.log_level);
		auto reloadedTaskDirTemplate = config.task_dir.length > 0
			? config.task_dir : defaultTaskDirTemplate;
		if (reloadedTaskDirTemplate != taskDirTemplate)
			warningf("Config task_dir changed; restart CyDo for the new task directory template to take effect");

		foreach (name; reused)
		{
			planned[name].setModelAliases(config.agents[name].model_aliases);
			planned[name].setSystemKeyword(config.system_keyword);
		}
		agentsByName = planned;
		agent = planned[newDefault];
		setNotice("config", Nullable!Notice.init);
		return true;
	}

	private void onConfigChanged()
	{
		infof("Config file changed, reloading...");
		TaskLaunchAvailability[int] availabilityBefore;
		foreach (tid, ref task; tasks)
			if (task.status != TaskStatus.importable)
				availabilityBefore[tid] = taskLaunchAvailability(task);
		if (!tryApplyRuntimeConfig())
			return;

		foreach (tid, ref task; tasks)
			scheduleHistoryOperations(tid);

		taskTypeCatalog.reloadProjects();
		taskSessionRunner.invalidateUsageProfiles();
		discoveryService.discoverWorkspaces(config);
		clientHub.broadcast(buildWorkspacesList(discoveryService.workspacesInfo));
		clientHub.broadcast(buildAgentsList(snapshotAgentEntries(), config.default_agent));
		foreach (tid, ref task; tasks)
			publishAvailabilityChange(task, taskLaunchAvailability(task),
				availabilityBefore.get(tid, TaskLaunchAvailability.init));
		broadcastTaskTypeLists();
		broadcastServerStatus();
		infof("Config reloaded successfully");
	}

	private void broadcastServerStatus()
	{
		clientHub.broadcast(buildServerStatus(
			authEnabled,
			config.dev_mode,
			webDistDir,
			config.ui,
			heicConverter.status,
		));
	}

	private void onProjectConfigChanged(string projectPath)
	{
		infof("Project config changed for %s, reloading task types...", projectPath);
		taskTypeCatalog.reloadProject(projectPath);
		taskSessionRunner.invalidateUsageProfiles();
		broadcastTaskTypesForPath(projectPath);
	}

	private void onUserTaskTypesChanged()
	{
		infof("User task types file changed, reloading task types...");
		if (tryReloadGlobalTaskTypes())
		{
			taskTypeCatalog.reloadProjects();
			taskSessionRunner.invalidateUsageProfiles();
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
			reportLoadFailure("task-types", "Global task types were not reloaded", e.msg, true);
			return false;
		}
		setNotice("task-types", Nullable!Notice.init);
		return true;
	}

	private string taskTypesSnapshot(string workspace, string projectPath)
	{
		auto types = taskTypeCatalog.getTaskTypesForProject(projectPath);
		auto entryPoints = taskTypeCatalog.getEntryPointsForProject(projectPath);
		auto settings = resolveSnapshotSettings(taskTypeCatalog.promptSearchPath(projectPath));
		string[] errors;
		auto snapshot = projectPath.length
			? buildTaskTypesListForProject(projectPath, types, entryPoints, workspace, config, errors, settings)
			: buildTaskTypesList(types, entryPoints, config.default_task_type, workspace, config, errors, settings);
		reportEntryAgentErrors(workspace, projectPath, errors);
		return snapshot;
	}

	private void serveTaskTypes(WebSocketAdapter ws, string workspace, string projectPath)
	{
		taskTypeSubscribers[projectPath][workspace][ws] = true;
		clientHub.sendTo(ws, Data(taskTypesSnapshot(workspace, projectPath).representation));
	}

	private void reportEntryAgentErrors(string workspace, string projectPath, string[] errors)
	{
		auto id = "task-types:entry-agents:" ~ encodeNoticeProjectPath(workspace)
			~ ":" ~ encodeNoticeProjectPath(projectPath);
		setNotice(id, errors.length ? Nullable!Notice(Notice(NoticeLevel.warning,
			"Entry point agents could not be resolved",
			"These entry points lack a usable default agent.", errors.join("\n"))) : Nullable!Notice.init);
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

	private void broadcastTaskTypeLists()
	{
		foreach (projectPath; taskTypeSubscribers.keys)
			broadcastTaskTypesForPath(projectPath);
	}

	private void handleRefreshWorkspacesMsg()
	{
		tryReloadGlobalTaskTypes();
		taskTypeCatalog.reloadProjects();
		taskSessionRunner.invalidateUsageProfiles();
		discoveryService.refresh(config);
		broadcastTaskTypeLists();
	}

	/// Read a prompt template file from the prompt search path and substitute variables.
	private string readPromptFile(string relativePath, string projectPath, string[string] vars)
	{
		auto source = promptTemplateSource(taskTypeCatalog.promptSearchPath(projectPath),
			relativePath);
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

	private AgentSession sessionForTask(int tid)
	{
		return taskSessionRunner.sessionForTask(tid);
	}

	private NativeSessionState nativeSessionState(int tid)
	{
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
			return codex.canRevertThread
				? NativeSessionState.liveReady
				: NativeSessionState.liveBusy;
		return NativeSessionState.dead;
	}

	private HistoryOperations historyOperationsForTask(int tid, Agent agent)
	{
		auto operations = selectHistoryOperations(agent.driver,
			nativeSessionState(tid), servedHistoryMode(tid));
		operations.edit_message = supportsMessageEditing(agent);
		operations.edit_raw_event = supportsRawEventEditing(agent);
		return operations;
	}

	/// Drivers, the runner and history loads can all signal in one transition.
	/// Read the matrix once those synchronous changes have finished.
	private void scheduleHistoryOperations(int tid)
	{
		if (shuttingDown || !clientHub.hasSubscribers(tid) || tid in pendingHistoryOperations)
			return;
		pendingHistoryOperations[tid] = true;
		onNextTick(socketManager, () {
			pendingHistoryOperations.remove(tid);
			if (shuttingDown || tid !in tasks || !clientHub.hasSubscribers(tid))
				return;
			auto resolution = resolveTaskHistory(tid);
			auto operations = resolution.kind == TaskHistoryResolutionKind.access
				? historyOperationsForTask(tid, resolution.requireAccess().agent)
				: HistoryOperations.init;
			clientHub.sendHistoryOperations(tid, operations);
		});
	}

	/// What the driver said of the history it served for the task: 0 when
	/// it has served none.
	private ubyte servedHistoryMode(int tid)
	{
		auto history = &tasks[tid].history;
		return history.isLoaded && history.isDriverServed ? history.historyMode : 0;
	}

	private bool taskAlive(int tid)
	{
		return taskSessionRunner.taskAlive(tid);
	}

	/// Resolved runtime driver for a task's configured agent, or "" if orphaned.
	private string driverForTask(int tid)
	{
		import std.conv : to;

		auto a = taskAgent(tid).agent;
		return a is null ? "" : to!string(a.driver);
	}

	/// The count `countTaskListChildren` yields for one task, without
	/// indexing every task.
	private size_t countTaskListChildrenOf(int parentTid)
	{
		auto parentData = parentTid in tasks;
		assert(parentData !is null, "Child count requested for missing task");
		if (parentData.projectPath.length == 0)
			return 0;
		auto parent = TaskListScope(parentTid, parentData.parentTid,
			parentData.workspace, parentData.projectPath);
		size_t count;
		foreach (tid, ref td; tasks)
			if (countsAsTaskListChild(parent,
				TaskListScope(tid, td.parentTid, td.workspace, td.projectPath)))
				count++;
		return count;
	}

	private TaskListScope[] captureTaskListScopes()
	{
		TaskListScope[] scopes;
		foreach (tid, ref td; tasks)
			scopes ~= TaskListScope(tid, td.parentTid, td.workspace, td.projectPath);
		return scopes;
	}

	private string[4] buildCurrentTasksListPackets(WebSocketAdapter connectingSocket)
	{
		auto scopes = captureTaskListScopes();
		auto childCounts = countTaskListChildren(scopes);
		TaskListEntry[] entries;
		foreach (taskScope; scopes)
		{
			auto td = taskScope.tid in tasks;
			assert(td !is null, "Captured task disappeared while building task list");
			auto alive = taskAlive(taskScope.tid);
			string killScope;
			auto canKill = taskSessionRunner.taskCanKill(taskScope.tid, killScope);
			auto driver = driverForTask(taskScope.tid);
			auto availability = taskLaunchAvailability(*td);
			if (td.status == TaskStatus.importable)
			{
				// Send any change to existing clients; the connecting client receives
				// the same availability in its initial list.
				if (td.tid in publishedImportAvailability_)
					publishAvailabilityChange(*td, availability, TaskLaunchAvailability.init, connectingSocket);
				else
					publishedImportAvailability_[td.tid] = availability;
			}
			entries ~= buildTaskEntry(*td, childCounts[taskScope.tid], alive, canKill, driver,
				taskSessionRunner.usageProfileForTask(taskScope.tid), availability.nonOfferBrowseOnly,
				draftImageSequence(), killScope, availability.importDestinations, availability.importUnavailableReason);
		}
		return buildTasksListPackets(entries);
	}

	private void broadcastTaskUpdate(int tid)
	{
		auto td = tid in tasks;
		assert(td !is null, "Task update requested for missing task");
		sendTaskUpdate(*td, taskLaunchAvailability(*td));
	}

	private void publishAvailabilityChange(ref TaskData task, TaskLaunchAvailability availability,
		TaskLaunchAvailability before = TaskLaunchAvailability.init, WebSocketAdapter excluded = null)
	{
		if (task.status == TaskStatus.importable)
		{
			auto published = task.tid in publishedImportAvailability_;
			if (published is null)
				return; // No client has received an availability snapshot for this offer.
			before = *published;
		}
		if (before != availability)
			sendTaskUpdate(task, availability, excluded);
	}

	private void sendTaskUpdate(ref TaskData td, TaskLaunchAvailability availability, WebSocketAdapter excluded = null)
	{
		auto tid = td.tid;
		if (td.status == TaskStatus.importable)
			publishedImportAvailability_[tid] = availability;
		else
			publishedImportAvailability_.remove(tid);
		string killScope;
		auto canKill = taskSessionRunner.taskCanKill(tid, killScope);
		clientHub.broadcastExcept(excluded, Data(toJson(TaskUpdatedMessage("task_updated",
			buildTaskEntry(td, countTaskListChildrenOf(tid), taskAlive(tid), canKill,
				driverForTask(tid), taskSessionRunner.usageProfileForTask(tid), availability.nonOfferBrowseOnly,
				draftImageSequence(), killScope, availability.importDestinations, availability.importUnavailableReason))).representation));
	}

	private void transitionTask(int tid, TaskStatus expectedFrom, TaskStatus to,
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

	private void handleRequestTaskTypesMsg(WebSocketAdapter ws, WsMessage json)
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

	private AgentInfoEntry[] snapshotAgentEntries()
	{
		import std.conv : to;
		import std.path : expandTilde;
		import std.process : environment;
		import std.string : toUpper;

		AgentInfoEntry[] entries;
		foreach (name, ref ac; config.agents)
		{
			// Build merged env: global sandbox.env → per-agent sandbox.env
			// (per-agent layered on top, matching resolveSandbox launch logic).
			string[string] env;
			foreach (k, v; config.sandbox.env)
				env[k] = expandTilde(v);
			foreach (k, v; ac.sandbox.env)
				env[k] = expandTilde(v);

			auto driver = ac.driver.value;  // SetInfo: post-overlay always set
			auto a = agentsByName.get(name, null);
			if (a is null)
				a = createConfiguredAppAgent(config, name);

			auto execPath = resolveExecutablePath(a.executableName(env), env);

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

			entries ~= AgentInfoEntry(
				name,
				to!string(driver),
				displayName,
				execPath.length > 0,
				driverSupportsEffort(driver),
				a.supportsLiveModelChange,
				models,
			);
		}
		return entries;
	}

	private void setNotice(string id, Nullable!Notice n, bool logNotice = true)
	{
		if (!n.isNull)
		{
			auto newNotice = n.get();
			auto existing = id in activeNotices;
			if (existing !is null && *existing == newNotice)
				return;
			activeNotices[id] = newNotice;
			if (logNotice)
			{
				if (newNotice.level == NoticeLevel.alert || newNotice.level == NoticeLevel.warning)
				{
					import std.algorithm : map;
					import std.array : join;

					auto action = newNotice.action_parts.length
						? newNotice.action_parts.map!(part => part.text).join("")
						: newNotice.action;
					warningf("NOTICE [%s]: %s — %s — %s", id, newNotice.description, newNotice.impact, action);
				}
				else
					infof("NOTICE [%s]: %s", id, newNotice.description);
			}
			clientHub.broadcast(buildNoticesList(activeNotices));
		}
		else
		{
			if (id !in activeNotices)
				return;
			activeNotices.remove(id);
			clientHub.broadcast(buildNoticesList(activeNotices));
		}
	}

	private void reportDiscoveryFailures(string[string] errorsByWorkspace)
	{
		import std.algorithm : startsWith;

		enum prefix = "discovery:";
		foreach (id; activeNotices.keys)
			if (id.startsWith(prefix) && id[prefix.length .. $] !in errorsByWorkspace)
				setNotice(id, Nullable!Notice.init);

		foreach (workspace, error; errorsByWorkspace)
			setNotice(prefix ~ workspace, Nullable!Notice(Notice(NoticeLevel.warning,
				"Project discovery for workspace '" ~ workspace ~ "' is unavailable",
				"Projects in this workspace are not listed.", error)));
	}

	private void reportProjectTaskTypeLoad(string projectPath, string error, bool keptPrevious)
	{
		auto id = "task-types:" ~ encodeNoticeProjectPath(projectPath);
		if (error is null)
			setNotice(id, Nullable!Notice.init);
		else
			reportLoadFailure(id, "Task types for " ~ projectPath ~ " failed to load", error,
				keptPrevious);
	}

	private void reportLoadFailure(string id, string description, string error, bool keptPrevious)
	{
		auto impact = keptPrevious
			? "Keeping the previously loaded version."
			: "Tasks in this project cannot be started until this is fixed.";
		setNotice(id, Nullable!Notice(Notice(NoticeLevel.alert, description, impact, error)),
			logNotice: false);
	}

	private void reportMcpToolDescriptionLimit(string projectPath, string taskType,
		ToolDescriptionViolation[] violations)
	{
		auto id = mcpToolDescriptionLimitNoticeId(projectPath, taskType);
		if (violations.length == 0)
		{
			setNotice(id, Nullable!Notice.init);
			return;
		}

		setNotice(id, Nullable!Notice(buildMcpToolDescriptionLimitNotice(
			violations)));
	}

	/// Extract the last assistant text from a task's history, truncated.
	/// Used for notification body when a task needs attention.
	private string extractLastAssistantText(int tid)
	{
		auto selected = taskAgent(tid);
		if (selected.agent is null)
		{
			reportUnavailableTaskAgent(tid, "Could not read the last assistant response", selected.name.unavailable);
			return null;
		}
		foreach_reverse (ref d; tasks[tid].history)
		{
			auto view = parseRawTaskEnvelope(cast(string) d.toGC());
			if (view.isUnconfirmed)
				continue;
			auto text = selected.agent.extractAssistantText(view.event);
			if (text.length > 0)
				return truncateTitle(text, 200);
		}
		return "";
	}

}

@("compaction triggers use the translated event type and status")
unittest
{
	bool triggers(string event)
	{
		auto probe = translatedEventAs!(App.HistoryBroadcastProbe)(event);
		return App.isCompactionReminderTriggerEvent(probe);
	}

	enum tool = `{"item_type":"tool_use","type":"item/started","input":`;
	assert(!triggers(tool ~ `{"type":"session/compacted"}}`));
	assert(!triggers(
		`{"item_type":"tool_use","status":"Compacting context","input":{"type":"session/status"},"type":"item/started"}`));
	assert(!triggers(`{"status":"Ready","input":{"status":"Compacting context"},"type":"session/status"}`));
	assert(triggers(`{"input":{"type":"item/started"},"type":"session\/compacted"}`));
	assert(triggers(`{"status":"Compacting context","type":"session\/status"}`));
}

@("raw compaction triggers require the exact notification method and item type")
unittest
{
	assert(App.isCompactionReminderTriggerRaw(
		`{"params":{"item":{"type":"contextCompaction"}},"method":"item\/started"}`));
	assert(!App.isCompactionReminderTriggerRaw(
		`{"method":"item/started","params":{"item":{"type":"commandExecution","input":{"type":"contextCompaction"}}}}`));
	assert(!App.isCompactionReminderTriggerRaw(
		`{"method":"item/completed","params":{"item":{"type":"contextCompaction","input":{"method":"item/started"}}}}`));
	assert(!App.isCompactionReminderTriggerRaw(
		`{"method":"item/started","params":{"item":{"type":"contextCompaction"}}`));
}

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
	app.config.system_keyword = "SYSTEM";
	app.tasks[tid] = TaskData(tid, "local", "/tmp");
	auto td = &app.tasks[tid];
	td.history.reset(Watermark.none());
	auto reminder = wrapKnownSystemMessage("SYSTEM",
		KnownSystemMessageKind.postCompactionTaskModeReminder, "Task instructions");
	td.reserveNativeSubmission("native-user", true, td.history.generation, "browser-user");
	td.publishNativeSubmissionReceipt("native-user", td.history.generation);

	auto body = `{"uuid":"native-user","pending":false,"text":` ~ toJson(reminder);
	auto tool = TranslatedEvent(body
		~ `,"item_type":"tool_use","input":{"type":"item/started","item_type":"user_message"},`
		~ `"type":"item/started"}`, null);
	auto toolPlan = app.planHistoryBroadcast(tid, tool);
	assert(toolPlan.currentEvent.translated == tool.translated);
	assert(!td.compactionReminderInFlight);

	import cydo.protocol : translatedEventParses;
	auto before = translatedEventParses;
	auto userPlan = app.planHistoryBroadcast(tid, TranslatedEvent(body
		~ `,"item_type":"user_message","type":"item\/started"}`, null));
	assert(translatedEventParses == before + 1);
	assert(userPlan.localUserProvenance == LocalUserProvenance.registeredLocal);
	assert(translatedEventAs!(App.HistoryBroadcastProbe)(userPlan.currentEvent.translated)
		.correlation_id == "browser-user");
	assert(td.compactionReminderInFlight);
}

@("agent name injection uses the outer session init type")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.protocol : SessionInitEvent;

	import cydo.protocol : translatedEventParses;
	import std.algorithm : canFind;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	enum tool = `{"item_type":"tool_use","input":{"type":"session/init"},"type":"item/started"}`;
	auto before = translatedEventParses;
	assert(app.injectAgentNameIntoSessionInit(tool, "configured-agent") is tool);
	assert(translatedEventParses == before + 1);
	before = translatedEventParses;
	assert(app.injectAgentNameIntoSessionInit(tool, "") is tool);
	assert(translatedEventParses == before);
	assertThrown!AssertError(app.injectAgentNameIntoSessionInit(
		`{"type":"session/init","session_id":"session-id"`, "configured-agent"));

	auto init = SessionInitEvent.init;
	auto original = toJson(init);
	assert(!original.canFind(`"agent_name"`));
	before = translatedEventParses;
	auto translated = app.injectAgentNameIntoSessionInit(original, "configured-agent");
	assert(translatedEventParses == before + 1);
	init.agent_name = "configured-agent";
	assert(translatedEventAs!SessionInitEvent(translated) == init);
	assert(app.injectAgentNameIntoSessionInit(translated, "other-agent") is translated);
}

unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	enum tid = 1;
	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[tid] = TaskData(tid, "local", "/tmp");
	app.tasks[tid].history.reset(Watermark.none());

	void checkSteeringFailure(string event, bool failure)
	{
		app.tasks[tid].compactionReminderInFlight = true;
		app.planHistoryBroadcast(tid, TranslatedEvent(event, null));
		assert(app.tasks[tid].compactionReminderInFlight == !failure);
	}

	checkSteeringFailure(
		`{"severity":"error","subject":"Agent error","body":"no active turn to steer","type":"cydo\/task_diagnostic"}`,
		true);
	checkSteeringFailure(
		`{"type":"cydo/task_diagnostic","severity":"error","subject":"Agent error","body":"ordinary diagnostic"}`,
		false);
	checkSteeringFailure(
		`{"type":"cydo/task_diagnostic","severity":"error","subject":"no active turn to steer","body":"ordinary diagnostic"}`,
		false);
	checkSteeringFailure(
		`{"item_type":"tool_use","body":"no active turn to steer","input":{"type":"cydo/task_diagnostic","body":"no active turn to steer"},"type":"item/started"}`,
		false);
	assertThrown!AssertError(app.planHistoryBroadcast(tid, TranslatedEvent(
		`{"type":"cydo/task_diagnostic","body":"no active turn to steer"`, null)));
}

unittest
{
	import ae.net.asockets : ConnectionState, IConnection;
	import ae.sys.dataset : joinData;
	import ae.utils.array : as;
	import std.algorithm : canFind;

	class StubWebSocketAdapter : WebSocketAdapter
	{
		string[] sent;

		this()
		{
			super(new class IConnection
			{
				ConnectionState state_ = ConnectionState.connected;
				void delegate(string, DisconnectType) disconnectHandler;

				@property ConnectionState state() { return state_; }
				void send(scope Data[] data, int priority) {}
				void disconnect(string reason, DisconnectType type)
				{
					state_ = ConnectionState.disconnected;
					disconnectHandler(reason, type);
				}
				@property void handleConnect(void delegate() value) {}
				@property void handleReadData(void delegate(Data) value) {}
				@property void handleDisconnect(void delegate(string, DisconnectType) value)
				{
					disconnectHandler = value;
				}
				@property void handleBufferFlushed(void delegate() value) {}
			});
		}

		override void send(scope Data[] data, int priority)
		{
			sent ~= cast(string) data.joinData().toGC().as!string;
		}
	}

	enum tid = 91;
	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[tid] = TaskData(tid, "local", "/tmp");
	app.tasks[tid].taskType = "implement";
	app.tasks[tid].processQueue = new TaskProcessQueue(
		(ProcessState state) => resolve(state), ProcessState.Alive);
	auto ws = new StubWebSocketAdapter;
	scope(exit) ws.disconnect("test complete", DisconnectType.requested);
	app.clientHub.add(ws);
	app.clientHub.subscribe(ws, tid);

	auto target = new GatedSubmissionSession;
	app.taskSessionRunner = new GatedSubmissionRunner(target, app);
	app.tasks[tid].beginConfirmedNativeUndo();

	// The entry guard precedes idle-start/active-steer work. It rejects both
	// paths to the task's subscribers without materializing a message.
	app.handleUserMessage(ws, WsMessage(type: "message", tid: tid,
		correlation_id: "00000000-0000-4000-8000-000000000020"));
	app.tasks[tid].turns.observeTurn();
	app.handleUserMessage(ws, WsMessage(type: "message", tid: tid,
		correlation_id: "00000000-0000-4000-8000-000000000020"));
	assert(ws.sent.length == 4);
	foreach (index; [0, 2])
		assert(jsonParse!ErrorMessage(ws.sent[index]).message.canFind("in progress"));

	// The delivery funnel also reports undo refusal to internal callers.
	import cydo.foundation.testing : drainNextTicks;

	string[] funnelRefusals;
	foreach (text; ["internal", "queued before undo"])
		app.sendPreparedTaskMessage(tid, target, app.tasks[tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", text)])
			.then((SubmissionOutcome outcome) {
				assert(outcome.rejection !is null);
				funnelRefusals ~= outcome.rejection.msg;
			}).ignoreResult();
	drainNextTicks();
	assert(funnelRefusals.length == 2 && funnelRefusals[0].canFind("not sent")
		&& funnelRefusals[1].canFind("not sent"),
		"Refused funnel delivery must report native rejection");
	assert(ws.sent.length == 4, "Funnel refusal must not emit a socket error");

	app.tasks[tid].markNativeUndoUnverified();
	app.handleUserMessage(ws, WsMessage(type: "message", tid: tid,
		correlation_id: "00000000-0000-4000-8000-000000000001"));
	assert(ws.sent.length == 6);
	auto error = jsonParse!ErrorMessage(ws.sent[$ - 2]);
	assert(error.message.canFind("may already have changed or lost history")
		&& error.message.canFind("blocked only in this running CyDo process"));
	auto receipt = jsonParse!SubmissionRejectionProbe(ws.sent[$ - 1]);
	assert(receipt.type == "cydo/submission_rejected"
		&& receipt.correlation_id == "00000000-0000-4000-8000-000000000001"
		&& receipt.tid == tid && receipt.kind == "native_undo_refused");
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

version (unittest) import ae.net.http.server : HttpServer;

version (unittest) private final class ShutdownTestMcpServer : HttpServer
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

version (unittest) private void withShutdownTestApp(void delegate(App) test)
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
		app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost.init);
		app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
		app.derivedTextJobs = new DerivedTextJobs(DerivedTextJobsHost(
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

@("Shutdown rejects queued browser submissions before disconnecting their sender")
unittest
{
	import cydo.agent.process : withAgentProcessRegistryForTest;

	foreach (scenario; ["send", "send behind Dead", "atomic create"])
	{
		withAgentProcessRegistryForTest({
			auto projectScratch = TestDir("a");
			auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
			auto app = fixture.app;
			auto task = fixture.tid in app.tasks;
			app.derivedTextJobs = new DerivedTextJobs(DerivedTextJobsHost(
				getTask: (int tid) => tid in app.tasks,
				snapshotTaskIds: () => app.tasks.keys,
			));
			app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost());
			auto exited = new Promise!ProcessState;
			if (scenario == "send behind Dead")
			{
				task.processQueue = new TaskProcessQueue(
					(ProcessState goal) => goal == ProcessState.Dead ? exited : resolve(goal),
					ProcessState.Alive);
				task.processQueue.requestDead().ignoreResult();
			}

			enum nonce = "00000000-0000-4000-8000-000000000114";
			if (scenario == "atomic create")
			{
				auto workspaceRoot = canonicalProjectPath(tempDir());
				app.config.workspaces = [WorkspaceConfig(name: "local", root: workspaceRoot)];
				app.config.agents["claude"] = app.config.agents["test"];
				app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
					workspaces: () => app.config.workspaces,
					taskDirTemplate: () => defaultTaskDirTemplate,
				));
				app.systemMessageNormalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
					systemKeyword: () => app.config.system_keyword,
				));
				app.taskLifecycle = TaskLifecycle(
					getTask: (int tid) => tid in app.tasks,
					persistStatus: &app.persistence.setLifecycleStatus,
					publishSnapshot: &app.broadcastTaskUpdate,
				);
				app.handleCreateTaskMsg(fixture.socket, WsMessage(type: "create_task",
					workspace: "local", project_path: workspaceRoot, agent_name: "claude", entry_point: "blank",
					content: JSONFragment(toJson([ContentBlock("text", "Queued first message")])),
					correlation_id: nonce));
				auto created = jsonParse!TaskCreatedMessage(fixture.socket.sent[0]);
				assert(created.type == "task_created" && created.agent_name == "claude", fixture.socket.sent[0]);
				task = created.tid in app.tasks;
			}
			else
				app.handleWsMessage(fixture.socket, toJson(
					testBrowserSubmission(fixture.tid, "Queued message", nonce)));
			assert(task.processQueue.alivePending && fixture.session.sendCalls == 0);
			app.shutdown();

			assert(fixture.socket.state == ConnectionState.disconnected);
			assert(submissionRejectionCount(fixture.socket.sent) == 1);
			auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
			assert(receipt.type == "cydo/submission_rejected"
				&& receipt.correlation_id == nonce && receipt.tid == task.tid
				&& receipt.reason == "Shutting down");
			assert(nonce !in task.inFlightUiNonceLineage);
			if (scenario == "send behind Dead")
				exited.fulfill(ProcessState.Dead);
			socketManager.loop();
			assert(submissionRejectionCount(fixture.socket.sent) == 1);
			assert(fixture.session.sendCalls == 0);
		});
	}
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
		auto sdk = new SdkProcess(SandboxInitLaunch([], ["sh", "-c", q"SCRIPT
read -r header
payload='{"jsonrpc":"2.0","id":1,"result":{"message":"health check","timestamp":0,"protocolVersion":2}}'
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
		auto process = __traits(getMember, sdk, "process");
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

version (unittest) private final class TestClaudePromptAgent : ClaudeCodeAgent
{
	override string executableName(string[string] env)
	{
		return "/bin/sh";
	}
}

version (unittest) private final class TestCopilotPromptAgent : CopilotAgent
{
	override string executableName(string[string] env)
	{
		return "/bin/sh";
	}
}

version (unittest) private final class TestCodexPromptAgent : CodexAgent
{
	override string executableName(string[string] env)
	{
		return "/bin/sh";
	}
}


version (unittest) private class GatedSubmissionSession : AgentSession, AbortedToolCallCorrection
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
	private bool closed_;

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
	@property bool supportsImages() const { return acceptsImages; }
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
	@property string killScope() const { return "test process"; }
	BackgroundWork[] runningWork;
	@property const(BackgroundWork)[] backgroundWork() { return runningWork; }
	@property void onNativeSessionStarted(void delegate(string) dg)
	{
		nativeSessionStartedHandler_ = dg;
		if (nativeSessionId_.length > 0 && dg !is null)
			dg(nativeSessionId_);
	}
	@property void onOutput(void delegate(TranslatedEvent) dg) { outputHandler_ = dg; }
	string startupFailure_;
	@property string startupFailure() { return startupFailure_; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	Nullable!ExecFailure execFailureForTest;
	bool nativeSessionResumableAtExit;
	@property bool nativeSessionResumable() { return nativeSessionResumableAtExit; }
	@property Nullable!MemoryKill memoryKill() { return Nullable!MemoryKill.init; }
	@property Nullable!ExecFailure execFailure() { return execFailureForTest; }
	void delegate(string) stderrHandler;
	@property void onStderr(void delegate(string line) dg) { stderrHandler = dg; }
	private SessionEnding ending_;
	void delegate() reapedHandler;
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
	@property bool alive() { return alive_; }
}

version (unittest) private final class GatedSubmissionRunner : TaskSessionRunner
{
	private AgentSession session_;
	private bool deferSessionUntilAlive_;
	private bool[int] launched_;
	size_t[int] sessionForTaskLookups;
	void delegate(int) onLaunch;
	/// When set, replaces the default `noSession()` resolution — used by
	/// tests that need `resolveTaskHistory` to resolve some other kind.
	TaskHistoryResolution delegate(int tid) resolveTaskHistoryOverride;

	this(AgentSession session, App app, bool deferSessionUntilAlive = false,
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
		if (host.pump is null)
			host.pump = (int tid) => false;
		if (host.publishTaskSnapshot is null)
			host.publishTaskSnapshot = (int tid) {};
		super(host);
		session_ = session;
		deferSessionUntilAlive_ = deferSessionUntilAlive;
	}

	override AgentSession sessionForTask(int tid)
	{
		sessionForTaskLookups[tid]++;
		if (deferSessionUntilAlive_ && tid !in launched_)
			return null;
		return session_;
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
			if (onLaunch !is null)
				onLaunch(tid);
			launched_[tid] = true;
			return resolve(state);
		};
	}
}

version (unittest)
	import cydo.agent.contract : DriverHistory, DriverHistoryLaunch, DriverServedHistoryAgent;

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
		DriverHistoryLaunch delegate() obtainLaunch)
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

		super(host);
		checkWorkspace_ = checkWorkspace;
		sharedTmpPath_ = buildPath(fixtureRoot, "shared-tmp");
		mkdirRecurse(sharedTmpPath_);
	}

	override TaskSessionLaunch prepareTaskSessionLaunch(int tid, TaskAgent taskAgent,
		TaskTypeDef* typeDef)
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

version (unittest) private final class SubmissionCaptureWebSocket : WebSocketAdapter
{
	string[] sent;
	private void delegate(string) onSend_;

	this(void delegate(string) onSend = null)
	{
		onSend_ = onSend;
		super(new class IConnection
		{
			ConnectionState state_ = ConnectionState.connected;
			void delegate(string, DisconnectType) disconnectHandler;

			@property ConnectionState state() { return state_; }
			void send(scope Data[] data, int priority) {}
			void disconnect(string reason, DisconnectType type)
			{
				state_ = ConnectionState.disconnected;
				disconnectHandler(reason, type);
			}
			@property void handleConnect(void delegate() value) {}
			@property void handleReadData(void delegate(Data) value) {}
			@property void handleDisconnect(void delegate(string, DisconnectType) value)
			{
				disconnectHandler = value;
			}
			@property void handleBufferFlushed(void delegate() value) {}
		});
	}

	override void send(scope Data[] data, int priority)
	{
		// Mirrors ae's own TcpConnection.send assert: a real disconnected
		// socket would abort the process here, so the fake must too, or a
		// caller that forgets to route through ClientHub's liveness check
		// would pass this test suite while still crashing in production.
		assert(state == ConnectionState.connected,
			"Attempted to send on a disconnected fake socket");
		auto payload = cast(string) data.joinData().toGC().as!string;
		sent ~= payload;
		if (onSend_)
			onSend_(payload);
	}
}

// A windowed history request must survive the generic WebSocket message parse.
unittest
{
	import cydo.domain.tasks.model : TaskHistoryStartMessage, TaskHistoryEndMessage;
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
		frames ~= toJson(TaskEventSeqEnvelope(tid, cast(int) seq, cast(long) seq, JSONFragment(event)));
	}
	auto agent = new DriverHistoryTestAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, "/unused-profile"), "driver-session");
	Promise!DriverHistory read;
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int taskId) => taskId in app.tasks,
		injectAgentNameIntoSessionInit: (string event, string agentName) => event,
		resolveTaskHistory: (int taskId) => task.history.isDriverServed
			? TaskHistoryResolution.access(access) : TaskHistoryResolution.noSession(),
		loadDriverHistory: (int taskId, HistoryAccess resolved) => read,
		broadcastHistoryOperations: (int taskId) {},
		historyOperations: (int taskId, Agent historyAgent) => HistoryOperations.init,
		normalizeKnownSystemMessageMeta: (string event, int taskId) => event,
		sendReplaySupplementalState: (WebSocketAdapter ws, int taskId) {},
		subscribe: (WebSocketAdapter ws, int taskId, Nullable!HistoryOperations operations) {},
		onHistorySubscribed: (int taskId) {},
		lastHistoryDelivery: &app.clientHub.lastHistoryDelivery,
		recordHistoryDelivery: &app.clientHub.recordHistoryDelivery,
	));
	auto socket = new SubmissionCaptureWebSocket;
	app.clientHub.add(socket);
	app.clientHub.subscribe(socket, tid);
	scope(exit) socket.disconnect("test complete", DisconnectType.requested);

	app.handleWsMessage(socket, `{"type":"request_history","tid":74,"max_events":2,"start_before":4}`);

	assert(socket.sent.length == 6);
	auto header = jsonParse!TaskHistoryStartMessage(socket.sent[0]);
	assert(header.type == "task_history_start" && header.tid == tid);
	assert(header.window_start == 2 && header.history_length == 6 && header.total == 4);
	assert(socket.sent[1 .. $ - 1] == frames[2 .. $]);
	assert(socket.sent[$ - 1] == toJson(TaskHistoryEndMessage("task_history_end", tid)));

	socket.sent.length = 0;
	app.handleWsMessage(socket, `{"type":"request_history","tid":74,"max_events":2,"start_before":7}`);
	assert(socket.sent.length == 1);
	auto error = jsonParse!ErrorMessage(socket.sent[0]);
	assert(error.type == "error" && error.tid == tid && error.operation == "request_history");
	assert(error.message == "History start_before exceeds history length");
	assert(app.clientHub.isSubscribed(socket, tid));

	auto fresh = new SubmissionCaptureWebSocket;
	app.clientHub.add(fresh);
	scope(exit) fresh.disconnect("test complete", DisconnectType.requested);
	enum outside = `{"type":"request_history","tid":74,"max_events":2,"start_before":7}`;
	app.handleWsMessage(fresh, outside);
	assert(fresh.sent.length == 1);
	auto freshError = jsonParse!ErrorMessage(fresh.sent[0]);
	assert(freshError.tid == tid && freshError.operation == "request_history");
	assert(freshError.message == "History start_before exceeds history length");

	fresh.sent.length = 0;
	socket.sent.length = 0;
	task.history.reset(Watermark.driverServed());
	read = new Promise!DriverHistory;
	app.handleWsMessage(socket, `{"type":"request_history","tid":74,"max_events":2}`);
	app.handleWsMessage(fresh, outside);
	assert(fresh.sent.length == 0 && socket.sent.length == 0);
	read.fulfill(DriverHistory([TranslatedEvent(user, "fresh")], 0));
	drainNextTicks();
	assert(socket.sent.length == 4 && fresh.sent.length == 1);
	assert(jsonParse!TaskHistoryEndMessage(socket.sent[$ - 1]).type == "task_history_end");
	assert(jsonParse!ErrorMessage(fresh.sent[0]) == freshError);

	// Field validation errors must wait behind an outstanding driver read.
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
		app.handleWsMessage(socket, `{"type":"request_history","tid":74,"max_events":2}`);
		app.handleWsMessage(socket, invalid);
		assert(socket.sent.length == 0, "The error must wait for the earlier history request: " ~ invalid);

		read.fulfill(DriverHistory([], 0));
		drainNextTicks();
		assert(socket.sent.length == 4, "Expected one history bundle followed by one error: " ~ invalid);
		header = jsonParse!TaskHistoryStartMessage(socket.sent[0]);
		assert(header.type == "task_history_start" && header.tid == tid && header.total == 0);
		assert(socket.sent[2] == toJson(TaskHistoryEndMessage("task_history_end", tid)));
		error = jsonParse!ErrorMessage(socket.sent[3]);
		assert(error.type == "error" && error.tid == tid && error.operation == "request_history");
	}
}

unittest
{
	auto childCounts = countTaskListChildren([
		TaskListScope(1, 0, "main", "/repo"),
		TaskListScope(2, 1, "main", "/repo"),
		TaskListScope(3, 2, "main", "/repo"),
		TaskListScope(4, 1, "main", "/other-project"),
		TaskListScope(5, 1, "other", "/repo"),
		TaskListScope(6, 0, "main", ""),
		TaskListScope(7, 6, "main", ""),
		TaskListScope(8, 1, "main", "/repo"),
	]);
	assert(childCounts[1] == 2,
		"Only same-workspace, same-project direct children count");
	assert(childCounts[2] == 1, "Grandchildren count only for their direct parent");
	assert(childCounts[6] == 0, "Parents without a project do not advertise children");
	assert(childCounts[3] == 0 && childCounts[4] == 0 && childCounts[5] == 0
		&& childCounts[7] == 0 && childCounts[8] == 0);
}

unittest
{
	import cydo.runtime.image.converter : UnavailableHeicConverter;

	@JSONPartial static struct FrameHeader { string type; }

	auto defsScratch = TestDir("a");
	auto defs = buildPath(defsScratch.path, "cydo-app-websocket-snapshot");
	mkdirRecurse(buildPath(defs, "prompts"));
	scope (exit) rmdirRecurse(defs);
	auto definitions = buildPath(defs, "task-types.yaml");
	write(definitions, "task_types: {}\n");
	write(buildPath(defs, "prompts", "blank.md"), "Blank prompt\n");

	auto app = new App(buildPath(defsScratch.path, "config"));
	app.persistence = Persistence(":memory:", Durability.fast);
	app.initializeDraftImageService();
	AgentConfig agentConfig;
	agentConfig.driver = typeof(agentConfig.driver)(AgentDriver.claude, true);
	app.config.agents["claude"] = agentConfig;
	app.config.default_agent = "claude";
	app.agentsByName["claude"] = new TestClaudePromptAgent;
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string) => true);
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
	app.heicConverter = new UnavailableHeicConverter("not configured");
	auto runner = new GatedSubmissionRunner(new GatedSubmissionSession, app);
	app.taskSessionRunner = runner;

	void addTask(int tid, int parentTid, string workspace, string projectPath,
		bool archived = false)
	{
		app.tasks[tid] = TaskData(tid, workspace, projectPath);
		app.tasks[tid].parentTid = parentTid;
		app.tasks[tid].archived = archived;
	}

	addTask(1, 0, "main", "/repo");
	addTask(2, 1, "main", "/repo", true);
	addTask(3, 2, "main", "/repo");
	addTask(4, 1, "main", "/other-project");
	addTask(5, 1, "other", "/repo");
	addTask(6, 0, "main", "");
	addTask(7, 6, "main", "");

	auto bulkCounts = countTaskListChildren(app.captureTaskListScopes());
	foreach (tid; [1, 2, 3, 4, 5, 6, 7])
		assert(app.countTaskListChildrenOf(tid) == bulkCounts[tid],
			"Single-task and bulk child counts agree");

	auto ws = new SubmissionCaptureWebSocket;
	scope(exit)
	{
		ws.disconnect("test complete", DisconnectType.requested);
		app.clientHub.remove(ws);
	}
	app.onWebSocketAccepted(ws);
	foreach (tid; [1, 2, 3, 4, 5, 6, 7])
		assert(runner.sessionForTaskLookups[tid] == 2,
			"Each snapshot task samples taskAlive and taskCanKill once");
	app.broadcastTaskUpdate(1);

	assert(ws.sent.length == 10);
	assert(jsonParse!FrameHeader(ws.sent[0]).type == "server_status");
	assert(jsonParse!FrameHeader(ws.sent[1]).type == "workspaces_list");
	assert(jsonParse!FrameHeader(ws.sent[2]).type == "task_types_list");
	assert(jsonParse!FrameHeader(ws.sent[3]).type == "agents_list");

	int[] snapshotTids;
	foreach (index; 4 .. 8)
	{
		auto packet = jsonParse!TasksListMessage(ws.sent[index]);
		assert(packet.type == "tasks_list");
		assert(packet.complete == (index == 7));
		foreach (entry; packet.tasks)
		{
			assert(!snapshotTids.canFind(entry.tid));
			snapshotTids ~= entry.tid;
		}
	}
	assert(snapshotTids == [1, 6, 4, 5, 7, 2, 3]);
	auto earlyPacket = jsonParse!TasksListMessage(ws.sent[4]);
	assert(earlyPacket.tasks.length == 2);
	assert(earlyPacket.tasks[0].tid == 1);
	assert(earlyPacket.tasks[0].childCount == 1,
		"Raw-archived same-scope children count in the frozen early packet");
	auto finalPacket = jsonParse!TasksListMessage(ws.sent[7]);
	assert(finalPacket.tasks.length == 2);
	assert(finalPacket.tasks[0].tid == 2 && finalPacket.tasks[0].archived);
	assert(finalPacket.tasks[1].tid == 3 && !finalPacket.tasks[1].archived,
		"Archived ancestry delivers descendants last without changing raw archive state");
	assert(jsonParse!FrameHeader(ws.sent[8]).type == "notices_list");

	auto update = jsonParse!TaskUpdatedMessage(ws.sent[9]);
	assert(update.type == "task_updated" && update.task.tid == 1);
	assert(update.task.childCount == 1,
		"Raw-archived same-scope children count, while cross-scope rows do not");
}

version (unittest)
	import cydo.server.draft_images : testHeicBytes, testJpegBytes;

version (unittest) private final class GatedSubmissionFixture
{
	import cydo.protocol : DraftImage;

	App app;
	GatedSubmissionSession session;
	SubmissionCaptureWebSocket socket;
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
		import cydo.workflow.history.native_history : LiveHistoryContext;

		auto agent = app.agentsByName["claude"];
		auto scratch = TestDir("a");
		auto context = LiveHistoryContext(agent,
			NativeHistoryProfile(agent.driver, scratch.path),
			"attachment-session", resuming);
		auto target = LiveHistoryWatchTarget(context, path is null
			? buildPath(context.profile.root, "attachment-session.jsonl") : path);
		app.jsonlTracker.admitClaudeQueueRow = &app.admitClaudeQueueRow;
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

	this(string dbPath, string root)
	{
		app = new App(buildPath(root, "config"));
		app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
		app.config.workspaces = [WorkspaceConfig(name: "local", root: root)];
		app.persistence = Persistence(dbPath, Durability.fast);
		app.initializeDraftImageService();
		app.taskLifecycle = TaskLifecycle(
			getTask: (int tid) => tid in app.tasks,
			persistStatus: &app.persistence.setLifecycleStatus,
			persistNeedsAttention: (int tid, bool needsAttention) =>
				app.persistence.setNeedsAttention(tid, needsAttention),
			publishSnapshot: &app.broadcastTaskUpdate,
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
		app.config.agents["test"] = testConfig;
		app.agentsByName["test"] = new TestCodexPromptAgent;
		AgentConfig claudeConfig;
		claudeConfig.driver = typeof(claudeConfig.driver)(AgentDriver.claude, true);
		app.config.agents["claude"] = claudeConfig;
		app.agentsByName["claude"] = new TestClaudePromptAgent;
		auto defsScratch = TestDir("a");
		auto defs = buildPath(defsScratch.path, "cydo-app-submission-task-types");
		mkdirRecurse(defs);
		scope (exit) rmdirRecurse(defs);
		auto definitions = buildPath(defs, "task-types.yaml");
		write(definitions, "task_types: {}\n");
		auto bundled = repositoryTestPath("defs");
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, bundled, definitions, (string name) => true);
		app.taskTypeCatalog.reloadGlobal();
		socket = new SubmissionCaptureWebSocket((string payload) {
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
		app.clientHub.add(socket);
		app.clientHub.subscribe(socket, tid);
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
			HistoryBoundary boundary, bool publish, ulong generation) {
			auto task = resolvedTid in app.tasks;
			if (task is null || task.history.generation != generation)
				return;
			app.historyPipeline.backfillHistoryBoundary(resolvedTid, seq, boundary, publish);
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
			if (type == "cydo/task_diagnostic" || type == "user_message/merged")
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
			getTask: (int lookupTid) {
				auto task = lookupTid in app.tasks;
				return task is null ? null : task;
			},
			resolveTaskHistory: &app.resolveTaskHistory,
			reportUnavailableHistory: &app.reportUnavailableHistory,
			injectAgentNameIntoSessionInit: (string event, string) => event,
			makeTaskDiagnosticEventJson: (string subject, string body) {
				TaskDiagnosticEvent event;
				event.severity = TaskDiagnosticSeverity.error;
				event.subject = subject;
				event.body = body;
				return toJson(event);
			},
			latchClaudeHistoryRejection: &app.jsonlTracker.latchClaudeHistoryRejection,
			sendToSubscribed: &captureSubmission,
			sendBrowserSubmissionReceipt: (WebSocketAdapter origin, int id, Data data, bool publishLive) {
				if (publishLive)
					captureSubmission(id, data);
				app.sendBrowserSubmissionReceipt(origin, id, data, publishLive);
			},
			normalizeKnownSystemMessageMeta: (string translated, int) => translated,
			noteLiveBoundaryCandidate: (int broadcastTid, size_t seq, string event,
				string raw, int sourceLine,
				LocalUserProvenance localUserProvenance) {
				liveProvenances ~= localUserProvenance;
				app.jsonlTracker.noteLiveBoundaryCandidate(broadcastTid, seq, event, raw,
					sourceLine,
					localUserProvenance == LocalUserProvenance.registeredLocal);
			},
			planBroadcast: (int broadcastTid, TranslatedEvent event) {
				return app.planHistoryBroadcast(broadcastTid, event);
			},
			broadcastHistoryOperations: (int) {},
		));
		app.derivedTextJobs = new DerivedTextJobs(DerivedTextJobsHost(
			getTask: (int lookupTid) {
				auto task = lookupTid in app.tasks;
				return task is null ? null : task;
			},
			snapshotTaskIds: () => app.tasks.keys,
			suggestionsEnabled: () => app.config.suggestions,
			hasSubscribers: (int tid) { ++suggestionChecks; return false; },
			readPromptFile: (int lookupTid, string relativePath,
				string[string] vars) {
				assert(relativePath == "prompts/generate-title.md");
				titlePromptReads++;
				titlePromptTids ~= lookupTid;
				return "";
			},
		));
		session = new GatedSubmissionSession;
		app.taskSessionRunner = new GatedSubmissionRunner(session, app);
	}
	void configureInitialSubmission(string workspaceRoot)
	{
		app.config.workspaces = [WorkspaceConfig(name: "local", root: workspaceRoot)];
		app.taskDirTemplate = "{{ workspace_root }}/tasks/{{ tid }}";
		app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
			getTask: (int tid) => tid in app.tasks,
			workspaces: () => app.config.workspaces,
			taskDirTemplate: () => app.taskDirTemplate,
		));
		app.systemMessageNormalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(getTask: (int tid) => withTestProcessQueue(tid in app.tasks)));
	}

}

@("Dispatch in a closed tool scope leaves the task quiescent")
unittest
{
	import std.conv : to;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.status = TaskStatus.alive;
	app.openToolCalls(tid);
	app.closeToolCalls(tid);

	McpResult[] results;
	app.dispatchTool("Task", tid.to!string, "closed-call", JSONFragment(`{"tasks":[]}`),
		new ToolCallCancellation).then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();

	assert(results.length == 1 && results[0].isError);
	assert(task.status == TaskStatus.alive && task.turns.quiescent);
}

@("Known system acceptance precedes the Codex echo and preserves a wait entered during flush")
unittest
{
	import cydo.agent.drivers.codex : deliverCodexUserEchoForTest, makeUnattachedCodexSessionForTest, readyCodexSessionForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : translatedEventHead;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);
	auto app = fixture.app;
	app.config.system_keyword = "SYSTEM";
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	task.status = TaskStatus.waiting;
	void delegate(int) confirmedExit;
	auto session = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
	readyCodexSessionForTest(session);
	app.taskSessionRunner = new GatedSubmissionRunner(session, app);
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
	app.sendPreparedKnownSystemMessage(tid, session, task.turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", text)], "{}", null).then((SubmissionOutcome outcome) {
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

@("Admitted Task dispatch keeps the caller busy while registering a batch")
unittest
{
	import std.algorithm : canFind;
	import std.conv : to;
	import std.typecons : tuple;

	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (scenario; [
		tuple(TaskStatus.alive, false),
		tuple(TaskStatus.pending, false),
		tuple(TaskStatus.completed, false),
		tuple(TaskStatus.waiting, false),
		tuple(TaskStatus.alive, true),
	])
	{
		auto scratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(scratch.path);
		auto app = fixture.app;
		app.config.system_keyword = "SYSTEM";
		auto tid = fixture.tid;
		auto parent = &app.tasks[tid];
		auto origin = scenario[0];
		parent.status = origin;
		parent.agentName = "test";
		if (origin == TaskStatus.completed)
		{
			parent.parentTid = app.createTask("local", parent.projectPath, "test");
			parent.relationType = "subtask";
		}
		auto aside = scenario[1] ? parent.turns.claim(TurnPurpose.aside) : null;

		int earlierChild;
		if (origin == TaskStatus.alive && aside is null)
		{
			earlierChild = app.createTask("local", parent.projectPath, "test");
			app.tasks[earlierChild].status = TaskStatus.active;
			app.tasks[earlierChild].parentTid = tid;
			app.persistence.addTaskDep(tid, earlierChild, cast(ulong) earlierChild, 0);
		}
		int child;
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: (int id) => id in app.tasks,
			reserveTask: (string workspace, string project, string agent) {
				assert(parent.turns.busy, "The caller must be busy before the handler creates a child");
				assert(parent.turns.turnOpen == (aside is null));
				assert(parent.status == (origin == TaskStatus.waiting ? TaskStatus.waiting : TaskStatus.active));
				if (earlierChild)
				{
					app.tasks[earlierChild].status = TaskStatus.completed;
					app.tasks[earlierChild].resultText = "Earlier child result";
					assert(app.workflowTools.recordChildTerminal(earlierChild));
				}
				child = app.reserveTask(workspace, project, agent);
				return child;
			},
			registerReservedTask: (int id, string workspace, string project, string agent) {
				app.registerReservedTask(id, workspace, project, agent);
			},
			persistTaskType: &app.persistence.setTaskType,
			persistWorkflowAssignment: &app.persistence.recordFirstSubmission,
			persistParentTid: &app.persistence.setParentTid,
			persistRelationType: &app.persistence.setRelationType,
			persistTitle: &app.persistence.setTitle,
			taskTypesForProject: (string) => [TaskTypeDef(name: "worker")],
			promptSearchPath: (string) => [scratch.path],
			resolveTaskAgent: (DjinjaTemplate, string agent, string) => agent,
			resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent) => agent,
			taskProducesCommitOutput: (string project, string taskType) => false,
			outputPath: (const TaskData*) => "",
			taskSystemPromptForMessage: (const TaskData*, TaskTypeDef*, Nullable!string) => "",
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars, string bodyVar) => "",
			systemKeyword: () => app.config.system_keyword,
			broadcastTaskCreated: (TaskCreatedMessage) {},
			broadcastTaskUpdate: &app.broadcastTaskUpdate,
			broadcastFocusHint: (int, int) {},
			shuttingDown: () => false,
			wakeSession: (int id, TaskWakeWrite write) {
				assert(id == child, "A child result must not wake the caller during dispatch");
				app.transitionTask(id, TaskStatus.pending, TaskStatus.active);
				return write(fixture.session);
			},
			sendTaskMessage: (int id, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
				const(ContentBlock)[] echo, string meta, string nonce, void delegate(TaskData*) commit) {
				app.tasks[id].turns.accept(claim);
				return resolve(SubmissionOutcome());
			},
			sendPreparedKnownSystemMessage: (int id, AgentSession target, TurnClaim claim, const(ContentBlock)[] content,
				string meta, string nonce, void delegate(TaskData*) commit) {
				assert(false, "Unexpected mailbox wake message");
				return resolve(SubmissionOutcome());
			},
			transitionTask: &app.transitionTask,
			transitionTaskFrom: &app.transitionTask,
			persistAddTaskDep: &app.persistence.addTaskDep,
			persistTaskDepResult: &app.persistence.setTaskDepResult,
			persistRemoveTaskBatch: &app.persistence.removeTaskBatch,
			loadTaskDeps: &app.persistence.loadTaskDeps,
			loadQuestions: &app.persistence.loadQuestions,
		));
		app.workflowTools.rebuildWaits();
		app.openToolCalls(tid);
		McpResult[] results;
		app.dispatchTool("Task", tid.to!string, "task-call",
			JSONFragment(`{"tasks":[{"description":"Child task","task_type":"worker","prompt":"Do the work"}]}`),
			new ToolCallCancellation).then((McpResult result) { results ~= result; }).ignoreResult();
		drainNextTicksAndDueTimers();

		assert(child != 0 && app.tasks[child].parentTid == tid);
		assert(app.workflowTools.hasLiveBatchOwner(child));
		assert(parent.status == TaskStatus.waiting);
		if (aside !is null)
			parent.turns.accept(aside);
		assert(parent.turns.turnPurpose == (aside is null ? TurnPurpose.mainWork : TurnPurpose.aside));

		if (!earlierChild)
		{
			assert(results.length == 0);
			app.tasks[child].status = TaskStatus.completed;
			app.tasks[child].resultText = "Child result";
			assert(app.workflowTools.recordChildTerminal(child));
			drainNextTicks();
		}
		assert(results.length == 1 && !results[0].isError);
		assert(results[0].text.canFind(earlierChild ? "Earlier child result" : "Child result"));
		app.workflowTools.onToolCallDelivered(tid.to!string, results[0]);
	}
}

// A turn/start reply received just before EOF must commit and ACK while
// the application can still use the session and its history generation.
unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	void delegate(int) replyThenExit;
	auto session = makeCodexSubmissionSessionForTest(fixture.tid, replyThenExit);
	fixture.app.taskSessionRunner = new GatedSubmissionRunner(session, fixture.app);
	auto task = &fixture.app.tasks[fixture.tid];
	auto generation = task.history.generation;
	enum nonce = "last-turn-nonce";
	int[] exits;
	session.onExit = (int status) {
		assert(nonce in task.recentNonces);
		assert(task.history.generation == generation);
		assert(fixture.publicationOrder == ["unconfirmed", "task_update"]);
		exits ~= status;
		fixture.app.taskSessionRunner = new GatedSubmissionRunner(null, fixture.app);
		task.history.reset(Watermark.none());
	};

	bool committed;
	fixture.app.sendPreparedTaskMessage(fixture.tid, session, fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "last turn")],
		null, null, nonce, false, null, MessageSource.user, true)
		.then((SubmissionOutcome outcome) {
			assert(outcome.rejection is null);
			committed = true;
		}).ignoreResult();
	assert(fixture.publicationOrder.length == 0);
	replyThenExit(42);
	drainNextTicksAndDueTimers();

	assert(committed && exits == [42]);
	assert(fixture.submissionMessages.length == 1
		&& fixture.submissionMessages[0].canFind("last turn"));
	assert(fixture.app.sessionForTask(fixture.tid) is null);
}

unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	enum previousActivity = 42;
	app.persistence.setLastActive(tid, previousActivity);
	app.tasks[tid].lastActive = previousActivity;

	bool committed;
	app.sendPreparedTaskMessage(tid, fixture.session, app.tasks[tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "accepted work")],
		nonce: "last-active-nonce")
		.then((SubmissionOutcome outcome) {
			assert(outcome.rejection is null);
			committed = true;
		}).ignoreResult();
	assert(fixture.session.gates.length == 1);
	assert(app.persistence.loadTasks()[0].lastActive == previousActivity);

	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(committed);
	assert(app.tasks[tid].lastActive > previousActivity);
	assert(app.persistence.loadTasks()[0].lastActive == app.tasks[tid].lastActive);
}

unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	void delegate(int) replyThenExit;
	auto session = makeCodexSubmissionSessionForTest(fixture.tid, replyThenExit);
	fixture.app.taskSessionRunner = new GatedSubmissionRunner(session, fixture.app);
	auto task = &fixture.app.tasks[fixture.tid];
	bool cancelled;
	session.onExit = (int status) {
		fixture.app.taskSessionRunner = new GatedSubmissionRunner(null, fixture.app);
	};
	fixture.app.sendPreparedTaskMessage(fixture.tid, session, fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "pending")]).then((SubmissionOutcome outcome) {
		assert(fixture.app.sessionForTask(fixture.tid) is null);
		cancelled = outcome.cancelled;
	}).ignoreResult();
	session.end(EndMode.finishTurn);
	assert(fixture.app.sessionForTask(fixture.tid) is null);
	drainNextTicksAndDueTimers();
	assert(cancelled);
}

unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto source = fixture.session;
	auto replacement = new GatedSubmissionSession;
	fixture.app.tasks[fixture.tid].agentName = "claude";
	fixture.app.taskSessionRunner = new GatedSubmissionRunner(replacement, fixture.app);
	Exception failure;
	void send(AgentSession target)
	{
		failure = null;
		fixture.app.sendPreparedTaskMessage(fixture.tid, target, fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "message")]).then((SubmissionOutcome outcome) { failure = outcome.rejection; }).ignoreResult();
	}
	send(source);
	drainNextTicks();
	assert(cast(SessionSubmissionCancelled) failure && replacement.sendCalls == 0);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);

	send(replacement);
	replacement.reject(0, "driver refused the message");
	drainNextTicks();
	assert(failure !is null && failure.msg == "driver refused the message");

	send(replacement);
	replacement.end(EndMode.finishTurn);
	replacement.reject(1, "closed");
	drainNextTicks();
	assert(cast(SessionSubmissionCancelled) failure);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);
}

version (unittest) private WsMessage testBrowserSubmission(int tid, string text,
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
	private enum persistedBrowserNonce = "00000000-0000-4000-8000-000000000001";
	private enum freshBrowserNonce = "00000000-0000-4000-8000-000000000099";

	// Standalone prompt from the Claude 2.1.330 burst captured in claude_queue.d.
	private enum canonicalBrowserTranscript = q"JSONL
{"parentUuid":null,"isSidechain":false,"promptId":"5715c8e6-89b0-4f7f-b1fb-a0538039204c","type":"user","message":{"role":"user","content":"reply with text 1"},"uuid":"00000000-0000-4000-8000-000000000001","timestamp":"2026-11-25T14:19:39.312Z","permissionMode":"bypassPermissions","promptSource":"sdk","turnOrigin":"sdk","turnPosition":{"promptIndex":0,"turnIndex":1},"turnAttributionKey":"00000000-0000-4000-8000-000000000001","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-burst-3-False/cwd","sessionId":"917b218a-5e19-494b-9937-4ad3b016c631","version":"2.1.330","gitBranch":"HEAD"}
JSONL";

	private enum steeringBrowserTranscript = q"JSONL
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-29T20:26:45.233Z","sessionId":"3b82c6d6-b915-4f81-8c1e-86596ec2d008","content":"reply with text 1"}
{"type":"queue-operation","operation":"remove","timestamp":"2026-11-29T20:26:46.867Z","sessionId":"3b82c6d6-b915-4f81-8c1e-86596ec2d008","content":"reply with text 1","reason":"absorbed_mid_turn","commandUuid":"00000000-0000-4000-8000-000000000001","deliveryId":"3fcdfb32-1125-41f9-93ad-574fbcfe8011"}
{"parentUuid":"baf7611e-e057-40b6-bbe3-bef2474a8215","isSidechain":false,"attachment":{"type":"queued_command","prompt":"reply with text 1","source_uuid":"00000000-0000-4000-8000-000000000001","delivery_id":"3fcdfb32-1125-41f9-93ad-574fbcfe8011","commandMode":"prompt","origin":{"kind":"human"},"timestamp":"2026-11-29T20:26:45.233Z","humanTurn":true},"type":"attachment","uuid":"c46fa9d8-c8ea-4643-8be9-f6e3377d84e8","timestamp":"2026-11-29T20:26:45.233Z","rendered":[{"content":"<system-reminder>\nThe user sent a new message while you were working:\nreply with text 1\n\nThis is how Claude Code surfaces messages the user sends mid-turn — within the running turn, often alongside the next tool result, rather than as a separate conversation turn. Address the message above as you continue this turn.\n</system-reminder>"}],"renderedRole":"system","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/56906/merged-runs/330-steer-1-False-human/cwd","sessionId":"3b82c6d6-b915-4f81-8c1e-86596ec2d008","version":"2.1.330","gitBranch":"HEAD"}
JSONL";

	private void withDeferredBrowserTranscript(string transcript, string agentName,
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
		scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto td = &fixture.app.tasks[fixture.tid];
		td.agentName = agentName;
		td.agentSessionId = "browser-session";
		auto agent = fixture.app.agentsByName[agentName];
		fixture.resolveHistoryWith((int tid) {
			assert(tid == fixture.tid);
			auto profile = NativeHistoryProfile(agent.driver, tempDir());
			if (auto driver = HistoryAccess.driverServingHistory(agent))
				return TaskHistoryResolution.access(
					HistoryAccess.driverServed(driver, profile, td.agentSessionId));
			return TaskHistoryResolution.access(
				HistoryAccess(agent, profile, td.agentSessionId, path));
		});
		td.history.reset(watermarkFromPath(path));
		assert(!td.history.isLoaded);
		verify(fixture);
	}

	private void submitBrowserTestMessage(GatedSubmissionFixture fixture, string nonce)
	{
		fixture.app.handleUserMessage(fixture.socket,
			testBrowserSubmission(fixture.tid, "browser submission", nonce));
		drainNextTicks();
	}

	private void assertBrowserDuplicate(GatedSubmissionFixture fixture, string nonce)
	{
		assert(fixture.socket.sent.length == 1);
		auto receipt = jsonParse!BrowserSubmissionDuplicateEvent(fixture.socket.sent[0]);
		assert(receipt.type == "cydo/submission_duplicate"
			&& receipt.tid == fixture.tid && receipt.browser_nonce == nonce);
	}

	private void verifyPersistedBrowserDuplicate(string transcript, string nonce)
	{
		withDeferredBrowserTranscript(transcript, "claude", (fixture) {
			auto observer = new SubmissionCaptureWebSocket();
			fixture.app.clientHub.add(observer);
			fixture.app.clientHub.subscribe(observer, fixture.tid);
			scope(exit) observer.disconnect("test complete", DisconnectType.requested);

			submitBrowserTestMessage(fixture, nonce);
			assertBrowserDuplicate(fixture, nonce);
			assert(fixture.session.sendCalls == 0 && fixture.submissionMessages.length == 0);
			assert(observer.sent.length == 0);
			assert(fixture.app.tasks[fixture.tid].history.isLoaded);
		});
	}

	private void acceptClaudeBrowserTestMessage(GatedSubmissionFixture fixture, string nonce)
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

@("Claude retires a browser resend of a persisted user UUID")
unittest
{
	verifyPersistedBrowserDuplicate(canonicalBrowserTranscript, persistedBrowserNonce);
}

@("Claude retires browser resends of both UUIDs in a persisted merge")
unittest
{
	import cydo.agent.drivers.claude_queue : claudeTwoSendMergeFixture;

	verifyPersistedBrowserDuplicate(claudeTwoSendMergeFixture, persistedBrowserNonce);
	verifyPersistedBrowserDuplicate(claudeTwoSendMergeFixture, "00000000-0000-4000-8000-000000000002");
}

@("Claude retires a browser resend of steering consumed in the transcript")
unittest
{
	verifyPersistedBrowserDuplicate(steeringBrowserTranscript, persistedBrowserNonce);
}

@("A cancelled browser nonce takes priority over a persisted Claude receipt")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		auto td = &fixture.app.tasks[fixture.tid];
		enum reason = "Submission cancelled when the session ended";
		td.cancelledNonces[persistedBrowserNonce] = BrowserSubmissionRejection(
			BrowserSubmissionRejectionKind.session_ended, reason);
		submitBrowserTestMessage(fixture, persistedBrowserNonce);
		assert(fixture.socket.sent.length == 1);
		auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[0]);
		assert(receipt.kind == cast(string) BrowserSubmissionRejectionKind.session_ended
			&& receipt.reason == reason && receipt.correlation_id == persistedBrowserNonce);
		assert(fixture.session.sendCalls == 0 && !td.history.isLoaded);
	});
}

@("Claude sends a fresh nonce when the transcript contains a different user UUID")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		submitBrowserTestMessage(fixture, freshBrowserNonce);
		acceptClaudeBrowserTestMessage(fixture, freshBrowserNonce);
	});
}

@("Claude remaps a browser nonce whose persisted user row was rewound")
unittest
{
	import cydo.agent.drivers.claude_transcript_fixtures : nativeRewind;

	withDeferredBrowserTranscript(nativeRewind, "claude", (fixture) {
		// The rewind marker cuts the user row for "alert-two".
		enum nonce = "86312dc4-ea4d-4950-97bd-a0bd1defba3d";
		submitBrowserTestMessage(fixture, nonce);
		assert(fixture.session.sendCalls == 1);
		auto nativeUuid = fixture.session.nativeSubmissionUuids[0];
		assert(nativeUuid.length && nativeUuid != nonce);
		acceptClaudeBrowserTestMessage(fixture, nonce);
		auto receipt = jsonParse!UnconfirmedUserEventEnvelope(fixture.submissionMessages[0]);
		assert(receipt.native_uuid == nativeUuid && receipt.browser_nonce == nonce);
	});
}

@("Claude remaps a legacy shared browser nonce and pairs its new native echo")
unittest
{
	import std.file : append;

	enum nonce = "01d1f1a2-9785-409e-b4fb-32bf13cf435e";
	foreach (attached; [false, true])
		withDeferredBrowserTranscript(import("claude-repeated-user-uuid.ldjson"), "claude", (fixture) {
			auto access = fixture.app.resolveTaskHistory(fixture.tid).requireAccess();
			auto tracker = &fixture.app.jsonlTracker;
			TestDir mirrorScratch;
			scope(exit) tracker.stopJsonlWatch(fixture.tid);
			if (attached)
			{
				fixture.app.historyPipeline.ensureHistoryLoaded(fixture.tid);
				mirrorScratch = fixture.attachClaudeMirror(fixture.tid, access.path, true);
			}
			submitBrowserTestMessage(fixture, nonce);
			assert(fixture.session.sendCalls == 1);
			auto uuid = fixture.session.nativeSubmissionUuids[0];
			assert(uuid.length && uuid != nonce);
			acceptClaudeBrowserTestMessage(fixture, nonce);
			auto receipt = jsonParse!UnconfirmedUserEventEnvelope(fixture.submissionMessages[0]);
			assert(receipt.native_uuid == uuid && receipt.browser_nonce == nonce);

			if (!attached)
				mirrorScratch = fixture.attachClaudeMirror(fixture.tid, access.path, true);
			fixture.app.historyPipeline.broadcastTask(fixture.tid,
				fixture.session.nativeUserEcho("browser submission", null, uuid));
			auto row = format!`{"type":"user","uuid":"%s","message":{"role":"user","content":"browser submission"}}`(uuid);
			append(access.path, row ~ "\n");
			tracker.ingestMirrorRows(fixture.tid, [row]);
			auto task = &fixture.app.tasks[fixture.tid];
			auto envelope = jsonParse!TaskEventEnvelope(task.history.lastEventContents());
			auto echo = jsonParse!ItemStartedEvent(envelope.event.json);
			assert(echo.uuid == uuid && echo.browser_nonce == nonce && echo.correlation_id == nonce);
			assert(echo.history_boundary.anchor == uuid && !echo.native_uuid_ambiguous);
			fixture.socket.sent = null;
			submitBrowserTestMessage(fixture, nonce);
			assertBrowserDuplicate(fixture, nonce);
			assert(fixture.session.sendCalls == 1);
		});
}

@("Claude remaps a browser nonce that matches a queued native submission")
unittest
{
	enum nonce = "01d1f1a2-9785-409e-b4fb-32bf13cf435e";
	withDeferredBrowserTranscript(import("claude-repeated-user-uuid.ldjson"), "claude", (fixture) {
		submitBrowserTestMessage(fixture, nonce);
		acceptClaudeBrowserTestMessage(fixture, nonce);
		auto first = jsonParse!UnconfirmedUserEventEnvelope(fixture.submissionMessages[0]);
		assert(first.native_uuid.length && first.native_uuid != nonce);

		auto task = &fixture.app.tasks[fixture.tid];
		auto queued = task.nativeSubmission(first.native_uuid);
		assert(queued.found && !queued.stdoutSeen && queued.tailState == SubmissionTailState.pending);

		submitBrowserTestMessage(fixture, first.native_uuid);
		assert(fixture.session.sendCalls == 2);
		auto secondUuid = fixture.session.nativeSubmissionUuids[1];
		assert(secondUuid.length && secondUuid != first.native_uuid && secondUuid != nonce);
		fixture.session.accept(1, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();

		assert(submissionRejectionCount(fixture.socket.sent) == 0);
		assert(fixture.submissionMessages.length == 2);
		auto second = jsonParse!UnconfirmedUserEventEnvelope(fixture.submissionMessages[1]);
		assert(second.native_uuid == secondUuid && second.browser_nonce == first.native_uuid);
		assert(task.nativeSubmissionCount == 2 && task.nativeSubmission(first.native_uuid) == queued);
	});
}

@("Claude remaps a browser nonce that is present beyond the replay watermark")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		fixture.app.tasks[fixture.tid].history.reset(Watermark.atBytes(1));
		submitBrowserTestMessage(fixture, persistedBrowserNonce);
		assert(fixture.session.sendCalls == 1);
		auto nativeUuid = fixture.session.nativeSubmissionUuids[0];
		assert(nativeUuid.length && nativeUuid != persistedBrowserNonce);
	});
}

@("A same-process browser resend receives a duplicate receipt after acceptance")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		submitBrowserTestMessage(fixture, freshBrowserNonce);
		acceptClaudeBrowserTestMessage(fixture, freshBrowserNonce);
		fixture.socket.sent = null;

		submitBrowserTestMessage(fixture, freshBrowserNonce);
		assertBrowserDuplicate(fixture, freshBrowserNonce);
		assert(fixture.session.sendCalls == 1 && fixture.submissionMessages.length == 1);
	});
}

@("Non-Claude browser admission submits without loading deferred history")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "test", (fixture) {
		submitBrowserTestMessage(fixture, persistedBrowserNonce);
		assert(fixture.session.sendCalls == 1);
		assert(!fixture.app.tasks[fixture.tid].history.isLoaded);
	});
}

@("A Claude browser send stays cancelled when its own deferred history load resets lineage")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		auto td = &fixture.app.tasks[fixture.tid];
		auto lineage = td.history.lineage;
		// A transcript becoming unavailable between snapshot and load resets history.
		fixture.resolveHistoryWith((int) =>
			TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.context, "claude", "browser-session",
				"The derived history file does not exist")));
		submitBrowserTestMessage(fixture, freshBrowserNonce);
		assert(td.history.isLoaded && td.history.lineage != lineage);
		assert(fixture.session.sendCalls == 0);
		auto first = fixture.socket.sent[$-1];
		auto receipt = jsonParse!SubmissionRejectionProbe(first);
		assert(receipt.kind == "history_cancelled" && receipt.correlation_id == freshBrowserNonce);
		fixture.socket.sent = null;
		submitBrowserTestMessage(fixture, freshBrowserNonce);
		assert(fixture.session.sendCalls == 0 && fixture.socket.sent == [first]);
	});
}

@("Claude sends a browser nonce matching a cancelled consumed event")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		fixture.app.appendClaudeMirrorEvent(fixture.tid,
			toJson(UserMessageConsumedEvent(uuid: freshBrowserNonce,
				consumed_as: "cancelled", correlation_id: freshBrowserNonce)));
		submitBrowserTestMessage(fixture, freshBrowserNonce);
		assert(fixture.session.sendCalls == 1);
	});
}

@("Claude sends a browser nonce matching the native UUID of a cancelled consumed event")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		fixture.app.appendClaudeMirrorEvent(fixture.tid,
			toJson(UserMessageConsumedEvent(uuid: "enqueue-1",
				consumed_as: "cancelled", native_uuid: freshBrowserNonce)));
		submitBrowserTestMessage(fixture, freshBrowserNonce);
		assert(fixture.session.sendCalls == 1);
	});
}

@("Claude rejects a browser send when a resolved transcript becomes unreadable before replay")
unittest
{
	import std.uuid : randomUUID;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("a");
	auto dir = scratch.path;
	auto path = buildPath(dir, "session.jsonl");
	write(path, canonicalBrowserTranscript);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	td.history.reset(watermarkFromPath(path));
	assert(!td.history.isLoaded);
	auto agent = fixture.app.agentsByName["claude"];
	fixture.resolveHistoryWith((int tid) {
		assert(tid == fixture.tid);
		auto resolution = TaskHistoryResolution.access(
			HistoryAccess(agent, NativeHistoryProfile(agent.driver, dir), "browser-session", path));
		// Replace the resolved file before the replay opens it, even under root.
		remove(path);
		mkdirRecurse(path);
		return resolution;
	});

	submitBrowserTestMessage(fixture, freshBrowserNonce);
	assert(fixture.session.sendCalls == 0);
	assertBrowserRejection(fixture.socket, freshBrowserNonce, fixture.tid,
		BrowserSubmissionRejectionKind.delivery_failed);
}

version (unittest) private string testUserCorrelation(TranslatedEvent event)
{
	return jsonParse!ItemStartedEvent(event.translated).correlation_id;
}

version (unittest) private import cydo.foundation.testing : drainNextTicks;

version (unittest) private auto assertBrowserRejection(
	SubmissionCaptureWebSocket socket, string nonce, int tid, BrowserSubmissionRejectionKind kind)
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

@("A message rejects an inline image after a draft image reference")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "test";
	fixture.session.acceptsImages = true;
	auto stored = fixture.uploadTestDraftPng(fixture.tid, "00000000-0000-4000-8000-000000000201");
	auto message = testBrowserSubmission(fixture.tid, "photo", "00000000-0000-4000-8000-000000000050");
	message.content = JSONFragment(toJson([ContentBlock(type: "draft_image", id: stored.id),
		ContentBlock("text", "photo"), ContentBlock(type: "image", data: "iVBORw0KGgo=", media_type: "image/png")]));

	fixture.app.handleUserMessage(fixture.socket, message);
	drainNextTicks();
	auto rejection = assertBrowserRejection(fixture.socket, message.correlation_id, fixture.tid,
		BrowserSubmissionRejectionKind.attachment_rejected);
	assert(rejection["attachment"].integer == 1);
	assert(rejection["reason"].str == "inline images are not supported");
	assert(fixture.session.sendCalls == 0);
	assert(!fixture.app.persistence.loadDraftImage(fixture.tid, stored.id).isNull);
}

@("A Claude local enqueue reaches its origin once regardless of subscription")
unittest
{
	import std.algorithm : filter;
	import std.array : array;

	foreach (subscribed; [false, true])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		app.tasks[tid].agentName = "claude";
		app.tasks[tid].agentSessionId = "claude-session";
		if (!subscribed)
			app.clientHub.unsubscribeAll(tid);

		auto observer = new SubmissionCaptureWebSocket;
		scope(exit) observer.disconnect("test complete", DisconnectType.requested);
		app.clientHub.add(observer);
		app.clientHub.subscribe(observer, tid);

		enum nonce = "00000000-0000-4000-8000-000000000051";
		app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "prompt", nonce));
		drainNextTicks();
		assert(fixture.session.sendCalls == 1);

		fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		auto receipts = fixture.socket.sent.filter!(frame => "unconfirmedUserEvent" in parseJSON(frame)).array;
		assert(receipts.length == 1);
		auto receipt = jsonParse!UnconfirmedUserEventEnvelope(receipts[0]);
		assert(receipt.tid == tid && receipt.browser_nonce == nonce && !receipt.agent_acked);
		assert(observer.sent.filter!(frame => "unconfirmedUserEvent" in parseJSON(frame)).array == receipts);
		assert(app.tasks[tid].history.length == 1);
	}
}

@("An unsubscribed browser receives the stored agent-acknowledged submission immediately")
unittest
{
	import std.algorithm : filter;
	import std.array : array;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	app.clientHub.unsubscribeAll(tid);
	assert(!app.clientHub.hasSubscribers(tid) && task.history.isLoaded);

	enum nonce = "00000000-0000-4000-8000-000000000051";
	app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "prompt", nonce));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && fixture.socket.sent.length == 0);

	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	auto receipts = fixture.socket.sent.filter!(frame => "unconfirmedUserEvent" in parseJSON(frame)).array;
	assert(receipts.length == 1);
	auto receipt = jsonParse!UnconfirmedUserEventEnvelope(receipts[0]);
	assert(receipt.tid == tid && receipt.correlation_id == nonce && receipt.agent_acked);
	assert(task.history.length == 1 && parseJSON(receipts[0])["seq"].integer == 0);
}
@("Delayed acceptance preserves draft edits saved after submission")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto task = &fixture.app.tasks[fixture.tid];
	task.agentName = "test";
	fixture.session.acceptsImages = true;
	enum submittedDraft = "draft being submitted";
	enum newerDraft = "new draft saved before acceptance";

	void saveDraft(string draft)
	{
		fixture.app.handleSetDraftMsg(fixture.socket, WsMessage(type: "set_draft",
			tid: fixture.tid, content: JSONFragment(toJson(draft))));
		assert(task.draft == draft && fixture.app.persistence.loadTasks()[0].draft == draft);
	}

	enum submittedId = "00000000-0000-4000-8000-000000000201";
	enum newerId = "00000000-0000-4000-8000-000000000202";
	enum unreferencedId = "00000000-0000-4000-8000-000000000203";
	auto submittedImage = fixture.uploadTestDraftPng(fixture.tid, submittedId);
	auto unreferencedImage = fixture.uploadTestDraftPng(fixture.tid, unreferencedId);
	saveDraft(submittedDraft);
	auto message = testBrowserSubmission(fixture.tid, submittedDraft, "00000000-0000-4000-8000-000000000054");
	message.content = JSONFragment(toJson([ContentBlock("text", submittedDraft),
		ContentBlock(type: "draft_image", id: submittedId)]));
	fixture.app.handleUserMessage(fixture.socket, message);
	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(fixture.tid, submittedDraft, "00000000-0000-4000-8000-000000000055"));
	drainNextTicks();
	assert(task.draftImages == [submittedImage, unreferencedImage]);
	assert(fixture.session.sendCalls == 2);
	saveDraft(newerDraft);
	assert(fixture.session.correlations == ["00000000-0000-4000-8000-000000000054", "00000000-0000-4000-8000-000000000055"]);
	auto delivered = fixture.session.contents[0];
	assert(delivered == [ContentBlock("text", submittedDraft),
		ContentBlock(type: "image", data: "iVBORw0KGgo=", media_type: "image/png")]);

	auto newerImage = fixture.uploadTestDraftPng(fixture.tid, newerId);
	assert(task.draftImages == [submittedImage, unreferencedImage, newerImage]);
	foreach (i, nonce; fixture.session.correlations)
	{
		fixture.session.accept(i, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(nonce in task.recentNonces);
		assert(task.draft == newerDraft, "Accepting " ~ nonce ~ " erased the newer in-memory draft");
		assert(fixture.app.persistence.loadTasks()[0].draft == newerDraft,
			"Accepting " ~ nonce ~ " erased the newer persisted draft");
		assert(task.draftImages == [unreferencedImage, newerImage]);
		assert(fixture.app.persistence.loadDraftImage(fixture.tid, submittedId).isNull);
		assert(!fixture.app.persistence.loadDraftImage(fixture.tid, unreferencedId).isNull);
		assert(!fixture.app.persistence.loadDraftImage(fixture.tid, newerId).isNull);
	}
}

@("A missing draft image reports its attachment index")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "test";
	auto stored = fixture.uploadTestDraftPng(fixture.tid, "00000000-0000-4000-8000-000000000201");
	auto message = testBrowserSubmission(fixture.tid, "photo", "00000000-0000-4000-8000-000000000054");
	message.content = JSONFragment(toJson([ContentBlock(type: "draft_image", id: stored.id),
		ContentBlock("text", "photo"), ContentBlock(type: "draft_image",
			id: "00000000-0000-4000-8000-000000000202")]));

	fixture.app.handleUserMessage(fixture.socket, message);
	drainNextTicks();
	auto rejection = assertBrowserRejection(fixture.socket, message.correlation_id, fixture.tid,
		BrowserSubmissionRejectionKind.attachment_rejected);
	assert(rejection["attachment"].integer == 1);
	assert(rejection["reason"].str == "image is no longer in the draft");
	assert(fixture.session.sendCalls == 0);
}

@("A rejected delivery keeps its referenced draft images")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto task = &fixture.app.tasks[fixture.tid];
	task.agentName = "test";
	fixture.session.acceptsImages = true;
	auto stored = fixture.uploadTestDraftPng(fixture.tid, "00000000-0000-4000-8000-000000000201");
	auto message = testBrowserSubmission(fixture.tid, "photo", "00000000-0000-4000-8000-000000000054");
	message.content = JSONFragment(toJson([ContentBlock("text", "photo"),
		ContentBlock(type: "draft_image", id: stored.id)]));

	fixture.app.handleUserMessage(fixture.socket, message);
	drainNextTicks();
	assert(fixture.session.sendCalls == 1);
	fixture.session.reject(0, "native refusal");
	drainNextTicks();

	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	assert(task.draftImages == [stored]);
	assert(!fixture.app.persistence.loadDraftImage(fixture.tid, stored.id).isNull);
}

unittest
{
	foreach (undo; [true, false])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto task = &fixture.app.tasks[fixture.tid];
		task.agentName = "test";
		if (undo)
			task.beginConfirmedNativeUndo();
		else
			task.archiving = true;
		auto message = testBrowserSubmission(fixture.tid, "blocked message", "00000000-0000-4000-8000-000000000056");
		fixture.app.handleUserMessage(fixture.socket, message);
		assertBrowserRejection(fixture.socket, message.correlation_id, fixture.tid, undo
			? BrowserSubmissionRejectionKind.native_undo_refused
			: BrowserSubmissionRejectionKind.task_archiving);
		drainNextTicks();
		assert(fixture.session.sendCalls == 0);
	}
}

version (linux) @("Draft image upload refuses HEIC while the converter is starting") unittest
{
	import ae.net.http.common : HttpStatusCode;
	import cydo.runtime.image.converter : makeGatedStartupConverter;
	import cydo.web.transport : DraftImageUploadResult;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto gate = new Promise!(immutable(ubyte)[]);
	fixture.app.heicConverter = makeGatedStartupConverter(gate, &fixture.app.broadcastServerStatus);
	enum id = "00000000-0000-4000-8000-000000000058";

	size_t responses;
	fixture.app.uploadDraftImage(fixture.tid, id, "photo.heic", "image/heic",
		cast(immutable(ubyte)[]) testHeicBytes, (DraftImageUploadResult result) {
			responses++;
			assert(result.status == HttpStatusCode.UnprocessableContent);
			assert(result.reason ==
				"HEIC conversion is unavailable on this server: checking the HEIC converter");
		});
	drainNextTicks();
	assert(responses == 1 && fixture.app.persistence.loadDraftImage(fixture.tid, id).isNull);
	gate.fulfill(testJpegBytes);
	drainNextTicks();
}

version (linux) unittest
{
	import cydo.runtime.image.converter : makeGatedStartupConverter;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	auto first = new SubmissionCaptureWebSocket;
	scope (exit) first.disconnect("test complete", DisconnectType.requested);
	auto second = new SubmissionCaptureWebSocket;
	scope (exit) second.disconnect("test complete", DisconnectType.requested);
	app.clientHub.add(first);
	app.clientHub.add(second);
	auto gate = new Promise!(immutable(ubyte)[]);
	app.heicConverter = makeGatedStartupConverter(gate, &app.broadcastServerStatus);
	assert(first.sent.length == 0 && second.sent.length == 0);
	gate.fulfill(testJpegBytes);
	drainNextTicks();

	foreach (client; [first, second])
	{
		assert(client.sent.length == 1);
		auto packet = parseJSON(client.sent[0]);
		assert(packet["type"].str == "server_status");
		assert(packet["heic_conversion"]["available"].boolean);
	}
}

unittest
{
	import std.conv : to;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.persistence = Persistence(":memory:", Durability.fast);
	app.initializeDraftImageService();
	auto asker = app.persistence.createTask();
	auto target = app.persistence.createTask();
	app.tasks[asker] = TaskData(asker, "local", "/tmp/cydo-app-delete-ask");
	app.tasks[asker].status = TaskStatus.waiting;
	app.tasks[target] = TaskData(target, "local", "/tmp/cydo-app-delete-ask");
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int tid) => tid in app.tasks,
	));
	app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost.init);
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		validateContinuationLaunch: &app.validateContinuationLaunch,
		validateStoredTemplateOverrides: &app.validateStoredTemplateOverrides,
		getTask: (int tid) => withTestProcessQueue(tid in app.tasks),
		afterWorkspacesSettled: lookup => resolve().then(lookup),
		tasksShareWorkspace: (int, int) => true,
		shuttingDown: () => false,
		persistInsertQuestion: &app.persistence.insertQuestion,
		persistDeleteQuestion: &app.persistence.deleteQuestion,
		broadcastFocusHint: (int, int) {},
	));

	McpResult[] results;
	app.workflowTools.handleAsk(asker.to!string, new RecordingEnricher, "question for pending task", target, new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	auto questions = app.persistence.loadQuestions();
	assert(questions.length == 1);
	assert(questions[0].askerTid == asker && questions[0].answererTid == target);
	assert(questions[0].text == "question for pending task");
	assert(results.length == 0);

	WsMessage deletion;
	deletion.type = "delete_task";
	deletion.tid = target;
	app.handleDeleteTaskMsg(deletion);
	drainNextTicks();

	assert(target !in app.tasks);
	auto remaining = app.persistence.loadTasks();
	assert(remaining.length == 1 && remaining[0].tid == asker);
	assert(results.length == 1, "Deleting the target must settle the blocked Ask once");
	assert(results[0].isError);
	assert(results[0].text == "Question " ~ questions[0].qid.to!string
		~ ": Session ended while waiting for Ask response");
	assert(app.persistence.loadQuestions().length == 0);
}

version (unittest) private final class PendingBatchDeletionFixture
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
		app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost.init);
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			validateContinuationLaunch: &app.validateContinuationLaunch,
			validateStoredTemplateOverrides: &app.validateStoredTemplateOverrides,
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
		assert(!app.workflowTools.hasRestoredWork(parent));
		assert(app.persistence.loadTaskDeps().length == 0);
	}
}

unittest
{
	import std.algorithm : canFind;

	enum Sibling { completesAfterDeletion, alreadyRecorded, none }

	foreach (sibling; [Sibling.completesAfterDeletion, Sibling.alreadyRecorded, Sibling.none])
	{
		auto f = new PendingBatchDeletionFixture(sibling != Sibling.none);
		f.app.tasks[f.parent].status = TaskStatus.waiting;
		f.app.workflowTools.rebuildWaits();

		if (sibling == Sibling.alreadyRecorded)
			f.completeSibling();
		assert(f.deliveries.length == 0 && f.focusHints.length == 0);

		f.deletePendingChild();
		if (sibling == Sibling.completesAfterDeletion)
		{
			auto batches = f.app.persistence.loadTaskDeps();
			assert(batches.length == 1 && batches[0].childTids == [f.survivor]);
			assert(f.deliveries.length == 0 && f.focusHints.length == 0);
			f.completeSibling();
		}

		assert(f.deliveries.length == 1, "Deleting the legacy pending slot must let the batch settle");
		if (sibling == Sibling.none)
		{
			assert(f.deliveries[0].canFind("<task_results>\n[]\n</task_results>"));
			assert(f.focusHints.length == 0);
		}
		else
		{
			assert(f.deliveries[0].canFind("survivor-result"));
			assert(f.focusHints == [[f.survivor, f.parent]]);
		}
		f.assertBatchCleared();
	}
}

unittest // A privileged refusal during restart settles the restored batch.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	foreach (restoredStatus; [TaskStatus.active, TaskStatus.waiting, TaskStatus.alive])
	{
		auto f = new PendingBatchDeletionFixture(false);
		auto app = f.app;
		auto child = &app.tasks[f.deleted];
		child.status = restoredStatus;
		child.agentSessionId = "restored-child-session";
		child.firstSubmissionAccepted = true;
		child.overrides.system_prompt_template = "Saved role";
		app.persistence.setStatus(f.deleted, cast(string) restoredStatus);
		app.persistence.setAgentSessionId(f.deleted, child.agentSessionId);
		app.persistence.setOverrides(f.deleted, toJson(child.overrides));
		app.tasks[f.parent].status = TaskStatus.waiting;
		app.tasks[f.parent].processQueue = new TaskProcessQueue((ProcessState goal) => resolve(goal));
		app.config.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
		app.config.workspaces = [WorkspaceConfig(name: "local")];
		auto defs = repositoryTestPath("defs");
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, buildPath(defs, "task-types.yaml"),
			(string name) => true);
		app.taskTypeCatalog.reloadGlobal();

		auto agent = new TestClaudePromptAgent;
		string diagnostic;
		app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int id) => id in app.tasks,
			snapshotTaskIds: () => [f.deleted],
			isSingletonTask: (const TaskData*) => false,
			hasRestoredWork: &app.workflowTools.hasRestoredWork,
			hasLiveBatchOwner: &app.workflowTools.hasLiveBatchOwner,
			pump: &app.workflowTools.pump,
			publishTaskSnapshot: (int id) {},
			agentForTask: (int id) => agent,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
			currentConfig: () => &app.config,
			shuttingDown: () => false,
			taskTypeCatalog: app.taskTypeCatalog,
			resetHistoryWatermarkOnly: (int id) => false,
			unsubscribeTaskHistorySubscribers: (int) {},
			emitTaskReload: (int) {},
			persistResultText: &app.persistence.setResultText,
			transitionTaskFrom: (int id, TaskStatus[] expected, TaskStatus to, TaskNotificationChange) {
				assert(id == f.deleted && expected.canFind(child.status));
				child.status = to;
				app.persistence.setStatus(id, cast(string) to);
			},
			appendTaskDiagnostic: (int id, string subject, string body) {
				assert(id == f.deleted && subject == "Failed to resume session");

				diagnostic = body;
			},
			recordChildTerminal: &app.workflowTools.recordChildTerminal,
		));
		child.processQueue = new TaskProcessQueue(app.taskSessionRunner.makeProcessQueueSF(f.deleted));
		app.resumeInFlightTasks();
		drainNextTicks();

		assert(child.status == TaskStatus.failed && !child.processQueue.alivePending && !child.processQueue.deadPending);
		assert(app.taskSessionRunner.sessionForTask(f.deleted) is null);
		assert(child.overrides.system_prompt_template.get == "Saved role");
		assert(diagnostic.canFind("sandbox.allow_privileged_task_overrides"));
		assert(f.deliveries.length == 1 && f.deliveries[0].canFind("System prompt template")
			&& f.deliveries[0].canFind("sandbox.allow_privileged_task_overrides"));
		f.assertBatchCleared();
	}
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-claude-alias-native-uuid.sqlite");
	if (exists(dbPath)) remove(dbPath);
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	AgentConfig config;
	config.driver = typeof(config.driver)(AgentDriver.claude, true);
	fixture.app.config.agents["work-claude"] = config;
	fixture.app.agentsByName["work-claude"] = new TestClaudePromptAgent;
	auto aliasTid = fixture.app.persistence.createTask();
	fixture.app.tasks[aliasTid] = TaskData(aliasTid, "local", "/tmp/alias");
	auto task = &fixture.app.tasks[aliasTid];
	task.taskType = "test";
	task.agentName = "work-claude";
	task.status = TaskStatus.active;
	task.history.reset(Watermark.none());
	task.processQueue = new TaskProcessQueue(
		(ProcessState state) { return resolve(state); }, ProcessState.Alive);
	fixture.app.clientHub.subscribe(fixture.socket, aliasTid);

	fixture.app.sendTaskMessage(aliasTid, fixture.app.sessionForTask(aliasTid), fixture.app.tasks[aliasTid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "alias prompt")])
		.ignoreResult();
	assert(fixture.session.gates.length == 1);
	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(task.nativeSubmissionCount == 1);
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-submission-transaction.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto app = new App(buildPath(dbPathScratch.path, "config"));
	app.persistence = Persistence(dbPath, Durability.fast);
	app.initializeDraftImageService();
	auto tid = app.persistence.createTask();
	app.tasks[tid] = TaskData(tid, "local", buildPath(dbPathScratch.path, "project"));
	app.tasks[tid].agentName = "test";
	app.tasks[tid].taskType = "test";
	app.tasks[tid].status = TaskStatus.active;
	app.tasks[tid].processQueue = new TaskProcessQueue(
		(ProcessState state) => resolve(state), ProcessState.Alive);
	app.tasks[tid].history.reset(Watermark.none());
	AgentConfig testConfig;
	testConfig.driver = typeof(testConfig.driver)(AgentDriver.codex, true);
	app.config.agents["test"] = testConfig;
	app.agentsByName["test"] = new TestCodexPromptAgent;
	app.jsonlTracker.getTask = (int lookupTid) {
		auto task = lookupTid in app.tasks;
		return task is null ? null : task;
	};
	app.jsonlTracker.resolveTaskHistory = (int lookupTid) =>
		TaskHistoryResolution.noSession();

	size_t userEventBroadcasts;
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int lookupTid) {
			auto task = lookupTid in app.tasks;
			return task is null ? null : task;
		},
		sendToSubscribed: (int broadcastTid, Data data) {
			assert(broadcastTid == tid);
			userEventBroadcasts++;
		},
	));
	app.derivedTextJobs = new DerivedTextJobs(DerivedTextJobsHost(
		getTask: (int lookupTid) {
			auto task = lookupTid in app.tasks;
			return task is null ? null : task;
		},
		suggestionsEnabled: () => app.config.suggestions,
	));
	auto session = new GatedSubmissionSession;
	app.taskSessionRunner = new GatedSubmissionRunner(session, app);
	TranslatedEvent[] userEchoes;
	session.onOutput = (TranslatedEvent event) {
		auto plan = app.planHistoryBroadcast(tid, event);
		assert(!plan.consumeCurrent);
		userEchoes ~= plan.currentEvent;
	};

	void assertCorrelation(TranslatedEvent event, string expectedNonce)
	{
		auto user = jsonParse!ItemStartedEvent(event.translated);
		assert(user.correlation_id == expectedNonce && user.browser_nonce == expectedNonce);
	}

	bool fulfilled;
	app.sendTaskMessage(tid, session, app.tasks[tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "gated submission")], null,
		null, "submission-nonce", false, null, MessageSource.user, true).then((SubmissionOutcome outcome) {
		assert(outcome.rejection is null);
		fulfilled = true;
	}).ignoreResult();

	assert(session.sendCalls == 1);
	assert(!fulfilled);
	assert(app.tasks[tid].turns.busy && !app.tasks[tid].turns.turnOpen);
	assert(app.tasks[tid].history.length == 0);
	assert(("submission-nonce" in app.tasks[tid].recentNonces) is null);
	assert(app.tasks[tid].nativeSubmissionCount == 0);
	assert(app.tasks[tid].pendingSubmissions.length == 0);
	assert(userEventBroadcasts == 0);

	session.acceptAndEmitUserEcho(0, "gated submission");
	drainNextTicks();

	assert(fulfilled);
	assert(app.tasks[tid].turns.busy);
	assert(app.tasks[tid].history.length == 1);
	assert(("submission-nonce" in app.tasks[tid].recentNonces) !is null);
	assert(userEventBroadcasts == 1);
	assert(userEchoes.length == 1);
	assertCorrelation(userEchoes[0], "submission-nonce");
	assert(app.tasks[tid].nativeSubmissionCount == 0);

	bool secondFulfilled;
	app.sendTaskMessage(tid, session, app.tasks[tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "following submission")], null,
		null, "following-nonce", false, null, MessageSource.user, true).then((SubmissionOutcome outcome) {
		assert(outcome.rejection is null);
		secondFulfilled = true;
	}).ignoreResult();
	assert(session.sendCalls == 2);
	assert(!secondFulfilled);
	session.acceptAndEmitUserEcho(1, "following submission");
	drainNextTicks();

	assert(secondFulfilled);
	assert(app.tasks[tid].history.length == 2);
	assert(userEventBroadcasts == 2);
	assert(userEchoes.length == 2);
	assertCorrelation(userEchoes[1], "following-nonce");
	assert(app.tasks[tid].nativeSubmissionCount == 0);
}

@("Early Claude stdout echo reports one ordering violation and leaves delivery running")
unittest
{
	import cydo.protocol : UnconfirmedUserEventEnvelope;

	foreach (tailFirst; [false, true])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		app.tasks[tid].agentName = "claude";
		auto mirrorScratch = fixture.attachClaudeMirror(tid);
		scope(exit) app.jsonlTracker.stopJsonlWatch(tid);

		enum nonce = "00000000-0000-4000-8000-000000000088";
		bool accepted;
		app.sendTaskMessage(tid, fixture.session, app.tasks[tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "early echo")], null,
			null, nonce, false, null, MessageSource.user, true).then((SubmissionOutcome outcome) {
			assert(outcome.rejection is null);
			accepted = true;
		}).ignoreResult();
		auto uuid = fixture.session.nativeSubmissionUuids[0];
		app.historyPipeline.broadcastTask(tid,
			fixture.session.nativeUserEcho("early echo", null, uuid));
		assert(fixture.liveProvenances ==
			[LocalUserProvenance.ordinary, LocalUserProvenance.registeredLocal]);
		auto published = jsonParse!TaskEventEnvelope(app.tasks[tid].history.lastEventContents());
		auto user = jsonParse!ItemStartedEvent(published.event.json);
		assert(user.uuid == uuid && user.correlation_id == nonce && user.browser_nonce == nonce);
		assert(!app.tasks[tid].unconsumedNativeSubmission(uuid));

		void ingestTail()
		{
			app.jsonlTracker.ingestMirrorRows(tid, [
				format(`{"type":"user","uuid":"%s","message":{"role":"user","content":"early echo"}}`, uuid)]);
		}
		if (tailFirst)
		{
			ingestTail();
			assert(app.tasks[tid].nativeSubmission(uuid).tailState == SubmissionTailState.canonical);
		}

		auto beforeReceipt = fixture.submissionMessages.length;
		fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		assert(accepted);
		assert(fixture.submissionMessages.length == beforeReceipt + 1);
		auto receipt = jsonParse!UnconfirmedUserEventEnvelope(fixture.submissionMessages[beforeReceipt]);
		assert(receipt.native_uuid == uuid && receipt.browser_nonce == nonce);

		if (!tailFirst)
			ingestTail();
		assert(!app.tasks[tid].nativeSubmission(uuid).found);

		app.historyPipeline.broadcastTask(tid,
			TranslatedEvent(`{"type":"turn/stop","item_id":"message-after-echo","api_block_count":0}`, null));
		auto historyEvent = jsonParse!TaskEventEnvelope(app.tasks[tid].history.lastEventContents());
		assert(jsonParse!TestPublicationProbe(historyEvent.event.json).type == "turn/stop");

		@JSONPartial static struct DiagnosticProbe { string subject, severity, body; }
		TaskEventSeqEnvelope[] diagnostics;
		foreach (payload; fixture.socket.sent)
		{
			auto event = jsonParse!TestPublicationProbe(payload).event.json;
			auto type = event.length > 0 ? jsonParse!TestPublicationProbe(event).type : null;
			if (type == "cydo/task_diagnostic" || type == "user_message/merged")
				diagnostics ~= jsonParse!TaskEventSeqEnvelope(payload);
		}
		assert(diagnostics.length == 1);
		auto publication = diagnostics[0];
		size_t storedDiagnostics;
		foreach (seq, ref entry; app.tasks[tid].history)
		{
			auto stored = parseRawTaskEnvelope(cast(string) entry.toGC());
			if (stored.isUnconfirmed
				|| jsonParse!TestPublicationProbe(stored.event).type != "cydo/task_diagnostic")
				continue;
			storedDiagnostics++;
			assert(seq == publication.seq && stored.ts == publication.ts
				&& stored.event == publication.event.json);
		}
		assert(storedDiagnostics == 1);

		auto diagnostic = jsonParse!DiagnosticProbe(publication.event.json);
		assert(diagnostic.subject == "Send ordering violation"
			&& diagnostic.severity == "error");
		auto body = diagnostic.body;
		assert(body.canFind(format("tid=%s uuid=%s browser_nonce=%s generation=%s",
			tid, uuid, nonce, app.tasks[tid].history.generation)), body);
		assert(body.canFind("stdout echo before receipt")
			&& body.canFind("reserved") && body.canFind("stdinEnqueueRequested")
			&& body.canFind("stdoutEchoObserved"), body);
	}
}

version (unittest) private GatedSubmissionFixture deferredClaudeHistoryFixture()
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	td.history.reset(Watermark.unreadable());
	fixture.resolveHistoryWith((int) =>
		TaskHistoryResolution.unavailable(UnavailableHistory(
			UnavailableHistoryKind.context, "claude", "missing-session",
			"The derived history file does not exist")));
	return fixture;
}

@("Unavailable deferred Claude history cancels a browser submission before writing")
unittest
{
	enum nonce = "00000000-0000-4000-8000-00000000000e";
	auto fixture = deferredClaudeHistoryFixture();
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto td = &app.tasks[tid];
	auto lineage = td.history.lineage;
	td.inFlightUiNonceLineage[nonce] = lineage;

	app.dispatchBrowserSubmission(fixture.socket, tid, nonce, lineage,
		[ContentBlock("text", "browser prompt")], null, null);
	drainNextTicks();

	auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(receipt.type == "cydo/submission_rejected" && receipt.tid == tid
		&& receipt.correlation_id == nonce && receipt.kind == "history_cancelled");
	assert(fixture.session.sendCalls == 0);
	assert(td.nativeSubmissionCount == 0 && td.pendingSubmissions.length == 0);
	assert(fixture.submissionMessages.length == 0);
	assert(fixture.publicationOrder.canFind("task_reload"));
	auto cancellation = nonce in td.cancelledNonces;
	assert(cancellation !is null && cancellation.kind == BrowserSubmissionRejectionKind.history_cancelled);
}

@("Unavailable deferred Claude history loads before a harness submission")
unittest
{
	import cydo.protocol : UnconfirmedUserEventEnvelope;

	auto fixture = deferredClaudeHistoryFixture();
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto td = &app.tasks[tid];
	auto lineage = td.history.lineage;

	bool accepted;
	app.sendPreparedTaskMessage(tid, fixture.session, app.tasks[tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "harness prompt")]).then((SubmissionOutcome outcome) {
		assert(outcome.rejection is null);
		accepted = true;
	}).ignoreResult();

	assert(fixture.session.sendCalls == 1);
	assert(td.history.isLoaded && td.history.lineage != lineage);
	assert(td.history.length == 1);
	auto storedEvent = jsonParse!TestPublicationProbe(td.history.lastEventContents()).event;
	auto diagnostic = jsonParse!TestDiagnosticProbe(storedEvent.json);
	assert(diagnostic.type == "cydo/task_diagnostic"
		&& diagnostic.subject == "Failed to load session history");
	assert(fixture.publicationOrder.canFind("task_reload"));
	auto uuid = fixture.session.nativeSubmissionUuids[0];
	assert(uuid.length > 0 && td.nativeSubmission(uuid).found);

	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();

	assert(accepted);
	assert(fixture.submissionMessages.length == 1);
	auto envelope = jsonParse!UnconfirmedUserEventEnvelope(fixture.submissionMessages[0]);
	assert(envelope.native_uuid == uuid);
}

@("An accepted Claude submission survives a lineage reset before receipt publication")
unittest
{
	import cydo.protocol : UnconfirmedUserEventEnvelope;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto td = &app.tasks[tid];
	td.agentName = "claude";

	bool accepted;
	app.sendPreparedTaskMessage(tid, fixture.session, app.tasks[tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "accepted prompt")]).then((SubmissionOutcome outcome) {
		assert(outcome.rejection is null);
		accepted = true;
	}).ignoreResult();
	assert(fixture.session.sendCalls == 1 && td.nativeSubmissionCount == 1);
	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	assert(fixture.submissionMessages.length == 0);

	app.resetSubmissionLineage(tid, Watermark.none());
	drainNextTicks();

	assert(accepted);
	assert(fixture.submissionMessages.length == 1);
	auto envelope = jsonParse!UnconfirmedUserEventEnvelope(fixture.submissionMessages[0]);
	assert(envelope.native_uuid.length == 0);
	assert(td.nativeSubmissionCount == 0);
}

unittest
{
	import cydo.protocol : UnconfirmedUserEventEnvelope;
	import std.uuid : UUID;

	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-harness-native-uuid.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "harness prompt")], null, null, "question:1").ignoreResult();
	assert(fixture.session.sendCalls == 1);
	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();

	assert(fixture.submissionMessages.length == 1);
	auto envelope = jsonParse!UnconfirmedUserEventEnvelope(fixture.submissionMessages[0]);
	assert(envelope.correlation_id == "question:1" && envelope.browser_nonce.length == 0);
	assert(envelope.native_uuid.length > 0);
	assert(!UUID(envelope.native_uuid).empty);
	assert(envelope.native_uuid == fixture.session.nativeSubmissionUuids[0]);
	assert(!fixture.app.tasks[fixture.tid].unconsumedNativeSubmission(envelope.native_uuid));
	auto echo = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("harness prompt", null, envelope.native_uuid));
	assert(testUserCorrelation(echo.currentEvent) == "question:1");
	assert(jsonParse!ItemStartedEvent(echo.currentEvent.translated).browser_nonce.length == 0);
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-invalid-browser-nonce.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	foreach (nonce; ["not-a-uuid", "", "A32A27AF-7CC1-429D-888D-637C6CFCF9DD",
		"00000000-0000-0000-0000-000000000000"])
	{
		fixture.socket.sent = null;
		fixture.app.handleUserMessage(fixture.socket,
			testBrowserSubmission(fixture.tid, "invalid browser submission", nonce));
		assert(td.inFlightUiNonceLineage.length == 0);
		assert(td.nativeSubmissionCount == 0);
		drainNextTicks();
		assert(fixture.session.sendCalls == 0);
		assert(submissionRejectionCount(fixture.socket.sent) == 1);
		auto rejection = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
		assert(rejection.kind == "invalid_message_nonce");
		assert(rejection.correlation_id == nonce);
		assert(rejection.tid == fixture.tid);
	}
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-submission-browser-nonce.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	auto message = testBrowserSubmission(fixture.tid, "browser submission",
		"00000000-0000-4000-8000-000000000002");
	fixture.app.handleUserMessage(fixture.socket, message);
	fixture.app.handleUserMessage(fixture.socket, message);

	assert(("00000000-0000-4000-8000-000000000002" in fixture.app.tasks[fixture.tid]
		.inFlightUiNonceLineage) !is null);
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && fixture.session.gates.length == 1);
	assert(fixture.session.nativeSubmissionUuids == [message.correlation_id]);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 1
		&& !fixture.app.tasks[fixture.tid].nativeSubmission(
			fixture.session.nativeSubmissionUuids[0]).stdoutSeen);

	fixture.session.reject(0, "submission rejected");
	drainNextTicks();
	assert(("00000000-0000-4000-8000-000000000002" in fixture.app.tasks[fixture.tid]
		.inFlightUiNonceLineage) is null);
	assert(("00000000-0000-4000-8000-000000000002" in fixture.app.tasks[fixture.tid].recentNonces)
		is null);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);

	fixture.app.handleUserMessage(fixture.socket, message);
	drainNextTicks();
	assert(fixture.session.sendCalls == 2 && fixture.session.gates.length == 2);
	assert(("00000000-0000-4000-8000-000000000002" in fixture.app.tasks[fixture.tid]
		.inFlightUiNonceLineage) !is null);
}

version (unittest)
{
	import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

	private final class DraftTestLogger : Logger
	{
		string[] writes;
		string[] warnings;
		string[] connections;

		this()
		{
			super(LogLevel.all);
		}

		override protected void writeLogMsg(ref LogEntry entry) @safe
		{
			import std.algorithm : startsWith;

			if (entry.logLevel == LogLevel.info && entry.msg.startsWith("draft-write "))
				writes ~= entry.msg.idup;
			if (entry.logLevel == LogLevel.warning && entry.msg.startsWith("draft-writeback "))
				warnings ~= entry.msg.idup;
			if (entry.logLevel == LogLevel.info && entry.msg.startsWith("draft-connection "))
				connections ~= entry.msg.idup;
		}
	}
}

@("Deleting an unpublished fork audits and removes its persisted draft")
unittest
{
	import cydo.domain.storage.persistence : createForkTask;
	import std.algorithm : any;
	import std.conv : to;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(getTask: (int tid) => withTestProcessQueue(tid in app.tasks)));
	auto childTid = createForkTask(app.persistence, fixture.tid, "fork-session",
		app.tasks[fixture.tid].projectPath, "local", "Fork source");
	app.persistence.setDraft(childTid, "fork draft");
	assert(childTid !in app.tasks);
	assert(app.persistence.loadTasks().any!(row => row.tid == childTid));

	auto previousLogger = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLogger;
	auto logger = new DraftTestLogger;
	stdThreadLocalLog = logger;

	app.deleteWorkflowTask(childTid);

	auto rows = app.persistence.loadTasks();
	assert(rows.length == 1 && rows[0].tid == fixture.tid);
	assert(childTid !in app.tasks);
	assert(logger.writes == [
		format!"draft-write tid=%d status=completed site=task-delete old_len=10 old_hash=20677293 new_len=0 new_hash=e3b0c442"(childTid),
	], logger.writes.to!string);
}

@("Draft writeback warns only when a browser restores the exact accepted draft")
unittest
{
	import std.conv : to;
	import cydo.runtime.image.converter : UnavailableHeicConverter;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].agentName = "test";
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
	app.heicConverter = new UnavailableHeicConverter("not configured");

	auto previousLogger = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLogger;
	auto logger = new DraftTestLogger;
	stdThreadLocalLog = logger;

	auto peer = new SubmissionCaptureWebSocket;
	peer.handleDisconnect = (string reason, DisconnectType type) {
		app.onWebSocketDisconnected(peer, reason, type);
	};
	app.onWebSocketAccepted(peer, "frontend-test");

	void save(string draft, string rawTrigger)
	{
		app.handleWsMessage(peer, format!`{"type":"set_draft","tid":%d,"content":%s,"trigger":%s}`(
			tid, toJson(draft), rawTrigger));
		assert(app.persistence.loadTasks()[0].draft == draft);
	}

	save("seed", `"controlled-edit"`);
	assert(logger.warnings.length == 0);
	app.handleUserMessage(fixture.socket,
		testBrowserSubmission(tid, "seed", "00000000-0000-4000-8000-000000000056"));
	drainNextTicks();
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(app.persistence.loadTasks()[0].draft == "");

	save("edit", `"edit"`);
	assert(logger.warnings.length == 0);
	save("seed", `"blur"`);
	save("edit", `{"source":"edit"}`);
	assert(logger.writes == [
		format!"draft-write tid=%d status=active site=browser old_len=0 old_hash=e3b0c442 new_len=4 new_hash=19b25856 conn=1 build=frontend-test trigger=controlled-edit"(tid),
		format!"draft-write tid=%d status=active site=acceptance-clear old_len=4 old_hash=19b25856 new_len=0 new_hash=e3b0c442"(tid),
		format!"draft-write tid=%d status=active site=browser old_len=0 old_hash=e3b0c442 new_len=4 new_hash=262121c5 conn=1 build=frontend-test trigger=edit"(tid),
		format!"draft-write tid=%d status=active site=browser old_len=4 old_hash=262121c5 new_len=4 new_hash=19b25856 conn=1 build=frontend-test trigger=blur"(tid),
		format!"draft-write tid=%d status=active site=browser old_len=4 old_hash=19b25856 new_len=4 new_hash=262121c5 conn=1 build=frontend-test trigger=unknown"(tid),
	], logger.writes.to!string);
	assert(logger.warnings == [
		format!"draft-writeback tid=%d status=active conn=1 build=frontend-test trigger=blur"(tid),
	], logger.warnings.to!string);
	peer.disconnect("test complete", DisconnectType.requested);
	assert(logger.connections == [
		"draft-connection event=open conn=1 build=frontend-test",
		"draft-connection event=close conn=1 build=frontend-test type=requested reason=test complete",
	], logger.connections.to!string);
}

version (unittest) private void assertTaskWriteResult(string frame, const WsMessage request, string error = null)
{
	auto result = jsonParse!TaskWriteResultMessage(frame);
	assert(result.type == "task_write_result" && result.tid == request.tid
		&& result.correlation_id == request.correlation_id);
	assert(result.error == error, result.error);
}

unittest // Reject malformed answer drafts before passing them to the workflow.
{
	import std.exception : assertThrown;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.workflowTools = new WorkflowToolsBackend(WorkflowToolsHost(resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent) => agent));
	foreach (draft; [
		`null`,
		`[{"selectedOptions":null,"other":false,"customText":""}]`,
		`[{"selectedOptions":[null],"other":false,"customText":""}]`,
		`[{"selectedOptions":[],"other":false,"customText":null}]`,
		`[{"selectedOptions":[],"other":null,"customText":""}]`,
		`[null]`,
		`[{"other":false,"customText":""}]`,
		`[{"selectedOptions":[],"customText":""}]`,
		`[{"selectedOptions":[],"other":false}]`,
		`{}`,
		`[[]]`,
		`[{"selectedOptions":{},"other":false,"customText":""}]`,
		`[{"selectedOptions":[false],"other":false,"customText":""}]`,
		`[{"selectedOptions":[],"other":0,"customText":""}]`,
		`[{"selectedOptions":[],"other":false,"customText":true}]`,
		`[{"selectedOptions":[],"other":false,"customText":"","extra":true}]`,
		`[{"selectedOptions":[],"other":false,"customText":"","customText":""}]`,
	])
	{
		assertThrown(app.handleSetAskUserDraftMsg(null,
			WsMessage(tid: 42, tool_use_id: "ask", draft: JSONFragment(draft))));
	}
	app.handleSetAskUserDraftMsg(null, WsMessage(tid: 42, tool_use_id: "ask", draft: JSONFragment(`[]`)));
	app.handleSetAskUserDraftMsg(null, WsMessage(tid: 42, tool_use_id: "ask",
		draft: JSONFragment(`[{"selectedOptions":[],"other":false,"customText":""}]`)));
	app.handleSetAskUserDraftMsg(null, WsMessage(tid: 42, tool_use_id: "ask",
		draft: JSONFragment(`[{"selectedOptions":[""],"other":false,"customText":""}]`)));
}

unittest // Reject malformed permission drafts before passing them to the workflow.
{
	import std.exception : assertThrown;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.workflowTools = new WorkflowToolsBackend(WorkflowToolsHost(resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent) => agent));
	foreach (draft; [
		`null`,
		`{"reasonOpen":true,"reason":null}`,
		`{"reasonOpen":null,"reason":""}`,
		`{"reasonOpen":true,"reason":[null]}`,
		`{"reason":""}`,
		`{"reasonOpen":true}`,
		`[]`,
		`{"reasonOpen":1,"reason":""}`,
		`{"reasonOpen":true,"reason":false}`,
		`{"reasonOpen":true,"reason":"","extra":true}`,
		`{"reasonOpen":true,"reason":"","reason":""}`,
	])
	{
		assertThrown(app.handleSetPermissionDraftMsg(null,
			WsMessage(tid: 42, tool_use_id: "permission", draft: JSONFragment(draft))));
	}
	app.handleSetPermissionDraftMsg(null, WsMessage(tid: 42, tool_use_id: "permission",
		draft: JSONFragment(`{"reasonOpen":true,"reason":""}`)));
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-browser-acceptance.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "test";
	auto draftSender = new SubmissionCaptureWebSocket;
	scope(exit) draftSender.disconnect("test complete", DisconnectType.requested);
	fixture.app.clientHub.add(draftSender);
	assert(td.draft == "");
	WsMessage setDraft;
	setDraft.type = "set_draft";
	setDraft.tid = fixture.tid;
	setDraft.content = JSONFragment(toJson("first draft"));
	fixture.app.handleSetDraftMsg(draftSender, setDraft);
	assert(draftSender.sent.length == 0);
	assert(fixture.socket.sent.length == 1);
	auto firstDraft = jsonParse!DraftUpdatedMessage(fixture.socket.sent[0]);
	assert(firstDraft.type == "draft_updated" && firstDraft.tid == fixture.tid
		&& firstDraft.old_draft == "" && firstDraft.new_draft == "first draft");
	setDraft.content = JSONFragment(toJson("recovered draft"));
	setDraft.correlation_id = "draft-write";
	fixture.app.handleSetDraftMsg(draftSender, setDraft);
	assert(draftSender.sent.length == 1);
	assertTaskWriteResult(draftSender.sent[0], setDraft);
	assert(fixture.socket.sent.length == 2);
	auto recoveryFrame = parseJSON(fixture.socket.sent[1]);
	assert(recoveryFrame["type"].str == "draft_updated" && recoveryFrame["tid"].integer == fixture.tid
		&& recoveryFrame["old_draft"].str == "first draft" && recoveryFrame["new_draft"].str == "recovered draft"
		&& "correlation_id" !in recoveryFrame);
	fixture.socket.sent = null;
	fixture.publicationOrder = null;
	td.status = TaskStatus.waiting;
	fixture.app.persistence.setStatus(fixture.tid, cast(string) td.status);
	td.description = "";
	td.firstSubmissionAccepted = false;
	td.title = "";
	td.draft = "saved retry draft";
	fixture.app.persistence.setDraft(fixture.tid, td.draft);
	td.lastSuggestions = GeneratedSuggestions(["pending suggestion"]);
	auto suggestionHandle = new Promise!string;
	td.suggestGenHandle = suggestionHandle;
	td.suggestGeneration = 41;
	Persistence.TaskRow readPersistedTask()
	{
		foreach (row; fixture.app.persistence.loadTasks())
			if (row.tid == fixture.tid)
				return row;
		assert(false, "Expected persisted browser task row");
	}
	auto message = testBrowserSubmission(fixture.tid, "first browser message",
		"00000000-0000-4000-8000-000000000003");
	fixture.app.handleUserMessage(fixture.socket, message);
	drainNextTicks();

	assert(fixture.session.sendCalls == 1);
	assert(td.status == TaskStatus.waiting);
	assert(td.description.length == 0 && td.title.length == 0
		&& td.draft == "saved retry draft");
	assert(td.history.length == 0 && td.turns.busy && !td.turns.turnOpen);
	assert(("00000000-0000-4000-8000-000000000003" in td.recentNonces) is null);
	assert(td.nativeSubmissionCount == 0
		&& td.pendingSubmissions.length == 0);
	assert(fixture.submissionMessages.length == 0 && fixture.socket.sent.length == 0
		&& fixture.titlePromptReads == 0);
	assert(td.lastSuggestions.items == ["pending suggestion"]
		&& td.suggestGenHandle is suggestionHandle && td.suggestGeneration == 41);
	assert(readPersistedTask().draft == "saved retry draft");

	fixture.publicationOrder = null;
	fixture.submissionMessages = null;
	fixture.submissionTids = null;
	fixture.socket.sent = null;
	fixture.session.reject(0, "first submission rejected");
	drainNextTicks();
	assert(td.status == TaskStatus.waiting);
	assert(td.description.length == 0 && td.title.length == 0
		&& td.draft == "saved retry draft");
	assert(td.history.length == 1 && !td.turns.busy);
	auto storedEvent = jsonParse!TestPublicationProbe(td.history.lastEventContents()).event;
	auto diagnostic = jsonParse!TestDiagnosticProbe(storedEvent.json);
	assert(diagnostic.type == "cydo/task_diagnostic"
		&& diagnostic.subject == "Failed to submit message"
		&& diagnostic.body == "first submission rejected");
	assert(("00000000-0000-4000-8000-000000000003" in td.recentNonces) is null
		&& ("00000000-0000-4000-8000-000000000003" in td.inFlightUiNonceLineage) is null);
	assert(td.nativeSubmissionCount == 0);
	assert(fixture.titlePromptReads == 0);
	assert(td.lastSuggestions.items == ["pending suggestion"]
		&& td.suggestGenHandle is suggestionHandle && td.suggestGeneration == 41);
	assert(readPersistedTask().draft == "saved retry draft");
	assert(fixture.socket.sent.length == 3);
	auto sentEvent = jsonParse!TestPublicationProbe(fixture.socket.sent[0]).event;
	assert(jsonParse!TestDiagnosticProbe(sentEvent.json) == diagnostic);
	assert(jsonParse!TaskUpdatedMessage(fixture.socket.sent[1]).type == "task_updated");
	auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[2]);
	assert(receipt.type == "cydo/submission_rejected"
		&& receipt.correlation_id == "00000000-0000-4000-8000-000000000003"
		&& receipt.tid == fixture.tid
		&& receipt.kind == "delivery_failed"
		&& receipt.reason == "first submission rejected");
	foreach (payload; fixture.socket.sent)
	{
		auto publication = jsonParse!TestPublicationProbe(payload);
		assert(publication.type != "task_reload"
			&& publication.unconfirmedUserEvent.json.length == 0);
	}

	fixture.publicationOrder = null;
	fixture.submissionMessages = null;
	fixture.submissionTids = null;
	fixture.socket.sent = null;
	fixture.app.handleUserMessage(fixture.socket, message);
	drainNextTicks();
	assert(fixture.session.sendCalls == 2);
	assert(toJson(fixture.session.contents[0]) == toJson(fixture.session.contents[1]));
	assert(td.status == TaskStatus.waiting && td.description.length == 0
		&& td.title.length == 0 && td.draft == "saved retry draft");
	assert(readPersistedTask().draft == "saved retry draft");

	td.archiving = true;
	fixture.app.handleUserMessage(fixture.socket, message);
	assert(fixture.socket.sent.length == 0,
		"An in-flight nonce replay must not be refused while archiving");
	td.archiving = false;

	fixture.session.accept(1, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(td.status == TaskStatus.waiting && readPersistedTask().status == TaskStatus.waiting);
	assert(td.description == "first browser message");
	assert(td.title == truncateTitle("first browser message", 80));
	assert(td.draft.length == 0 && td.history.length == 2 && td.turns.busy);
	assert(("00000000-0000-4000-8000-000000000003" in td.recentNonces) !is null);
	assert(td.nativeSubmissionCount == 0);
	assert(fixture.titlePromptReads == 1);
	assert(td.lastSuggestions.items.length == 0 && td.suggestGenHandle is suggestionHandle
		&& td.suggestGeneration == 42);
	assert(readPersistedTask().draft.length == 0);
	assert(fixture.publicationOrder == ["title_update", "draft_updated",
		"unconfirmed", "task_update"]);
	bool sentDraftClear;
	foreach (payload; fixture.socket.sent)
	{
		auto publication = jsonParse!TestPublicationProbe(payload);
		if (publication.type == "draft_updated")
		{
			auto draft = jsonParse!DraftUpdatedMessage(payload);
			assert(draft.old_draft == "saved retry draft" && draft.new_draft.length == 0);
			sentDraftClear = true;
		}
		if (publication.type == "task_updated")
		{
			auto task = jsonParse!TaskUpdatedMessage(payload).task;
			assert(task.status == "waiting" && task.isProcessing);
		}
	}
	assert(sentDraftClear);

	fixture.socket.sent = null;
	fixture.app.handleUserMessage(fixture.socket, message);
	drainNextTicks();
	assert(fixture.session.sendCalls == 2);
	assertBrowserDuplicate(fixture, message.correlation_id);

	fixture.socket.sent = null;
	td.archiving = true;
	fixture.app.handleUserMessage(fixture.socket, message);
	drainNextTicks();
	assert(fixture.session.sendCalls == 2);
	assertBrowserDuplicate(fixture, message.correlation_id);

	td.archiving = false;
	td.status = TaskStatus.alive;
	fixture.app.persistence.setStatus(fixture.tid, cast(string) td.status);
	td.turns.closeTurnForTest();
	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(fixture.tid, "new turn", "00000000-0000-4000-8000-000000000004"));
	drainNextTicks();
	assert(fixture.session.sendCalls == 3 && td.status == TaskStatus.alive);
	fixture.session.accept(2, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(td.status == TaskStatus.active && readPersistedTask().status == TaskStatus.active);
}

unittest
{
	// A browser can disconnect after submitting but before the async
	// sendMessage continuation fires. The continuation still holds the now-
	// stale ws it captured; sending a rejection to it must not crash the
	// single-threaded backend (a bare ws.send would assert on a disconnected
	// socket) and must not be delivered, since there is no longer a browser
	// to receive it.
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-browser-submission-disconnect.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	auto td = &fixture.app.tasks[fixture.tid];
	td.status = TaskStatus.waiting;
	td.description = "";
	td.firstSubmissionAccepted = false;
	td.title = "";

	auto message = testBrowserSubmission(fixture.tid, "disconnecting message",
		"00000000-0000-4000-8000-000000000005");
	fixture.app.handleUserMessage(fixture.socket, message);
	drainNextTicks();
	assert(fixture.session.sendCalls == 1);

	// Wire disconnection the way transport.d wires every real socket, so
	// disconnect() drives both the connection state and clientHub removal
	// through the same path production uses.
	fixture.socket.handleDisconnect = (string reason, DisconnectType type) {
		fixture.app.onWebSocketDisconnected(fixture.socket, reason, type);
	};
	fixture.socket.disconnect();
	fixture.socket.sent = null;
	fixture.session.reject(0, "submission rejected after disconnect");
	drainNextTicks();

	assert(fixture.socket.sent.length == 0,
		"A disconnected client must not receive a submission rejection");
	assert(td.status == TaskStatus.waiting);
	assert(("00000000-0000-4000-8000-000000000005" in td.recentNonces) is null
		&& ("00000000-0000-4000-8000-000000000005" in td.inFlightUiNonceLineage) is null);
}

version (unittest) @JSONPartial private struct TestDiagnosticProbe
{
	string type;
	string subject;
	string body;
}

version (unittest) @JSONPartial private struct TestPublicationProbe
{
	@JSONOptional string type;
	@JSONOptional JSONFragment unconfirmedUserEvent;
	@JSONOptional JSONFragment event;
}

version (unittest) @JSONPartial private struct SubmissionRejectionProbe
{
	@JSONOptional string type;
	@JSONOptional string correlation_id;
	@JSONOptional int tid;
	@JSONOptional string kind;
	@JSONOptional string reason;
}

version (unittest) private size_t submissionRejectionCount(string[] frames)
{
	return frames.count!(frame => jsonParse!SubmissionRejectionProbe(frame).type == "cydo/submission_rejected");
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-browser-history-cancelled.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto message = testBrowserSubmission(fixture.tid, "cancelled browser submission",
		"00000000-0000-4000-8000-000000000006");
	fixture.app.handleUserMessage(fixture.socket, message);
	fixture.app.resetHistoryWatermarkOnly(fixture.tid);
	drainNextTicks();

	assert(fixture.session.sendCalls == 0);
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	assert(jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]).kind == "history_cancelled");
	assert(fixture.app.tasks[fixture.tid].history.length == 0);
}

@("Copilot history shrink settles written submissions by echo evidence")
unittest
{
	import cydo.agent.drivers.copilot : makeCopilotSubmissionSessionForTest;
	import cydo.protocol : translatedEventHead;

	foreach (echoed; [false, true])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		void delegate() echo, reply;
		auto session = makeCopilotSubmissionSessionForTest(tid, echo, reply);
		app.agentsByName["test"] = new CopilotAgent;
		app.taskSessionRunner = new GatedSubmissionRunner(session, app);
		app.jsonlTracker.onLineageInvalidated = &app.handleHistoryLineageInvalidated;
		app.jsonlTracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.noLiveBinding();
		size_t userEchoes;
		session.onOutput = (TranslatedEvent event) {
			auto head = translatedEventHead(event.translated);
			if (head.type == "item/started" && head.item_type == "user_message")
			{
				++userEchoes;
				app.historyPipeline.appendAndBroadcastTaskEvent(tid, event);
			}
		};

		enum nonce = "00000000-0000-4000-8000-000000000009";
		auto message = testBrowserSubmission(tid, "prompt", nonce);
		app.handleUserMessage(fixture.socket, message);
		drainNextTicks();
		if (echoed)
			echo();
		assert(userEchoes == 0 && nonce in app.tasks[tid].inFlightUiNonceLineage);

		app.jsonlTracker.onLineageInvalidated(tid);
		drainNextTicks();
		if (!echoed)
			echo();
		reply();
		drainNextTicks();
		assert(userEchoes == (echoed ? 1 : 0));
		assert(submissionRejectionCount(fixture.socket.sent) == (echoed ? 0 : 1));
		if (echoed)
			{
			import std.algorithm : filter;
			import std.array : array;

			auto receipts = fixture.socket.sent
				.filter!(frame => "unconfirmedUserEvent" in parseJSON(frame)).array;
			assert(nonce in app.tasks[tid].recentNonces && receipts.length == 1
				&& jsonParse!UnconfirmedUserEventEnvelope(receipts[0]).agent_acked);
		}
		else
		{
			auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
			assert(receipt.type == "cydo/submission_rejected" && receipt.correlation_id == nonce
				&& receipt.tid == tid && receipt.kind == "history_cancelled");
			app.handleUserMessage(fixture.socket, message);
			drainNextTicks();
			assert(submissionRejectionCount(fixture.socket.sent) == 2);
			assert(jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]) == receipt);
			assert(userEchoes == 0 && nonce !in app.tasks[tid].recentNonces);
		}
	}
}

unittest
{
	import cydo.agent.drivers.copilot : CopilotSession;

	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-driver-history-cancellation.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	AgentSession[] sessions = [
		cast(AgentSession) new CodexSession(null, fixture.tid, SessionConfig.init, "SYSTEM"),
		new CopilotSession(null, fixture.tid, "copilot-undo", "", "."),
	];
	foreach (i, session; sessions)
	{
		// Both drivers buffer messages before app-server readiness. Undo
		// invalidates those messages before stopping the session.
		fixture.app.taskSessionRunner = new GatedSubmissionRunner(session, fixture.app);
		fixture.socket.sent = null;
		auto nonce = ["00000000-0000-4000-8000-000000000007",
			"00000000-0000-4000-8000-000000000008"][i];
		fixture.app.handleWsMessage(fixture.socket,
			toJson(testBrowserSubmission(fixture.tid, "queued before undo", nonce)));
		drainNextTicks();
		assert(submissionRejectionCount(fixture.socket.sent) == 0);
		assert(nonce in fixture.app.tasks[fixture.tid].inFlightUiNonceLineage);

		fixture.app.resetHistoryWatermarkOnly(fixture.tid);
		drainNextTicks();

		assert(submissionRejectionCount(fixture.socket.sent) == 1);
		assert(jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]).kind == "history_cancelled");
		assert(nonce !in fixture.app.tasks[fixture.tid].inFlightUiNonceLineage);
	}
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-browser-queued-native-undo.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	enum nonce = "00000000-0000-4000-8000-000000000008";
	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(fixture.tid, "queued before undo", nonce));
	fixture.app.tasks[fixture.tid].beginConfirmedNativeUndo();
	drainNextTicks();

	assert(fixture.session.sendCalls == 0);
	assert(nonce !in fixture.app.tasks[fixture.tid].inFlightUiNonceLineage);
	void assertPairedRefusal(string expectedNonce)
	{
		assert(submissionRejectionCount(fixture.socket.sent) == 1);
		auto error = parseJSON(fixture.socket.sent[$ - 2]);
		auto receipt = parseJSON(fixture.socket.sent[$ - 1]);
		assert(error["type"].str == "error" && error["tid"].integer == fixture.tid);
		assert(receipt["type"].str == "cydo/submission_rejected"
			&& receipt["correlation_id"].str == expectedNonce
			&& receipt["tid"].integer == fixture.tid
			&& receipt["kind"].str == "native_undo_refused"
			&& receipt["reason"].str == error["message"].str);
	}

	assertPairedRefusal(nonce);
	fixture.socket.sent = null;
	enum entryNonce = "00000000-0000-4000-8000-000000000009";
	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(fixture.tid, "new send during undo", entryNonce));
	assert(fixture.session.sendCalls == 0);
	assert(fixture.socket.sent.length == 2);
	assertPairedRefusal(entryNonce);
}

unittest
{
	// A tid supplied for a task that no longer exists — as opposed to the
	// create-path's omitted tid, covered by the create-validation-nonce
	// assertion — must still carry that tid back on the receipt.
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-browser-task-unavailable.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto missingTid = fixture.tid + 1;
	assert(missingTid !in fixture.app.tasks);
	auto message = testBrowserSubmission(missingTid, "message for a missing task",
		"00000000-0000-4000-8000-00000000000a");
	fixture.app.handleUserMessage(fixture.socket, message);

	assert(fixture.session.sendCalls == 0);
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(receipt.type == "cydo/submission_rejected"
		&& receipt.correlation_id == "00000000-0000-4000-8000-00000000000a"
		&& receipt.tid == missingTid
		&& receipt.kind == "task_unavailable");
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-browser-task-archiving.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].archiving = true;
	auto message = testBrowserSubmission(fixture.tid, "message during archiving",
		"00000000-0000-4000-8000-00000000000b");
	fixture.app.handleUserMessage(fixture.socket, message);

	assert(fixture.session.sendCalls == 0);
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(receipt.type == "cydo/submission_rejected"
		&& receipt.correlation_id == "00000000-0000-4000-8000-00000000000b"
		&& receipt.tid == fixture.tid
		&& receipt.kind == "task_archiving");
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-browser-receipt-routing.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto bystander = new SubmissionCaptureWebSocket();
	scope(exit) bystander.disconnect("test complete", DisconnectType.requested);
	fixture.app.clientHub.add(bystander);
	fixture.app.clientHub.subscribe(bystander, fixture.tid);
	fixture.app.tasks[fixture.tid].archiving = true;

	auto message = testBrowserSubmission(fixture.tid, "message during archiving",
		"00000000-0000-4000-8000-00000000000c");
	fixture.app.handleUserMessage(fixture.socket, message);

	assert(fixture.session.sendCalls == 0);
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(receipt.type == "cydo/submission_rejected"
		&& receipt.tid == fixture.tid
		&& receipt.correlation_id == "00000000-0000-4000-8000-00000000000c"
		&& receipt.kind == "task_archiving");
	assert(submissionRejectionCount(bystander.sent) == 1);
	assert(jsonParse!SubmissionRejectionProbe(bystander.sent[$ - 1]) == receipt);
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.config.system_keyword = "SYSTEM";
	fixture.app.config.workspaces = [WorkspaceConfig(name: "create", root: root)];
	fixture.app.taskDirTemplate = "{{ workspace_root }}/tasks/{{ tid }}";
	fixture.app.taskTypeCatalog = new TaskTypeCatalog(fixture.app.configDir, defs,
		buildPath(defs, "task-types.yaml"), (string name) => name == "claude");
	fixture.app.agentsByName["claude"] = new TestClaudePromptAgent;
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
			fixture.app.broadcastTaskUpdate(lookupTid);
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
				alive: false,
				workspace: task.workspace,
				projectPath: task.projectPath,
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
					alive: false,
					workspace: task.workspace,
					projectPath: task.projectPath,
				);
			return snapshots;
		},
	), new TreeTurns);
	fixture.app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(getTask: (int tid) => withTestProcessQueue(tid in fixture.app.tasks)));
	auto runner = new GatedSubmissionRunner(fixture.session, fixture.app, true);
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
		fixture.app.handleCreateTaskMsg(fixture.socket, message);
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
	fixture.app.handleCreateTaskMsg(fixture.socket,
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
	assertCreateValidationRejected(invalid, App.outsideWorkspaceReason);

	invalid = createMessage("invalid submission", "10000000-0000-4000-8000-000000000203");
	invalid.workspace = "";
	invalid.entry_point = "removed-entry-point";
	assertCreateValidationRejected(invalid, App.outsideWorkspaceReason);
	invalid.project_path = "";
	invalid.content = JSONFragment.init;
	assertCreateValidationRejected(invalid, App.outsideWorkspaceReason);

	invalid = createMessage("invalid draft", "10000000-0000-4000-8000-000000000204");
	auto outsideProject = TestDir("outside-project");
	mkdirRecurse(buildPath(outsideProject.path, ".cydo"));
	write(buildPath(outsideProject.path, ".cydo", "task-types.yaml"), "task_types: [");
	invalid.project_path = outsideProject.path;
	invalid.content = JSONFragment.init;
	assertCreateValidationRejected(invalid, App.outsideWorkspaceReason);

	auto systemEntryPoint = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath)
		.byName("internal");
	assert(systemEntryPoint !is null && systemEntryPoint.system);
	invalid = createMessage("invalid submission", "create-system-entry-point-nonce");
	invalid.entry_point = "internal";
	assertCreateValidationRejected(invalid, "Unknown entry point: internal");

	fixture.socket.sent = null;
	fixture.app.handleCreateTaskMsg(fixture.socket,
		createMessage("cancelled direct first message", "00000000-0000-4000-8000-000000000030"));
	assert(fixture.socket.sent.length > 0
		&& fixture.socket.sent[0].canFind(`"type":"task_created"`), "Text-only creation is synchronous");
	auto cancelledTid = latestTid();
	auto cancelled = &fixture.app.tasks[cancelledTid];
	drainNextTicks();
	assert(fixture.session.sendCalls == 1);
	fixture.app.resetHistoryWatermarkOnly(cancelledTid);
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
	fixture.app.handleCreateTaskMsg(fixture.socket,
		createMessage("rejected direct first message", "00000000-0000-4000-8000-000000000031"));
	auto rejectedTid = latestTid();
	fixture.app.clientHub.subscribe(fixture.socket, rejectedTid);
	auto rejected = &fixture.app.tasks[rejectedTid];
	auto rejectedCreationPublications = fixture.socket.sent.dup;
	assert(rejectedCreationPublications.length == 3
		&& jsonParse!TaskCreatedMessage(rejectedCreationPublications[0]).type == "task_created"
		&& jsonParse!FocusHintMessage(rejectedCreationPublications[1]).type == "focus_hint"
		&& jsonParse!TaskUpdatedMessage(rejectedCreationPublications[2]).type == "task_updated");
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
		&& !rejected.turns.turnOpen && rejected.lastSuggestions.items.length == 0
		&& fixture.titlePromptReads == 0 && fixture.socket.sent.length == 0
		&& fixture.submissionMessages.length == 0 && fixture.publicationOrder.length == 0);

	// An agent can reject its outstanding delivery before exit resets history.
	fixture.session.reject(1, "initial direct submission rejected");
	fixture.app.resetHistoryWatermarkOnly(rejectedTid);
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
	fixture.app.handleSetDraftMsg(fixture.socket, WsMessage(type: "set_draft",
		tid: rejectedTid,
		content: JSONFragment(toJson("rejected direct first message"))));
	assert(rejected.draft == "rejected direct first message"
		&& rowFor(rejectedTid).draft == "rejected direct first message");

	fixture.publicationOrder = null;
	fixture.submissionMessages = null;
	fixture.submissionTids = null;
	fixture.socket.sent = null;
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
	fixture.app.handleCreateTaskMsg(fixture.socket,
		createMessage("accepted direct first message", "00000000-0000-4000-8000-000000000032"));
	auto acceptedTid = latestTid();
	fixture.app.clientHub.subscribe(fixture.socket, acceptedTid);
	auto accepted = &fixture.app.tasks[acceptedTid];
	auto acceptedCreationPublications = fixture.socket.sent.dup;
	assert(acceptedCreationPublications.length == 3
		&& jsonParse!TaskCreatedMessage(acceptedCreationPublications[0]).type == "task_created"
		&& jsonParse!FocusHintMessage(acceptedCreationPublications[1]).type == "focus_hint"
		&& jsonParse!TaskUpdatedMessage(acceptedCreationPublications[2]).type == "task_updated");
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
		&& accepted.lastSuggestions.items.length == 0 && fixture.titlePromptReads == 0
		&& fixture.socket.sent.length == 0 && fixture.submissionMessages.length == 0
		&& fixture.publicationOrder.length == 0);
	fixture.session.accept(3, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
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
	fixture.app.handleCreateTaskMsg(fixture.socket,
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
	fixture.app.persistence.setDraft(browserTid, "browser worktree retry draft");
	fixture.app.clientHub.subscribe(fixture.socket, browserTid);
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
	auto disconnectingSocket = new SubmissionCaptureWebSocket();
	fixture.app.clientHub.add(disconnectingSocket);
	disconnectingSocket.handleDisconnect = (string reason, DisconnectType type) {
		fixture.app.onWebSocketDisconnected(disconnectingSocket, reason, type);
	};
	fixture.app.handleCreateTaskMsg(disconnectingSocket,
		createMessage("disconnected direct first message", "00000000-0000-4000-8000-000000000033"));
	auto disconnectingTid = latestTid();
	auto disconnecting = &fixture.app.tasks[disconnectingTid];
	drainNextTicks();
	assert(fixture.session.sendCalls == 9);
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
		fixture.app.handleCreateTaskMsg(fixture.socket,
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
			super(host);
		}

		override TaskSessionLaunch prepareTaskSessionLaunch(int tid, TaskAgent taskAgent,
			TaskTypeDef* typeDef)
		{
			++launchAttempts;
			throw new Exception(launchFailure);
		}
	}

	auto failingRunner = new FailingLaunchRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tid in fixture.app.tasks,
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
		resetHistoryWatermarkOnly: &fixture.app.resetHistoryWatermarkOnly,
		unsubscribeTaskHistorySubscribers: (int) {},
		emitTaskReload: (int) {},
	));
	fixture.app.taskSessionRunner = failingRunner;

	auto sendsBeforeLaunchFailures = fixture.session.sendCalls;
	void assertLaunchRejected(int tid, string correlationId, bool historyCancelled = false)
	{
		drainNextTicks();
		auto task = &fixture.app.tasks[tid];
		assert(task.status == TaskStatus.failed && rowFor(tid).resultText == launchFailure);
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
	fixture.app.handleCreateTaskMsg(fixture.socket,
		createMessage("atomic launch failure", "00000000-0000-4000-8000-000000000034"));
	assertLaunchRejected(latestTid(), "00000000-0000-4000-8000-000000000034");

	auto normalTid = fixture.app.createTask("create", projectPath, "claude", "isolated");
	fixture.app.tasks[normalTid].taskType = "direct_test";
	fixture.app.persistence.setTaskType(normalTid, "direct_test");
	fixture.app.clientHub.subscribe(fixture.socket, normalTid);
	fixture.socket.sent = null;
	enum normalLaunchNonce = "00000000-0000-4000-8000-000000000010";
	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(normalTid, "normal launch failure", normalLaunchNonce));
	assertLaunchRejected(normalTid, normalLaunchNonce, true);
	assert(failingRunner.launchAttempts == 2 && fixture.session.sendCalls == sendsBeforeLaunchFailures);

	assert(normalLaunchNonce !in fixture.app.tasks[normalTid].inFlightUiNonceLineage);

	fixture.app.taskSessionRunner = runner;
	fixture.app.config.default_agent = "test";
	fixture.app.config.workspaces[0].default_agent = "claude";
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
		auto tid = fixture.app.createUserTask(spec);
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
		auto tid = fixture.app.createUserTask(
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
		auto tid = fixture.app.createUserTask(spec);
		assert(fixture.app.tasks[tid].agentName == "test" && rowFor(tid).agentName == "test");
		auto beforeRejected = latestTid();
		type.agent = original;
		auto error = collectException(fixture.app.createUserTask(spec));
		assert(error !is null && error.msg.canFind("resolved to 'claude'"), error is null ? "" : error.msg);
		assert(latestTid() == beforeRejected);
	}
	auto gate = &fixture.app.config.workspaces[0].sandbox.allow_privileged_task_overrides;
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
		fixture.app.handleWsMessage(fixture.socket, toJson(create));
		auto tid = latestTid();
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
			content: JSONFragment(toJson("description"))));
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
		foreach (command; ["set_draft", "set_task_title", "set_agent_name", "set_entry_point", "set_task_overrides"])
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
		fixture.app.tasks[tid].agentName = "";
		expectResult(WsMessage(type: "set_entry_point", tid: tid, entry_point: ""),
			null, "Unknown entry point: ");
		expectResult(WsMessage(type: "set_agent_name", tid: tid, agent_name: ""),
			null, "Unknown agent: ");
		fixture.app.tasks[tid].status = TaskStatus.importable;
		foreach (command; ["set_draft", "set_task_title", "set_agent_name", "set_entry_point", "set_task_overrides", "set_task_type"])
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
	auto config = &fixture.app.config;
	auto settingsType = taskTypes.byName("direct_test");
	auto entryPoints = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath);
	auto dirs = fixture.app.taskTypeCatalog.promptSearchPath(projectPath);
	TaskSettingsDefaults defaultsFor(string agentName)
	{
		auto modelClass = resolveModelClass(settingsType.model_class, "create", agentName);
		return fixture.app.resolveTaskSettingsDefaults(*settingsType, entryPoints.byName("isolated").prompt_template,
			taskTypes.isInteractive(entryPoints, settingsType.name), "create", agentName,
			fixture.app.agentsByName.get(agentName, fixture.app.tryCreateConfiguredAppAgent(agentName)), modelClass, dirs);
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
	fixture.app.agentsByName["claude"].setModelAliases(config.agents["claude"].model_aliases);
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
		fixture.app.resolveSnapshotSettings(dirs)));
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
		auto entries = fixture.app.snapshotAgentEntries();
		auto copilot = entries.find!(agent => agent.name == "copilot");
		assert(copilot.length > 0 && !copilot[0].is_available);
	}

	auto agentEntries = fixture.app.snapshotAgentEntries();
	foreach (name, driver; ["claude": "claude", "copilot": "copilot", "test": "codex"])
	{
		auto configured = agentEntries.find!(agent => agent.name == name);
		assert(configured.length > 0 && configured[0].driver == driver);
		auto agent = configured[0];
		assert(agent.supports_effort == (driver != "copilot"));
		assert(agent.supports_live_model_change == (driver != "copilot"));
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
		assert(afterSwitch.system_prompt.outcome == TaskPromptOutcome.none && afterSwitch.system_prompt_template.isNull);
		assert(afterSwitch.first_message.text.canFind("later binding Blank prompt"));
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
		auto claude = fixture.app.agentsByName["claude"];
		config.agents.remove("claude");
		fixture.app.agentsByName.remove("claude");
		scope (exit)
		{
			config.agents["claude"] = claudeConfig;
			fixture.app.agentsByName["claude"] = claude;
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
	fixture.app.handleCreateTaskMsg(fixture.socket, inlineImageCreate);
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
	fixture.app.handleCreateTaskMsg(fixture.socket, draftImageCreate);
	drainNextTicks();
	auto draftImageRejection = assertBrowserRejection(fixture.socket, draftImageCreate.correlation_id, -1,
		BrowserSubmissionRejectionKind.attachment_rejected);
	assert(draftImageRejection["attachment"].integer == 0);
	assert(draftImageRejection["reason"].str == "draft images can only be sent in a message");
	assert(latestTid() == beforeAttachmentTid && fixture.app.tasks.length == beforeAttachmentTaskCount
		&& fixture.session.sendCalls == beforeAttachmentSends);

	{
		auto ep = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
		auto tid = fixture.app.createEntryPointTask("create", projectPath, "claude", ep);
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
		fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "first request", "10000000-0000-4000-8000-00000000020a"));
		drainNextTicks();
		assert(submissionRejectionCount(fixture.socket.sent) == 1);
		assert(fixture.socket.sent[$ - 1].canFind(gateKey));
		assert(task.status == TaskStatus.pending && rowFor(tid).status == TaskStatus.pending);
		assert(task.worktreeTid == 0 && !exists(path) && fixture.session.sendCalls == sends);
		assert(rowFor(tid).overrides == toJson(overrideRequest.overrides));

		overrideRequest.overrides = TaskOverrides.init;
		fixture.app.handleWsMessage(fixture.socket, toJson(overrideRequest));
		assert(task.overrides == TaskOverrides.init);
		fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "first request", "10000000-0000-4000-8000-00000000020b"));
		drainNextTicks();
		assert(task.worktreeTid == tid && rowFor(tid).worktreeTid == tid && exists(path));
		assert(fixture.session.sendCalls == sends + 1);
		fixture.session.accept(sends, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		*gate = SetInfo!bool(true);
	}

	{
		auto ep = fixture.app.taskTypeCatalog.getEntryPointsForProject(projectPath).byName("isolated");
		auto tid = fixture.app.createEntryPointTask("create", projectPath, "claude", ep);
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
		auto tid = fixture.app.createEntryPointTask("create", projectPath, "claude", ep);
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
		app.taskSessionRunner = new GatedSubmissionRunner(fixture.session, app, true);
		scope (exit) app.taskSessionRunner = runner;
		auto previousWorkflow = app.workflowTools;
		scope (exit) app.workflowTools = previousWorkflow;
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: (int tid) => tid in app.tasks,
			shuttingDown: () => false,
		));
		auto previousSuggestions = app.config.suggestions;
		scope (exit) app.config.suggestions = previousSuggestions;
		app.config.suggestions = false;
		auto tid = app.createTask("create", projectPath, "claude");
		auto task = &app.tasks[tid];
		task.agentSessionId = "resumable-session";
		task.status = TaskStatus.completed;
		app.persistence.setStatus(tid, cast(string) task.status);

		auto request = toJson(WsMessage(type: "resume", tid: tid));
		app.handleWsMessage(fixture.socket, request);
		app.handleWsMessage(fixture.socket, request);
		assert(task.status == TaskStatus.alive && !app.taskAlive(tid));
		drainNextTicks();
		assert(app.taskAlive(tid) && task.status == TaskStatus.alive && rowFor(tid).status == TaskStatus.alive);

		app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int tid) => tid in app.tasks,
			shuttingDown: () => true,
		));
		auto stoppedTid = app.createTask("create", projectPath, "claude");
		auto stopped = &app.tasks[stoppedTid];
		stopped.agentSessionId = "session-before-shutdown";
		stopped.status = TaskStatus.completed;
		app.persistence.setStatus(stoppedTid, cast(string) stopped.status);

		app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "resume", tid: stoppedTid)));
		assert(stopped.status == TaskStatus.alive && !app.taskAlive(stoppedTid));
		drainNextTicks();
		assert(stopped.status == TaskStatus.waiting && rowFor(stoppedTid).status == TaskStatus.waiting);
		assert(!stopped.processQueue.alivePending && !stopped.processQueue.deadPending && !app.taskAlive(stoppedTid));
	}

	{
		auto app = fixture.app;
		auto blockedLaunchRunner = new FailingLaunchRunner(TaskSessionRunnerHost(
			getTask: (int tid) => tid in app.tasks,
			taskAgent: &app.taskAgent,
			currentConfig: () => &app.config,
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
			auto socket = new SubmissionCaptureWebSocket((string payload) {
				if (launchPath == LaunchPath.createWithContent && payload.canFind(`"type":"task_created"`))
					*gate = SetInfo!bool(false);
			});
			socket.handleDisconnect = (string reason, DisconnectType type) {
				app.onWebSocketDisconnected(socket, reason, type);
			};
			app.clientHub.add(socket);
			scope (exit) socket.disconnect("test complete", DisconnectType.requested);
			int tid;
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
				tid = app.createEntryPointTask("create", projectPath, "claude", ep);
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
					app.handleWsMessage(socket, toJson(WsMessage(type: "resume", tid: tid)));
				else
					app.handleWsMessage(socket, toJson(testBrowserSubmission(tid, "first request", "10000000-0000-4000-8000-000000000210")));
			}

			drainNextTicks();
			auto task = &app.tasks[tid];
			auto expectedStatus = launchPath == LaunchPath.resume ? TaskStatus.completed : TaskStatus.pending;
			assert(task.status == expectedStatus && rowFor(tid).status == expectedStatus);
			assert(task.worktreeTid == 0 && rowFor(tid).worktreeTid == 0
				&& blockedLaunchRunner.launchAttempts == 0);
			assert(!task.processQueue.alivePending && !task.processQueue.deadPending && rowFor(tid).overrides == toJson(overrides));
			if (launchPath == LaunchPath.resume)
				assert(task.history.lastEventContents().canFind(taskOverrideLabel(field)) && task.history.lastEventContents().canFind(gateKey));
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
		auto parentTid = app.createEntryPointTask("create", projectPath, "claude", ep);
		auto workflow = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			taskCreationRefusal: &app.taskCreationRefusal,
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
			resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent) {
				return resolveTaskAgentPolicy(app.config, type, workspace).typeAgent(agent);
			},
			taskProducesCommitOutput: (string project, string taskType) => false,
			outputPath: (const TaskData* task) => app.taskPathResolver.outputPath(task),
			taskSystemPromptForMessage: &app.taskSystemPromptForMessage,
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars, string bodyVar) => "",
			systemKeyword: () => "SYSTEM",
			broadcastTaskCreated: (TaskCreatedMessage message) {},
			broadcastTaskUpdate: &app.broadcastTaskUpdate,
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
			auto configured = app.config.workspaces;
			scope (exit) app.config.workspaces = configured;
			app.config.workspaces = [WorkspaceConfig(name: "create", root: home)];
			auto previousTid = latestTid();
			auto reason = app.taskCreationRefusal("create", projectPath);
			assert(reason.length > 0);
			auto refused = workflow.handleCreateTask(parentTid.to!string, enricher, 0,
				"Child title", "direct_test", assignment);
			assert(refused.prepare is null && refused.error.isError && refused.error.text.canFind(reason));
			string singletonError;
			app.singletonForTask(parentTid, "internal").then((int) {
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
		auto synchronous = collectException(fixture.app.handleCreateTaskMsg(fixture.socket,
			createMessage("cannot insert text task", "00000000-0000-4000-8000-00000000005c")));
		assert(synchronous !is null && synchronous.msg.canFind(insertFailure));
		assert(fixture.socket.sent.length == 0 && latestTid() == previousTid
			&& fixture.app.tasks.length == taskCount && fixture.session.sendCalls == sends);
	}

	// An unborn repository cannot supply the HEAD required by git worktree add.
	auto unbornProject = buildPath(root, "unborn");
	mkdirRecurse(unbornProject);
	initTestRepo(gitEnv, unbornProject);

	{
		import std.exception : collectException;

		auto ep = fixture.app.taskTypeCatalog.getEntryPointsForProject(unbornProject).byName("isolated");
		auto tid = fixture.app.createEntryPointTask("create", unbornProject, "claude", ep);
		auto task = &fixture.app.tasks[tid];
		fixture.app.clientHub.subscribe(fixture.socket, tid);
		fixture.socket.sent = null;
		auto sends = fixture.session.sendCalls;
		auto launches = launchCount;
		auto text = testBrowserSubmission(tid, "text to unborn repo", "00000000-0000-4000-8000-00000000005e");
		auto synchronous = collectException(fixture.app.handleUserMessage(fixture.socket, text));
		assert(synchronous !is null && synchronous.msg.canFind("Failed to create required worktree"));
		assert(text.correlation_id !in task.inFlightUiNonceLineage);
		assert(fixture.socket.sent.length == 0 && task.history.length == 0);
		assert(task.worktreeTid == 0 && task.status == TaskStatus.pending
			&& launchCount == launches && fixture.session.sendCalls == sends);
	}

	auto caller = &fixture.app.tasks[fixture.tid];
	caller.workspace = "create";
	caller.projectPath = unbornProject;
	caller.taskType = "direct_test";
	fixture.app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		validateContinuationLaunch: &fixture.app.validateContinuationLaunch,
		validateStoredTemplateOverrides: &fixture.app.validateStoredTemplateOverrides,
		getTask: (int tid) => withTestProcessQueue(tid in fixture.app.tasks),
		taskTypesForProject: &fixture.app.taskTypeCatalog.getTaskTypesForProject,
		entryPointsForProject: &fixture.app.taskTypeCatalog.getEntryPointsForProject,
		readPromptFile: &fixture.app.readPromptFile,
		createUserTask: &fixture.app.createUserTask,
		startUserTask: &fixture.app.startUserTask,
	));
	auto previousTid = latestTid();
	auto sendsBeforePreparationFailure = fixture.session.sendCalls;
	McpResult[] toolResults;
	fixture.app.dispatchTool("CreateTask", format!"%d"(fixture.tid), "create-task-call",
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

// Regression: a rejected initial Codex turn/start can settle before a later
// process-exit callback observes the same task.
@("Kill after process reap leaves exit classification and the Kill control unchanged")
unittest
{
	testSubmissionThroughExit("kill during reap drain");
	testSubmissionThroughExit("kill during failed startup drain");
}

unittest
{
	foreach (scenario; ["queued sends during startup failure", "initial wake superseded", "atomic create then end", "first message then end", "send then delete", "stale tab", "same nonce after exit", "carried submission ends",
		"terminal mailbox wake", "yield retry wake", "unrelated history reset",
		"manual resume first", "manual resume loses workspace", "manual resume second", "manual resume after drain",
		"pre-exit wake after reset", "same tick", "two stale sends", "kill after send",
		"kill before send", "send before end", "healthy send", "live subtask steering", "undo before exit",
		"reopen finished subtask by message", "reopen finished subtask interactive", "reopen finished subtask via Resume",
		"reopen failed subtask by message",
		"transport closed", "transport closes after wake", "transport closes after wake with reset",
		"transport exits between grants", "transport late third send",
		"transport closes after wake and queues a late send", "retry genuine delivery failure",
		"crash supersedes send", "restart nudge", "shutdown wake",
		"question during auto-end", "question during auto-end then crash", "question during consumer auto-end",
		"question during failed consumer auto-end", "mailbox rejected after exit"])
		testSubmissionThroughExit(scenario);
	foreach (scenario; ["kill-reload-wire", "end-reload-wire", "pending-successor-kill-wire"])
		testSubmissionThroughExit(scenario);
}

@("refusing mailbox delivery parks the batch while a browser claim is pending")
unittest { testSubmissionThroughExit("refused overlapping mailbox delivery"); }

@("refusing mailbox delivery parks the batch while a top-level session stays open")
unittest { testSubmissionThroughExit("refused top-level mailbox delivery"); }

@("refusing mailbox delivery parks the batch while the idle awaited child closes")
unittest { testSubmissionThroughExit("refused awaited mailbox delivery"); }

@("refusing a follow-up closes the idle session and preserves the completed child")
unittest { testSubmissionThroughExit("refused completed child follow-up"); }

@("End returns a pending mailbox delivery for the replacement session")
unittest { testSubmissionThroughExit("mailbox rejected before exit"); }

@("refusing the initial message closes the idle failed session")
unittest { testSubmissionThroughExit("initial rejection"); }

@("a pending browser message holds an Ask until the message is refused")
unittest { testSubmissionThroughExit("browser refusal pumps Ask"); }

@("a mailbox Ask is presented before its barrier releases the turn result")
unittest { testSubmissionThroughExit("answer reminder after receipt barrier"); }

@("an accepted standalone answer reminder preserves the report")
unittest { testSubmissionThroughExit("accepted answer reminder"); }

@("refusing an answer reminder advances to the next reminder and then closes")
unittest { testSubmissionThroughExit("refused answer reminders"); }

@("a missing answer reminder template settles and closes the awaited child")
unittest { testSubmissionThroughExit("missing answer reminder template"); }

@("a refused answer reminder waits for a pending browser message to settle")
unittest { testSubmissionThroughExit("answer reminder with pending browser message"); }

@("an empty mailbox at wake grant yields and closes the idle awaited child")
unittest { testSubmissionThroughExit("empty mailbox at grant"); }

@("Copilot Ask after auto-end waits for the replacement session")
unittest
{
	testSubmissionThroughExit("copilot ask during shutdown");
}

@("Consumer auto-end fails a queued Ask and delivers the queued batch after exit")
unittest
{
	testSubmissionThroughExit("question and batch during consumer auto-end");
}

@("Ordinary Codex exits keep their launch classification independently of status")
unittest
{
	foreach (scenario; ["ordinary status 1", "ordinary status 143", "bare status 143",
		"ordinary 143 during startup"])
		testSubmissionThroughExit(scenario);
}

@("A Codex startup wait notice cannot classify an ordinary exit as a missing executable")
unittest
{
	testSubmissionThroughExit("startup notice only");
}

@("every App sender carries its turn purpose")
unittest
{
	foreach (sender; ["approve retry", "compaction", "background", "browser before yield",
		"browser after yield", "gate retry"])
		testSubmissionThroughExit("purpose: " ~ sender);
}

@("held End gate refused by native undo")
unittest { testSubmissionThroughExit("held End gate refused by native undo"); }

@("held End gate history cancellation closes the writable owner without rechecking")
unittest { testSubmissionThroughExit("held End gate history cancelled after send"); }

@("held End gate native undo refusal closes even after undo becomes idle")
unittest { testSubmissionThroughExit("held End gate refused before undo becomes idle"); }

@("held End during native undo")
unittest { testSubmissionThroughExit("held End gate during native undo"); }

@("held End gate retry refused")
unittest { testSubmissionThroughExit("held End gate retry refused"); }

@("shutdown cancels a queued End gate without failing the task")
unittest { testSubmissionThroughExit("held End gate queued at shutdown"); }

@("End now cancels an End gate before its queued wake grant")
unittest { testSubmissionThroughExit("held End gate cancelled by End now"); }

@("a refused End gate closes despite an accepted browser follow-up")
unittest { testSubmissionThroughExit("held End gate refusal with follow-up"); }

@("transport loss cancels a queued End gate and preserves the browser wake")
unittest { testSubmissionThroughExit("held End gate queued at transport loss"); }

@("a late End gate receipt leaves the replacement session alone")
unittest { testSubmissionThroughExit("held End gate late receipt after transport loss"); }

@("held End gate turn")
unittest { testSubmissionThroughExit("held End gate turn"); }

@("held End during turn")
unittest { testSubmissionThroughExit("held End during turn"); }

@("held End during turn with question")
unittest { testSubmissionThroughExit("held End during turn with question"); }

@("held End idle with question")
unittest { testSubmissionThroughExit("held End idle with question"); }

@("held End idle with two questions")
unittest { testSubmissionThroughExit("held End idle with two questions"); }

@("held End with refused browser claim")
unittest { testSubmissionThroughExit("held End with refused browser claim"); }

@("held End with refused delivery")
unittest { testSubmissionThroughExit("held End with refused delivery"); }

@("held End keeps its user intent after a terminal mailbox refusal")
unittest { testSubmissionThroughExit("held End with refused terminal delivery"); }

@("held End with rejected wake")
unittest { testSubmissionThroughExit("held End with rejected wake"); }

@("End now cancels a browser submission waiting for its wake grant")
unittest { testSubmissionThroughExit("held End with queued browser wake"); }

@("held End from two tabs")
unittest { testSubmissionThroughExit("held End from two tabs"); }

@("held End with background already reminded")
unittest { testSubmissionThroughExit("held End with background already reminded"); }

@("held End with new background work")
unittest { testSubmissionThroughExit("held End with new background work"); }

@("held End with accepted browser claim")
unittest { testSubmissionThroughExit("held End with accepted browser claim"); }

@("held End with background and question")
unittest { testSubmissionThroughExit("held End with background and question"); }

@("held End during shutdown")
unittest { testSubmissionThroughExit("held End during shutdown"); }

@("Already-ending duplicate must preserve the queued successor")
unittest
{
	testSubmissionThroughExit("held End with successor control");
	testSubmissionThroughExit("held End with successor duplicate");
}

@("held End already ending")
unittest { testSubmissionThroughExit("held End already ending"); }

@("a user message extends a held End through its result")
unittest { testSubmissionThroughExit("held End extended by browser message"); }

@("held End with pending continuation")
unittest { testSubmissionThroughExit("held End with pending continuation"); }

@("held End overtaken by exit")
unittest { testSubmissionThroughExit("held End overtaken by exit"); }

version (unittest) private void testSubmissionThroughExit(string scenario)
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
	bool heldEndGate = scenario.startsWith("held End gate");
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
	if (senderPurpose || heldEnd)
	{
		mkdirRecurse(buildPath(defs, "system_prompts"));
		write(buildPath(defs, "system_prompts", "role.md"), "Task role");
		write(buildPath(defs, "system_prompts", "master.md"), "{{role_prompt}}");
		write(buildPath(defs, "prompts", "approve_and_retry.md"), "Retry {{tool_name}}");
		write(buildPath(defs, "prompts", "background_work_reminder.md"), "{{background_work}}");
	}
	mkdirRecurse(buildPath(defs, "gates"));
	write(buildPath(defs, "gates", "missing_outputs.md"), "{{missing_outputs}}\n");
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.config.system_keyword = "SYSTEM";
	fixture.app.config.workspaces = [WorkspaceConfig(name: "test", root: root)];
	fixture.app.taskDirTemplate = "{{ workspace_root }}/tasks/{{ tid }}";
	fixture.app.taskTypeCatalog = new TaskTypeCatalog(fixture.app.configDir, defs,
		buildPath(defs, "task-types.yaml"), (string name) => name == "codex" || name == "copilot");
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
			if (questionAutoEnd)
				fixture.app.workflowTools.onTaskTerminal(tid);
			if (scenario == "terminal mailbox wake" || scenario.startsWith("mailbox rejected"))
			{
				++terminalWakes;
				fixture.app.workflowTools.pump(tid);
			}
		},
		publishSnapshot: (int tid) {
			fixture.app.broadcastTaskUpdate(tid);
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
	fixture.app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		appendAndBroadcastRecoveryDeliveryDiagnostic: (int tid, string subject, string body) {
			recoveryDiagnostics ~= subject ~ ": " ~ body;
		},
		taskAlive: (int tid) => fixture.app.taskSessionRunner.sessionForTask(tid) !is null,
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
		tasksShareWorkspace: (int a, int b) => true,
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
		broadcastTaskUpdate: (int tid) {},
		systemKeyword: () => "SYSTEM",
		buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
			string[string] vars, string bodyVar) => "",
		sendTaskMessage: (int tid, AgentSession target, TurnClaim claim,
			const(ContentBlock)[] blocks, const(ContentBlock)[] broadcastContent, string meta, string nonce, void delegate(TaskData*) commit) =>
			fixture.app.sendTaskMessage(tid, target, claim, blocks, broadcastContent, meta, nonce, acceptedSubmissionMutation: commit),
		settleClaim: (int tid, TurnClaim claim, SubmissionOutcome outcome) =>
			fixture.app.taskSessionRunner.settleClaim(tid, claim, outcome),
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
	fixture.app.agentsByName[agentName] = agent;
	fixture.app.config.agents[agentName] = fixture.app.config.agents["test"];
	string[] launchDiagnostics;
	string launchDiagnosticBody;
	auto runner = new PreparedSubmissionExitRunner(root, TaskSessionRunnerHost(
		getTask: (int tid) {
			auto task = tid in fixture.app.tasks;
			return task is null ? null : task;
		},
		agentForTask: (int tid) => cast(Agent) agent,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		setAgentSessionId: (int tid, string sessionId) {},
		startJsonlWatch: (int tid) {},
		broadcastHistoryOperations: (int tid) {},
		broadcastTask: (int tid, TranslatedEvent event) {
			if (noticeOnly)
				fixture.app.clientHub.sendTo(fixture.socket, Data(event.translated.representation));
		},
		publishTaskSnapshot: (int tid) {
			fixture.app.broadcastTaskUpdate(tid);
		},
		pump: (int tid) => fixture.app.workflowTools.pump(tid),
		hasLiveBatchOwner: (int tid) => ((gatePurpose || liveSubtaskSteering) && fixture.app.workflowTools.hasLiveBatchOwner(tid))
			|| scenario == "yield retry wake" || consumerAutoEnd || answerReminder
			|| emptyMailboxAtGrant || awaitedDeliveryRefusal,
		checkOutputGate: (int tid) =>
			YieldGateFinding(YieldGate.outputs, missingOutputs ? "missing output" : null),
		currentConfig: () => &fixture.app.config,
		taskDir: (const TaskData* task) => fixture.app.taskPathResolver.taskDir(task),
		resolveSharedTmpPath: (int tid) => buildPath(root, "shared-tmp"),
		evaluateDiskUsage: (int tid) {
			++diskScans;
			return mootGateRefusal
				? reject!DiskEvaluation(new Exception("Unexpected disk scan after moot End gate refusal"))
				: resolve(DiskEvaluation.init);
		},
		checkWorktreeBranchGate: (int tid) {
			++branchProbes;
			return fixture.app.checkWorktreeBranchGate(tid);
		},
		markYieldGateNagged: &fixture.app.markYieldGateNagged,
		requestYieldGateRetry: (int tid, YieldGateFinding finding) {
			++yieldWakes;
			fixture.app.requestYieldGateRetry(tid, finding);
		},
		hasPendingChildQuestion: &fixture.app.workflowTools.hasPendingChildQuestion,
		failPresentedChildQuestions: &fixture.app.workflowTools.failPresentedChildQuestions,
		persistYieldedOutcome: &fixture.app.persistence.setYieldedOutcome,
		finalizeCompletedSubTask: &fixture.app.workflowTools.finalizeCompletedSubTask,
		sendPendingChildAnswerReminder: (int tid, AgentSession target) =>
			(answerReminder || heldEnd) && fixture.app.workflowTools.sendPendingChildAnswerReminder(tid, target),
		sendBackgroundWorkReminder: &fixture.app.sendBackgroundWorkReminder,
		onTaskTurnCompletedAlive: (int tid) {
			++completedTurns;
			if (completionScenario)
				fixture.app.onTaskTurnCompletedAlive(tid);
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
		sendSystemRestartNudge: (int tid, AgentSession target, TurnClaim claim, bool retry) {
			++restartNudges;
			return fixture.app.sendTaskMessage(tid, target, claim, [ContentBlock("text", "restart nudge")]);
		},
		resetHistoryWatermarkOnly: (int tid) {
			fixture.app.tasks[tid].history.reset(Watermark.none());
			return false;
		},
		resetHistoryWatermarkAfterExit: (int tid) {
			fixture.app.tasks[tid].history.reload(Watermark.none());
			historyReset = true;
			return false;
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
		emitTaskReload: (int tid) {
			if (checkWireOrder)
				fixture.app.emitTaskReload(tid);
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

		unsubscribeTaskHistorySubscribers: (int tid) {},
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
	fixture.app.handleCreateTaskMsg(fixture.socket, message);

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
			fixture.app.handleUserMessage(fixture.socket,
				testBrowserSubmission(createdTid, "first Codex message", "00000000-0000-4000-8000-000000000102"));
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
		assert(task.status == TaskStatus.completed);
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
		&& task.status == TaskStatus.active);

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
		runner.killTask(createdTid);
		assert(!exiting.canKill && exiting.stops == 0 && !task.wasKilledByUser && !task.sessionKilled);
		exiting.deliverServerExit(7);
		drainNextTicks();
		assert(task.status == TaskStatus.failed);
		if (scenario == "kill during failed startup drain")
			assert(launchDiagnostics == ["Failed to resume session"]
				&& launchDiagnosticBody.canFind("CYDO_CODEX_BIN"));
		else
			assert(launchDiagnostics.length == 0 && task.error == "Process exited unexpectedly");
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
		assert(launchDiagnostics.length == 0 && task.history.lineage == originalLineage);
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
				old.outputHandler_(TranslatedEvent(
					`{"type":"turn/result","subtype":"success","result":"finished"}`, null));
				drainNextTicks();
			}
			void accept(size_t index)
			{
				old.accept(index, AgentSubmissionReceipt.appServerAccepted);
				drainNextTicks();
			}
			void question(string text, bool presented = true)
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
			size_t heldSnapshots()
			{
				return fixture.socket.sent.count!(frame =>
					jsonParse!TestPublicationProbe(frame).type == "task_updated"
					&& jsonParse!TaskUpdatedMessage(frame).task.end_requested);
			}

			switch (scenario)
			{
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
					task.beginConfirmedNativeUndo();
					while (task.processQueue.alivePending)
						drainSubmissionTick();
					assertHeld();
					assert(task.turns.busy && old.sendCalls == 1 && runner.canWrite(createdTid, old));
					task.clearNativeUndoRefusalBeforeDispatch();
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
				task.beginConfirmedNativeUndo();
				drainNextTicks();
				assert(old.sendCalls == 1 && task.status != TaskStatus.failed && task.error.length == 0);
				assert(!task.history.lastEventContents().canFind("Failed to request missing outputs"));
				assertClose();
				break;
			case "held End gate during native undo":
				result();
				task.beginConfirmedNativeUndo();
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
				auto other = new SubmissionCaptureWebSocket;
				scope (exit) other.disconnect("test complete", DisconnectType.requested);
				app.handleWsMessage(other, wire);
				assert(task.processQueue.deadPending);
				// Wake rejection reports immediately when the queued grant is consumed.
				while (task.processQueue.alivePending)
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
				auto other = new SubmissionCaptureWebSocket;
				scope (exit) other.disconnect("test complete", DisconnectType.requested);
				app.handleWsMessage(other, wire);
				assert(task.processQueue.deadPending);
				assertClose();
				end();
				drainNextTicks();
				assert(old.closes == 1 && old.sendCalls == 2);
				assert(submissionRejectionCount(fixture.socket.sent) == 0);
				accept(1); // A late driver receipt cannot revive the cancelled submission.
				assertBrowserRejection(fixture.socket, nonce, createdTid, BrowserSubmissionRejectionKind.session_ended);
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
				assert(submissionRejectionCount(fixture.socket.sent) == 0,
					"Duplicate End cancelled a submission queued behind the existing Dead");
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
				app.handleApproveRetryMsg(fixture.socket, WsMessage(tid: createdTid,
					content: JSONFragment(`{"tool_name":"Bash","input":{"command":"pwd"}}`)));
				break;
			case "purpose: compaction":
				assert(app.maybeSendCompactionReminderSteering(createdTid));
				expected = "main report";
				break;
			case "purpose: background":
				app.sendBackgroundWorkReminder(createdTid, old, [BackgroundWork("test", "build")]);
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
				app.requestYieldGateRetry(createdTid, YieldGateFinding(YieldGate.outputs, "missing report"));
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
		if (scenario == "cancelled delivery during observed work")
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
			assert(backend.hasRestoredWork(createdTid));
			assert(task.turns.turnOpen && task.status == TaskStatus.completed);
			fixture.socket.sent = null;
			old.deliverServerExit(0);
			drainNextTicks();
			assert(fixture.socket.sent.any!(frame =>
				jsonParse!TestPublicationProbe(frame).type == "task_updated"
					&& jsonParse!TaskUpdatedMessage(frame).task.tid == createdTid
					&& !jsonParse!TaskUpdatedMessage(frame).task.isProcessing));
			assert(latestSession !is old,
				"Cancelled delivery left its batch parked after Dead without waking the next session");
			assert(latestSession.sendCalls == 1);
			assert(latestSession.contents[0][0].text.canFind("batch payload"));
			latestSession.accept(0, AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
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
			assert(backend.hasRestoredWork(createdTid) && app.persistence.loadTaskDeps().length == 1);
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
			auto sender = new SubmissionCaptureWebSocket;
			fixture.app.clientHub.add(sender);
			scope (exit) {
				fixture.app.clientHub.remove(sender);
				sender.disconnect("probe complete", DisconnectType.requested);
			}
			enum nonce = "00000000-0000-4000-8000-000000000105";
			auto request = WsMessage(tid: createdTid);
			if (scenario == "pending-successor-kill-wire")
				task.relationType = "subtask";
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
				fixture.app.handleKillMsg(request);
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
				assert(!answer.isError && answer.text.jsonParse!AnswerResult.message == "first answer");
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
					&& secondAnswer.text.jsonParse!AnswerResult.message == "fresh-session answer");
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
		auto tab = new SubmissionCaptureWebSocket;
		fixture.app.clientHub.add(tab);
		scope(exit)
		{
			fixture.app.clientHub.remove(tab);
			tab.disconnect("test complete", DisconnectType.requested);
		}
		auto request = WsMessage(tid: createdTid);
		void submit(string nonce = "00000000-0000-4000-8000-000000000106")
		{
			fixture.app.handleUserMessage(tab, testBrowserSubmission(createdTid, "stale tab prompt", nonce));
		}
		void resume()
		{
			old.alive_ = false;
			task.agentSessionId = "retired-owner-session";
			fixture.app.config.suggestions = false;
			fixture.app.handleResumeMsg(fixture.socket, request);
			assert(task.processQueue.alivePending);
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
				fixture.app.config.suggestions = false;
				fixture.app.handleResumeMsg(fixture.socket, request);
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
			fixture.app.handleKillMsg(request);
		}
		else if (scenario != "crash supersedes send" && scenario != "shutdown wake"
			&& scenario != "undo before exit")
			fixture.app.taskSessionRunner.endTask(createdTid);

		if (scenario == "manual resume loses workspace")
		{
			resume();
			assert(task.processQueue.deadPending && task.processQueue.alivePending);
			fixture.app.config.workspaces = [];
			assert(fixture.app.taskLaunchRefusal(*task) !is null);
			auto replyStart = fixture.socket.sent.length;
			old.deliverServerExit(0);
			drainNextTicks();
			assert(launchDiagnostics == ["Failed to resume session"]
				&& launchDiagnosticBody.canFind("unknown workspace 'test'"));
			assert(task.status == TaskStatus.failed && runner.sessionForTask(createdTid) is null);
			assert(latestSession is old);
			assert(fixture.socket.state == ConnectionState.connected);
			assert(!fixture.socket.sent[replyStart .. $].canFind!(frame =>
				jsonParse!TestPublicationProbe(frame).type == "error"));
			return;
		}
		if (scenario == "manual resume first")
			resume();
		if (scenario == "stale tab")
			drainNextTicks();
		if (scenario == "undo before exit")
		{
			// The mutation owns the new lineage and settles it at the Dead grant.
			task.undoStopInProgress = true;
			runner.requestDead(createdTid, {
				task.history.reset(Watermark.none());
				fixture.app.emitTaskReload(createdTid, TaskReloadReason.undo);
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
			fixture.app.handleKillMsg(request);
		bool reset = scenario.canFind("reset") || scenario == "undo before exit";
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
			&& scenario != "undo before exit")
			assert(old.closes == 1);
		if (scenario != "crash supersedes send")
			assert(task.processQueue.deadPending);
		auto status = scenario == "crash supersedes send" ? 1
			: scenario.canFind("kill") ? 143 : 0;
		old.deliverServerExit(status);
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
		if (scenario != "undo before exit")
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
				assert(!fixture.app.workflowTools.hasRestoredWork(createdTid));
			}
			if (mailboxRetry)
			{
				assert(latestSession.correlations == ["batch:1"]);
				assert(task.turns.turnOpen && !fixture.app.workflowTools.hasRestoredWork(createdTid));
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

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-rejected-newer.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";

	foreach (index, nonce; ["queue-one-nonce", "queue-two-nonce",
		"queue-three-nonce"])
	{
		fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
			[ContentBlock("text", "accepted queue message " ~ nonce)], null, null,
			nonce).ignoreResult();
		fixture.session.accept(index, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
	}
	assert(td.nativeSubmissionCount == 3 && td.pendingSubmissions == [
		PendingSubmission("accepted queue message queue-one-nonce",
			fixture.session.nativeSubmissionUuids[0]),
		PendingSubmission("accepted queue message queue-two-nonce",
			fixture.session.nativeSubmissionUuids[1]),
		PendingSubmission("accepted queue message queue-three-nonce",
			fixture.session.nativeSubmissionUuids[2]),
	]);

	auto pendingSubmissions = td.pendingSubmissions.dup;
	auto nativeSubmissionCount = td.nativeSubmissionCount;
	auto historyGeneration = td.history.generation;
	string[] historyPrefix;
	foreach (index; 0 .. td.history.length)
		historyPrefix ~= cast(string) td.history.opIndex(index).toGC().as!string;

	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"rejected newer message", "00000000-0000-4000-8000-000000000011"));
	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"unrelated pending message", "00000000-0000-4000-8000-000000000012"));
	drainNextTicks();
	assert(fixture.session.sendCalls == 5);
	assert(("00000000-0000-4000-8000-000000000011" in td.inFlightUiNonceLineage) !is null
		&& ("00000000-0000-4000-8000-000000000012" in td.inFlightUiNonceLineage) !is null);

	fixture.session.reject(3, "newer submission rejected");
	drainNextTicks();
	assert(td.pendingSubmissions == pendingSubmissions);
	assert(td.nativeSubmissionCount == nativeSubmissionCount + 1);
	assert(td.history.generation == historyGeneration
		&& td.history.length == historyPrefix.length + 1);
	foreach (index; 0 .. historyPrefix.length)
		assert(cast(string) td.history.opIndex(index).toGC().as!string == historyPrefix[index]);
	auto storedEvent = jsonParse!TestPublicationProbe(td.history.lastEventContents()).event;
	auto diagnostic = jsonParse!TestDiagnosticProbe(storedEvent.json);
	assert(diagnostic.type == "cydo/task_diagnostic"
		&& diagnostic.subject == "Failed to submit message"
		&& diagnostic.body == "newer submission rejected");
	assert(("00000000-0000-4000-8000-000000000011" in td.inFlightUiNonceLineage) is null);
	assert(("00000000-0000-4000-8000-000000000011" in td.recentNonces) is null);
	assert(("00000000-0000-4000-8000-000000000012" in td.inFlightUiNonceLineage) !is null);

	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"rejected newer message", "00000000-0000-4000-8000-000000000011"));
	drainNextTicks();
	assert(fixture.session.sendCalls == 6 && fixture.session.gates.length == 6);
	assert(("00000000-0000-4000-8000-000000000011" in td.inFlightUiNonceLineage) !is null);
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-local-receipt-echoes.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "first local prompt")], null, null,
		"first-local-nonce").ignoreResult();
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "[SYSTEM: internal reminder]")]).ignoreResult();
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "second local prompt")], null, null,
		"second-local-nonce").ignoreResult();
	assert(fixture.session.sendCalls == 3);

	foreach (index; 0 .. fixture.session.gates.length)
	{
		fixture.session.accept(index, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
	}
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 3);
	assert(fixture.session.nativeSubmissionUuids.length == 3);
	assert(fixture.submissionMessages.length == 3);
	foreach (payload; fixture.submissionMessages)
		assert(!jsonParse!UnconfirmedUserEventEnvelope(payload).agent_acked);

	auto first = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("first local prompt", null,
			fixture.session.nativeSubmissionUuids[0]));
	assert(testUserCorrelation(first.currentEvent) == "first-local-nonce");
	auto system = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("[SYSTEM: internal reminder]", null,
			fixture.session.nativeSubmissionUuids[1]));
	assert(testUserCorrelation(system.currentEvent).length == 0);
	auto second = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("second local prompt", null,
			fixture.session.nativeSubmissionUuids[2]));
	assert(testUserCorrelation(second.currentEvent) == "second-local-nonce");
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 3);
	foreach (uuid; fixture.session.nativeSubmissionUuids)
		assert(fixture.app.tasks[fixture.tid].nativeSubmission(uuid).stdoutSeen);
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-server-receipt-echoes.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "test";
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "first app-server prompt")], null, null,
		"first-app-server-nonce").ignoreResult();
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "second app-server prompt")], null, null,
		"second-app-server-nonce").ignoreResult();
	drainNextTicks();
	assert(fixture.session.sendCalls == 2);

	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	fixture.session.accept(1, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);
	assertThrown!AssertError(fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("unknown app-server prompt", "unknown-nonce")));
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);

	auto second = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("second app-server prompt",
			"second-app-server-nonce"));
	assert(testUserCorrelation(second.currentEvent) == "second-app-server-nonce");
	auto first = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("first app-server prompt",
			"first-app-server-nonce"));
	assert(testUserCorrelation(first.currentEvent) == "first-app-server-nonce");
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);
	assertThrown!AssertError(fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("second app-server prompt",
			"second-app-server-nonce")));
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-replay-app-server-receipt.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "test";
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "receipt prompt")], null, null,
		"replay-receipt-nonce").ignoreResult();
	drainNextTicks();
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();

	ItemStartedEvent replay;
	replay.item_id = "replay-user";
	replay.item_type = "user_message";
	replay.content = [ContentBlock("text", "receipt prompt")];
	replay.correlation_id = "replay-receipt-nonce";
	replay.is_replay = true;
	fixture.app.planHistoryBroadcast(fixture.tid,
		TranslatedEvent(toJson(replay), null));

	// Replay can retain public correlation metadata, but it cannot consume the
	// one-shot app-server receipt belonging to a live echo.
	auto live = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("receipt prompt", "replay-receipt-nonce"));
	assert(testUserCorrelation(live.currentEvent) == "replay-receipt-nonce");
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-attachment-absorption.sqlite");
	if (exists(dbPath)) remove(dbPath);
	scope(exit) if (exists(dbPath)) remove(dbPath);
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	auto mirrorScratch = fixture.attachClaudeMirror(fixture.tid);
	enum localOne = "20000000-0000-4000-8000-000000000001";
	enum localTwo = "20000000-0000-4000-8000-000000000002";
	enum unknown = "20000000-0000-4000-8000-000000000003";
	td.reserveNativeSubmission(localOne, true, td.history.generation);
	td.publishNativeSubmissionReceipt(localOne, td.history.generation);
	td.reserveNativeSubmission(localTwo, true, td.history.generation);
	td.publishNativeSubmissionReceipt(localTwo, td.history.generation);

	// Attachments carry the only native identity for absorption. Their order is
	// independent from queue presentation, so each retires only its exact UUID.
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"attachment","uuid":"attach-two","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command","source_uuid":"` ~ localTwo ~ `"}}`]);
	assert(td.nativeSubmissionCount == 2
		&& td.nativeSubmission(localTwo).tailState == SubmissionTailState.absorbed
		&& td.nativeSubmission(localOne).tailState == SubmissionTailState.pending);
	fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("two", null, localTwo));
	assert(td.nativeSubmissionCount == 1 && td.nativeSubmission(localOne).tailState
		== SubmissionTailState.pending);
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"attachment","uuid":"attach-one","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command","source_uuid":"` ~ localOne ~ `"}}`]);
	assert(td.nativeSubmissionCount == 1
		&& td.nativeSubmission(localOne).tailState == SubmissionTailState.absorbed);
	fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("one", null, localOne));
	assert(td.nativeSubmissionCount == 0);
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"attachment","uuid":"attach-unknown","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command","source_uuid":"` ~ unknown ~ `"}}`]);
	assert(td.nativeSubmissionCount == 0);
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"attachment","uuid":"attach-no-source","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command"}}`]);
	assert(td.nativeSubmissionCount == 0);
}

version (unittest) private string[] collectClaudeContext(GatedSubmissionFixture fixture)
{
	import std.algorithm : sort;
	import std.array : array;

	fixture.app.historyPipeline.ensureHistoryLoaded(fixture.tid);
	auto td = &fixture.app.tasks[fixture.tid];
	string[] context;
	foreach (ref entry; td.history)
	{
		auto envelope = cast(string) entry.toGC();
		auto event = extractEventFromEnvelope(envelope);
		if (parseJSON(event)["type"].str == "agent/context")
			context ~= event;
	}
	return context.sort.array;
}

@("Claude admission rejection freezes the current mirror batch")
unittest
{
	import cydo.domain.tasks.model : parseTaskEnvelope;
	import std.algorithm : startsWith;
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto td = &app.tasks[tid];
	td.agentName = "claude";
	auto mirrorScratch = fixture.attachClaudeMirror(tid);
	scope(exit) app.jsonlTracker.stopJsonlWatch(tid);
	enum canonical = "00000000-0000-4000-8000-000000000001";
	td.reserveNativeSubmission(canonical, true, td.history.generation);
	enum later = "00000000-0000-4000-8000-000000000002";
	td.reserveNativeSubmission(later, true, td.history.generation);

	string[] resolved;
	app.jsonlTracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, bool, ulong) {
		resolved ~= boundary.anchor;
	};
	app.jsonlTracker.noteLiveBoundaryCandidate(tid, 0, `{"type":"item/started","item_type":"user_message","uuid":"` ~ later ~ `"}`);
	app.jsonlTracker.noteLiveBoundaryCandidate(tid, 1, `{"type":"turn/stop","uuid":"M","api_block_count":1}`);
	auto start = fixture.socket.sent.length;
	app.jsonlTracker.ingestMirrorRows(tid, [
		`{"type":"user","uuid":"` ~ canonical ~ `","mergedSendUuids":["` ~ canonical ~ `"],"message":{"content":"invalid merge"}}`,
		`{"type":"user","uuid":"` ~ later ~ `","message":{"content":"next prompt"}}`,
		`{"type":"assistant","uuid":"reply","parentUuid":"` ~ later ~ `","apiBlockIndex":0,"message":{"id":"M","content":[{"type":"text","text":"reply"}]}}`,
		`{"type":"attachment","uuid":"context","parentUuid":"` ~ later ~ `","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`,
	]);

	@JSONPartial static struct Diagnostic { string type, subject, body; }
	Diagnostic[] diagnostics;
	foreach (payload; fixture.socket.sent[start .. $])
	{
		auto view = parseTaskEnvelope!Diagnostic(payload);
		if (!view.isUnconfirmed && view.event.type == "cydo/task_diagnostic")
			diagnostics ~= view.event;
	}
	assert(td.nativeSubmission(canonical).tailState == SubmissionTailState.pending);
	assert(td.nativeSubmission(later).tailState == SubmissionTailState.pending);
	assert(collectClaudeContext(fixture).length == 0);
	assert(resolved.length == 0 && diagnostics.length == 1
		&& diagnostics[0].subject == "Failed to load session history"
		&& diagnostics[0].body.startsWith("Live mirror row " ~ canonical ~ ": "),
		toJson(resolved) ~ " " ~ toJson(diagnostics));
}

@("Claude live malformed attachments stop the mirror")
unittest
{
	verifyClaudeAttachmentDiagnostics(true);
}

@("Claude malformed attachments stop disk catch-up")
unittest
{
	verifyClaudeAttachmentDiagnostics(false);
}

version (unittest) private void verifyClaudeAttachmentDiagnostics(bool mirror)
{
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";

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

@("Claude context waits for its stored owner and follows it on the wire")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.protocol.context_order : ContextTarget;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	auto path = buildPath(projectScratch.path, "cydo-app-context-owner-order.jsonl");
	write(path, "");
	scope(exit) remove(path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	auto agent = fixture.app.agentsByName["claude"];
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, projectScratch.path), "attachment-session", path)));
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	fixture.app.clientHub.subscribe(fixture.socket, tid);

	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"Run the hook"}}`;
	enum first = `{"type":"attachment","uuid":"first","parentUuid":"prompt","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum second = `{"type":"attachment","uuid":"second","parentUuid":"first","timestamp":"2026-11-25T15:44:37.686Z","attachment":{"type":"hook_success"}}`;
	auto replay = agent.createHistoryReplay();
	auto owner = replay.translateHistoryLine(prompt, 1)[0];
	write(path, prompt ~ "\n" ~ first ~ "\n");
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [prompt, first]);
	assert(td.history.length == 0 && fixture.submissionMessages.length == 0);
	fixture.app.historyPipeline.appendAndBroadcastTaskEvent(tid, owner);
	write(path, prompt ~ "\n" ~ first ~ "\n" ~ second ~ "\n");
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [second]);

	@JSONPartial static struct Record
	{
		string type;
		string uuid;
		@JSONOptional ContextTarget owner;
	}
	string[] indexed;
	foreach (payload; fixture.submissionMessages)
		if (!jsonParse!TestPublicationProbe(payload).type.length)
			indexed ~= payload;
	assert(td.history.length == 3 && indexed.length == 3);
	foreach (i, uuid; ["prompt", "first", "second"])
	{
		auto wire = parseRawTaskEnvelope(indexed[i]);
		auto stored = parseRawTaskEnvelope(cast(string) td.history[i].toGC());
		auto record = jsonParse!Record(wire.event);
		assert(record.uuid == uuid && jsonParse!Record(stored.event) == record);
		if (i > 0)
			assert(record.type == "agent/context" && record.owner.id == "prompt" && wire.event == stored.event);
	}
}

version (unittest) private void publishClaudeFixtureOwners(GatedSubmissionFixture fixture, string[] rows)
{
	import cydo.protocol.context_order : ContextOrder;
	import cydo.protocol : TurnStopEvent;
	@JSONPartial static struct OwnerProbe
	{
		string type;
		@JSONOptional string item_type, item_id, uuid;
	}
	auto replay = fixture.app.agentsByName["claude"].createHistoryReplay();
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

@("Claude exit reattaches the context chain across a lineage change")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum prompt = `{"type":"user","uuid":"prompt","message":{"role":"user","content":"Run the hook"}}`;
	enum mirrored = `{"type":"attachment","uuid":"hook","parentUuid":"prompt","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_additional_context","content":"hook output"}}`;
	enum unmirrored = `{"type":"attachment","uuid":"exit-hook","parentUuid":"hook","timestamp":"2026-11-25T15:44:37.686Z","attachment":{"type":"hook_success","stdout":"exit output"}}`;
	auto agent = fixture.app.agentsByName["claude"];
	fixture.resolveHistoryWith((int lookupTid) {
		assert(lookupTid == tid);
		return TaskHistoryResolution.access(HistoryAccess(agent,
			NativeHistoryProfile(agent.driver, "/tmp"), "attachment-session", path));
	});
	foreach (resuming; [false, true])
	{
		write(path, prompt ~ "\n");
		scope(exit) remove(path);
		scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
		td.history.reset(Watermark.none());
		auto mirrorScratch = fixture.attachClaudeMirror(tid, path, resuming);
		publishClaudeFixtureOwners(fixture, [prompt]);
		write(path, prompt ~ "\n" ~ mirrored ~ "\n");
		fixture.app.jsonlTracker.ingestMirrorRows(tid, [mirrored]);
		assert(td.history.length == 2);

		auto generation = td.history.generation;
		fixture.app.emitTaskReload(tid, TaskReloadReason.continuation);
		assert(td.history.generation == generation);
		write(path, prompt ~ "\n" ~ mirrored ~ "\n" ~ unmirrored ~ "\n");
		fixture.app.jsonlTracker.finalReconcileJsonlIfPresent(tid);
		fixture.app.jsonlTracker.finalReconcileJsonlIfPresent(tid);
		assert(td.history.length == 3);

		auto live = collectClaudeContext(fixture);
		fixture.app.jsonlTracker.invalidateLineage(tid);
		td.history.reset(watermarkFromPath(path));
		assert(live.length == 2 && live == collectClaudeContext(fixture));

	}
}

@("Claude native undo waits for a separate marker after an in-flight queue removal")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.separateFrames); }

@("Claude native undo admits a post-marker merge from the same frame once")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.sameFrame); }

@("Claude native undo releases a queue reservation made before dispatch")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.reservedBeforeUndo); }

@("Claude native undo blocks sends after an answered rewind exits without a marker")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.exitBeforeMarker); }

@("Claude native undo is unverified when its mirror marker is missing on disk")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.markerMissingOnDisk); }

@("Claude native undo returns to idle when Claude refuses the rewind")
unittest { verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase.refusal); }

version (unittest) private enum ClaudeUndoMirrorCase
{
	separateFrames, sameFrame, reservedBeforeUndo, exitBeforeMarker, markerMissingOnDisk, refusal,
}

version (unittest) private void verifyClaudeNativeUndoMirror(ClaudeUndoMirrorCase scenario)
{
	import std.algorithm : any, count;
	import std.array : join;
	import std.exception : collectException;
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
	enum merge = `{"type":"user","uuid":"` ~ canonical ~ `","parentUuid":"retained","mergedSendUuids":["`
		~ member ~ `"],"message":{"role":"user","content":"merged"}}`;
	enum before = initial ~ abandoned ~ "\n" ~ enqueue ~ "\n";
	enum withRemoval = before ~ removal ~ "\n";
	enum rewound = withRemoval ~ marker ~ "\n";

	auto driver = ClaudeUndoTestSession(sessionId);
	bool driverClosed, socketDisconnected;
	scope(exit) if (!driverClosed) driver.close();
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	// Cancel the socket's idle timer before the driver's event loop drains.
	scope(exit) if (!socketDisconnected) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto path = buildPath(scratch.path, sessionId ~ ".jsonl");
	auto backup = buildPath(scratch.path, "backup.jsonl");
	scope(exit) if (exists(backup)) remove(backup);
	write(path, before);
	scope(exit) remove(path);
	scope(exit) app.jsonlTracker.stopJsonlWatch(tid);
	app.taskSessionRunner = new GatedSubmissionRunner(driver.session, app);
	auto td = &app.tasks[tid];
	td.agentName = "claude";
	td.agentSessionId = sessionId;
	auto agent = app.agentsByName["claude"];
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path), sessionId, path);
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(access));
	size_t reloads;
	app.taskMutationService = new TaskMutationService(TaskMutationServiceHost(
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
		nativeSessionState: &app.nativeSessionState,
		writableSession: &app.taskSessionRunner.writableSession,
		validateForkDestination: (const TaskData*) {},
		prepareHistoryForkDestination: (int) => HistoryForkDestination("backup", backup),
		makeProcessQueueSF: &app.taskSessionRunner.makeProcessQueueSF,
		broadcastTaskCreated: (TaskCreatedMessage message) { app.clientHub.broadcast(toJson(message)); },
		broadcastTaskUpdate: &app.broadcastTaskUpdate,
		invalidateJsonlLineage: &app.jsonlTracker.invalidateLineage,
		resetSubmissionLineage: &app.resetSubmissionLineage,
		unsubscribeTaskHistorySubscribers: &app.clientHub.unsubscribeAll,
		emitTaskReload: (int id, TaskReloadReason reason, string anchor) {
			++reloads;
			app.emitTaskReload(id, reason, anchor);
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
	if (scenario == Scenario.reservedBeforeUndo)
	{
		write(path, withRemoval);
		mirror(removal);
		auto reserved = collectException!ClaudeHistoryError(
			app.jsonlTracker.claudeSendIdentities(tid).check(canonical, [member], 0));
		assert(reserved !is null && reserved.msg.canFind("Claude merge member was already used"));
	}

	ulong[] mergeGenerations;
	app.jsonlTracker.onClaudeTranscriptRow = (int id, string row, TranslatedEvent[] events) {
		if (row == merge)
			mergeGenerations ~= td.history.generation;
		app.onClaudeTranscriptRow(id, row, events);
	};

	if (scenario == Scenario.exitBeforeMarker)
	{
		app.clientHub.remove(fixture.socket);
		fixture.socket.disconnect("replace exit test socket", DisconnectType.requested);
		fixture.socket = new SubmissionCaptureWebSocket((string payload) {
			auto reply = jsonParse!TestPublicationProbe(payload);
			if (reply.type == "error")
			{
				app.clientHub.remove(fixture.socket);
				fixture.socket.disconnect("undo error received", DisconnectType.requested);
				socketDisconnected = true;
			}
		});
		app.clientHub.add(fixture.socket);
		app.clientHub.subscribe(fixture.socket, tid);
	}
	enum undoCorrelation = "undo-confirmation";
	app.handleWsMessage(fixture.socket, `{"type":"undo_task","tid":` ~ to!string(tid)
		~ `,"anchor":"dead","revert_conversation":true,"correlation_id":"` ~ undoCorrelation ~ `"}`);
	drainNextTicks();
	assert(td.nativeUndoState == NativeUndoState.inFlight, fixture.socket.sent.join("\n"));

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
		write(path, rewound ~ merge ~ "\n");
		driver.answer(success, false);
		assertAwaitingMarker();
		mirror(removal, marker, merge);
		break;
	case Scenario.separateFrames:
	case Scenario.reservedBeforeUndo:
		write(path, rewound);
		driver.answer(success);
		assertAwaitingMarker();
		if (scenario == Scenario.separateFrames)
		{
			mirror(removal);
			drainNextTicks();
			assertAwaitingMarker();
		}
		mirror(marker);
		// The new feed must allow this merge member before it is mirrored again.
		app.jsonlTracker.claudeSendIdentities(tid).check(canonical, [member], 0);
		write(path, rewound ~ merge ~ "\n");
		mirror(merge);
		break;
	case Scenario.exitBeforeMarker:
		driver.answer(success);
		assertAwaitingMarker();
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

	if (scenario == Scenario.exitBeforeMarker || scenario == Scenario.markerMissingOnDisk
		|| scenario == Scenario.refusal)
	{
		const refused = scenario == Scenario.refusal;
		assert(td.nativeUndoState == (refused ? NativeUndoState.idle : NativeUndoState.unverified));
		assert(td.history.generation == generation && reloads == 0);
		assert(wireCount("task_reload") == 0 && wireCount("undo_result") == 0);
		auto replies = fixture.socket.sent;
		assert(replies.length > 0);
		auto error = jsonParse!ErrorMessage(replies[$ - 1]);
		assert(error.type == "error" && error.tid == tid
			&& error.operation == "undo" && error.correlation_id == undoCorrelation);
		assert(error.message.canFind(refused ? "Claude refused to rewind"
			: "sends are blocked only in this running CyDo process"), error.message);
		if (scenario == Scenario.markerMissingOnDisk)
			assert(error.message.canFind("Claude rewind marker is missing from its transcript"), error.message);
		if (scenario == Scenario.exitBeforeMarker)
		{
			assert(error.message.canFind("Claude exited before mirroring its rewind marker"), error.message);
			auto sender = new SubmissionCaptureWebSocket;
			scope(exit) sender.disconnect("test complete", DisconnectType.requested);
			app.clientHub.add(sender);
			app.clientHub.subscribe(sender, tid);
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
	assert(td.history.generation == generation + 1);
	assert(td.history.watermark.maxBytes == rewound.length);
	assert(mergeGenerations == [td.history.generation]);
	app.historyPipeline.ensureHistoryLoaded(tid);
	assert(!fixture.socket.sent.any!(payload => isDiagnostic(payload)));
	assert(!td.history.anyEvent(&isDiagnostic));
	// A UUID reserved by a removal can be reused as a standalone prompt.
	// Membership in an admitted merge forbids even standalone reuse.
	auto used = collectException!ClaudeHistoryError(
		app.jsonlTracker.claudeSendIdentities(tid).check(member, null, 0));
	assert(used !is null && used.msg.canFind("Claude send UUID was already used"));
}

@("Claude context after native rewind matches pipeline replay at every captured split")
unittest
{
	import std.array : array, join;
	import std.json : JSONType;
	import cydo.agent.drivers.claude_transcript_fixtures : nativeRewind;
	import cydo.foundation.text.jsonl : jsonlRows;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	scope(exit) remove(path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	auto agent = fixture.app.agentsByName["claude"];
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/tmp"), "attachment-session", path)));

	auto rows = nativeRewind.jsonlRows.array;
	enum marker = 28;
	auto cutParent = parseJSON(rows[18])["uuid"].str;
	assert(parseJSON(rows[marker - 1])["rewound"].type == JSONType.true_);
	foreach (split; marker .. rows.length + 1)
	{
		auto prefix = rows[0 .. split].join("\n") ~ "\n";
		write(path, prefix);
		fixture.app.jsonlTracker.invalidateLineage(tid);
		td.history.reset(watermarkFromPath(path));
		auto catchUpEnd = split + (rows.length - split) / 2;
		write(path, rows[0 .. catchUpEnd].join("\n") ~ "\n");
		auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
		write(path, nativeRewind);
		fixture.app.jsonlTracker.ingestMirrorRows(tid, rows[catchUpEnd .. $]);
		publishClaudeFixtureOwners(fixture, rows[split .. $]);

		auto live = collectClaudeContext(fixture);
		fixture.app.jsonlTracker.invalidateLineage(tid);
		td.history.reset(watermarkFromPath(path));
		assert(live == collectClaudeContext(fixture),
			format("context mismatch after rewind at split %s", split));
		assert(live.count!(entry => parseJSON(entry)["uuid"].str == cutParent) == 1);
	}
}

@("Claude exit catch-up excludes rewound attachments and their ownership")
unittest
{
	verifyClaudeRewindCatchUp(false);
}

@("Claude fresh attach excludes rewound ownership when the marker follows the watermark")
unittest
{
	verifyClaudeRewindCatchUp(true);
}

version (unittest) private void verifyClaudeRewindCatchUp(bool withPrefix)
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	auto agent = fixture.app.agentsByName["claude"];
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/tmp"), "attachment-session", path)));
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

@("Claude continuation reattach retains deferred context in the history pipeline")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum unread = `{"type":"attachment","uuid":"deferred","parentUuid":null,"timestamp":"2026-11-25T15:44:37.684Z","attachment":{"type":"hook_success"}}`;
	enum prior = `{"type":"user","uuid":"prior","message":{"content":"prior"}}`;
	enum child = `{"type":"attachment","uuid":"child","parentUuid":"prior","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	write(path, "");
	scope(exit) remove(path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	auto agent = fixture.app.agentsByName["claude"];
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/tmp"), "attachment-session", path)));
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	write(path, unread ~ "\n");
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [unread]);
	fixture.app.emitTaskReload(tid, TaskReloadReason.continuation);
	fixture.app.jsonlTracker.finalReconcileJsonlIfPresent(tid);
	write(path, unread ~ "\n" ~ prior ~ "\n" ~ child ~ "\n");
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [prior, child]);
	publishClaudeFixtureOwners(fixture, [prior]);

	auto live = collectClaudeContext(fixture);
	assert(live.length == 2);
	foreach (entry; live)
	{
		auto event = parseJSON(entry);
		assert(event["owner"]["id"].str == "prior" && event["setup_anchor"].str == "prior");
	}
	fixture.app.jsonlTracker.invalidateLineage(tid);
	td.history.reset(watermarkFromPath(path));
	assert(live == collectClaudeContext(fixture));
}

@("Claude file catch-up diagnoses an invalid attachment identity and keeps a following prompt")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum malformed = `{"type":"attachment","uuid":{},"timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"prompt"}}`;
	write(path, malformed ~ "\n" ~ prompt ~ "\n");
	scope(exit) remove(path);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	publishClaudeFixtureOwners(fixture, [prompt]);
	auto replay = fixture.app.agentsByName["claude"].createHistoryReplay();
	assert(td.history.length == 2);
	auto envelope = cast(string) td.history[0].toGC();
	assert(extractEventFromEnvelope(envelope) == replay.translateHistoryLine(malformed, 1)[0].translated);
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [
		`{"type":"attachment","uuid":"child","parentUuid":"prompt","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`,
	]);
	auto context = collectClaudeContext(fixture);
	assert(context.length == 1);
	auto event = parseJSON(context[0]);
	assert(event["uuid"].str == "child" && event["owner"]["id"].str == "prompt"
		&& event["setup_anchor"].str == "prompt");
}

@("Claude absorbs a queued command independently of its context timestamp")
unittest
{
	enum sourceUuid = "f96f6388-129f-4963-baed-e7e948ad324e";
	foreach (timestamp; ["", `"timestamp":"now",`])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto tid = fixture.tid;
		auto td = &fixture.app.tasks[tid];
		td.agentName = "claude";
		auto mirrorScratch = fixture.attachClaudeMirror(tid);
		scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);

		td.reserveNativeSubmission(sourceUuid, true, td.history.generation);
		auto row = `{"type":"attachment","uuid":"rejected",` ~ timestamp
			~ `"attachment":{"type":"queued_command","source_uuid":"` ~ sourceUuid ~ `"}}`;
		fixture.app.jsonlTracker.ingestMirrorRows(tid, [row]);
		assert(td.nativeSubmission(sourceUuid).tailState == SubmissionTailState.absorbed);
		assert(td.history.length == 1);
		auto event = extractEventFromEnvelope(cast(string) td.history.lastEventContents());
		assert(parseJSON(event)["type"].str == "agent/unrecognized");
	}
}

@("Claude tracker classifies each file or mirror row once with queue admission wired")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_store : loadTaskHistory, translateTestHistoryRow;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	auto tracker = &fixture.app.jsonlTracker;
	auto agent = fixture.app.agentsByName["claude"];
	auto historyScratch = TestDir("a");
	auto path = buildPath(historyScratch.path, "history.jsonl");
	enum baseline = `{"type":"user","uuid":"baseline","message":{"content":"baseline"}}`;
	enum canonical = "00000000-0000-0000-0000-000000000001";
	enum mirrored = `{"type":"user","uuid":"` ~ canonical ~ `","message":{"content":"mirrored"}}`;
	enum unread = `{"type":"user","uuid":"unread","message":{"content":"unread"}}`;
	enum finalRow = `{"type":"user","uuid":"final","message":{"content":"final"}}`;
	enum detachedRow = `{"type":"user","uuid":"detached","message":{"content":"detached"}}`;

	string content = baseline ~ "\n\n";
	write(path, content);
	scope(exit) remove(path);
	scope(exit) tracker.stopJsonlWatch(tid);
	td.history.reset(watermarkFromPath(path));
	td.history.load(maxBytes => loadTaskHistory(tid, path, translateTestHistoryRow, maxBytes));
	tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/tmp"), "attachment-session", path));

	auto before = ClaudeCodeAgent.historyRowClassifications;
	auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 1, "fresh attach");

	td.reserveNativeSubmission(canonical, true, td.history.generation);
	content ~= mirrored ~ "\n";
	write(path, content);
	before = ClaudeCodeAgent.historyRowClassifications;
	tracker.ingestMirrorRows(tid, [mirrored]);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 1, "registered mirror row");
	assert(td.nativeSubmission(canonical).tailState == SubmissionTailState.canonical);

	tracker.invalidateLineage(tid);
	content ~= unread ~ "\n";
	write(path, content);
	before = ClaudeCodeAgent.historyRowClassifications;
	tracker.startJsonlWatch(tid);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 3, "same-generation reattach");

	content ~= finalRow ~ "\n";
	write(path, content);
	before = ClaudeCodeAgent.historyRowClassifications;
	tracker.finalReconcileJsonlIfPresent(tid);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 4, "exit with attached feed");

	tracker.invalidateLineage(tid);
	content ~= detachedRow ~ "\n";
	write(path, content);
	before = ClaudeCodeAgent.historyRowClassifications;
	tracker.finalReconcileJsonlIfPresent(tid);
	assert(ClaudeCodeAgent.historyRowClassifications - before == 5, "exit with detached feed");
}

@("Claude 2.1.330 queued_command mirror row absorbs the registered native submission")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	auto td = &fixture.app.tasks[tid];
	td.agentName = "claude";
	auto mirrorScratch = fixture.attachClaudeMirror(tid);
	scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);

	enum nativeUuid = "f96f6388-129f-4963-baed-e7e948ad324e";
	enum prompt = `reply with "PROBE_QUEUED"`;
	auto generation = td.history.generation;
	td.reserveNativeSubmission(nativeUuid, true, generation, prompt);

	// Verbatim Claude 2.1.330 transcript row 52.
	enum row = `{"parentUuid":"289afce4-cadb-49fa-a850-205c12a295d7","isSidechain":false,"attachment":{"type":"queued_command","prompt":"reply with \"PROBE_QUEUED\"","source_uuid":"f96f6388-129f-4963-baed-e7e948ad324e","delivery_id":"70b68cc9-3df5-449a-855f-f7c6db97d313","commandMode":"prompt","timestamp":"2026-11-25T15:44:37.685Z"},"type":"attachment","uuid":"d2b2bf68-3899-49e2-ae1e-75e74e8688e0","timestamp":"2026-11-25T15:44:37.685Z","rendered":[{"content":"<system-reminder>\nThe user sent a new message while you were working:\nreply with \"PROBE_QUEUED\"\n\nThis is how Claude Code surfaces messages the user sends mid-turn — within the running turn, often alongside the next tool result, rather than as a separate conversation turn. Address the message above as you continue this turn.\n</system-reminder>"}],"renderedRole":"system","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49282/v2-mirror-combined/project","sessionId":"55ce65d4-abd4-4034-ab9d-ba02aa758c14","version":"2.1.330","gitBranch":"HEAD"}`;
	fixture.app.jsonlTracker.ingestMirrorRows(tid, [row]);

	assert(td.nativeSubmission(nativeUuid).tailState == SubmissionTailState.absorbed);
	assert(td.history.length == 0);
	// The tracker rejects a canonical identity it has already recorded as absorbed.
	assertThrown!AssertError(fixture.app.jsonlTracker.noteQueueCanonicalIdentity(
		tid, nativeUuid, row, generation));
}

@("Claude submission reconciliation is independent of mirror frame batching")
unittest
{
	import std.array : join;
	import std.file : write;

	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-attachment-frame-equivalence.sqlite");
	if (exists(dbPath)) remove(dbPath);
	scope(exit) if (exists(dbPath)) remove(dbPath);
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto splitTid = fixture.app.persistence.createTask();
	fixture.app.tasks[splitTid] = TaskData(splitTid, "local", fixture.app.tasks[fixture.tid].projectPath);
	fixture.app.tasks[splitTid].taskType = "test";
	fixture.app.tasks[splitTid].status = TaskStatus.active;
	fixture.app.tasks[splitTid].history.reset(Watermark.none());

	size_t run(int tid, bool split)
	{
		auto td = &fixture.app.tasks[tid];
		td.agentName = "claude";
		enum nativeOne = "20000000-0000-4000-8000-000000000004";
		enum nativeTwo = "20000000-0000-4000-8000-000000000005";
		td.reserveNativeSubmission(nativeOne, true, td.history.generation);
		td.reserveNativeSubmission(nativeTwo, true, td.history.generation);
		auto pathScratch = TestDir("a");
		auto path = buildPath(pathScratch.path, "cydo-app-attachment-frame-equivalence.jsonl");
		if (split)
			write(path, "");
		scope(exit) if (split) remove(path);
		auto mirrorScratch = fixture.attachClaudeMirror(tid, split ? path : null);
		scope(exit) fixture.app.jsonlTracker.stopJsonlWatch(tid);
		td.reserveNativeSubmission("native-user", true, td.history.generation);
		td.publishNativeSubmissionReceipt("native-user", td.history.generation);
		auto publicationStart = fixture.submissionMessages.length;
		string[] rows = [
			`{"type":"queue-operation","operation":"enqueue","timestamp":"2026-06-11T06:00:00Z","sessionId":"S","content":"turn opener"}`,
			`{"type":"queue-operation","operation":"dequeue","timestamp":"2026-06-11T06:00:01Z","sessionId":"S"}`,
			`{"parentUuid":"p","isSidechain":false,"type":"user","uuid":"tool-result-1","toolUseResult":{"stdout":"ok"},"message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"ok"}]}}`,
			`{"type":"atis-latch","atis":"","sessionId":"S"}`,
			`{"type":"user","uuid":"native-user","message":{"role":"user","content":"turn opener"}}`,
			`{"type":"assistant","uuid":"asst-1","apiBlockIndex":0,"message":{"id":"asst-1","content":[{"type":"text","text":"after steer"}],"model":"m","usage":{"input_tokens":1,"output_tokens":1}}}`,
			`{"type":"queue-operation","operation":"enqueue","content":"one"}`,
			`{"type":"queue-operation","operation":"enqueue","content":"two"}`,
			`{"type":"attachment","uuid":"attachment-two","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command","source_uuid":"` ~ nativeTwo ~ `"}}`,
			`{"type":"attachment","uuid":"attachment-one","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"queued_command","source_uuid":"` ~ nativeOne ~ `"}}`,
			`{"type":"queue-operation","operation":"remove"}`,
			`{"type":"queue-operation","operation":"remove"}`,
		];
		if (split)
		{
			write(path, rows[0 .. 2].join("\n") ~ "\n");
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows[0 .. 2]);
			fixture.app.jsonlTracker.invalidateLineage(tid);
		}
		fixture.app.historyPipeline.broadcastTask(tid,
			fixture.session.nativeUserEcho("turn opener", null, "native-user"));
		if (split)
		{
			write(path, rows[0 .. 10].join("\n") ~ "\n");
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows[2 .. 10]);
			assert(td.nativeSubmission(nativeOne).tailState == SubmissionTailState.pending
				&& td.nativeSubmission(nativeTwo).tailState == SubmissionTailState.pending);
			foreach (message; fixture.submissionMessages[publicationStart .. $])
				assert(!message.canFind(`"type":"task_history_boundary_replaced"`));
			fixture.app.jsonlTracker.startJsonlWatch(tid);
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows[10 .. $]);
		}
		else
			fixture.app.jsonlTracker.ingestMirrorRows(tid, rows);
		assert(td.nativeSubmission(nativeOne).tailState == SubmissionTailState.absorbed
			&& td.nativeSubmission(nativeTwo).tailState == SubmissionTailState.absorbed);
		import cydo.protocol : HistoryBoundaryKind, TaskHistoryBoundaryReplacedEnvelope;

		size_t canonicalBoundaries;
		foreach (index; 0 .. td.history.length)
		{
			auto envelope = jsonParse!TestPublicationProbe(cast(string) td.history.opIndex(index).unsafeContents);
			if (envelope.event.json.length == 0)
				continue;
			auto type = jsonParse!TestPublicationProbe(envelope.event.json).type;
			// The live queue lifecycle is read from stdout; the tail reports none.
			assert(type != "user_message/consumed");
			if (type != "item/started")
				continue;
			auto item = jsonParse!ItemStartedEvent(envelope.event.json);
			if (item.history_boundary.anchor.length == 0)
				continue;
			assert(item.uuid != nativeOne && item.uuid != nativeTwo);
			assert(item.history_boundary.anchor != nativeOne
				&& item.history_boundary.anchor != nativeTwo);
			if (item.item_type == "user_message" && item.uuid == "native-user"
				&& item.history_boundary.kind == HistoryBoundaryKind.user
				&& item.history_boundary.anchor == "native-user")
				++canonicalBoundaries;
		}
		assert(canonicalBoundaries == 1);
		size_t canonicalReplacements;
		foreach (message; fixture.submissionMessages[publicationStart .. $])
		{
			if (jsonParse!TestPublicationProbe(message).type != "task_history_boundary_replaced")
				continue;
			auto envelope = jsonParse!TaskHistoryBoundaryReplacedEnvelope(message);
			auto item = jsonParse!ItemStartedEvent(envelope.event.json);
			assert(item.uuid == "native-user" && item.history_boundary.kind == HistoryBoundaryKind.user
				&& item.history_boundary.anchor == "native-user");
			++canonicalReplacements;
		}
		assert(canonicalReplacements == 1);
		// The live queue lifecycle is read from stdout; the mirror reports none.
		foreach (index; 0 .. td.history.length)
			assert(!(cast(string) td.history.opIndex(index).unsafeContents)
				.canFind(`"type":"user_message/consumed"`));
		return canonicalBoundaries;
	}

	assert(run(fixture.tid, false) == run(splitTid, true));
}

unittest
{
	enum browserNonce = "00000000-0000-4000-8000-000000000013";
	enum freshNonce = "00000000-0000-4000-8000-000000000014";
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-submission-lineage.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "old echoed prompt")], null, null,
		"old-echo-nonce").ignoreResult();
	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(fixture.app.tasks[fixture.tid].history.length == 1);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 1);

	bool oldReceiptRejected;
	fixture.app.sendTaskMessage(fixture.tid, fixture.app.sessionForTask(fixture.tid), fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork),
		[ContentBlock("text", "old receipt prompt")], null, null,
		"old-receipt-nonce").then((SubmissionOutcome outcome) {
		assert(cast(SubmissionHistoryCancelled) outcome.rejection !is null);
		oldReceiptRejected = true;
	}).ignoreResult();
	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"old rejected prompt", "00000000-0000-4000-8000-000000000013"));
	drainNextTicks();
	assert(fixture.session.gates.length == 3);
	assert(("00000000-0000-4000-8000-000000000013" in fixture.app.tasks[fixture.tid]
		.inFlightUiNonceLineage) !is null);

	auto oldGeneration = fixture.app.tasks[fixture.tid].history.generation;
	fixture.app.resetHistoryWatermarkOnly(fixture.tid);
	assert(fixture.app.tasks[fixture.tid].history.generation != oldGeneration);
	assert(fixture.app.tasks[fixture.tid].history.length == 0);
	// The old local echo record must not label the first native echo of the
	// replacement lineage.
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 0);
	assert(browserNonce in fixture.app.tasks[fixture.tid].inFlightUiNonceLineage);

	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"old rejected prompt", browserNonce));
	drainNextTicks();
	assert(fixture.session.gates.length == 3);
	assert(fixture.session.nativeSubmissionUuids[2] == browserNonce);

	auto beforeStaleReceipts = fixture.socket.sent.length;
	fixture.session.gates[1].reject(new SubmissionHistoryCancelled("Message submission invalidated"));
	drainNextTicks();
	assert(fixture.socket.sent.length == beforeStaleReceipts);
	assert(oldReceiptRejected);

	fixture.session.closed_ = true;
	fixture.session.gates[2].reject(new SubmissionHistoryCancelled("Message submission invalidated"));
	drainNextTicks();
	fixture.session.closed_ = false;
	assert(fixture.socket.sent.length == beforeStaleReceipts + 1);
	auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(receipt.kind == "history_cancelled" && receipt.correlation_id == browserNonce);
	assert(fixture.app.tasks[fixture.tid].history.length == 0);
	assert("old-receipt-nonce" !in fixture.app.tasks[fixture.tid].recentNonces);
	assert(browserNonce !in fixture.app.tasks[fixture.tid].recentNonces);
	assert(browserNonce !in fixture.app.tasks[fixture.tid].inFlightUiNonceLineage);

	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"old rejected prompt", browserNonce));
	drainNextTicks();
	assert(fixture.session.gates.length == 3);
	auto replay = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
	assert(replay == receipt);

	fixture.app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"new generation prompt", freshNonce));
	drainNextTicks();
	assert(fixture.session.gates.length == 4);
	assert(fixture.session.nativeSubmissionUuids[3] == freshNonce);
	assert(fixture.app.tasks[fixture.tid].nativeSubmission(freshNonce).found);

	fixture.session.accept(3, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(fixture.app.tasks[fixture.tid].history.length == 1);
	assert((freshNonce in fixture.app.tasks[fixture.tid].recentNonces)
		!is null);
	assert((freshNonce in fixture.app.tasks[fixture.tid]
		.inFlightUiNonceLineage) is null);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 1);

	auto newEcho = fixture.app.planHistoryBroadcast(fixture.tid,
		fixture.session.nativeUserEcho("new generation prompt", null,
			fixture.session.nativeSubmissionUuids[3]));
	assert(testUserCorrelation(newEcho.currentEvent) == freshNonce);
	assert(fixture.app.tasks[fixture.tid].nativeSubmissionCount == 1
		&& fixture.app.tasks[fixture.tid].nativeSubmission(
			fixture.session.nativeSubmissionUuids[3]).stdoutSeen);
}

@("stale Claude withdrawals cannot settle a reused UUID")
unittest
{
	static class WithdrawalSession : ClaudeCodeSession
	{
		Promise!bool withdrawal;
		string withdrawnUuid;
		this() { super("true"); }
		override Promise!bool withdrawQueuedMessage(string uuid)
		{
			withdrawnUuid = uuid;
			withdrawal = new Promise!bool;
			return withdrawal;
		}
	}

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto session = new WithdrawalSession;
	scope(exit) session.beginEnding(EndingCause.requested, null);
	auto app = fixture.app;
	app.taskSessionRunner = new GatedSubmissionRunner(session, app);
	auto td = &app.tasks[fixture.tid];
	enum uuid = "00000000-0000-4000-8000-000000000099";
	enum nonce = "00000000-0000-4000-8000-000000000098";
	td.reserveNativeSubmission(uuid, true, td.history.generation, nonce);
	app.handleUnsendMessage(fixture.socket,
		WsMessage(type: "unsend_message", tid: fixture.tid, correlation_id: nonce));
	assert(session.withdrawnUuid == uuid);
	app.resetHistoryWatermarkOnly(fixture.tid);
	td.reserveNativeSubmission(uuid, true, td.history.generation, nonce);
	auto frames = fixture.socket.sent.length;
	session.withdrawal.fulfill(true);
	drainNextTicks();
	assert(td.unconsumedNativeSubmission(uuid));
	assert(td.history.length == 0 && fixture.socket.sent.length == frames);
}

version (unittest) private bool isKnownPromptParityAgent(string name)
{
	return ["claude", "codex", "copilot", "pi"].canFind(name);
}

version (unittest) private void writePromptParityFixture(string root)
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

unittest
{
	auto tmpScratch = TestDir("a");
	auto tmp = buildPath(tmpScratch.path, "cydo-app-empty-prompt");
	scope (exit)
	{
		if (exists(tmp))
			rmdirRecurse(tmp);
	}
	mkdirRecurse(buildPath(tmp, "prompts"));
	write(buildPath(tmp, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(tmp, "prompts", "empty.md"), " \n\t");

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, tmp,
		buildPath(tmp, "task-types.yaml"), &isKnownPromptParityAgent);
	assert(app.readPromptFile("prompts/empty.md", "", null) == "");
}

unittest
{
	import std.path : dirName;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-missing-output-template");
	scope (exit) if (exists(root)) rmdirRecurse(root);

	auto configDir = buildPath(root, "config");

	auto bundled = repositoryTestPath("defs");
	assert(exists(buildPath(bundled, "gates", "missing_outputs.md")),
		"bundled missing-output template is required");
	auto app = new App(configDir);
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, bundled,
		buildPath(bundled, "task-types.yaml"), &isKnownPromptParityAgent);
	auto project = buildPath(root, "project");
	mkdirRecurse(project);
	string details = "- /output/report.md\n- {{another_placeholder}}";
	auto body = app.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]);
	assert(body == "Your task type declares outputs that were not produced:\n"
		~ details ~ "\n\n"
		~ "Please produce the missing output(s) before finishing. "
		~ "Write your report to your output file if you haven't already.\n\n"
		~ "Your earlier final message stays your result. End this turn with a one-line\n"
		~ "note about what you did in response to this check.\n");
	auto message = wrapKnownSystemMessage("SYSTEM",
		KnownSystemMessageKind.missingRequiredOutputs, body);
	assert(message == "[SYSTEM: Missing required outputs]\n\n" ~ body ~ "\n\n[/SYSTEM]");
	KnownSystemMessageMatch match;
	assert(tryKnownSystemMessageMatch("Missing required outputs", match));
	assert(match.kind == KnownSystemMessageKind.missingRequiredOutputs);

	auto userTemplate = buildPath(configDir, "defs", "gates", "missing_outputs.md");
	mkdirRecurse(dirName(userTemplate));
	write(userTemplate, "user {{missing_outputs}}");
	assert(app.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]) == "user " ~ details);
	auto projectTemplate = buildPath(project, ".cydo", "defs", "gates", "missing_outputs.md");
	mkdirRecurse(dirName(projectTemplate));
	write(projectTemplate, "project one {{missing_outputs}}");
	assert(app.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]) == "project one " ~ details);
	write(projectTemplate, "project two {{missing_outputs}}");
	assert(app.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]) == "project two " ~ details);
	assertThrown!Exception(app.readPromptFile("gates/absent.md", project, null));
}

unittest
{
	import std.algorithm : canFind;
	import std.format : format;
	import std.path : dirName;
	import cydo.workflow.sessions.disk_usage : DiskEvaluation;
	import cydo.workflow.sessions.shared_tmp_runs : SharedTmpExclusivity;
	import cydo.workflow.sessions.yield_gates : checkDiskCleanupGate;
	import cydo.runtime.storage.disk_usage : DiskCategory, DiskSymlink, DiskTopPath, DiskUnmeasured;
	import cydo.runtime.storage.nix_roots : NixClosureEntry, nixClosureLabel;
	import std.array : replace;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-disk-cleanup-template");
	if (exists(root)) rmdirRecurse(root);
	scope (exit) if (exists(root)) rmdirRecurse(root);
	auto configDir = buildPath(root, "config");
	auto bundled = repositoryTestPath("defs");
	assert(exists(buildPath(bundled, "gates", "disk_cleanup.md")));
	auto app = new App(configDir);
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, bundled,
		buildPath(bundled, "task-types.yaml"), &isKnownPromptParityAgent);
	auto project = buildPath(root, "project");
	mkdirRecurse(project);
	DiskEvaluation minimal;
	minimal.usage.taskBytes = 12;
	minimal.usage.totalBytes = 12;
	auto minimalVars = checkDiskCleanupGate(minimal, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto minimalBody = app.readPromptFile("gates/disk_cleanup.md", project, minimalVars);
	assert(minimalBody.canFind("Task directory /task: 12 bytes"));
	assert(minimalBody.canFind("Signed total: 12 bytes"));
	assert(minimalBody.replace("\n", " ").canFind("Apparent size overstates physical use of sparse files."));
	foreach (optional; ["Temporary directory", "Shared temporary directory",
		"Top positive subtree deltas", "Paths whose size could not be measured",
		"chmod", "shared temporary total", nixClosureLabel,
		"does not guarantee reclamation", "fork-base blob size", "Deleted tracked files",
		"(none)", "{{", "{%", "\n\n\n"])
		assert(!minimalBody.canFind(optional), minimalBody);

	DiskEvaluation sharedTemporary;
	sharedTemporary.usage.sharedTemporaryBytes = 12;
	sharedTemporary.usage.totalBytes = 12;
	enum own = "These entries appeared in the shared temporary directory while this task";
	enum ownAndSubtasks = "These entries appeared in the shared temporary directory while only this";
	enum sharedWording = "Other tasks in this tree may have created some of them, so remove only files";
	auto wording = [
		SharedTmpExclusivity.alone: own,
		SharedTmpExclusivity.withDescendants: ownAndSubtasks,
		SharedTmpExclusivity.withOthers: sharedWording,
	];
	foreach (exclusivity, expected; wording)
	{
		auto attributionVars = checkDiskCleanupGate(sharedTemporary, 10,
			"/task", "/tmp/task", "/tmp", "/host-tmp/task", exclusivity).vars;
		auto body = app.readPromptFile("gates/disk_cleanup.md", project, attributionVars);
		assert(body.canFind("Shared temporary directory /tmp: 12 bytes"), body);
		foreach (candidate; wording.byValue)
			assert(body.canFind(candidate) == (candidate == expected), body);
		foreach (artifact; ["{{", "{%", "\n\n\n"])
			assert(!body.canFind(artifact), body);
	}

	DiskEvaluation zeroByteTemporary;
	zeroByteTemporary.usage.taskBytes = 12;
	zeroByteTemporary.usage.totalBytes = 12;
	zeroByteTemporary.usage.topPaths = [
		DiskTopPath(DiskCategory.temporary, "scratch", 15),
	];
	zeroByteTemporary.usage.unmeasured = [
		DiskUnmeasured(DiskCategory.sharedTemporary, "blocked", "Permission denied"),
	];
	auto zeroByteVars = checkDiskCleanupGate(zeroByteTemporary, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto zeroByteBody = app.readPromptFile("gates/disk_cleanup.md", project, zeroByteVars);
	assert(zeroByteBody.canFind("Temporary directory /tmp/task: 0 bytes"));
	assert(zeroByteBody.canFind("15 temporary scratch"));
	assert(zeroByteBody.canFind("Shared temporary directory /tmp: 0 bytes"));
	assert(zeroByteBody.canFind("sharedTemporary /tmp/blocked"));
	assert(zeroByteBody.canFind("shared temporary total"));

	DiskEvaluation truncatedUnmeasured;
	foreach (index; 0 .. 10)
		truncatedUnmeasured.usage.unmeasured ~= DiskUnmeasured(
			DiskCategory.sharedTemporary, format("blocked-%d", index), "Permission denied");
	truncatedUnmeasured.usage.unmeasured ~= DiskUnmeasured(
		DiskCategory.temporary, "omitted-scratch", "Permission denied");
	auto truncatedVars = checkDiskCleanupGate(truncatedUnmeasured, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto truncatedBody = app.readPromptFile("gates/disk_cleanup.md", project, truncatedVars);
	assert(truncatedBody.canFind("Shared temporary directory /tmp: 0 bytes"), truncatedBody);
	assert(truncatedBody.canFind("shared temporary total"), truncatedBody);
	assert(truncatedBody.canFind("sharedTemporary /tmp/blocked-9\n... and 1 more"), truncatedBody);
	assert(!truncatedBody.canFind("omitted-scratch"), truncatedBody);
	assert(!truncatedBody.canFind("Temporary directory /tmp/task"), truncatedBody);

	DiskEvaluation temporaryClosure;
	temporaryClosure.usage.symlinks = [
		DiskSymlink("/host-tmp/task/result", "/nix/store/example", ""),
	];
	temporaryClosure.nix.entries = [
		NixClosureEntry(["/host-tmp/task/result"], "/nix/store/example", 100),
	];
	auto closureVars = checkDiskCleanupGate(temporaryClosure, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto closureBody = app.readPromptFile("gates/disk_cleanup.md", project, closureVars);
	assert(closureBody.canFind("100 /nix/store/example /tmp/task/result"), closureBody);
	assert(closureBody.canFind("Temporary directory /tmp/task: 0 bytes"), closureBody);

	DiskEvaluation evaluation;
	evaluation.hasForkWorktree = true;
	evaluation.usage.taskBytes = -10;
	evaluation.usage.temporaryBytes = 15;
	evaluation.usage.sharedTemporaryBytes = 7;
	evaluation.usage.totalBytes = 12;
	evaluation.usage.topPaths = [DiskTopPath(DiskCategory.temporary, "build{{x}}", 15)];
	evaluation.usage.unmeasured = [
		DiskUnmeasured(DiskCategory.task, "blocked", "Permission denied"),
	];
	evaluation.usage.symlinks = [
		DiskSymlink("/host-tmp/nested/result", "../target", "nested/result"),
	];
	evaluation.nix.entries = [
		NixClosureEntry(["/task/result", "/host-tmp/nested/result"], "/nix/store/example", 100),
	];
	auto vars = checkDiskCleanupGate(evaluation, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	vars["x"] = "must-not-expand";
	auto bundledBody = app.readPromptFile("gates/disk_cleanup.md", project, vars);
	assert(bundledBody.canFind("Task directory /task: -10 bytes"));
	assert(bundledBody.canFind("Temporary directory /tmp/task: 15 bytes"));
	assert(bundledBody.canFind("Shared temporary directory /tmp: 7 bytes"));
	assert(bundledBody.canFind("Signed total: 12 bytes"));
	assert(bundledBody.canFind("Top positive subtree deltas"));
	assert(bundledBody.canFind("15 temporary build{{x}}"));
	assert(!bundledBody.canFind("must-not-expand"));
	assert(!bundledBody.replace("build{{x}}", "").canFind("{{"));
	assert(bundledBody.canFind("Paths whose size could not be measured"));
	assert(bundledBody.canFind("task blocked"));
	assert(bundledBody.canFind("chmod -R u+rwx"));
	assert(bundledBody.canFind("shared temporary total"));
	assert(bundledBody.canFind("fork-base blob size"));
	assert(bundledBody.replace("\n", " ").canFind("Apparent size overstates physical use of sparse files."));
	assert(bundledBody.canFind(nixClosureLabel));
	assert(bundledBody.canFind("100 /nix/store/example /task/result, /tmp/nested/result"));
	assert(!bundledBody.canFind("/host-tmp/nested/result"));
	auto nonIsolatedVars = checkDiskCleanupGate(evaluation, 10,
		"/task", "/host-tmp/task", "/host-tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).vars;
	auto nonIsolatedBody = app.readPromptFile("gates/disk_cleanup.md", project, nonIsolatedVars);
	assert(nonIsolatedBody.canFind("100 /nix/store/example /host-tmp/nested/result, /task/result"));
	assert(bundledBody.canFind("Retain required outputs, shared inputs, and needed build"));
	assert(!bundledBody.canFind("will not be repeated"));
	assert(bundledBody.canFind("Other independent requirements"));
	assert(bundledBody.canFind("does not guarantee reclamation"));
	auto userTemplate = buildPath(configDir, "defs", "gates", "disk_cleanup.md");
	mkdirRecurse(dirName(userTemplate));
	write(userTemplate, "user {{total_bytes}}");
	assert(app.readPromptFile("gates/disk_cleanup.md", project, vars) == "user 12");
	auto projectTemplate = buildPath(project, ".cydo", "defs", "gates", "disk_cleanup.md");
	mkdirRecurse(dirName(projectTemplate));
	write(projectTemplate, "project {{total_bytes}}");
	assert(app.readPromptFile("gates/disk_cleanup.md", project, vars) == "project 12");
	write(projectTemplate, "updated {{total_bytes}}");
	assert(app.readPromptFile("gates/disk_cleanup.md", project, vars) == "updated 12");
	assertThrown!Exception(app.readPromptFile("gates/missing-required-disk.md", project, vars));
}

unittest // Launch eligibility and task snapshots agree on the stored workspace.
{
	import std.typecons : tuple;

	auto root = TestDir("browse-only");
	auto app = new App(buildPath(root.path, "config"));
	auto local = buildPath(root.path, "local");
	auto sharedRoot = buildPath(root.path, "shared");
	app.config.workspaces = [WorkspaceConfig(name: "local", root: local),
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
		auto snapshot = buildTaskEntry(task, 0, false, false, null, null,
			availability.nonOfferBrowseOnly, 0, null, availability.importDestinations, availability.importUnavailableReason);
		assert(snapshot.browse_only == entry[3]);
		if (task.status == TaskStatus.importable)
		{
			assert(toJson(snapshot).canFind(`"import_workspaces":[]`));
			assert(snapshot.import_unavailable_reason == (entry[1] == outside ? "uncovered" : "other"));
		}
		else
			assert(!toJson(snapshot).canFind(`"import_workspaces"`));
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
	auto app = fixture.app;
	app.heicConverter = new UnavailableHeicConverter("not configured");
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
	app.config = loadRuntimeConfig(app.configDir);
	app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost.init);
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost(
		snapshotTasks: &app.snapshotDiscoveryTasks,
		broadcastScanStatus: (bool active) {},
		broadcastWorkspaces: (WorkspaceInfo[] workspaces) {},
		workspacesDiscovered: () {},
		reportDiscoveryFailures: (string[string] errors) {},
	), null, (WorkspaceDiscoveryJob[] jobs) =>
		resolve(jobs.map!(job => WorkspaceDiscoveryOutcome(job.workspace, true)).array));
	auto socket = new SubmissionCaptureWebSocket;
	app.clientHub.add(socket);
	scope (exit) app.clientHub.remove(socket);
	app.tasks.clear();
	app.tasks[1] = TaskData(1, "a", a);
	app.tasks[2] = TaskData(2, "b", b);
	app.tasks[1].status = TaskStatus.completed;
	app.tasks[2].status = TaskStatus.completed;

	void assertReload(string config, bool[] expected)
	{
		socket.sent = null;
		write(configFile, config);
		app.onConfigChanged();
		bool[] updates;
		foreach (payload; socket.sent)
		{
			if (jsonParse!TestPublicationProbe(payload).type != "task_updated")
				continue;
			auto update = jsonParse!TaskUpdatedMessage(payload);
			assert(update.task.tid == 1);
			updates ~= update.task.browse_only;
		}
		assert(updates == expected);
		drainNextTicks();
	}

	assertReload(configHeader ~ workspaceB, [true]);
	assertReload(fullConfig, [false]);
	assertReload(configHeader ~ "  a: {root: ~}\n", []);
}

unittest // Config reload publishes agent changes only after validation.
{
	import std.array : replace;
	import std.datetime : Clock;
	import std.logger : sharedLog;
	import cydo.auth.credential : PasswordCredential;
	import cydo.auth.sessions : AuthMethod, SessionStore;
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
	app.config = loadRuntimeConfig(configDir);
	app.configWatcher = new ConfigWatcher(configDir, ConfigWatcherHost.init);
	app.configWatcher.start(app.config.ui.custom_css.path);
	scope (exit) app.configWatcher.stop();
	app.taskTypeCatalog = new TaskTypeCatalog(configDir, root, definitions,
		name => isConfiguredAgentName(app.config, name));
	app.taskTypeCatalog.reloadGlobal();
	foreach (agentName; app.config.agents.keys)
		app.agentsByName[agentName] = app.createConfiguredAppAgent(app.config, agentName);
	app.agent = app.agentsByName[app.config.default_agent];

	auto acceptedConfig = app.config;
	auto acceptedAgents = app.agentsByName.dup;
	auto acceptedDefault = app.agent;

	auto nullRoot = original.replace("workspaces: {}", "workspaces: {home: {root: ~}}");
	foreach (candidate; [
		original.replace("default_agent: work-claude", "default_agent: missing"),
		"workspaces: {}\ndefault_agent: other\nagents:\n  other:\n    driver: claude\n",
		nullRoot,
	])
	{
		write(configFile, candidate);
		app.onConfigChanged();
		assert(app.config == acceptedConfig, candidate);
		assert(app.agentsByName.length == acceptedAgents.length, candidate);
		foreach (name, originalAgent; acceptedAgents)
			assert(app.agentsByName.get(name, null) is originalAgent, name);
		assert(app.agent is acceptedDefault, candidate);
		auto notice = "config" in app.activeNotices;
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
		write(configFile, original ~ "sandbox: {memory: {max: 1G}}\n");
		assert(!app.tryApplyRuntimeConfig());
		assert(app.config == acceptedConfig);
		assert(app.agentScopeHost_.isNull);
		auto notice = "config" in app.activeNotices;
		assert(notice !is null);
		assert(notice.description == "config.yaml was not reloaded");
		assert(notice.action.canFind("systemd user service"), notice.action);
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
		assert(app.tryApplyRuntimeConfig());
		assert(!exists(marker));
	}
	else
		assert(app.tryApplyRuntimeConfig());
	assert("config" !in app.activeNotices, "An accepted config reload should clear the notice");
	assert(app.agentsByName["work-claude"] is acceptedDefault);
	assert(acceptedDefault.resolveModelSpec("large").model == "after-reload");
	assert(app.agentsByName["other"] !is acceptedAgents["other"]);
	assert(app.agentsByName["other"].driver == AgentDriver.codex);
	assert(app.agent is app.agentsByName["other"]);

	// Register a live socket before aging its session past the new lifetime.
	auto persistence = Persistence(":memory:", Durability.fast);
	auto auth = new AuthGate(true, &persistence, Nullable!PasswordCredential.init,
		lifetime: () => app.config.auth.lifetimeSeconds());
	app.transport = new TransportAdapter(null, WebSocketCallbacks.init,
		null, null, McpCallbacks.init, auth);
	auto sessions = SessionStore(&persistence, () => Clock.currTime());
	auto token = sessions.create(AuthMethod.password, "");
	auto socket = new SubmissionCaptureWebSocket;
	auth.register(socket, sessions.validate(token, "").get.hash);
	persistence.db.db.exec("UPDATE auth_sessions SET last_seen_at = last_seen_at - 10800");
	assert(!sessions.validate(token, "").isNull);
	assert(socket.state == ConnectionState.connected);

	write(configFile, original ~ "auth: {session_lifetime: {hours: 2}}\n");
	assert(app.tryApplyRuntimeConfig());
	foreach (string hash; persistence.db.stmt!"SELECT token_hash FROM auth_sessions".iterate())
		assert(false, "Reload should delete the expired session: " ~ hash);
	assert(socket.state == ConnectionState.disconnected,
		"Reload should disconnect the expired session's WebSocket");
}

version (unittest) private struct TaskTypeLoadNoticeFixture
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
		app.config.workspaces = [WorkspaceConfig(name: "local", root: root)];
		app.config.default_agent = "claude";
		AgentConfig claudeConfig;
		claudeConfig.driver = typeof(claudeConfig.driver)(AgentDriver.claude, true);
		app.config.agents["claude"] = claudeConfig;
		auto fixture = &this;
		app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost(
			onProjectConfigChanged: (string path) {
				fixture.app.onProjectConfigChanged(path);
				if (fixture.onNoticeCleared && fixture.projectNoticeId !in fixture.app.activeNotices)
					fixture.onNoticeCleared();
			},
		));
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string name) => name == "claude",
			&app.reportProjectTaskTypeLoad, &app.configWatcher.ensureProjectWatch);
		app.taskTypeCatalog.reloadGlobal();
		app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
		app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost.init);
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
		assert(projectNoticeId !in app.activeNotices, "Repair should clear the notice via the watcher");
	}


	void assertLoadNotice(string id, string description, string impact, string path)
	{
		auto notice = id in app.activeNotices;
		assert(notice !is null, "Expected load failure notice " ~ id);
		assert(notice.level == NoticeLevel.alert);
		assert(notice.description == description);
		assert(notice.impact == impact);
		assert(notice.action.canFind(path) && notice.action.canFind("syntax error"), notice.action);
	}

	void assertSubmissionRefused(SubmissionCaptureWebSocket socket, string correlationId, int tid)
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
		auto socket = new SubmissionCaptureWebSocket;
		scope (exit) socket.disconnect("test complete", DisconnectType.requested);
		fixture.app.handleRequestTaskTypesMsg(socket, WsMessage(project_path: fixture.project));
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
	assert("task-types" !in fixture.app.activeNotices);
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
	app.archiveManager = new ArchiveManager(ArchiveManagerHost.init, new TreeTurns);

	app.configWatcher.start();
	auto message = WsMessage(type: "create_task", workspace: "local",
		project_path: fixture.project, agent_name: "claude", entry_point: "start",
		correlation_id: "create-with-broken-task-types");
	{
		auto socket = new SubmissionCaptureWebSocket;
		app.clientHub.add(socket);
		scope (exit)
		{
			app.clientHub.remove(socket);
			socket.disconnect("test complete", DisconnectType.requested);
		}
		app.handleCreateTaskMsg(socket, message);
		fixture.assertSubmissionRefused(socket, "create-with-broken-task-types", -1);
	}
	assert(app.persistence.loadTasks().length == 0);
	assert(fixture.projectNoticeId in app.activeNotices);

	fixture.repairThroughWatcher();
	auto socket = new SubmissionCaptureWebSocket;
	app.clientHub.add(socket);
	scope (exit)
	{
		app.clientHub.remove(socket);
		socket.disconnect("test complete", DisconnectType.requested);
	}
	message.correlation_id = "create-after-repair";
	app.handleCreateTaskMsg(socket, message);
	assert(submissionRejectionCount(socket.sent) == 0);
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
	app.persistence.setDraft(tid, "Start work");
	app.tasks[tid] = TaskData(tid, "local", fixture.project);
	app.tasks[tid].history.reset(Watermark.none());
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int id) => id in app.tasks,
	));
	app.tasks[tid].taskType = "worker";
	app.tasks[tid].entryPoint = "start";
	app.tasks[tid].draft = "Start work";
	app.tasks[tid].processQueue = new TaskProcessQueue(
		delegate Promise!ProcessState(ProcessState state) {
			assert(false, "A refused draft must not start the task");
		},
		ProcessState.Dead,
	);
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: (int lookupTid, out ArchiveTaskSnapshot snapshot) {
			snapshot.tid = lookupTid;
			return lookupTid == tid;
		},
	), new TreeTurns);
	auto socket = new SubmissionCaptureWebSocket;
	app.clientHub.add(socket);
	scope (exit) socket.disconnect("test complete", DisconnectType.requested);

	enum nonce = "00000000-0000-4000-8000-00000000003c";
	app.handleUserMessage(socket, testBrowserSubmission(tid, "Start work", nonce));
	fixture.assertSubmissionRefused(socket, nonce, tid);
	auto rows = app.persistence.loadTasks();
	assert(rows.length == 1 && rows[0].tid == tid);
	assert(rows[0].status == TaskStatus.pending && rows[0].description.length == 0);
	assert(rows[0].draft == "Start work");
}

version (unittest) private final class FailingLaunchAgent : CodexAgent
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
	app.config.workspaces = [WorkspaceConfig(name: "local", root: tmp, sandbox: sandbox)];
	AgentConfig codexConfig;
	codexConfig.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
	codexConfig.sandbox.env["HOME"] = tmp;
	codexConfig.sandbox.env["CYDO_CODEX_BIN"] = buildPath(tmp, "codex");
	codexConfig.sandbox.env["CODEX_HOME"] = buildPath(tmp, "codex-profile");
	app.config.agents["codex"] = codexConfig;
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

	app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
		runtimeBase: RuntimeDirBase(tmp, "cydo"),
		bwrapCandidates: Nullable!(string[])([fakeBwrap]),
		getTask: &getTask,
		taskDir: (const TaskData* td) => buildPath(tmp, "task"),
		outputPath: (const TaskData* td) => buildPath(tmp, "task", "output"),
		effectiveCwd: (const TaskData* td) => projectPath,
		worktreePath: (const TaskData* td) => "",
		currentConfig: () => &app.config,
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
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		validateContinuationLaunch: &app.validateContinuationLaunch,
		validateStoredTemplateOverrides: &app.validateStoredTemplateOverrides,
		getTask: &getTask,
		permissionSettings: &permissionSettings,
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
	app.dispatchTool("UnsandboxedCommand", "41", "host-command-call", args, new ToolCallCancellation)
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
	app.config.sandbox = SandboxConfig(
		isolate_filesystem: SetInfo!bool(false),
		isolate_processes: SetInfo!bool(false),
		isolate_environment: SetInfo!bool(false),
	);
	app.config.workspaces = [WorkspaceConfig(name: "local", root: workspaceRoot,
		sandbox: app.config.sandbox)];
	AgentConfig codexConfig;
	codexConfig.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
	codexConfig.sandbox = app.config.sandbox;
	codexConfig.sandbox.env["HOME"] = tmp;
	codexConfig.sandbox.env["CYDO_CODEX_BIN"] = buildPath(tmp, "codex");
	codexConfig.sandbox.env["CODEX_HOME"] = buildPath(tmp, "codex-profile");
	app.config.agents["codex"] = codexConfig;
	AgentConfig claudeConfig;
	claudeConfig.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	claudeConfig.sandbox = app.config.sandbox;
	claudeConfig.sandbox.env["HOME"] = tmp;
	claudeConfig.sandbox.env["CYDO_CLAUDE_BIN"] = buildPath(tmp, "claude");
	claudeConfig.sandbox.env["CLAUDE_CONFIG_DIR"] = buildPath(tmp, "claude-profile");
	app.config.agents["claude"] = claudeConfig;
	AgentConfig copilotConfig;
	copilotConfig.driver = SetInfo!AgentDriver(AgentDriver.copilot, true);
	copilotConfig.sandbox = app.config.sandbox;
	copilotConfig.sandbox.env["HOME"] = tmp;
	copilotConfig.sandbox.env["CYDO_COPILOT_BIN"] = buildPath(tmp, "copilot");
	copilotConfig.sandbox.env["COPILOT_HOME"] = buildPath(tmp, "copilot-profile");
	app.config.agents["copilot"] = copilotConfig;
	app.taskDirTemplate = "{{ workspace_root }}/.cydo/tasks/{{ tid }}";
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, buildPath(tmp, "defs"),
		buildPath(tmp, "defs", "task-types.yaml"),
		&isKnownPromptParityAgent);
	app.tasks[41] = TaskData(41, "local", projectPath);
	app.tasks[41].taskType = "parent";
	app.tasks[41].agentName = "codex";
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		getTask: (int tid) {
			auto td = tid in app.tasks;
			return td is null ? null : &app.tasks[tid];
		},
		workspaces: () => [WorkspaceConfig(name: "local", root: workspaceRoot)],
		taskDirTemplate: () => app.taskDirTemplate,
	));
	app.agentsByName["codex"] = new TestCodexPromptAgent();

	TaskTypeDef* currentTypeDef()
	{
		return app.taskTypeCatalog.getTaskTypesForProject(projectPath).byName("parent");
	}

	app.config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	auto codexPrompt = app.taskSystemPromptForMessage(&app.tasks[41], currentTypeDef(), app.tasks[41].overrides.system_prompt_template);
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
			td.overrides.system_prompt_template.nullify();
		}

		assert(app.taskSystemPromptForMessage(td, null, td.overrides.system_prompt_template) is null);
		td.overrides.system_prompt_template = "{{default}}";
		assertThrown!ConfigFileException(app.taskSystemPromptForMessage(td, null, td.overrides.system_prompt_template));
		td.overrides.system_prompt_template = "REPLACEMENT ROLE";
		auto role = app.taskSystemPromptForMessage(td, null, td.overrides.system_prompt_template);
		assert(app.buildPostCompactionReminder(td.taskType, role).canFind("REPLACEMENT ROLE"));

		app.systemMessageNormalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);
		ContentBlock[] firstMessage;
		string metadata;
		app.renderSessionStartMessage(td, [ContentBlock("text", "original first message")],
			"original first message", null, firstMessage, metadata);
		auto text = extractContentText(firstMessage);
		assert(text.canFind("REPLACEMENT ROLE") && text.canFind("original first message"));
	}

	// Claude receives the role as a developer prompt, but the continuation must validate it.
	{
		auto types = app.taskTypeCatalog.getTaskTypesForProject(projectPath);
		auto parent = types.byName("parent");
		auto destination = types.byName("review");
		destination.system_prompt_template = parent.system_prompt_template;
		parent.knowledge_base = "source knowledge";
		scope (exit)
		{
			destination.system_prompt_template = null;
			parent.knowledge_base = null;
		}

		auto store = Persistence(":memory:", Durability.fast);
		auto tid = store.createTask();
		app.tasks[tid] = TaskData(tid, "local", projectPath);
		scope (exit) app.tasks.remove(tid);
		auto task = &app.tasks[tid];
		task.taskType = "parent";
		task.agentName = "claude";
		task.status = TaskStatus.active;
		task.overrides.system_prompt_template = "{{ default }} ({{ knowledge_base }})";
		auto original = task.overrides;
		store.setTaskType(tid, task.taskType);
		store.setOverrides(tid, toJson(original));
		app.agentsByName["claude"] = new TestClaudePromptAgent;
		assert(app.agentForTask(tid).supportsDeveloperPrompt);
		assert(app.renderTaskRolePrompt(task, parent, original.system_prompt_template).canFind("source knowledge"));

		string diagnostic;
		auto workflow = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			validateContinuationLaunch: &app.validateContinuationLaunch,
			validateStoredTemplateOverrides: &app.validateStoredTemplateOverrides,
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
			taskSystemPromptForMessage: &app.taskSystemPromptForMessage,
			taskDir: &app.taskPathResolver.resolveTaskDirForTask,
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars, string bodyVar) => "",
			emitTaskReload: (int id, TaskReloadReason reason) { assert(false, "Invalid continuation reached submission"); },
		));
		app.config.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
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
		app.config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		assert(!workflow.handleSwitchMode(tid.to!string, "review").isError);
		workflow.spawnContinuation(tid);
		auto saved = store.loadTasks()[0];
		assert(task.status == TaskStatus.failed);
		assert(diagnostic.canFind("System prompt template") && diagnostic.canFind("knowledge_base"), diagnostic);
		assert(task.taskType == "parent" && saved.taskType == "parent");
		assert(task.overrides == original && saved.overrides == toJson(original));
	}

	auto runner = new TaskSessionRunner(TaskSessionRunnerHost(
		runtimeBase: RuntimeDirBase(tmp, "cydo"),
		getTask: (int tid) {
			auto td = tid in app.tasks;
			return td is null ? null : &app.tasks[tid];
		},
		taskDir: (const TaskData* td) => app.taskPathResolver.taskDir(td),
		outputPath: (const TaskData* td) => app.taskPathResolver.outputPath(td),
		effectiveCwd: (const TaskData* td) => app.taskPathResolver.effectiveCwd(td),
		worktreePath: (const TaskData* td) => app.taskPathResolver.worktreePath(td),
		currentConfig: () => &app.config,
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
	assert(!app.tasks[41].isGitCheckout);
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

	app.tasks[41].agentName = "copilot";
	auto copilotLaunch = runner.prepareTaskSessionLaunch(41, new TestCopilotPromptAgent(),
		currentTypeDef());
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

version (unittest) private void writeToolDescriptionLimitFixture(string root,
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

	TaskData[int] tasks;
	tasks[7] = TaskData(7, "local", projectPath);
	tasks[7].taskType = "parent";
	tasks[7].agentName = "claude";

	auto taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		getTask: (int tid) {
			auto td = tid in tasks;
			return td is null ? null : &tasks[tid];
		},
		workspaces: () => [WorkspaceConfig(name: "local", root: workspaceRoot)],
		taskDirTemplate: () => "{{ workspace_root }}/.cydo/tasks/{{ tid }}",
	));

	ToolDescriptionViolation[][] reportedViolations;
	string[] reportedProjects;
	string[] reportedTaskTypes;

	auto runner = new TaskSessionRunner(TaskSessionRunnerHost(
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
	runner.prepareTaskSessionLaunch(7, agent, typeDef);
	assert(reportedViolations.length == 2);
	assert(reportedViolations[1].length == 0);
}

unittest
{
	auto configScratch = TestDir("a");
	App app = new App(configScratch.path);

	auto projectPath = "/tmp/project";
	auto taskType = "review";
	auto noticeId = mcpToolDescriptionLimitNoticeId(projectPath, taskType);
	auto expectedId = "mcp-tool-description-limit:2f746d702f70726f6a656374:review";
	assert(noticeId == expectedId);

	auto violations = [
		ToolDescriptionViolation("review", "Task", 2205, mcpToolDescriptionMaxChars),
		ToolDescriptionViolation("review", "SwitchMode", 2104,
			mcpToolDescriptionMaxChars),
		ToolDescriptionViolation("review", "Handoff", 2055,
			mcpToolDescriptionMaxChars),
		ToolDescriptionViolation("review", "AskUserQuestion", 2001,
			mcpToolDescriptionMaxChars),
	];

	app.reportMcpToolDescriptionLimit(projectPath, taskType, violations);
	auto stored = noticeId in app.activeNotices;
	assert(stored !is null);
	assert(stored.level == NoticeLevel.warning);
	assert(stored.description.canFind("oversized MCP tool descriptions"));
	assert(stored.description.canFind("2000-character limit"));
	assert(stored.impact
		== "Largest violations: review/Task 2205 > 2000; review/SwitchMode 2104 > 2000; review/Handoff 2055 > 2000");
	assert(!stored.impact.canFind("AskUserQuestion"));
	assert(stored.action
		== "Shorten user/project task-type guidance or move verbose guidance into system prompts.");
	assert(stored.action_kind == "");

	app.reportMcpToolDescriptionLimit(projectPath, taskType, []);
	assert((noticeId in app.activeNotices) is null);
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
		out SubmissionCaptureWebSocket socket)
	{
		if (exists(dbPath))
			remove(dbPath);
		auto configScratch = TestDir("a");
		auto app = new App(configScratch.path);
		app.persistence = Persistence(dbPath, Durability.fast);
		app.initializeDraftImageService();
		tid = app.persistence.createTask();
		app.tasks[tid] = TaskData(tid, "local", "/tmp/cydo-app-exit-unavailable");
		app.tasks[tid].taskType = "test";
		app.tasks[tid].status = TaskStatus.active;

		auto unavailable = TaskHistoryResolution.unavailable(UnavailableHistory(
			UnavailableHistoryKind.context, "claude", "session-1",
			"The derived history file does not exist"));
		auto runner = new GatedSubmissionRunner(new GatedSubmissionSession, app);
		runner.resolveTaskHistoryOverride = (int) => unavailable;
		app.taskSessionRunner = runner;

		// `App.start()` (not `App`'s default constructor) is what wires
		// historyPipeline/jsonlTracker/derivedTextJobs in production; this
		// fixture wires the same collaborators by hand, using the App's own
		// private resolveTaskHistory/reportUnavailableHistory so the exit
		// path under test exercises the real reporting logic.
		app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: (int lookupTid) {
				auto task = lookupTid in app.tasks;
				return task is null ? null : task;
			},
			resolveTaskHistory: &app.resolveTaskHistory,
			reportUnavailableHistory: &app.reportUnavailableHistory,
			makeTaskDiagnosticEventJson: &app.makeTaskDiagnosticEventJson,
			sendToSubscribed: &app.clientHub.sendToSubscribed,
		));
		app.jsonlTracker.getTask = (int lookupTid) {
			auto task = lookupTid in app.tasks;
			return task is null ? null : task;
		};
		app.jsonlTracker.resolveTaskHistory = &app.resolveTaskHistory;
		app.derivedTextJobs = new DerivedTextJobs(DerivedTextJobsHost(
			getTask: (int lookupTid) {
				auto task = lookupTid in app.tasks;
				return task is null ? null : task;
			},
			suggestionsEnabled: () => app.config.suggestions,
		));

		reloadCount = new int;
		// Capture the pointer by value, not the `out` parameter itself: the
		// closure outlives this call frame, so closing over `reloadCount`
		// directly would leave it pointing at a dangling slot in the caller.
		auto reloadCountRef = reloadCount;
		socket = new SubmissionCaptureWebSocket((string payload) {
			if (payload.canFind(`"type":"task_reload"`))
				(*reloadCountRef)++;
		});
		app.clientHub.add(socket);
		return app;
	}

	// Sub-case A: history was never loaded live (the common case — nobody
	// was viewing the task). ensureHistoryLoadedForExit performs the
	// resolution itself and must not report it.
	void checkNeverLoaded(bool delegate(App, int) reset, string dbSuffix)
	{
		auto dbPathScratch = TestDir("a");
		auto dbPath = buildPath(dbPathScratch.path, "cydo-app-exit-unavailable");
		scope(exit) if (exists(dbPath)) remove(dbPath);
		int tid;
		int* reloadCount;
		SubmissionCaptureWebSocket socket;
		auto app = buildFixture(dbPath, tid, reloadCount, socket);
		scope(exit)
		{
			socket.disconnect("test complete", DisconnectType.requested);
			app.clientHub.remove(socket);
		}

		assert(!app.tasks[tid].history.isLoaded);
		auto historyResolution = app.historyPipeline.ensureHistoryLoadedForExit(tid);
		assert(app.tasks[tid].history.isLoaded);
		app.jsonlTracker.finalReconcileJsonlIfPresent(tid, historyResolution);
		assert(*reloadCount == 0, "pre-boundary exit-path load/reconcile must not report");

		auto reloadEmitted = reset(app, tid);
		assert(reloadEmitted);
		assert(*reloadCount == 1, "post-exit reset must report exactly once: " ~ dbSuffix);
	}

	// Sub-case B: history was already loaded live before onExit ran (a
	// client was subscribed), so ensureHistoryLoadedForExit short-circuits.
	// finalReconcileJsonlIfPresent must self-resolve without reporting.
	void checkAlreadyLoaded(bool delegate(App, int) reset, string dbSuffix)
	{
		auto dbPathScratch = TestDir("a");
		auto dbPath = buildPath(dbPathScratch.path, "cydo-app-exit-unavailable");
		scope(exit) if (exists(dbPath)) remove(dbPath);
		int tid;
		int* reloadCount;
		SubmissionCaptureWebSocket socket;
		auto app = buildFixture(dbPath, tid, reloadCount, socket);
		scope(exit)
		{
			socket.disconnect("test complete", DisconnectType.requested);
			app.clientHub.remove(socket);
		}
		app.tasks[tid].history.reset(Watermark.unreadable());
		app.tasks[tid].history.load((ulong) => LoadedHistory.init);
		assert(app.tasks[tid].history.isLoaded);
		app.clientHub.subscribe(socket, tid);

		auto historyResolution = app.historyPipeline.ensureHistoryLoadedForExit(tid);
		assert(historyResolution.isNull, "already-loaded history must short-circuit");
		app.jsonlTracker.finalReconcileJsonlIfPresent(tid, historyResolution);
		assert(*reloadCount == 0, "pre-boundary exit-path load/reconcile must not report");

		auto reloadEmitted = reset(app, tid);
		assert(reloadEmitted);
		assert(*reloadCount == 1, "post-exit reset must report exactly once: " ~ dbSuffix);
		assert(socket.sent.length == 1);
		@JSONPartial struct ReloadProbe { string type; int tid; string reason; }
		auto reload = jsonParse!ReloadProbe(socket.sent[0]);
		assert(reload.type == "task_reload" && reload.tid == tid && reload.reason == TaskReloadReason.history_unavailable);
		assert(app.tasks[tid].history.length == 1);
	}

	// resetHistoryWatermarkAfterExit — the default onExit branch.
	checkNeverLoaded((App app, int tid) => app.resetHistoryWatermarkAfterExit(tid), "after-exit");
	checkAlreadyLoaded((App app, int tid) => app.resetHistoryWatermarkAfterExit(tid), "after-exit");
	// resetHistoryWatermarkOnly — used on startup failure and during undo.
	checkNeverLoaded((App app, int tid) => app.resetHistoryWatermarkOnly(tid), "only");
	checkAlreadyLoaded((App app, int tid) => app.resetHistoryWatermarkOnly(tid), "only");
}

version (unittest) private final class ArchivePendingExitProbeRunner : TaskSessionRunner
{
	bool pending = true;
	int deliveries;

	this()
	{
		super(TaskSessionRunnerHost.init);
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

unittest
{
	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[1] = TaskData(1, "local", "/tmp/cydo-archive-pending-exit");
	auto runner = new ArchivePendingExitProbeRunner;
	app.taskSessionRunner = runner;
	assert(app.updateArchiveTaskState(1, true, true));
	assert(runner.deliveries == 1 && !runner.pending);
	assert(app.tasks[1].archived && app.tasks[1].archiving);
	assert(app.updateArchiveTaskState(1, false, false));
	assert(runner.deliveries == 1);
	assert(!app.tasks[1].archived && !app.tasks[1].archiving);
}


@("Malformed Claude transcript attachments leave the native submission pending")
unittest
{
	enum uuid = "00000000-0000-4000-8000-000000000001";
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto mirrorScratch = fixture.attachClaudeMirror(tid);
	auto td = &app.tasks[tid];
	td.reserveNativeSubmission(uuid, true, td.history.generation, "nonce");

	enum attachment = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"`
		~ uuid ~ `"}}`;
	foreach (line; ["", `"attachment"`, attachment ~ " garbage"])
	{
		// Exercise the admission callback directly since the mirror can filter malformed rows upstream.
		app.admitClaudeQueueRow(tid, line, 1, false, null);
		assert(td.nativeSubmission(uuid).tailState == SubmissionTailState.pending, line);
	}

	assert(app.admitClaudeQueueRow(tid, attachment, 2, false, null));
	assert(td.nativeSubmission(uuid).tailState == SubmissionTailState.absorbed);
}

@("Malformed Claude mirror rows use a partially parsed UUID only for diagnostics")
unittest
{
	import cydo.domain.tasks.model : parseTaskEnvelope;
	enum uuid = "00000000-0000-4000-8000-000000000001";
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto mirrorScratch = fixture.attachClaudeMirror(tid);
	auto td = &app.tasks[tid];
	td.reserveNativeSubmission(uuid, true, td.history.generation, "nonce");

	assert(app.admitClaudeQueueRow(tid, `{"type":"user"} trailing`, 1, false, null));
	assert(td.history.length == 0);
	@JSONPartial static struct Diagnostic { string subject, body; }
	foreach (spelling; [uuid, `\u0030` ~ uuid[1 .. $]])
	{
		assert(!app.admitClaudeQueueRow(tid,
			`{"type":"user","uuid":"` ~ spelling ~ `"} []`, 2, false, null));
		assert(td.nativeSubmission(uuid).tailState == SubmissionTailState.pending);
		assert(td.history.length == 1, "same-generation rejection appended a second diagnostic");
		auto envelope = jsonParse!TaskEventEnvelope(cast(string) td.history[0].toGC());
		auto diagnostic = jsonParse!Diagnostic(envelope.event.json);
		assert(diagnostic.body.canFind("Live mirror row " ~ uuid ~ ": "));
	}
	app.jsonlTracker.invalidateLineage(tid);
	td.history.reset(Watermark.none());
	td.clearSubmissionCorrelationState();
	auto reopenedMirror = fixture.attachClaudeMirror(tid);
	td.reserveNativeSubmission(uuid, true, td.history.generation, "new-nonce");
	assert(!app.admitClaudeQueueRow(tid,
		`{"type":"user","uuid":"\u0030` ~ uuid[1 .. $] ~ `"} []`, 2, false, null));
	assert(td.history.length == 1);
	auto diagnostic = parseTaskEnvelope!Diagnostic(cast(string) td.history[0].toGC()).event;
	assert(diagnostic.subject == "Failed to load session history");
	assert(diagnostic.body.canFind("Live mirror row " ~ uuid ~ ": "));
}

@("Claude mirror recognizes the canonical echo after nested user-shaped tool input")
unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-verify-42206-tail.sqlite");
	if (exists(dbPath)) remove(dbPath);
	scope(exit) if (exists(dbPath)) remove(dbPath);
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	auto mirrorScratch = fixture.attachClaudeMirror(fixture.tid);
	td.reserveNativeSubmission("local-echo", true, td.history.generation);
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"assistant","uuid":"assistant-row","apiBlockIndex":0,"message":{"id":"msg_api","content":[{"type":"tool_use","id":"tool-id","name":"mcp__test__save","input":{"type":"user","nested":{"type":"assistant","isMeta":true,"isSidechain":true,"subtype":"compact_boundary","operation":"queue-operation"}}}]}}`]);
	fixture.app.jsonlTracker.ingestMirrorRows(fixture.tid, [
		`{"type":"user","uuid":"local-echo","message":{"role":"user","content":"next"}}`]);
	assert(td.nativeSubmission("local-echo").tailState == SubmissionTailState.canonical);
}

@("Post-compaction reminder echo arms the in-flight guard")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.config.system_keyword = "SYSTEM";
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	auto reminder = systemMessagePrefix(fixture.app.config.system_keyword,
		KnownSystemMessageKind.postCompactionTaskModeReminder) ~ "\n\nTask mode reminder";
	foreach (parentToolUseId; [null, "parent-tool"])
	{
		td.compactionReminderInFlight = false;
		ItemStartedEvent event;
		event.item_id = "reminder-echo";
		event.item_type = "user_message";
		event.content = [ContentBlock("text", reminder)];
		event.parent_tool_use_id = parentToolUseId;
		fixture.app.planHistoryBroadcast(fixture.tid, TranslatedEvent(toJson(event), null));
		assert(td.compactionReminderInFlight);
	}
}

version (unittest) private void withLegacyLastActiveTask(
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
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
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

unittest
{
	import std.datetime : SysTime;
	import std.file : append, setTimes, write;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	withLegacyLastActiveTask((fixture, runner, path) {
		enum timestamp = "2026-03-30T14:29:14.993Z";
		auto expected = SysTime.fromISOExtString(timestamp).stdTime;
		write(path, `{"type":"assistant","timestamp":"` ~ timestamp ~ `"}` ~ "\n"
			~ "{\"type\":\"mode\"}\n");
		auto task = &fixture.app.tasks[fixture.tid];
		auto agent = new ClaudeCodeAgent;
		runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.access(
			HistoryAccess(agent, NativeHistoryProfile(agent.driver, tempDir()),
				task.agentSessionId, path));

		fixture.app.recoverLastActive();
		assert(task.lastActive == expected);
		assert(fixture.app.persistence.loadTasks()[0].lastActive == expected);

		append(path, "{\"type\":\"last-prompt\"}\n");
		auto newer = SysTime.fromISOExtString("2026-03-31T00:00:00Z");
		setTimes(path, newer, newer);
		// Simulate reloading the persisted value on the next startup.
		task.lastActive = fixture.app.persistence.loadTasks()[0].lastActive;
		runner.resolveTaskHistoryOverride = delegate TaskHistoryResolution(int tid) {
			assert(false, "Recovered tasks must not resolve history again");
		};
		fixture.app.recoverLastActive();
		assert(task.lastActive == expected);
		assert(fixture.app.persistence.loadTasks()[0].lastActive == expected);
	});
}

unittest
{
	import std.file : write;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	foreach (malformed; ["", "invalid JSON", "{}",
		`{"type":"attachment","timestamp":"bogus"}`])
	{
		withLegacyLastActiveTask((fixture, runner, path) {
			write(path, malformed.length != 0
				? "{\"type\":\"user\",\"timestamp\":\"2026-03-30T14:29:14Z\"}\n" ~ malformed ~ "\n"
				: "{\"type\":\"last-prompt\"}\n");
			auto task = &fixture.app.tasks[fixture.tid];
			auto agent = new ClaudeCodeAgent;
			runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.access(
				HistoryAccess(agent, NativeHistoryProfile(agent.driver, tempDir()),
					task.agentSessionId, path));

			fixture.app.recoverLastActive();
			assert(task.lastActive == task.createdAt);
			assert(fixture.app.persistence.loadTasks()[0].lastActive
				== (malformed.length != 0 ? 0 : task.createdAt));
		});
	}
}

unittest
{
	import cydo.workflow.history.native_history : DriverHistoryTestAgent;

	withLegacyLastActiveTask((fixture, runner, path) {
		auto task = &fixture.app.tasks[fixture.tid];
		auto agent = new DriverHistoryTestAgent;
		runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.access(
			HistoryAccess.driverServed(agent,
				NativeHistoryProfile(agent.driver, "/unused-profile"), task.agentSessionId));

		fixture.app.recoverLastActive();
		assert(task.lastActive == task.createdAt);
		assert(fixture.app.persistence.loadTasks()[0].lastActive == task.createdAt);
	});
}

unittest
{
	withLegacyLastActiveTask((fixture, runner, path) {
		auto task = &fixture.app.tasks[fixture.tid];
		runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.unavailable(
			UnavailableHistory(UnavailableHistoryKind.context, "claude",
				task.agentSessionId, "The derived history file does not exist"));

		fixture.app.recoverLastActive();
		assert(task.lastActive == task.createdAt);
		assert(fixture.app.persistence.loadTasks()[0].lastActive == 0);
	});
}

@("An armed guard suppresses a second post-compaction reminder")
unittest
{
	import cydo.protocol : SessionCompactedEvent;

	auto gitEnv = testGitEnvironment();
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-compaction-reminder");
	if (exists(root)) rmdirRecurse(root);
	scope(exit) rmdirRecurse(root);
	mkdirRecurse(buildPath(root, "system_prompts"));
	write(buildPath(root, "system_prompts", "master.md"), "{{ role_prompt }}");
	write(buildPath(root, "system_prompts", "test.md"), "Test task instructions");
	// The catalog synthesizes a blank entry point whose prompt must exist.
	mkdirRecurse(buildPath(root, "prompts"));
	write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions,
		"task_types:\n"
		~ "  test:\n"
		~ "    model_class: large\n"
		~ "    system_prompt_template: system_prompts/test.md\n");

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto td = &app.tasks[fixture.tid];
	// Use the fixture's Codex agent, which receives task instructions as user messages.
	td.agentName = "test";
	td.projectPath = root;
	app.config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	app.config.workspaces = [WorkspaceConfig(name: "local", root: root)];
	app.config.system_keyword = "SYSTEM";
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, definitions, (string name) => true);
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		workspaces: () => [WorkspaceConfig(name: "local", root: root)],
		taskDirTemplate: () => "{{ workspace_root }}/tasks/{{ tid }}",
	));
	app.systemMessageNormalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);

	auto compacted = TranslatedEvent(toJson(SessionCompactedEvent.init), null);
	app.planHistoryBroadcast(fixture.tid, compacted);
	assert(fixture.session.sendCalls == 1, "The first compaction must submit a reminder");
	assert(td.compactionReminderInFlight);

	app.planHistoryBroadcast(fixture.tid, compacted);
	assert(fixture.session.sendCalls == 1, "An in-flight reminder must suppress a second submission");

	// A catalog reload removed the role while the task was still running.
	td.compactionReminderInFlight = false;
	td.taskType = "vanished-type";
	td.overrides.system_prompt_template = "{{ default }}";
	auto historyLength = td.history.length;
	app.historyPipeline.broadcastTask(fixture.tid, compacted);
	assert(td.history.length == historyLength + 1);
	assert(fixture.submissionMessages[$ - 1].canFind(`"type":"session/compacted"`));
	drainNextTicks();

	assert(fixture.session.sendCalls == 1 && !td.compactionReminderInFlight);
	assert(td.history.length == historyLength + 2);
	assert(fixture.socket.sent.canFind!(payload => payload.canFind("Failed to deliver post-compaction reminder")
		&& payload.canFind("nothing further down the prompt search path")));

}

version (unittest) private final class DriverHistoryTurnFixture
{
	GatedSubmissionFixture base;
	Promise!DriverHistory[] reads;
	TaskData* td;

	this(string root)
	{
		import cydo.workflow.history.native_history : DriverHistoryTestAgent;

		base = new GatedSubmissionFixture(":memory:", root);
		auto app = base.app;
		app.config.suggestions = false;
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
			publishSnapshot: (int tid) => app.broadcastTaskUpdate(tid),
		);
		td = &app.tasks[base.tid];
		td.agentName = "claude";
		td.history.reset(Watermark.driverServed());
	}
}

// A turn that ends without result text becomes alive at once; only the
// notification text waits for the history read.
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new DriverHistoryTurnFixture(projectScratch.path);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto td = fixture.td;
	fixture.base.app.onTaskTurnCompletedAlive(fixture.base.tid);
	assert(td.status == TaskStatus.alive && td.needsAttention);
	assert(td.notificationBody.length == 0 && fixture.reads.length == 1);

	auto updates = fixture.base.publicationOrder.length;
	fixture.reads[0].fulfill(DriverHistory([TranslatedEvent(
		`{"type":"item/started","item_id":"a","item_type":"text","text":"last words"}`, null)], 0));
	drainNextTicks();
	assert(td.notificationBody == "last words");
	assert(fixture.base.publicationOrder[updates .. $] == ["task_update"]);
}

@("Notification text skips an unconfirmed user envelope")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	auto task = &fixture.app.tasks[fixture.tid];
	enum assistant = `{"type":"item/started","item_id":"a","item_type":"text","text":"last words"}`;
	task.history.appendLive(Data(toJson(TaskEventEnvelope(fixture.tid, 0,
		JSONFragment(assistant))).representation), null);
	fixture.app.historyPipeline.appendUnconfirmedUserMessage(fixture.tid,
		[ContentBlock("text", "provisional")], null, null, "nonce");
	assert(task.history.length == 2);

	assert(fixture.app.extractLastAssistantText(fixture.tid) == "last words");
}

@("Notification text rejects an envelope without either event key")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	fixture.app.tasks[fixture.tid].history.appendLive(Data(`{"tid":7,"ts":0}`), null);

	assertThrown!AssertError(fixture.app.extractLastAssistantText(fixture.tid));
}

// A configured singleton finishes its turn without raising a notification.
unittest
{
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-singleton-turn");
	scope(exit) rmdirRecurse(root);
	mkdirRecurse(buildPath(root, "prompts"));
	write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(root, "prompts", "start.md"), "{{task_description}}\n");
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions,
		"task_types:\n"
		~ "  test:\n"
		~ "    model_class: large\n"
		~ "singletons:\n"
		~ "  turn_test_singleton:\n"
		~ "    task_type: test\n"
		~ "    title: Turn test singleton\n"
		~ "    description: Turn test singleton\n"
		~ "    prompt_template: prompts/start.md\n");

	auto projectScratch = TestDir("a");
	auto fixture = new DriverHistoryTurnFixture(projectScratch.path);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.base.app;
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, definitions, (string name) => true);
	auto td = fixture.td;
	td.projectPath = root;
	td.entryPoint = "turn_test_singleton";
	td.resultText = "Singleton finished";
	app.touchAndPersistLastActive(fixture.base.tid);
	auto lastActive = td.lastActive;

	app.onTaskTurnCompletedAlive(fixture.base.tid);

	assert(td.status == TaskStatus.alive);
	assert(td.lastActive == lastActive);
	assert(!td.needsAttention);
	assert(td.notificationBody.length == 0);
	auto row = app.persistence.loadTasks()[0];
	assert(row.lastActive == td.lastActive);
	assert(!row.needsAttention);
}

// The session exits while the text is being read: the stale read and its
// replacement settle without touching the failed task.
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new DriverHistoryTurnFixture(projectScratch.path);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto td = fixture.td;
	fixture.base.app.onTaskTurnCompletedAlive(fixture.base.tid);
	assert(fixture.reads.length == 1);

	td.history.reset(Watermark.driverServed());
	td.status = TaskStatus.failed;
	auto updates = fixture.base.publicationOrder.length;
	fixture.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();
	assert(fixture.reads.length == 2);
	fixture.reads[1].fulfill(DriverHistory([TranslatedEvent(
		`{"type":"item/started","item_id":"a","item_type":"text","text":"last words"}`, null)], 0));
	drainNextTicks();
	assert(td.status == TaskStatus.failed && td.notificationBody.length == 0);
	assert(fixture.base.publicationOrder.length == updates);
}

// A release followed by a new claim in the same transition must leave all
// subscribers busy. Replay establishes the starting policy for each socket.
unittest
{
	import cydo.domain.tasks.model : HistoryOperationsMessage;
	import cydo.domain.tasks.history_operations : HistoryOperationMechanism;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	auto runner = new GatedSubmissionRunner(null, app);
	auto agent = new TestCodexPromptAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, "/unused-profile"), "driver-session");
	runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.access(access);
	app.taskSessionRunner = runner;
	enum tid = 42;
	app.tasks[tid] = TaskData(tid, "local", "/tmp");
	auto task = &app.tasks[tid];
	task.agentName = "codex";
	auto ws = new SubmissionCaptureWebSocket;
	scope (exit) ws.disconnect("test complete", DisconnectType.requested);
	app.clientHub.add(ws);
	app.clientHub.subscribe(ws, tid, Nullable!HistoryOperations(
		app.historyOperationsForTask(tid, agent)));

	task.beginConfirmedNativeUndo();
	app.scheduleHistoryOperations(tid);
	drainNextTicks();
	assert(ws.sent.length == 1);
	auto busy = jsonParse!HistoryOperationsMessage(ws.sent[0]);
	assert(busy.history_operations.fork.agent_turn == HistoryOperationMechanism.none);

	task.completeVerifiedNativeUndoCleanup();
	app.scheduleHistoryOperations(tid);
	task.beginConfirmedNativeUndo();
	app.scheduleHistoryOperations(tid);
	assert(ws.sent.length == 1, "A compound transition cannot publish synchronously");
	drainNextTicks();
	assert(ws.sent.length == 1, "A release and reacquisition must not advertise Fork");

	task.completeVerifiedNativeUndoCleanup();
	app.scheduleHistoryOperations(tid);
	drainNextTicks();
	assert(ws.sent.length == 2);
	auto ready = jsonParse!HistoryOperationsMessage(ws.sent[1]);
	assert(ready.history_operations.fork.agent_turn == HistoryOperationMechanism.codex_native);
}

// Editing rewrites a history file. A driver-served history has none: both
// edits are refused, and nothing is loaded for them.
unittest
{
	import cydo.workflow.history.native_history : DriverHistoryTestAgent;
	import cydo.workflow.tasks.mutations : TaskMutationService, TaskMutationServiceHost;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto agent = new DriverHistoryTestAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, "/unused-profile"), "driver-session");
	auto service = new TaskMutationService(TaskMutationServiceHost(
		getTask: (int tid) => tid in app.tasks,
		historyOwner: (int tid) => HistoryOwner.none,
		resolveTaskHistory: (int tid) => TaskHistoryResolution.access(access),
		ensureHistoryLoaded: (int tid) {
			assert(0, "A refused edit must not load history");
		},
	));
	auto td = &app.tasks[fixture.tid];
	td.agentSessionId = "driver-session";
	td.history.reset(Watermark.driverServed());

	WsMessage message;
	message.tid = fixture.tid;
	message.seq = 0;
	message.anchor = "enqueue-1";
	service.handleEditRawEvent(fixture.socket, message);
	assert(fixture.socket.sent[$ - 1].canFind("Editing events is not supported for this agent"));
	service.handleEditMessage(fixture.socket, message);
	assert(fixture.socket.sent[$ - 1].canFind("Editing messages is not supported for this agent"));
	assert(!td.history.isLoaded);
}

unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import std.file : readText;

	auto pathScratch = TestDir("a");
	auto path = buildPath(pathScratch.path, "cydo-app-copilot-edit-message.jsonl");
	enum original = `{"type": "user.message", "id": "user-id", "data": {"content": "original"}}` ~ "\n";
	write(path, original);
	scope(exit) remove(path);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto agent = new CopilotAgent;
	auto access = HistoryAccess(agent,
		NativeHistoryProfile(agent.driver, tempDir()), "copilot-session", path);
	app.tasks[fixture.tid].agentSessionId = access.sessionId;
	app.taskMutationService = new TaskMutationService(TaskMutationServiceHost(
		getTask: (int tid) => tid in app.tasks,
		historyOwner: (int tid) => HistoryOwner.none,
		resolveTaskHistory: (int tid) => TaskHistoryResolution.access(access),
		invalidateJsonlLineage: (int tid) {
			assert(0, "A refused edit must not invalidate Copilot history");
		},
	));

	auto repliesBefore = fixture.socket.sent.length;
	app.handleEditMessage(fixture.socket, WsMessage(
		tid: fixture.tid, anchor: "user-id", content: JSONFragment(toJson("replacement"))));
	assert(fixture.socket.sent.length == repliesBefore + 1, "Expected an edit refusal");
	auto reply = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(reply.type == "error" && reply.tid == fixture.tid
		&& reply.message == "Editing messages is not supported for this agent");
	assert(readText(path) == original, "A refused edit must leave Copilot history intact");
	drainNextTicksAndDueTimers();
}

version (unittest) private final class CodexOfferFixture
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
		import cydo.workflow.discovery.service : NativeSessionKey;

		base = new GatedSubmissionFixture(restart ? ":memory:" : dbPath, root);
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
		app.config.sandbox = sandbox;
		app.config.agents["test"].sandbox = sandbox;
		app.config.agents["test"].sandbox.env["HOME"] = root;
		app.config.agents["test"].sandbox.env["CYDO_CODEX_BIN"] = buildPath(root, "codex");
		app.config.agents["test"].sandbox.env["CODEX_HOME"] = profileRoot;
		app.config.workspaces = [WorkspaceConfig(name: "local", root: root, sandbox: sandbox)];
		app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
		app.discoveryService.workspacesInfo = [
			WorkspaceInfo("local", [ProjectInfo("project", projectPath, false, true)])
		];
		app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
			runtimeBase: app.runtimeBase,
			getTask: (int taskId) => taskId in app.tasks,
			currentConfig: () => &app.config,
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
			reportUnavailableHistory: &app.reportUnavailableHistory,
			makeTaskDiagnosticEventJson: &app.makeTaskDiagnosticEventJson,
			sendBrowserSubmissionReceipt: &app.sendBrowserSubmissionReceipt,
			isSubscribed: &app.clientHub.isSubscribed,
			sendBufferedHistory: &app.clientHub.sendToSubscribedExcept,
			sendReplaySupplementalState: (WebSocketAdapter ws, int taskId) {},
			subscribe: (WebSocketAdapter ws, int taskId, Nullable!HistoryOperations) {},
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
		app.withDiscoveryMutationTransaction(() {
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

@("An unchanged importable rescan preserves the task and history silently")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto queue = app.tasks[tid].processQueue;
	auto generation = app.tasks[tid].history.generation;
	auto createdAt = app.tasks[tid].createdAt;
	auto rows = app.persistence.loadTasks();
	auto count = app.tasks.length;

	fixture.reconcile(2, [fixture.specFor(2)]);

	assert(app.tasks.length == count && app.persistence.loadTasks() == rows);
	assert(app.tasks[tid].processQueue is queue && app.tasks[tid].createdAt == createdAt);
	assert(app.tasks[tid].history.generation == generation);
	assert(app.importableScanRecords_[tid].scanGeneration == 2);
	assert(app.resolveTaskHistory(tid).kind == TaskHistoryResolutionKind.access);
	fixture.assertTaskFrames([]);
}

@("Changed importable metadata is persisted and broadcast on the existing task")
unittest
{
	import std.algorithm : find;
	alias TaskFrame = CodexOfferFixture.TaskFrame;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto createdAt = app.tasks[tid].createdAt;
	auto spec = fixture.specFor(2);
	spec.title = "Updated Codex thread";
	spec.lastActive++;
	spec.projectPath = buildPath(root, "other-project");
	mkdirRecurse(spec.projectPath);

	fixture.reconcile(2, [spec]);

	auto rows = app.persistence.loadTasks().find!(row => row.tid == tid);
	assert(rows.length > 0);
	auto row = rows[0];
	auto task = &app.tasks[tid];
	assert(task.title == spec.title && task.lastActive == spec.lastActive
		&& task.projectPath == spec.projectPath && task.createdAt == createdAt);
	assert(row.title == spec.title && row.lastActive == spec.lastActive
		&& row.projectPath == spec.projectPath && row.createdAt == createdAt);
	fixture.assertTaskFrames([TaskFrame("task_updated", tid)]);
}

@("Changed importable locator announces a deferred history reset")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto generation = app.tasks[tid].history.generation;
	auto spec = fixture.specFor(2);
	spec.scanRecord.discovered.mtime++;

	fixture.reconcile(2, [spec]);

	auto history = &app.tasks[tid].history;
	assert(history.generation == generation + 1);
	assert(history.watermark == App.historyWatermark(app.resolveTaskHistory(tid).requireAccess()));
	fixture.assertTaskFrames([CodexOfferFixture.TaskFrame("task_reload", tid)]);
}

@("Changed importable locator reloads history that was already requested")
unittest
{
	alias TaskFrame = CodexOfferFixture.TaskFrame;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto tid = fixture.tid;
	fixture.requestHistory();
	assert(fixture.driverReads == 1 && fixture.app.tasks[tid].history.isLoaded);
	fixture.base.socket.sent = null;
	auto spec = fixture.specFor(2);
	spec.scanRecord.discovered.mtime++;

	fixture.reconcile(2, [spec]);

	auto history = &fixture.app.tasks[tid].history;
	assert(!history.isLoaded && !history.isLoading && history.watermark.isDeferred);
	fixture.assertTaskFrames([TaskFrame("task_reload", tid)]);

	fixture.requestHistory();
	assert(fixture.driverReads == 2 && history.isLoaded);
}

@("In-flight import preview retries validate the current workspace")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	fixture.firstRead = new Promise!DriverHistory;
	auto disconnected = new SubmissionCaptureWebSocket;
	app.handleWsMessage(disconnected, toJson(RequestHistory(tid: tid, workspace: "local")));
	fixture.requestHistory();
	assert(fixture.driverReads == 1 && app.tasks[tid].history.isLoading);

	auto spec = fixture.specFor(2);
	spec.scanRecord.discovered.mtime++;
	spec.scanRecord.producingContexts = [ConfiguredNativeHistoryContext("test", "remaining", "", false)];
	app.config.workspaces[0].name = "remaining";
	app.discoveryService.workspacesInfo[0].name = "remaining";
	fixture.reconcile(2, [spec]);
	assert(!app.tasks[tid].history.isLoaded && !app.tasks[tid].history.isLoading);
	fixture.base.socket.sent = null;
	disconnected.disconnect("preview waiter disconnected", DisconnectType.requested);

	fixture.firstRead.fulfill(DriverHistory([TranslatedEvent(CodexOfferFixture.retainedEvent, null)], 0));
	drainNextTicks();
	assert(fixture.driverReads == 1 && !app.tasks[tid].history.isLoaded && !app.tasks[tid].history.isLoading);
	assert(disconnected.sent.length == 0);
	auto frames = fixture.base.socket.sent;
	assert(frames.length == 2, toJson(frames));
	auto update = jsonParse!TaskUpdatedMessage(frames[0]);
	assert(update.type == "task_updated" && update.task.tid == tid
		&& update.task.import_workspaces.get == ["remaining"]);
	auto error = jsonParse!ErrorMessage(frames[1]);
	assert(error.type == "error" && error.tid == tid
		&& error.message == "The selected workspace does not contain the import preview checkout");

	fixture.requestHistory("remaining");
	assert(fixture.driverReads == 2 && app.tasks[tid].history.isLoaded);
	assert(fixture.base.socket.sent[$ - 1].canFind(`"type":"task_history_end"`));
}

@("A mixed importable scan publishes only the new offer")
unittest
{
	import std.algorithm : find;
	alias TaskFrame = CodexOfferFixture.TaskFrame;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto kept = fixture.specFor(2);
	auto added = kept;
	added.scanRecord.key.sessionId = "added-session";
	added.scanRecord.discovered.sessionId = "added-session";
	added.scanRecord.discovered.exactHistoryPath = buildPath(fixture.profileRoot, "sessions", "added.jsonl");
	write(added.scanRecord.discovered.exactHistoryPath, "{}\n");

	fixture.reconcile(2, [kept, added]);

	auto offers = app.persistence.loadImportableIdentities();
	assert(offers.length == 2);
	auto newOffer = offers.find!(offer => offer.sessionId == "added-session");
	assert(newOffer.length > 0);
	auto newTid = newOffer[0].tid;
	assert(newTid != fixture.tid && fixture.tid in app.tasks && newTid in app.tasks);
	assert(app.importableScanRecords_.length == 2);
	assert(app.importableScanRecords_[fixture.tid].scanGeneration == 2
		&& app.importableScanRecords_[newTid].scanGeneration == 2);
	fixture.assertTaskFrames([TaskFrame("task_created", newTid), TaskFrame("task_updated", newTid)]);
}

@("A persisted importable offer keeps its task ID after restart")
unittest
{
	import std.uuid : randomUUID;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto path = buildPath(root, "tasks.sqlite");
	int tid;
	ImportableTaskSpec spec;
	{
		auto first = new CodexOfferFixture(root, path);
		tid = first.tid;
		spec = first.specFor(1);
		first.base.socket.disconnect("test complete", DisconnectType.requested);
		first.app.persistence = Persistence.init;
	}
	auto fixture = new CodexOfferFixture(root, path, true);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	assert(app.tasks[tid].status == TaskStatus.importable);
	assert(app.resolveTaskHistory(tid).kind == TaskHistoryResolutionKind.unavailable);
	assert(!app.tasks[tid].history.isLoaded && !app.tasks[tid].history.isLoading);
	assert(app.tasks[tid].history.watermark == Watermark.unreadable());

	fixture.reconcile(1, [spec]);

	auto offers = app.persistence.loadImportableIdentities();
	assert(offers.length == 1 && offers[0].tid == tid);
	assert(app.importableScanRecords_[tid].scanGeneration == 1);
	assert(app.tasks[tid].history.watermark == App.historyWatermark(
		app.resolveTaskHistory(tid).requireAccess()));
	fixture.assertTaskFrames([CodexOfferFixture.TaskFrame("task_reload", tid)]);
}

@("The same importable session under a changed profile gets a new task ID")
unittest
{
	alias TaskFrame = CodexOfferFixture.TaskFrame;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto spec = fixture.specFor(2);
	auto profileRoot = buildPath(root, "other-profile");
	auto sessions = buildPath(profileRoot, "sessions");
	mkdirRecurse(sessions);
	spec.scanRecord.key.profileRoot = profileRoot;
	spec.scanRecord.discovered.exactHistoryPath = buildPath(sessions, "rollout.jsonl");
	write(spec.scanRecord.discovered.exactHistoryPath, "{}\n");
	app.config.agents["test"].sandbox.env["CODEX_HOME"] = profileRoot;

	fixture.reconcile(2, [spec]);

	auto offers = app.persistence.loadImportableIdentities();
	assert(offers.length == 1);
	auto newTid = offers[0].tid;
	assert(newTid != fixture.tid && offers[0].profileRoot == profileRoot
		&& offers[0].sessionId == fixture.sessionId);
	assert(fixture.tid !in app.tasks && fixture.tid !in app.importableScanRecords_
		&& newTid in app.tasks);
	fixture.assertTaskFrames([
		TaskFrame("task_deleted", fixture.tid), TaskFrame("task_created", newTid),
		TaskFrame("task_updated", newTid),
	]);
}

@("An importable rescan leaves a promoted task in place")
unittest
{
	import std.algorithm : find;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.handleWsMessage(fixture.base.socket,
		toJson(WsMessage(type: "promote_task", tid: tid, workspace: "local")));
	assert(app.tasks[tid].status == TaskStatus.completed);
	fixture.base.socket.sent = null;

	fixture.reconcile(2, []);

	assert(app.tasks[tid].status == TaskStatus.completed);
	auto rows = app.persistence.loadTasks().find!(row => row.tid == tid);
	assert(rows.length > 0 && rows[0].status == "completed");
	fixture.assertTaskFrames([]);
}

@("Stale importable scans leave committed offers untouched")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	fixture.reconcile(2, [fixture.specFor(2)]);
	auto rows = app.persistence.loadTasks();
	auto tid = fixture.tid;
	auto original = app.importableScanRecords_[tid];
	auto originalTitle = app.tasks[tid].title;
	auto stale = fixture.specFor(1);
	stale.title = "Stale title";

	app.withDiscoveryMutationTransaction(() {
		assert(app.reconcileImportableTasks(1, [stale]) is null);
	});

	assert(app.persistence.loadTasks() == rows);
	assert(app.tasks.length == rows.length && app.tasks[tid].title == originalTitle);
	assert(app.importableScanRecords_.length == 1 && app.importableScanRecords_[tid] == original);
	fixture.assertTaskFrames([]);
}

@("Queued history validation errors flush buffered frames only to recipients")
unittest
{
	import cydo.domain.tasks.model : TaskHistoryEndMessage, TaskHistoryStartMessage;
	import std.json : parseJSON;


	foreach (invalid; [`"max_events":"bad"`, `"max_events":-1`, `"start_before":-1`])
	{
		auto scratch = TestDir("a");
		auto root = scratch.path;
		auto fixture = new CodexOfferFixture(root);
		auto reader = fixture.base.socket;
		auto origin = new SubmissionCaptureWebSocket();
		auto rejected = new SubmissionCaptureWebSocket();
		auto subscriber = new SubmissionCaptureWebSocket();
		auto liveSubscriber = new SubmissionCaptureWebSocket();
		scope(exit) rejected.disconnect("test complete", DisconnectType.requested);
		scope(exit) subscriber.disconnect("test complete", DisconnectType.requested);
		scope(exit) liveSubscriber.disconnect("test complete", DisconnectType.requested);
		scope(exit) reader.disconnect("test complete", DisconnectType.requested);
		scope(exit) origin.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		foreach (socket; [origin, rejected, subscriber, liveSubscriber])
			app.clientHub.add(socket);
		app.clientHub.subscribe(subscriber, fixture.tid);
		app.clientHub.subscribe(liveSubscriber, fixture.tid);
		fixture.blockedRead = new Promise!DriverHistory;
		auto request = format!`{"type":"request_history","tid":%d,"workspace":"local"`(fixture.tid);
		app.handleWsMessage(reader, request ~ "}");
		app.tasks[fixture.tid].status = TaskStatus.active;
		auto invalidRequest = request ~ "," ~ invalid ~ "}";
		app.handleWsMessage(origin, invalidRequest);
		app.handleWsMessage(rejected, invalidRequest);
		app.handleWsMessage(subscriber, invalidRequest);
		app.handleWsMessage(origin, request ~ "}");
		enum nonce = "00000000-0000-4000-8000-000000000001";
		app.historyPipeline.appendUnconfirmedUserMessage(fixture.tid,
			[ContentBlock("text", "accepted")], null, null, nonce, null, nonce, true, origin);
		app.historyPipeline.appendAndBroadcastTaskEvent(fixture.tid,
			TranslatedEvent(CodexOfferFixture.retainedEvent, null));
		assert(fixture.driverReads == 1 && origin.sent.length == 0);
		assert(rejected.sent.length == 0 && subscriber.sent.length == 0
			&& liveSubscriber.sent.length == 0);

		fixture.blockedRead.fulfill(DriverHistory.init);
		drainNextTicks();
		assert(rejected.sent.length == 1);
		assert(jsonParse!ErrorMessage(rejected.sent[0]).operation == "request_history");
		assert(subscriber.sent.length == 3);
		assert(jsonParse!ErrorMessage(subscriber.sent[0]).operation == "request_history");
		assert(liveSubscriber.sent == subscriber.sent[1 .. $]);
		assert(origin.sent.length >= 6);
		assert(jsonParse!ErrorMessage(origin.sent[0]).operation == "request_history");
		auto receipt = jsonParse!UnconfirmedUserEventEnvelope(origin.sent[1]);
		assert(receipt.agent_acked && receipt.browser_nonce == nonce);
		assert(parseJSON(origin.sent[1])["seq"].integer == 0);
		assert(subscriber.sent[1] == origin.sent[1]);
		assert(parseJSON(subscriber.sent[2])["seq"].integer == 1);
		assert(parseJSON(subscriber.sent[2])["event"]["item_id"].str == "retained");
		assert(jsonParse!TaskHistoryStartMessage(origin.sent[2]).type == "task_history_start");
		assert(origin.sent[3] == origin.sent[1]);
		assert(jsonParse!TaskHistoryEndMessage(origin.sent[$ - 1]).type == "task_history_end");
	}
}

@("A failed driver read preserves buffered frame order and recipients")
unittest
{
	import std.json : parseJSON;
	import std.array : join;

	string[] failures;
	foreach (rejectRequest; [true, false])
	{
		auto scratch = TestDir("a");
		auto fixture = new CodexOfferFixture(scratch.path);
		auto app = fixture.app;
		auto reader = fixture.base.socket;
		auto subscriber = new SubmissionCaptureWebSocket();
		auto observer = new SubmissionCaptureWebSocket();
		auto outsider = new SubmissionCaptureWebSocket();
		auto origin = new SubmissionCaptureWebSocket();
		scope(exit)
			foreach (socket; [reader, subscriber, observer, outsider, origin])
				socket.disconnect("test complete", DisconnectType.requested);
		foreach (socket; [subscriber, observer, outsider, origin])
			app.clientHub.add(socket);
		auto tid = fixture.tid;
		app.clientHub.subscribe(subscriber, tid);
		app.clientHub.subscribe(observer, tid);

		fixture.blockedRead = new Promise!DriverHistory;
		auto request = format!`{"type":"request_history","tid":%d,"workspace":"local"}`(tid);
		auto invalid = format!`{"type":"request_history","tid":%d,"max_events":-1}`(tid);
		app.handleWsMessage(reader, request);
		app.tasks[tid].status = TaskStatus.active;
		app.handleWsMessage(subscriber, rejectRequest ? invalid : request);
		app.handleWsMessage(outsider, invalid);
		enum nonce = "00000000-0000-4000-8000-000000000001";
		app.historyPipeline.appendUnconfirmedUserMessage(tid,
			[ContentBlock("text", "accepted")], null, null, nonce, null, nonce, true, origin);
		app.historyPipeline.appendAndBroadcastTaskEvent(tid,
			TranslatedEvent(CodexOfferFixture.retainedEvent, null));
		assert(fixture.driverReads == 1 && app.tasks[tid].history.isLoading);
		foreach (socket; [reader, subscriber, observer, outsider, origin])
			assert(socket.sent.length == 0);

		fixture.blockedRead.reject(new Exception("test driver read failure"));
		drainNextTicks();

		string[] summarize(string[] sent)
		{
			import std.conv : to;
			string[] result;
			foreach (payload; sent)
			{
				auto frame = parseJSON(payload);
				if (auto seq = "seq" in frame)
					result ~= seq.integer.to!string;
				else if (auto type = "type" in frame)
					result ~= type.str;
			}
			return result;
		}
		auto received = summarize(subscriber.sent);
		auto expected = rejectRequest ? ["error", "0", "1", "2"] :
			["task_history_start", "0", "1", "2", "history_operations", "task_history_end"];
		assert(summarize(outsider.sent) == ["error"]);
		assert(summarize(origin.sent) == ["0"]);
		assert(summarize(observer.sent) == ["0", "1", "2"]);
		if (received != expected)
			failures ~= format!"reject=%s: expected %s, received %s; subscriber frames: %s"
				(rejectRequest, expected, received, subscriber.sent);
	}
	assert(failures.length == 0, failures.join("\n"));
}

@("Deleting an importable offer settles its blocked history requests")
unittest
{
	import cydo.domain.tasks.model : TaskHistoryEndMessage;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	auto socket = fixture.base.socket;
	scope(exit) socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	fixture.blockedRead = new Promise!DriverHistory;
	socket.sent.length = 0;
	auto request = format!`{"type":"request_history","tid":%d,"workspace":"local"}`(fixture.tid);
	app.handleWsMessage(socket, request);
	app.handleWsMessage(socket, request);
	assert(fixture.driverReads == 1 && socket.sent.length == 0);

	ImportableReconciliationCommit publish;
	app.withDiscoveryMutationTransaction(() {
		publish = app.reconcileImportableTasks(2, []);
	});
	publish();
	assert(fixture.tid !in app.tasks);
	assert(socket.sent.length == 3, "Deletion must settle the active and queued requests");
	auto deleted = jsonParse!TaskDeletedMessage(socket.sent[0]);
	assert(deleted.type == "task_deleted" && deleted.tid == fixture.tid);
	foreach (frame; socket.sent[1 .. 3])
	{
		auto reply = jsonParse!ErrorMessage(frame);
		assert(reply.type == "error" && reply.tid == fixture.tid && reply.operation == "request_history");
	}

	// The client sent this request before it received task_deleted.
	app.handleWsMessage(socket, request);
	assert(socket.sent.length == 4 && fixture.driverReads == 1);
	auto crossing = jsonParse!ErrorMessage(socket.sent[3]);
	assert(crossing.type == "error" && crossing.tid == fixture.tid && crossing.operation == "request_history");

	fixture.blockedRead.fulfill(DriverHistory([TranslatedEvent(CodexOfferFixture.retainedEvent, null)], 0));
	drainNextTicks();
	assert(socket.sent.length == 4, "The late driver read must not send a duplicate reply");

	auto nextTid = fixture.base.tid;
	app.tasks[nextTid].history.reset(Watermark.none());
	app.handleWsMessage(socket, format!`{"type":"request_history","tid":%d}`(nextTid));
	auto survivor = jsonParse!TaskHistoryEndMessage(socket.sent[$ - 1]);
	assert(survivor.type == "task_history_end" && survivor.tid == nextTid);
}

@("Rolling back importable reconciliation emits no draft audit logs")
unittest
{
	import std.algorithm : any;
	import std.conv : to;
	import std.exception : assertThrown;

	class AbortReconciliation : Exception
	{
		this() { super("Abort reconciliation"); }
	}

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope (exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto spec = fixture.specFor(2);
	auto originalTitle = spec.title;
	spec.title = "Updated during reconciliation";
	auto added = spec;
	added.scanRecord.key.sessionId = "added-session";
	added.scanRecord.discovered.sessionId = "added-session";
	auto originalRows = app.persistence.loadTasks();

	auto previousLogger = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLogger;
	auto logger = new DraftTestLogger;
	stdThreadLocalLog = logger;

	assertThrown!AbortReconciliation(app.withDiscoveryMutationTransaction(() {
		auto publish = app.reconcileImportableTasks(2, [spec, added]);
		assert(publish !is null);
		auto staged = app.persistence.loadTasks();
		assert(staged.any!(row => row.tid == fixture.tid && row.title == spec.title));
		assert(staged.any!(row => row.status == "importable" && row.tid != fixture.tid));
		throw new AbortReconciliation;
	}));

	assert(app.persistence.loadTasks() == originalRows);
	assert(app.tasks.length == originalRows.length && app.tasks[fixture.tid].title == originalTitle);
	assert(app.importableScanRecords_.length == 1
		&& app.importableScanRecords_[fixture.tid].scanGeneration == 1);
	fixture.assertTaskFrames([]);
	assert(fixture.base.socket.sent.length == 0);
	assert(logger.writes.length == 0, logger.writes.to!string);
}

@("Refreshing importable tasks logs draft creation and deletion")
unittest
{
	import std.algorithm : any;
	import std.conv : to;

	auto previousLogger = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLogger;
	auto logger = new DraftTestLogger;
	stdThreadLocalLog = logger;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope (exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;

	ImportableReconciliationCommit publish;
	app.withDiscoveryMutationTransaction(() {
		publish = app.reconcileImportableTasks(2, []);
	});
	assert(logger.writes.length == 1, "Draft deletion must be audited during publication");
	assert(fixture.tid in app.tasks);
	publish();
	assert(fixture.tid !in app.tasks && fixture.tid !in app.importableScanRecords_);
	assert(!app.persistence.loadTasks().any!(row => row.tid == fixture.tid));
	fixture.assertTaskFrames([CodexOfferFixture.TaskFrame("task_deleted", fixture.tid)]);
	assert(logger.writes == [
		format!"draft-write tid=%d status=importable site=importable-create old_len=0 old_hash=e3b0c442 new_len=0 new_hash=e3b0c442"(fixture.tid),
		format!"draft-write tid=%d status=importable site=importable-refresh-delete old_len=0 old_hash=e3b0c442 new_len=0 new_hash=e3b0c442"(fixture.tid),
	], logger.writes.to!string);
}

unittest
{
	import std.conv : to;
	import std.json : parseJSON;

	auto gitEnv = testGitEnvironment();
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-commands");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	auto socket = fixture.base.socket;
	auto message = WsMessage(tid: fixture.tid, workspace: "local");
	foreach (command; ["create_task", "message", "resume", "interrupt", "unsend_message",
		"background_tool_call", "close_stdin", "kill", "dismiss_attention", "fork_task", "undo_task",
		"edit_message", "edit_raw_event", "set_archived", "set_draft", "delete_task",
		"ask_user_response", "set_ask_user_draft", "set_permission_draft", "permission_prompt_response", "permission_prompt_cancel_timeout",
		"approve_retry", "refresh_workspaces",
		"set_task_title", "set_task_type", "set_entry_point", "set_agent_name", "request_task_types"])
	{
		message.type = command;
		foreach (dryRun; command == "undo_task" ? [false, true] : [false])
		{
			message.dry_run = dryRun;
			message.correlation_id = command == "undo_task" ? "offer-undo" : null;
			auto before = socket.sent.length;
			app.handleWsMessage(socket, toJson(message));
			assert(socket.sent.length == before + 1, command);
			auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
			const settingWrite = command == "set_entry_point" || command == "set_agent_name"
				|| command == "set_task_title" || command == "set_task_type";
			assert(error.type == "error" && error.tid == fixture.tid
				&& error.message == (settingWrite ? command ~ " requires correlation_id"
					: "Import this session before using task commands"), command);
			if (command == "undo_task")
				assert(error.operation == (dryRun ? "undo_preview" : "undo")
					&& error.correlation_id == "offer-undo");
			else
			{
				auto fields = parseJSON(socket.sent[$ - 1]).object;
				assert("operation" !in fields && "correlation_id" !in fields, command);
			}
		}
	}
	foreach (dryRun; [true, false])
	{
		auto before = socket.sent.length;
		app.handleWsMessage(socket, `{"type":"undo_task","tid":`
			~ to!string(fixture.tid) ~ `,"unexpected_field":true,"dry_run":`
			~ to!string(dryRun) ~ `,"correlation_id":"malformed-undo"}`);
		assert(socket.sent.length == before + 1);
		auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
		assert(error.type == "error" && error.tid == fixture.tid
			&& error.message == (dryRun ? "Invalid undo preview request" : "Invalid undo request")
			&& error.operation == (dryRun ? "undo_preview" : "undo")
			&& error.correlation_id == "malformed-undo", socket.sent[$ - 1]);
	}

	assert(task.status == TaskStatus.importable && fixture.driverReads == 0);

	app.handleWsMessage(socket, `{"type":"request_history","tid":`
		~ to!string(fixture.tid) ~ `,"workspace":"local"}`);
	drainNextTicks();
	assert(fixture.driverReads == 1 && task.history.isLoaded);
	assert(socket.sent[$ - 1].canFind(`"type":"task_history_end"`));
	bool readRaw;
	app.lookupRawSource(fixture.tid, 0, (RawSourceLookupResult result) {
		assert(result.status == RawSourceLookupStatus.ok && result.raw is null);
		readRaw = true;
	});
	assert(readRaw && fixture.driverReads == 1);

	message.type = "promote_task";
	message.correlation_id = null;
	app.handleWsMessage(socket, toJson(message));
	assert(task.status == TaskStatus.completed && task.workspace == "local");

	assert(task.description.length == 0);
	auto importedTitle = task.title;
	assert(importedTitle.length > 0);
	auto before = socket.sent.length;
	app.handleWsMessage(socket, toJson(WsMessage(type: "set_task_title", correlation_id: "settings-test",
		tid: fixture.tid, title: "")));
	assert(socket.sent.length == before + 1);
	auto error = jsonParse!TaskWriteResultMessage(socket.sent[$ - 1]);
	assert(error.tid == fixture.tid && error.error == "Title cannot be empty after a task has started");
	assert(task.title == importedTitle);
	foreach (row; app.persistence.loadTasks())
		if (row.tid == fixture.tid)
			assert(row.title == importedTitle);
}

unittest
{
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-history");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto resolution = fixture.app.resolveTaskHistory(fixture.tid);
	assert(resolution.kind == TaskHistoryResolutionKind.access);
	auto access = resolution.requireAccess();
	assert(access.isDriverServed, "A discovered Codex offer must resolve history through the driver");
	assert(access.sessionId == fixture.sessionId && access.profile.root == fixture.profileRoot);
	assert(fixture.app.tasks[fixture.tid].history.isDriverServed,
		"The offer's history store must match its driver-served access");
}

unittest
{
	import std.exception : assertThrown;

	auto gitEnv = testGitEnvironment();
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-selected-workspace");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	auto other = app.config.workspaces[0];
	other.name = "other";
	other.sandbox.env["CODEX_HOME"] = buildPath(root, "other-profile");
	app.config.workspaces = [other, app.config.workspaces[0]];
	auto projects = app.discoveryService.workspacesInfo[0].projects;
	app.discoveryService.workspacesInfo = [WorkspaceInfo("other", projects),
		app.discoveryService.workspacesInfo[0]];

	assert(app.taskLaunchAvailability(*task).importDestinations.get == ["local"]);
	{
		auto workspaces = app.config.workspaces;
		auto record = fixture.tid in app.importableScanRecords_;
		auto producingContexts = record.producingContexts;
		scope (exit)
		{
			app.config.workspaces = workspaces;
			record.producingContexts = producingContexts;
		}
		record.producingContexts ~= ConfiguredNativeHistoryContext("test", "", "", false);
		app.config.workspaces = [other];
		auto availability = app.taskLaunchAvailability(*task);
		assert(availability.importDestinations.get.length == 0);
		assert(availability.importUnavailableReason == "profile-mismatch-only");

		auto undiscovered = workspaces[1];
		undiscovered.name = "undiscovered";
		app.config.workspaces ~= undiscovered;
		availability = app.taskLaunchAvailability(*task);
		assert(availability.importDestinations.get.length == 0);
		assert(availability.importUnavailableReason == "other");
	}

	auto access = app.resolveImportPreview(*task, "local");
	assert(access.previewWorkspace.get == "local" && access.profile.root == fixture.profileRoot);
	assertThrown!Exception(app.resolveImportPreview(*task, "other"));

	auto socket = fixture.base.socket;
	auto before = socket.sent.length;
	app.handleRequestHistory(socket, RequestHistory(tid: fixture.tid, workspace: "local"));
	app.handleRequestHistory(socket, RequestHistory(tid: fixture.tid, workspace: "other"));
	assert(socket.sent.length == before, "The rejection must wait for the older preview bundle");
	drainNextTicks();
	assert(jsonParse!TaskHistoryEndMessage(socket.sent[$ - 2]).type == "task_history_end");
	auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
	assert(error.tid == fixture.tid && error.operation == "request_history");

	app.handlePromoteTaskMsg(socket, WsMessage(type: "promote_task", tid: fixture.tid, workspace: "other"));
	error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
	assert(error.tid == fixture.tid && error.message.canFind("into workspace 'other'"));
	assert(task.status == TaskStatus.importable && task.workspace == "");
	app.handlePromoteTaskMsg(socket, WsMessage(type: "promote_task", tid: fixture.tid, workspace: "local"));
	assert(task.status == TaskStatus.completed && task.workspace == "local");
}

@("Config reload updates import destinations when a workspace is removed")
unittest
{
	import cydo.runtime.config : configPath;
	import cydo.runtime.image.converter : UnavailableHeicConverter;
	import cydo.workflow.discovery.service : WorkspaceDiscoveryJob, WorkspaceDiscoveryOutcome;

	auto scratch = TestDir("import-reload");
	auto fixture = new CodexOfferFixture(scratch.path);
	scope (exit)
	{
		fixture.app.clientHub.remove(fixture.base.socket);
		fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	}
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	auto socket = fixture.base.socket;

	app.heicConverter = new UnavailableHeicConverter("not configured");
	app.configWatcher = new ConfigWatcher(app.configDir, ConfigWatcherHost.init);
	auto project = ProjectInfo("project", task.projectPath, false, true);
	auto retained = app.config.workspaces[0];
	retained.name = "retained";
	app.broadcastDiscoveryWorkspaces(app.discoveryService.workspacesInfo);
	fixture.assertTaskFrames([]);
	socket.sent = null;
	app.config.workspaces ~= retained;
	app.importableScanRecords_[tid].producingContexts ~=
		ConfiguredNativeHistoryContext("test", "retained", "", false);
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost(
		snapshotTasks: &app.snapshotDiscoveryTasks,
		broadcastScanStatus: (bool) {},
		broadcastWorkspaces: &app.broadcastDiscoveryWorkspaces,
		workspacesDiscovered: () {},
		reportDiscoveryFailures: (string[string]) {},
	), null, (WorkspaceDiscoveryJob[] jobs) {
		assert(jobs.length == 1 && jobs[0].workspace == "retained");
		WorkspaceDiscoveryOutcome outcome;
		outcome.workspace = "retained";
		outcome.ok = true;
		outcome.projects = [project];
		return resolve([outcome]);
	});
	app.discoveryService.workspacesInfo = [
		WorkspaceInfo("local", [project]), WorkspaceInfo("retained", [project]),
	];
	assert(app.taskLaunchAvailability(*task).importDestinations.get == ["local", "retained"]);
	app.broadcastDiscoveryWorkspaces(app.discoveryService.workspacesInfo);
	fixture.assertTaskFrames([CodexOfferFixture.TaskFrame("task_updated", tid)]);
	socket.sent = null;
	app.broadcastDiscoveryWorkspaces(app.discoveryService.workspacesInfo);
	fixture.assertTaskFrames([]);


	mkdirRecurse(app.configDir);
	write(configPath(app.configDir),
		"default_agent: test\nagents:\n  test:\n    driver: codex\n    sandbox:\n      env:\n"
		~ "        HOME: " ~ toJson(scratch.path) ~ "\n"
		~ "        CODEX_HOME: " ~ toJson(fixture.profileRoot) ~ "\n"
		~ "sandbox: {isolate_filesystem: false, isolate_processes: false, isolate_environment: false}\n"
		~ "workspaces:\n  retained: {root: " ~ toJson(scratch.path) ~ "}\n");
	socket.sent = null;
	app.onConfigChanged();
	bool updated;
	foreach (payload; socket.sent)
	{
		if (jsonParse!TestPublicationProbe(payload).type != "task_updated")
			continue;
		auto entry = jsonParse!TaskUpdatedMessage(payload).task;
		if (entry.tid != tid)
			continue;
		assert(!entry.browse_only && entry.import_workspaces.get == ["retained"], payload);
		updated = true;
	}
	assert(updated, "A destination change must publish even when browse_only stays false");
	drainNextTicks();

	app.handlePromoteTaskMsg(socket, WsMessage(type: "promote_task", tid: tid, workspace: "local"));
	assert(jsonParse!ErrorMessage(socket.sent[$ - 1]).message == App.outsideWorkspaceReason);
	assert(task.status == TaskStatus.importable);
	app.handlePromoteTaskMsg(socket, WsMessage(type: "promote_task", tid: tid, workspace: "retained"));
	assert(task.status == TaskStatus.completed && task.workspace == "retained");
}

@("An import refusal publishes the now unavailable offer to every client")
unittest
{
	import std.exception : assertThrown;

	foreach (preview; [false, true])
	{
		auto scratch = TestDir("import-refusal");
		auto fixture = new CodexOfferFixture(scratch.path);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto socket = fixture.base.socket;
		auto observer = new SubmissionCaptureWebSocket;
		app.clientHub.add(observer);
		scope (exit)
		{
			app.clientHub.remove(observer);
			observer.disconnect("test complete", DisconnectType.requested);
			app.clientHub.remove(socket);
			socket.disconnect("test complete", DisconnectType.requested);
		}
		fixture.requestHistory();
		socket.sent = null;
		observer.sent = null;
		remove(fixture.rolloutPath);
		auto task = tid in app.tasks;
		if (preview)
			assertThrown!Exception(app.resolveImportPreview(*task, "local"));
		else
		{
			app.handlePromoteTaskMsg(socket, WsMessage(type: "promote_task", tid: tid, workspace: "local"));
			assert(jsonParse!ErrorMessage(socket.sent[0]).message
				== "The imported session history is no longer available");
		}
		assert(task.status == TaskStatus.importable);
		assert(observer.sent.length == 1, toJson(observer.sent));
		auto entry = jsonParse!TaskUpdatedMessage(observer.sent[0]).task;
		assert(entry.tid == tid && entry.browse_only && entry.import_workspaces.get.length == 0
			&& entry.import_unavailable_reason == "other", observer.sent[0]);
		assert(socket.sent[$ - 1] == observer.sent[0]);

		observer.sent = null;
		app.broadcastDiscoveryWorkspaces(app.discoveryService.workspacesInfo);
		assert(observer.sent.length == 1);
		assert(jsonParse!TestPublicationProbe(observer.sent[0]).type == "workspaces_list");
	}
}

unittest
{
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-raw-source");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	bool answered;
	fixture.app.lookupRawSource(fixture.tid, 0, (RawSourceLookupResult result) {
		assert(result.status == RawSourceLookupStatus.historyNotLoaded);
		answered = true;
	});
	assert(answered && fixture.driverReads == 0);
}

unittest
{
	auto gitEnv = testGitEnvironment();
	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-promotion");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto td = fixture.tid in app.tasks;
	assert(!td.history.isLoaded && !td.history.isLoading);
	WsMessage message;
	message.tid = fixture.tid;
	message.workspace = "local";
	app.handlePromoteTaskMsg(fixture.base.socket, message);
	assert(td.status == TaskStatus.completed && td.workspace == "local");

	bool loaded;
	app.historyPipeline.whenHistoryLoaded(fixture.tid, () { loaded = true; });
	drainNextTicks();
	assert(loaded && fixture.driverReads == 1 && td.history.length == 1
		&& (cast(string) td.history[0].unsafeContents).canFind("retained turn"),
		"The first load after promotion must deliver the driver transcript");
}

unittest
{
	import std.file : readText;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-codex-offer-edits");
	scope(exit) if (exists(root)) rmdirRecurse(root);
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	size_t editLoads;
	app.taskMutationService = new TaskMutationService(TaskMutationServiceHost(
		getTask: (int tid) => tid in app.tasks,
		historyOwner: &app.taskSessionRunner.historyOwner,
		resolveTaskHistory: &app.resolveTaskHistory,
		ensureHistoryLoaded: (int tid) {
			editLoads++;
			app.tasks[tid].history.load((ulong) => LoadedHistory.init);
		},
	));
	auto socket = fixture.base.socket;
	WsMessage message;
	message.tid = fixture.tid;
	message.anchor = "message-id";
	message.seq = 0;
	app.handleEditMessage(socket, message);
	auto messageReply = socket.sent[$ - 1];
	app.handleEditRawEvent(socket, message);
	auto eventReply = socket.sent[$ - 1];
	assert(messageReply.canFind("Editing messages is not supported for this agent")
		&& eventReply.canFind("Editing events is not supported for this agent"),
		"Expected both Codex offer edits to be refused: " ~ messageReply ~ " / " ~ eventReply);
	assert(editLoads == 0 && readText(fixture.rolloutPath) == "{}\n");
}

unittest // Live-file lookup reads through the task's existing launch.
{
	import cydo.foundation.testing : externalTestsEnabled, requiredPin;
	import std.uuid : randomUUID;
	import cydo.protocol : DirectoryEntry, DirectoryEntryKind, DirectoryListing;

	if (!externalTestsEnabled("live-file lookup through the task launch"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");

	auto tmpScratch = TestDir("a");
	auto tmp = buildPath(tmpScratch.path, "cydo-live-file");
	mkdirRecurse(tmp);
	scope (exit) rmdirRecurse(tmp);
	auto missing = buildPath(tmp, "missing.md");
	auto binary = buildPath(tmp, "binary.bin");
	auto markdown = buildPath(tmp, "a note.md");
	auto png = buildPath(tmp, "image.png");
	auto directory = buildPath(tmp, "docs");
	mkdirRecurse(directory);
	write(buildPath(directory, "readme.md"), "hello");
	enum markdownText = "# Héading\n";
	immutable(ubyte)[] pngBytes = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
	write(binary, [cast(ubyte) 0xFF]);
	write(markdown, markdownText);
	write(png, pngBytes);

	enum tid = 41;
	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[tid] = TaskData(tid, "local", tmp);
	auto task = &app.tasks[tid];
	task.launch.nativeHistoryProfile.root = buildPath(tmp, "live-profile");
	// The runner supplies the test executable as $2. Forward the CLI arguments.
	task.launch.sandboxPrefix = ["/bin/sh", "-c", `exec "$1" "$3" "$4" "$5"`, "cydo", cli];
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: (int id, out ArchiveTaskSnapshot snapshot) {
			assert(id == tid);
			snapshot.tid = id;
			snapshot.archiving = task.archiving;
			return true;
		},
	), new TreeTurns);
	app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) {
			assert(id == tid);
			return task;
		},
		agentForTask: delegate Agent(int id) {
			assert(0, "A live-file read must reuse the existing launch");
		},
	));

	SandboxReadResult lookup(string path)
	{
		Nullable!SandboxReadResult result;
		app.lookupLiveFile(tid, path, (SandboxReadResult value) { result = value; });
		socketManager.loop();
		assert(!result.isNull, "Live-file lookup did not settle for " ~ path);
		return result.get;
	}

	auto missingResult = lookup(missing);
	assert(missingResult.status == SandboxReadStatus.unavailable);
	assert(missingResult.reason.canFind(missing)
		&& missingResult.reason.canFind("No such file or directory"), missingResult.reason);

	auto binaryResult = lookup(binary);
	assert(binaryResult.status == SandboxReadStatus.unavailable);
	assert(binaryResult.reason == binary ~ " is neither a PNG/JPEG/GIF/WebP image nor UTF-8 text",
		binaryResult.reason);

	auto markdownResult = lookup(markdown);
	assert(markdownResult.status == SandboxReadStatus.ok, markdownResult.reason);
	assert(markdownResult.mediaType == "text/plain; charset=utf-8");
	assert(markdownResult.bytes == cast(immutable(ubyte)[]) markdownText);

	auto pngResult = lookup(png);
	assert(pngResult.status == SandboxReadStatus.ok, pngResult.reason);
	assert(pngResult.mediaType == "image/png");
	assert(pngResult.bytes == pngBytes);

	auto directoryResult = lookup(directory);
	assert(directoryResult.status == SandboxReadStatus.ok, directoryResult.reason);
	assert(directoryResult.mediaType == "application/json");
	auto listing = jsonParse!DirectoryListing(cast(string) directoryResult.bytes);
	assert(listing.total == 1);
	assert(listing.entries == [DirectoryEntry("readme.md", DirectoryEntryKind.file, null, false, Nullable!ulong(5))]);

	void injectSandboxOutput(string output)
	{
		task.launch.sandboxPrefix = ["/bin/sh", "-c", `printf '%s' "$1"`, "cydo", output];
	}
	injectSandboxOutput("file\ncontrol");
	auto controlResult = lookup(markdown);
	assert(controlResult.status == SandboxReadStatus.ok, controlResult.reason);
	assert(controlResult.bytes == cast(immutable(ubyte)[]) "control");

	foreach (output; ["unknown\n{}", "directory\n{\"entries\":[],\"total\":\"invalid\"}"])
	{
		injectSandboxOutput(output);
		auto invalidResult = lookup(directory);
		assert(invalidResult.status == SandboxReadStatus.unavailable, output);
	}
}

unittest // An archived task refuses live-file reads before building a launch or loading history.
{
	enum tid = 42;
	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	app.tasks[tid] = TaskData(tid, "local", "/tmp/cydo-archived-live-file");
	auto task = &app.tasks[tid];
	task.archived = true;
	task.history.reset(Watermark.driverServed());
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int id) => id in app.tasks,
		resolveTaskHistory: delegate TaskHistoryResolution(int id) {
			assert(0, "An archived live-file read must not resolve cold history");
		},
	));
	app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		agentForTask: delegate Agent(int id) {
			assert(0, "An archived live-file read must not build a launch");
		},
	));

	Nullable!SandboxReadResult result;
	app.lookupLiveFile(tid, "/tmp/file.md", (SandboxReadResult value) { result = value; });

	assert(!result.isNull);
	assert(result.get.status == SandboxReadStatus.unavailable);
	assert(result.get.reason == "The task is archived");
	assert(!task.history.isLoaded && !task.history.isLoading);
}

unittest // Git lookups run the internal CLI and isolate Git from inherited settings.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.path : dirName;
	import cydo.protocol : GitCommitView, GitFileDiff, GitFileDiffKind, GitDiffHunk;
	import cydo.workflow.git_view : GitViewTestRepo;
	import cydo.foundation.testing : externalTestsEnabled, requiredPin;

	if (!externalTestsEnabled("internal CLI Git lookups")) return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "content\n");
	auto hash = fixture.commit("A commit from the requested repository");
	auto other = GitViewTestRepo("sha1");
	other.put("other", "different content\n");
	other.commit("A commit from the inherited repository");

	auto marker = buildPath(fixture.root, "helper-ran");
	auto helper = buildPath(fixture.root, "helper");
	write(helper, "#!/bin/sh\n: > '" ~ marker ~ "'\n");
	assert(chmod((helper ~ "\0").ptr, octal!755) == 0);
	write(buildPath(fixture.root, ".gitconfig"), "[core]\n\tfsmonitor = " ~ helper ~ "\n");

	enum tid = 43;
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
	bool allowLaunch = true;
	app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) {
			assert(id == tid && allowLaunch, "Archived Git reads must be refused before launch");
			return task;
		},
		agentForTask: delegate Agent(int id) {
			assert(0, "Git reads must reuse the existing launch");
		},
	));

	void useGitPath(string path)
	{
		// Skip the runner's executable and invoke the freshly built test binary.
		task.launch.sandboxPrefix = ["/bin/sh", "-c",
			`export PATH="$2" GIT_DIR="$3" GIT_CONFIG_PARAMETERS="$4" HOME="$5"; cli="$1"; shift 6; exec "$cli" "$@"`,
			"cydo", cli, path, buildPath(other.repo, ".git"), "'core.fsmonitor'='" ~ helper ~ "'", fixture.root];
	}

	SandboxReadResult lookup(bool file)
	{
		Nullable!SandboxReadResult result;
		SandboxReadReady ready = (SandboxReadResult value) { result = value; };
		if (file)
			app.lookupGitCommitFile(tid, fixture.fileQuery(hash, "file"), ready);
		else
			app.lookupGitCommit(tid, GitCommitQuery(hash[0 .. 8], [fixture.repo]), ready);
		socketManager.loop();
		assert(!result.isNull, "Git lookup did not settle");
		return result.get;
	}

	useGitPath(dirName(fixture.gitPath));
	auto commit = lookup(false);
	assert(commit.status == SandboxReadStatus.ok, commit.reason);
	assert(commit.mediaType == "application/json");
	auto view = jsonParse!GitCommitView(cast(string) commit.bytes);
	assert(view.hash == hash && view.repository == fixture.repo);
	assert(view.subject == "A commit from the requested repository");
	auto file = lookup(true);
	assert(file.status == SandboxReadStatus.ok, file.reason);
	assert(file.mediaType == "application/json");
	auto diff = jsonParse!GitFileDiff(cast(string) file.bytes);
	assert(diff.kind == GitFileDiffKind.text);
	assert(diff.hunks == [GitDiffHunk(0, 0, 1, 1, ["+content"])]);
	assert(!exists(marker), "Inherited Git configuration invoked its helper");

	auto testPath = buildPath(fixture.root, "bin");
	mkdirRecurse(testPath);
	useGitPath(testPath);
	foreach (readFile; [false, true])
	{
		auto missing = lookup(readFile);
		assert(missing.status == SandboxReadStatus.unavailable);
		assert(missing.reason.canFind("git is not on PATH in this task's sandbox"), missing.reason);
	}
	auto fakeGit = buildPath(testPath, "git");
	write(fakeGit, "#!/bin/sh\nprintf '%s\\n' 'git version 2.30.2'\n");
	assert(chmod((fakeGit ~ "\0").ptr, octal!755) == 0);
	foreach (readFile; [false, true])
	{
		auto outdated = lookup(readFile);
		assert(outdated.status == SandboxReadStatus.unavailable);
		assert(outdated.reason.canFind("older than 2.31"), outdated.reason);
	}

	task.archived = true;
	allowLaunch = false;
	foreach (readFile; [false, true])
	{
		auto archived = lookup(readFile);
		assert(archived.status == SandboxReadStatus.unavailable);
		assert(archived.reason == "The task is archived");
	}
}

unittest // A draft title cleared during submission falls back to automatic generation.
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	auto socket = fixture.socket;
	task.agentName = "test";
	task.status = TaskStatus.pending;
	task.description = "";
	task.firstSubmissionAccepted = false;
	app.handleWsMessage(socket, toJson(WsMessage(type: "set_task_title", correlation_id: "settings-test",
		tid: fixture.tid, title: "Preset title")));
	app.handleUserMessage(socket,
		testBrowserSubmission(fixture.tid, "First prompt", "10000000-0000-4000-8000-000000000014"));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && task.description == "");
	app.handleWsMessage(socket, toJson(WsMessage(type: "set_task_title", correlation_id: "settings-test",
		tid: fixture.tid, title: "")));
	assert(task.title == "" && !task.titleGenDone);
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(task.description == "First prompt");
	assert(task.title == "First prompt");
	assert(app.persistence.loadTasks()[0].title == task.title);
	assert(fixture.titlePromptReads == 1);
}

unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	auto socket = fixture.socket;
	scope(exit) socket.disconnect("test complete", DisconnectType.requested);
	fixture.app.config.dev_mode = false;
	fixture.app.derivedTextJobs = new DerivedTextJobs(DerivedTextJobsHost(
		devMode: () => fixture.app.config.dev_mode,
	));
	auto before = socket.sent.length;
	fixture.app.handleWsMessage(socket, toJson(WsMessage(
		type: "suggestion_feedback", tid: fixture.tid, trace_id: "../x", note: "bad")));
	assert(socket.sent.length == before + 1);
	auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
	assert(error.type == "error" && error.tid == fixture.tid);
	assert(error.message == "Suggestion feedback requires dev_mode");
}

@("Claude merged mirror retires both sends and publishes their canonical link")
unittest
{
	foreach (stdoutFirst; [false, true])
		verifyClaudeMergePublication(stdoutFirst, false);
	verifyClaudeMergePublication(false, true);
}

version (unittest) private void verifyClaudeMergePublication(bool stdoutFirst, bool reset)
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto td = &app.tasks[tid];
	td.agentName = "claude";

	auto mirrorScratch = fixture.attachClaudeMirror(tid);
	scope(exit) app.jsonlTracker.stopJsonlWatch(tid);

	// Stdout and the persisted user row from 330-interrupt-2-False-human.
	enum member = "00000000-0000-4000-8000-000000000001";
	enum canonical = "00000000-0000-4000-8000-000000000002";
	enum mergedText = "reply with text 1\nreply with text 2";
	td.reserveNativeSubmission(member, true, td.history.generation);
	td.publishNativeSubmissionReceipt(member, td.history.generation);
	td.reserveNativeSubmission(canonical, true, td.history.generation);
	td.publishNativeSubmissionReceipt(canonical, td.history.generation);
	app.historyPipeline.broadcastTask(tid,
		fixture.session.nativeUserEcho("reply with text 1", null, member));
	assert(td.nativeSubmissionCount == 2);

	auto echo = fixture.session.nativeUserEcho(mergedText, null, canonical);
	if (stdoutFirst)
		app.historyPipeline.broadcastTask(tid, echo);

	auto firstBroadcast = fixture.socket.sent.length;
	auto firstAppend = td.history.length;
	auto merge = `{"type":"user","uuid":"` ~ canonical ~ `","mergedSendUuids":["`
		~ member ~ `"],"message":{"role":"user","content":` ~ toJson(mergedText) ~ "}}";
	app.jsonlTracker.ingestMirrorRows(tid, [merge, merge]);
	if (!stdoutFirst)
	{
		assert(td.nativeSubmissionCount == 1);
		assert(td.history.length == firstAppend);
		assert(fixture.socket.sent.length == firstBroadcast);

		if (reset)
		{
			app.jsonlTracker.invalidateLineage(tid);
			td.clearSubmissionCorrelationState();
			td.history.reset(Watermark.none());
			auto resetMirrorScratch = fixture.attachClaudeMirror(tid);
			td.reserveNativeSubmission(canonical, true, td.history.generation);
			td.publishNativeSubmissionReceipt(canonical, td.history.generation);
			app.historyPipeline.broadcastTask(tid, echo);
			assert(td.history.length == 1);
			assert(fixture.socket.sent.length == firstBroadcast);
			return;
		}

		td.history.contextOrder.clearHolds();
		auto pending = jsonParse!ItemStartedEvent(echo.translated);
		pending.pending = true;
		app.historyPipeline.broadcastTask(tid, TranslatedEvent(toJson(pending), null));
		assert(td.history.length == firstAppend + 1);
		assert(fixture.socket.sent.length == firstBroadcast);
		app.historyPipeline.broadcastTask(tid, echo);
		firstAppend += 2;
	}
	assert(td.nativeSubmissionCount == 0);
	assert(td.history.length == firstAppend + 1);
	assert(fixture.socket.sent.length == firstBroadcast + 1);
	auto live = jsonParse!TaskEventSeqEnvelope(fixture.socket.sent[firstBroadcast]);
	auto stored = parseRawTaskEnvelope(cast(string) td.history[firstAppend].toGC());
	assert(live.seq == firstAppend && live.ts == stored.ts && live.event.json == stored.event);
	foreach (payload; [fixture.socket.sent[firstBroadcast],
		cast(string) td.history.opIndex(firstAppend).unsafeContents])
	{
		auto envelope = parseRawTaskEnvelope(payload);
		auto merged = jsonParse!UserMessageMergedEvent(envelope.event);
		assert(envelope.tid == tid && merged.type == "user_message/merged");
		assert(merged.uuid == canonical && merged.merged_uuids == [member]);
	}

	// Once retired, a late member echo must not claim a later ordinary row.
	string[] resolved;
	app.jsonlTracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, bool, ulong) {
		resolved ~= boundary.anchor;
	};
	app.historyPipeline.broadcastTask(tid,
		fixture.session.nativeUserEcho("reply with text 1", null, member));
	// Empty membership keeps this unregistered row on the ordinary mirror path.
	app.jsonlTracker.ingestMirrorRows(tid, [
		`{"type":"user","uuid":"later-user","mergedSendUuids":[ ],"message":{"role":"user","content":"next"}}`]);
	assert(resolved.length == 0);
	app.historyPipeline.broadcastTask(tid,
		fixture.session.nativeUserEcho("next", null, "later-user"));
	assert(resolved == ["later-user"]);
}

@("Claude merge links keep their canonical ordering across replay cuts")
unittest
{
	import cydo.protocol : TurnStopEvent;
	import cydo.workflow.history.window : selectReplayWindow;

	foreach (mirrorFirst; [false, true])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto td = &app.tasks[tid];
		auto mirrorScratch = fixture.attachClaudeMirror(tid);
		scope(exit) app.jsonlTracker.stopJsonlWatch(tid);
		enum first = "00000000-0000-4000-8000-000000000001";
		enum second = "00000000-0000-4000-8000-000000000002";
		enum canonical = "00000000-0000-4000-8000-000000000003";
		foreach (uuid; [first, second, canonical])
		{
			td.reserveNativeSubmission(uuid, true, td.history.generation);
			app.historyPipeline.appendUnconfirmedUserMessage(tid,
				[ContentBlock("text", uuid)], null, null, null, uuid);
		}
		foreach (uuid; [first, second])
			app.historyPipeline.broadcastTask(tid, fixture.session.nativeUserEcho(uuid, null, uuid));
		enum merge = `{"type":"user","uuid":"` ~ canonical ~ `","mergedSendUuids":["`
			~ first ~ `","` ~ second ~ `"],"message":{"role":"user","content":"merged"}}`;
		if (mirrorFirst)
			app.jsonlTracker.ingestMirrorRows(tid, [merge]);
		const canonicalSeq = td.history.length;
		app.historyPipeline.broadcastTask(tid, fixture.session.nativeUserEcho("merged", null, canonical));
		const assistantSeq = td.history.length;
		app.historyPipeline.appendAndBroadcastTaskEvent(tid,
			TranslatedEvent(toJson(ItemStartedEvent(item_id: "answer", item_type: "text", text: "answer")), null));
		app.historyPipeline.appendAndBroadcastTaskEvent(tid,
			TranslatedEvent(toJson(TurnStopEvent(uuid: "assistant", api_block_count: 1)), null));
		if (!mirrorFirst)
			app.jsonlTracker.ingestMirrorRows(tid, [merge]);

		const mergeSeq = mirrorFirst ? canonicalSeq + 1 : td.history.length - 1;
		auto stored = parseRawTaskEnvelope(cast(string) td.history[mergeSeq].toGC());
		auto link = jsonParse!UserMessageMergedEvent(stored.event);
		assert(link.uuid == canonical && link.merged_uuids == [first, second]);
		assert(canonicalSeq < mergeSeq);
		if (mirrorFirst)
		{
			foreach (budget; 1 .. td.history.length)
			{
				const start = selectReplayWindow(td.history, budget, 0).start;
				assert(start <= canonicalSeq || start > mergeSeq);
			}
		}
		else
			assert(selectReplayWindow(td.history, td.history.length - assistantSeq, 0).start == assistantSeq);
	}
}

@("Claude mirror rejects reuse of an unregistered merge member")
unittest
{
	@JSONPartial static struct DiagnosticProbe { string type, severity, subject, body; }
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto td = &app.tasks[tid];
	td.agentName = "claude";

	auto mirrorScratch = fixture.attachClaudeMirror(tid);
	scope(exit) app.jsonlTracker.stopJsonlWatch(tid);

	enum member = "00000000-0000-4000-8000-000000000001";
	enum first = "00000000-0000-4000-8000-000000000002";
	enum second = "00000000-0000-4000-8000-000000000003";
	enum mergedText = "first\nsecond";
	foreach (uuid; [first, second])
	{
		td.reserveNativeSubmission(uuid, true, td.history.generation);
		td.publishNativeSubmissionReceipt(uuid, td.history.generation);
		app.historyPipeline.broadcastTask(tid, fixture.session.nativeUserEcho(mergedText, null, uuid));
	}
	assert(td.nativeSubmissionCount == 2 && !td.nativeSubmission(member).found);

	auto firstBroadcast = fixture.socket.sent.length;
	auto firstAppend = td.history.length;
	string mergeRow(string uuid)
	{
		return `{"type":"user","uuid":"` ~ uuid ~ `","mergedSendUuids":["` ~ member
			~ `"],"message":{"role":"user","content":` ~ toJson(mergedText) ~ "}}";
	}
	app.jsonlTracker.ingestMirrorRows(tid, [mergeRow(first), mergeRow(second)]);

	assert(td.nativeSubmissionCount == 1 && !td.nativeSubmission(first).found);
	auto pending = td.nativeSubmission(second);
	assert(pending.found && pending.stdoutSeen && pending.tailState == SubmissionTailState.pending);
	assert(td.history.length == firstAppend + 2);
	assert(fixture.socket.sent.length == firstBroadcast + 2);
	foreach (payloads; [fixture.socket.sent[firstBroadcast .. $], [
		cast(string) td.history.opIndex(firstAppend).unsafeContents,
		cast(string) td.history.opIndex(firstAppend + 1).unsafeContents]])
	{
		auto published = parseRawTaskEnvelope(payloads[0]);
		auto merged = jsonParse!UserMessageMergedEvent(published.event);
		assert(published.tid == tid && merged.type == "user_message/merged");
		assert(merged.uuid == first && merged.merged_uuids == [member]);

		auto rejected = parseRawTaskEnvelope(payloads[1]);
		auto diagnostic = jsonParse!DiagnosticProbe(rejected.event);
		assert(rejected.tid == tid && diagnostic.type == "cydo/task_diagnostic");
		assert(diagnostic.severity == "error" && diagnostic.subject == "Failed to load session history");
		assert(diagnostic.body.canFind("Live mirror row " ~ second ~ ": "), diagnostic.body);
		assert(diagnostic.body.canFind(member) && diagnostic.body.canFind("[field mergedSendUuids[0]]"),
			diagnostic.body);
	}
}

@("Claude mirror reserves structural send identities before reconciling local submissions")
unittest
{
	import std.uuid : randomUUID;
	import cydo.workflow.history.jsonl_store : loadTaskHistory, translateTestHistoryRow;

	@JSONPartial static struct DiagnosticProbe { string type, severity, subject, body; }
	static struct Scenario
	{
		string name, row, field;
		bool mergeFirst, baseline;
		string canonical;
	}

	enum member = "00000000-0000-4000-8000-000000000001";
	enum canonical = "00000000-0000-4000-8000-000000000002";
	enum localMember = "00000000-0000-4000-8000-000000000003";
	enum prompt = `{"type":"user","uuid":"` ~ member
		~ `","message":{"role":"user","content":"prior"}}`;
	enum meta = `{"type":"user","uuid":"` ~ member
		~ `","isMeta":true,"message":{"role":"user","content":"unattributed"}}`;
	enum absorbed = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","commandUuid":"`
		~ member ~ `","content":"prior"}`;
	enum memberField = "mergedSendUuids[1]";
	foreach (scenario; [
		Scenario("ordinary prompt before merge", prompt, "mergedSendUuids[0]", false, false, canonical),
		Scenario("ordinary prompt after merge", prompt, "uuid", true, false, canonical),
		Scenario("ordinary prompt shares the merge canonical UUID", prompt, "uuid", false, false, member),
		Scenario("ordinary prompt in attach baseline", prompt, memberField, false, true, canonical),
		Scenario("unattributed meta before merge", meta, memberField, false, false, canonical),
		Scenario("unattributed meta after merge", meta, "uuid", true, false, canonical),
		Scenario("absorbed remove before merge", absorbed, memberField, false, false, canonical),
		Scenario("absorbed remove after merge", absorbed, "commandUuid", true, false, canonical),
	])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto td = &app.tasks[tid];
		td.agentName = "claude";

		auto historyScratch = TestDir("a");
		string path;
		if (scenario.baseline)
		{
			auto baseline = scenario.row ~ "\n";
			path = buildPath(historyScratch.path, "identity.jsonl");
			write(path, baseline);
			td.history.reset(Watermark.atBytes(baseline.length));
			td.history.load(maxBytes => loadTaskHistory(tid, path, translateTestHistoryRow, maxBytes));
		}
		scope(exit) if (path !is null) remove(path);
		auto mirrorScratch = fixture.attachClaudeMirror(tid, path);
		scope(exit) app.jsonlTracker.stopJsonlWatch(tid);

		assert(!td.nativeSubmission(member).found, scenario.name);
		if (!scenario.mergeFirst && !scenario.baseline)
			app.jsonlTracker.ingestMirrorRows(tid, [scenario.row]);

		foreach (uuid; [localMember, scenario.canonical])
		{
			td.reserveNativeSubmission(uuid, true, td.history.generation);
			td.publishNativeSubmissionReceipt(uuid, td.history.generation);
			app.historyPipeline.broadcastTask(tid, fixture.session.nativeUserEcho("first\nsecond", null, uuid));
		}
		auto members = scenario.canonical == member ? [localMember] : [localMember, member];
		if (scenario.field == "mergedSendUuids[0]")
			members = [member, localMember];
		auto merge = `{"type":"user","uuid":"` ~ scenario.canonical ~ `","mergedSendUuids":`
			~ toJson(members) ~ `,"message":{"role":"user","content":"first\nsecond"}}`;
		if (scenario.mergeFirst)
		{
			auto start = fixture.socket.sent.length;
			app.jsonlTracker.ingestMirrorRows(tid, [merge]);
			assert(td.nativeSubmissionCount == 0, scenario.name);
			assert(fixture.socket.sent.length == start + 1, scenario.name);
			auto envelope = parseRawTaskEnvelope(fixture.socket.sent[start]);
			auto merged = jsonParse!UserMessageMergedEvent(envelope.event);
			assert(merged.type == "user_message/merged" && merged.uuid == scenario.canonical
				&& merged.merged_uuids == members, scenario.name);
		}

		auto firstBroadcast = fixture.socket.sent.length;
		auto firstAppend = td.history.length;
		app.jsonlTracker.ingestMirrorRows(tid, [scenario.mergeFirst ? scenario.row : merge]);
		assert(td.nativeSubmissionCount == (scenario.mergeFirst ? 0 : 2), scenario.name);
		if (!scenario.mergeFirst)
			foreach (uuid; [localMember, scenario.canonical])
			{
				auto pending = td.nativeSubmission(uuid);
				assert(pending.found && pending.stdoutSeen && pending.tailState == SubmissionTailState.pending,
					scenario.name);
			}

		assert(fixture.socket.sent.length == firstBroadcast + 1, scenario.name);
		assert(td.history.length == firstAppend + 1, scenario.name);
		foreach (payload; [fixture.socket.sent[firstBroadcast],
			cast(string) td.history.opIndex(firstAppend).unsafeContents])
		{
			auto envelope = parseRawTaskEnvelope(payload);
			auto diagnostic = jsonParse!DiagnosticProbe(envelope.event);
			assert(envelope.tid == tid && diagnostic.type == "cydo/task_diagnostic", scenario.name);
			assert(diagnostic.severity == "error" && diagnostic.subject == "Failed to load session history",
				scenario.name);
			assert(diagnostic.body.canFind(member) && diagnostic.body.canFind("[field " ~ scenario.field ~ "]"),
				scenario.name ~ ": " ~ diagnostic.body);
		}
	}
}

@("Claude mirror diagnoses invalid merge rows without retiring submissions")
unittest
{
	@JSONPartial static struct DiagnosticProbe { string type, severity, subject, body; }
	static struct Scenario
	{
		string name;
		string members;
		SubmissionTailState priorTail;
		bool retired;
		string content = `"first\nsecond"`;
		string field = "mergedSendUuids";
	}

	enum member = "00000000-0000-4000-8000-00000000000a";
	enum canonical = "00000000-0000-4000-8000-000000000002";
	enum prior = "00000000-0000-4000-8000-000000000003";
	enum firstMember = `["` ~ member ~ `",`;
	enum priorMember = firstMember ~ `"` ~ prior ~ `"]`;
	enum priorFirst = `["` ~ prior ~ `","` ~ member ~ `"]`;
	foreach (scenario; [
		Scenario("null member", firstMember ~ "null]",
			SubmissionTailState.pending, false, `"first\nsecond"`, "mergedSendUuids[1]"),
		Scenario("noncanonical UUID", firstMember ~ `"00000000-0000-4000-8000-00000000000A"]`,
			SubmissionTailState.pending, false, `"first\nsecond"`, "mergedSendUuids[1]"),
		Scenario("duplicate member", firstMember ~ `"` ~ member ~ `"]`,
			SubmissionTailState.pending, false, `"first\nsecond"`, "mergedSendUuids[1]"),
		Scenario("canonical UUID used as a member", firstMember ~ `"` ~ canonical ~ `"]`,
			SubmissionTailState.pending, false, `"first\nsecond"`, "mergedSendUuids[1]"),
		Scenario("outstanding absorbed member", priorMember, SubmissionTailState.absorbed),
		Scenario("outstanding canonical member", priorFirst, SubmissionTailState.canonical, false,
			`"first\nsecond"`, "mergedSendUuids[0]"),
		Scenario("retired absorbed member", priorMember, SubmissionTailState.absorbed, true),
		Scenario("retired canonical member", priorFirst, SubmissionTailState.canonical, true,
			`"first\nsecond"`, "mergedSendUuids[0]"),
		Scenario("numeric merge text", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"text","text":88}]`, "message.content[0].text"),
		Scenario("empty merge text", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"text","text":""}]`, "message.content[0].text"),
		Scenario("unsupported merge sibling", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"text","text":"first\nsecond"},{"type":"unsupported"}]`, "message.content[1].type"),
		Scenario("empty merge image data", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"text","text":"first\nsecond"},{"type":"image","source":{"data":"","media_type":"image/png"}}]`,
			"message.content[1].source.data"),
		Scenario("omitted merge text", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"text"}]`, "message.content[0].text"),
		Scenario("untyped merge sibling", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"text","text":"first"},{"text":"second"}]`, "message.content[1].type"),
		Scenario("omitted image source", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"image"}]`, "message.content[0].source"),
		Scenario("wrong image source type", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"image","source":[]}]`, "message.content[0].source"),
		Scenario("omitted image data", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"image","source":{"media_type":"image/png"}}]`, "message.content[0].source.data"),
		Scenario("wrong image data type", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"image","source":{"data":88,"media_type":"image/png"}}]`, "message.content[0].source.data"),
		Scenario("omitted image media type", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"image","source":{"data":"AA=="}}]`, "message.content[0].source.media_type"),
		Scenario("wrong image media type", `["` ~ member ~ `"]`, SubmissionTailState.pending, false,
			`[{"type":"image","source":{"data":"AA==","media_type":88}}]`, "message.content[0].source.media_type"),
	])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto td = &app.tasks[tid];
		td.agentName = "claude";

		auto mirrorScratch = fixture.attachClaudeMirror(tid);
		scope(exit) app.jsonlTracker.stopJsonlWatch(tid);

		if (scenario.priorTail != SubmissionTailState.pending)
		{
			td.reserveNativeSubmission(prior, true, td.history.generation);
			td.publishNativeSubmissionReceipt(prior, td.history.generation);
			auto priorRow = scenario.priorTail == SubmissionTailState.absorbed
				? `{"type":"attachment","uuid":"prior-attachment","attachment":{"type":"queued_command","source_uuid":"`
					~ prior ~ `"}}`
				: `{"type":"user","uuid":"` ~ prior ~ `","message":{"role":"user","content":"prior"}}`;
			app.jsonlTracker.ingestMirrorRows(tid, [priorRow]);
			auto observed = td.nativeSubmission(prior);
			assert(observed.found && observed.tailState == scenario.priorTail && !observed.stdoutSeen,
				scenario.name);
			if (scenario.retired)
			{
				app.historyPipeline.broadcastTask(tid, fixture.session.nativeUserEcho("prior", null, prior));
				assert(!td.nativeSubmission(prior).found, scenario.name);
			}
		}

		td.reserveNativeSubmission(member, true, td.history.generation);
		td.publishNativeSubmissionReceipt(member, td.history.generation);
		td.reserveNativeSubmission(canonical, true, td.history.generation);
		td.publishNativeSubmissionReceipt(canonical, td.history.generation);
		app.historyPipeline.broadcastTask(tid, fixture.session.nativeUserEcho("first", null, member));
		app.historyPipeline.broadcastTask(tid, fixture.session.nativeUserEcho("first\nsecond", null, canonical));

		auto firstBroadcast = fixture.socket.sent.length;
		auto firstAppend = td.history.length;
		auto submissionCount = td.nativeSubmissionCount;
		auto priorSubmission = td.nativeSubmission(prior);
		app.jsonlTracker.ingestMirrorRows(tid, [
			`{"type":"user","uuid":"` ~ canonical ~ `","mergedSendUuids":` ~ scenario.members
			~ `,"message":{"role":"user","content":` ~ scenario.content ~ "}}"]);

		assert(td.nativeSubmissionCount == submissionCount, scenario.name);
		assert(td.nativeSubmission(prior) == priorSubmission, scenario.name);
		foreach (uuid; [member, canonical])
		{
			auto submission = td.nativeSubmission(uuid);
			assert(submission.found && submission.stdoutSeen
				&& submission.tailState == SubmissionTailState.pending, scenario.name);
		}

		assert(td.history.length == firstAppend + 1, scenario.name);
		assert(fixture.socket.sent.length == firstBroadcast + 1, scenario.name);
		foreach (payload; [fixture.socket.sent[firstBroadcast],
			cast(string) td.history.opIndex(firstAppend).unsafeContents])
		{
			auto envelope = parseRawTaskEnvelope(payload);
			auto diagnostic = jsonParse!DiagnosticProbe(envelope.event);
			assert(envelope.tid == tid && diagnostic.type == "cydo/task_diagnostic", scenario.name);
			assert(diagnostic.severity == "error", scenario.name);
			assert(diagnostic.subject == "Failed to load session history", scenario.name);
			assert(diagnostic.body.canFind("[field " ~ scenario.field ~ "]"), diagnostic.body);
			assert(diagnostic.body.canFind("Live mirror row " ~ canonical ~ ": "), diagnostic.body);
			assert(!diagnostic.body.canFind("line 0"), diagnostic.body);
			if (scenario.priorTail != SubmissionTailState.pending)
				assert(diagnostic.body.canFind(prior), scenario.name);
		}
	}
}

@("Claude mirror catch-up diagnoses malformed rows at their physical file lines")
unittest
{
	import std.file : mkdir;
	import std.uuid : randomUUID;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-claude-mirror-diagnostics");
	mkdir(root);
	scope(exit) rmdirRecurse(root);
	auto path = buildPath(root, "transcript.jsonl");

	enum member = "00000000-0000-4000-8000-000000000001";
	enum canonical = "00000000-0000-4000-8000-000000000002";
	enum merge = `{"type":"user","uuid":"` ~ canonical ~ `","mergedSendUuids":["` ~ member
		~ `"],"message":{"role":"user","content":[{"type":"text","text":88}]}}`;
	enum attachment = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":88}}`;
	enum invalidUuidAttachment = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"invalid"}}`;
	write(path, "\n" ~ merge ~ "\n\n" ~ attachment ~ "\n" ~ invalidUuidAttachment ~ "\n");

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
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
	assert(diagnostic.body.canFind("[line 2, field message.content[0].text]"), diagnostic.body);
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
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	app.config.default_agent = "claude";
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, configPath, &isKnownPromptParityAgent);
	auto caller = fixture.tid;
	app.tasks[caller] = TaskData(caller, "local", project);
	app.tasks[caller].agentName = "claude";
	app.tasks[caller].status = TaskStatus.active;
	(cast(GatedSubmissionRunner) app.taskSessionRunner).onLaunch = (int tid) {
		app.tasks[tid].status = TaskStatus.active;
	};
	app.tasks[caller].taskType = "caller";
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int tid) => withTestProcessQueue(tid in app.tasks),
		taskTypesForProject: &app.taskTypeCatalog.getTaskTypesForProject,
		entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
		singletonsForProject: &app.taskTypeCatalog.singletonsForProject,
		effectiveCwd: (const TaskData* task) => task.projectPath,
		readPromptFile: &app.readPromptFile,
		findExistingSingleton: &app.findExistingSingleton,
		singletonForTask: &app.singletonForTask,
	));

	auto templateError = collectException(app.readPromptFile(startupPrompt, project, null));
	assert(templateError !is null && templateError.msg.canFind("relative.md"));
	Exception rejection;
	auto thrown = collectException(app.singletonForTask(caller, "integrator").then(
		(int) { assert(false, "Singleton startup should reject"); },
		(Exception e) { rejection = e; },
	).ignoreResult());
	drainNextTicks();
	auto rows = app.persistence.loadTasks();
	assert(rows.length == 1 && rows[0].tid == caller, "A broken startup prompt must not create a singleton row");
	assert(thrown is null, thrown is null ? "" : thrown.msg);
	assert(rejection !is null && rejection.msg == templateError.msg);

	McpResult[] results;
	app.dispatchTool("Request", caller.to!string, "singleton-request",
		JSONFragment(`{"to":"integrator","message":"land this"}`), new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(results.length == 1 && results[0].isError);
	assert(results[0].text == templateError.msg);
	rows = app.persistence.loadTasks();
	assert(rows.length == 1 && rows[0].tid == caller, "A broken startup prompt must not create a singleton row");
	{
		import configy.attributes : SetInfo;
		auto worker = app.taskTypeCatalog.getTaskTypesForProject(project).byName("worker");
		worker.allowed_agents = SetInfo!(string[])(["test"], true);
		results = null;
		app.dispatchTool("Request", caller.to!string, "disallowed-singleton",
			JSONFragment(`{"to":"integrator","message":"land this"}`), new ToolCallCancellation)
			.then((McpResult result) { results ~= result; }).ignoreResult();
		drainNextTicks();
		assert(results.length == 1 && results[0].isError);
		assert(results[0].text.canFind("resolved to 'claude'") && results[0].text.canFind("[test]"));
		assert(app.persistence.loadTasks().length == 1);
		worker.allowed_agents = typeof(worker.allowed_agents).init;
	}
	remove(buildPath(overrideDefs, startupPrompt));
	results = null;
	app.dispatchTool("Request", caller.to!string, "singleton-request",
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
	app.dispatchTool("Request", caller.to!string, "singleton-request",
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
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto td = &fixture.app.tasks[fixture.tid];
		td.agentName = "claude";
		auto error = new Exception("injected submission failure");
		SubmissionOutcome[] outcomes;
		Exception[] failures;
		fixture.app.sendPreparedTaskMessage(fixture.tid, fixture.session, fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "prompt")])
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

@("Browser submission surfaces unexpected publication failure without a rejection frame")
unittest
{
	import std.exception : collectException;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto error = new Exception("could not publish accepted browser submission");
	fixture.submissionPublicationFailure = error;
	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(fixture.tid, "browser message", "00000000-0000-4000-8000-0000000000f2"));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1);
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	assert(collectException(drainNextTicks()) is error);
	assert(submissionRejectionCount(fixture.socket.sent) == 0);
	assert(!fixture.app.tasks[fixture.tid].history.lastEventContents().canFind("Failed to submit message"));
}

@("Initial submission and missing-output retry handle only native refusal")
unittest
{
	import std.exception : collectException;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	mkdirRecurse(buildPath(root, "gates"));
	mkdirRecurse(buildPath(root, "prompts"));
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
			scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
			fixture.configureInitialSubmission(root);
			auto app = fixture.app;
			auto td = &app.tasks[fixture.tid];
			app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, configPath, (string name) => true);
			td.entryPoint = "direct";
			td.projectPath = root;
			SubmissionOutcome[] outcomes;
			if (initial)
				app.submitInitialMessage(fixture.tid, [ContentBlock("text", "first message")],
					MessageSource.user).then((SubmissionOutcome outcome) { outcomes ~= outcome; }).ignoreResult();
			else
			{
				auto child = fixture.tid;
				auto parent = app.persistence.createTask();
				app.tasks[parent] = TaskData(parent, "local", root);
				app.tasks[parent].status = TaskStatus.active;
				app.tasks[parent].turns.observeTurn();
				td.parentTid = parent;
				td.relationType = "subtask";
				td.resultText = "main report";
				td.turns.yield();
				app.persistence.setYieldedOutcome(child, td.resultText);
				app.markYieldGateNagged(child, YieldGate.outputs);
				app.persistence.addTaskDep(parent, child, cast(ulong) child, 0);
				app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
					getTask: (int tid) => withTestProcessQueue(tid in app.tasks),
					persistTaskDepResult: &app.persistence.setTaskDepResult,
					loadTaskDeps: &app.persistence.loadTaskDeps,
					loadQuestions: &app.persistence.loadQuestions,
					shuttingDown: () => false,
				));
				app.workflowTools.rebuildWaits();
				app.taskLifecycle.onTaskTerminal = (int tid) => app.workflowTools.onTaskTerminal(tid);
				app.taskSessionRunner = new GatedSubmissionRunner(fixture.session, app, false, TaskSessionRunnerHost(
					getTask: (int tid) => tid in app.tasks,
					hasLiveBatchOwner: &app.workflowTools.hasLiveBatchOwner,
					persistResultText: &app.persistence.setResultText,
					persistYieldedOutcome: &app.persistence.setYieldedOutcome,
					transitionTaskFrom: &app.transitionTask,
					recordChildTerminal: &app.workflowTools.recordChildTerminal,
				));
				app.requestYieldGateRetry(child, YieldGateFinding(YieldGate.outputs, "missing report"));
			}
			drainNextTicks();
			assert(fixture.session.sendCalls == 1);
			auto error = new Exception("injected sender failure");
			auto subject = initial ? "Failed to submit initial message" : "Failed to request missing outputs";
			if (accepted)
			{
				fixture.submissionPublicationFailure = error;
				fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
				assert(collectException(drainNextTicks()) is error);
				assert(td.status == TaskStatus.active && outcomes.length == 0);
				assert(!td.history.lastEventContents().canFind(subject));
				assert(submissionRejectionCount(fixture.socket.sent) == 0);
			}
			else
			{
				fixture.session.gates[0].reject(error);
				drainNextTicks();
				auto summary = initial ? error.msg
					: "main report\n\nNote added after a pre-yield check: " ~ error.msg;
				assert(td.status == TaskStatus.failed && td.resultText == summary);
				assert(td.history.lastEventContents().canFind(subject));
				if (initial)
					assert(outcomes.length == 1 && outcomes[0].rejection is error);
				else
					assert(app.persistence.loadTaskDeps()[0].results[0].length > 0);
			}
			if (!initial)
				assert(app.persistence.loadTasks()[0].yielded);
		}
}

@("System message senders surface unexpected publication failures")
unittest
{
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
			scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
			fixture.configureInitialSubmission(root);
			auto app = fixture.app;
			app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, configPath, (string name) => true);
			auto td = &app.tasks[fixture.tid];
			td.projectPath = root;
			td.agentName = "test";

			final switch (sender)
			{
			case Sender.approveRetry:
				app.handleApproveRetryMsg(fixture.socket, WsMessage(tid: fixture.tid,
					content: JSONFragment(`{"tool_name":"Bash","input":{"command":"pwd"}}`)));
				break;
			case Sender.compaction:
				assert(app.maybeSendCompactionReminderSteering(fixture.tid));
				assert(td.compactionReminderInFlight);
				break;
			case Sender.background:
				app.sendBackgroundWorkReminder(fixture.tid, fixture.session, [BackgroundWork("test", "build")]);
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
				assert(fixture.socket.sent.length == 0);
				assert(!td.history.lastEventContents().canFind(compactionDiagnostic));
				assert(td.compactionReminderInFlight == (sender == Sender.compaction));
			}
			else if (result == Result.cancelled)
			{
				fixture.session.closed_ = true;
				fixture.session.gates[0].reject(error);
				drainNextTicks();
				assert(fixture.socket.sent.length == 0);
				assert(td.status == TaskStatus.active && td.history.length == 0);
			}
			else
			{
				auto previous = stdThreadLocalLog;
				scope (exit) stdThreadLocalLog = previous;
				auto logger = new WarningLogger;
				stdThreadLocalLog = logger;
				fixture.session.gates[0].reject(error);
				drainNextTicks();
				assert(td.status == TaskStatus.active && !td.compactionReminderInFlight);
				final switch (sender)
				{
				case Sender.approveRetry:
					assert(fixture.socket.sent.length == 1 && fixture.socket.sent[0].canFind(error.msg));
					break;
				case Sender.compaction:
					assert(td.history.lastEventContents().canFind(compactionDiagnostic));
					break;
				case Sender.background:
					assert(fixture.socket.sent.length == 0 && td.history.length == 0);
					assert(logger.warnings.length == 1);
					assert(logger.warnings[0].canFind(format(
						"Could not send background work reminder to tid=%d: %s", fixture.tid, error.msg)));
					break;
				}
			}
		}
}

version (unittest) private enum RejectedYieldRetry { missingTemplate, stopped, blankRejection, launchFailure, blankLaunchFailure, endDuringLaunch, holdDuringLaunch, lateSuccess, lateError, resultBeforeRefusal }

version (unittest) private void assertRejectedYieldGateReminder(RejectedYieldRetry retry)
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
	bool holdDuringLaunch = retry == RejectedYieldRetry.holdDuringLaunch;
	if (holdDuringLaunch)
	{
		mkdirRecurse(buildPath(root, "gates"));
		write(buildPath(root, "gates", "missing_outputs.md"), "{{missing_outputs}}");
	}
	auto configPath = buildPath(root, "task-types.yaml");
	write(configPath, "task_types:\n  test:\n    model_class: large\n");
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, configPath, (string name) => true);
	auto child = fixture.tid;
	auto parent = app.persistence.createTask();
	app.tasks[parent] = TaskData(parent, "local", root);
	app.tasks[parent].status = TaskStatus.active;
	app.tasks[child].projectPath = root;
	app.tasks[child].parentTid = parent;
	app.persistence.addTaskDep(parent, child, cast(ulong) child, 0);
	string[] results;
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int tid) => withTestProcessQueue(tid in app.tasks),
		persistTaskDepResult: &app.persistence.setTaskDepResult,
		persistResultText: &app.persistence.setResultText,
		outputPath: (const TaskData* task) => "",
		taskProducesCommitOutput: (string path, string type) => false,
		transitionTaskFrom: &app.transitionTask,
		loadTaskDeps: &app.persistence.loadTaskDeps,
		loadQuestions: &app.persistence.loadQuestions,
		persistRemoveTaskBatch: &app.persistence.removeTaskBatch,
		broadcastFocusHint: (int fromTid, int toTid) {},
		broadcastTaskUpdate: &app.broadcastTaskUpdate,
		onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
		shuttingDown: () => false,
		wakeSession: (int tid, TaskWakeWrite write) => resolve().then(() => write(app.sessionForTask(tid))),
		systemKeyword: () => "SYSTEM",
		buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
			string[string] vars, string bodyVar) => "{}",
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
	app.markYieldGateNagged(child, YieldGate.outputs);

	bool launchFails = retry == RejectedYieldRetry.launchFailure || retry == RejectedYieldRetry.blankLaunchFailure;
	bool endDuringLaunch = retry == RejectedYieldRetry.endDuringLaunch || holdDuringLaunch;
	bool resultBeforeRefusal = retry == RejectedYieldRetry.resultBeforeRefusal;
	bool lateResult = retry == RejectedYieldRetry.lateSuccess || retry == RejectedYieldRetry.lateError;
	bool overlappingTurn = resultBeforeRefusal || lateResult;
	bool liveSession = retry == RejectedYieldRetry.missingTemplate || retry == RejectedYieldRetry.stopped || overlappingTurn;
	enum launchError = "simulated gate reminder launch failure";
	auto launchReason = retry == RejectedYieldRetry.blankLaunchFailure ? "" : launchError;
	auto host = TaskSessionRunnerHost(
		getTask: (int tid) => tid in app.tasks,
		taskTypeCatalog: app.taskTypeCatalog,
		shuttingDown: () => false,
		pump: &app.workflowTools.pump,
		publishTaskSnapshot: (int tid) {},
		hasLiveBatchOwner: &app.workflowTools.hasLiveBatchOwner,
		hasPendingChildQuestion: &app.workflowTools.hasPendingChildQuestion,
		sendPendingChildAnswerReminder: &app.workflowTools.sendPendingChildAnswerReminder,
		persistResultText: &app.persistence.setResultText,
		persistYieldedOutcome: &app.persistence.setYieldedOutcome,
		resetHistoryWatermarkOnly: &app.resetHistoryWatermarkOnly,
		unsubscribeTaskHistorySubscribers: (int) {},
		emitTaskReload: (int) {},
		transitionTaskFrom: &app.transitionTask,
		appendTaskDiagnostic: &app.historyPipeline.appendTaskDiagnostic,

		recordChildTerminal: &app.workflowTools.recordChildTerminal,
		finalizeCompletedSubTask: &app.workflowTools.finalizeCompletedSubTask,
	);
	auto agent = new YieldGateTestAgent;
	if (holdDuringLaunch)
	{
		app.agentsByName["claude"] = agent;
		task.agentName = "claude";
	}
	if (liveSession)
	{
		configureControllableSessionHost(host, agent);
		app.taskSessionRunner = new FollowUpExitRunner(root, host);
		app.taskSessionRunner.spawnTaskSession(child);
		task.processQueue = new TaskProcessQueue(
			app.taskSessionRunner.makeProcessQueueSF(child), ProcessState.Alive);
	}
	else if (endDuringLaunch)
	{
		app.markYieldGateNagged(child, YieldGate.worktreeBranch);
		app.markYieldGateNagged(child, YieldGate.diskCleanup);
		configureControllableSessionHost(host, agent);
		app.taskSessionRunner = new FollowUpExitRunner(root, host);
		auto transition = app.taskSessionRunner.makeProcessQueueSF(child);
		task.processQueue = new TaskProcessQueue((ProcessState state) {
			auto result = transition(state);
			if (state == ProcessState.Alive)
				onNextTick(socketManager, () {
					app.handleCloseStdinMsg(WsMessage(tid: child));
					if (holdDuringLaunch)
					{
						assert(task.turns.endRequested && task.turns.busy);
						assert(!task.processQueue.deadPending && !agent.session.inputClosed);
					}
					else
					{
						app.handleCloseStdinMsg(WsMessage(tid: child));
						agent.session.exit(0);
					}
				});
			return result;
		}, ProcessState.Dead);
	}
	else if (launchFails)
	{
		host.taskAgent = delegate TaskAgent(const TaskData* task) {
			assert(task.tid == child);
			throw new Exception(launchReason);
		};
		app.taskSessionRunner = new TaskSessionRunner(host);
		task.processQueue = new TaskProcessQueue(
			app.taskSessionRunner.makeProcessQueueSF(child), ProcessState.Dead);
	}
	else
	{
		app.taskSessionRunner = new TaskSessionRunner(host);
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
	app.requestYieldGateRetry(child, YieldGateFinding(YieldGate.outputs, "missing report"));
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
		case RejectedYieldRetry.endDuringLaunch, RejectedYieldRetry.holdDuringLaunch: assert(0);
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
		foreach (ref entry; task.history)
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
			app.handleKillMsg(stop);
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

version (unittest) private void assertLateBrowserReceiptRejected(bool exits, AgentSubmissionReceipt receipt)
{
	import std.algorithm : find;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	auto lastActive = task.lastActive;
	enum nonce = "00000000-0000-4000-8000-000000000057";
	if (exits)
		fixture.session.onExit = (int status) {
			app.taskSessionRunner = new GatedSubmissionRunner(null, app);
		};
	app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "late receipt", nonce));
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

	assert(fixture.submissionMessages.length == 0, "Late receipt published an unconfirmed user event");
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	auto rejection = fixture.socket.sent.find!(frame =>
		jsonParse!SubmissionRejectionProbe(frame).type == "cydo/submission_rejected")[0];
	assert(jsonParse!SubmissionRejectionProbe(rejection).kind == "session_ended");
	assert(nonce !in task.recentNonces && !task.hasAppServerAcceptedCorrelationForTest(nonce));
	assert(task.history.length == 0 && task.nativeSubmissionCount == 0);
	assert(!task.turns.busy && task.lastActive == lastActive);
}

@("a browser receipt cannot commit after its session starts ending")
unittest { assertLateBrowserReceiptRejected(false, AgentSubmissionReceipt.localEnqueued); }

@("a browser receipt followed synchronously by exit cannot commit acceptance")
unittest { assertLateBrowserReceiptRejected(true, AgentSubmissionReceipt.localEnqueued); }

@("an app-server receipt cannot acknowledge after its session starts ending")
unittest { assertLateBrowserReceiptRejected(false, AgentSubmissionReceipt.appServerAccepted); }

@("an app-server receipt cannot acknowledge after synchronous exit")
unittest { assertLateBrowserReceiptRejected(true, AgentSubmissionReceipt.appServerAccepted); }

@("a browser replay deduplicated at wake grant releases its pending turn")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	enum nonce = "00000000-0000-4000-8000-000000000059";
	app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "replayed at grant", nonce));
	assert(task.turns.busy && fixture.session.sendCalls == 0);

	task.recentNonces[nonce] = true;
	drainNextTicks();

	assert(fixture.session.sendCalls == 0 && task.turns.quiescent);
	assert(task.history.length == 0);
	assert(fixture.socket.sent.count!(frame =>
		jsonParse!TestPublicationProbe(frame).type == "cydo/submission_duplicate") == 1);
}

@("a refused browser message pumps idle work without reporting a completed turn")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	fixture.configureInitialSubmission("/tmp");
	int pumps, completions;
	app.taskSessionRunner = new GatedSubmissionRunner(fixture.session, app, false,
		TaskSessionRunnerHost(
			pump: (int tid) { assert(tid == fixture.tid); ++pumps; return false; },
			onTaskTurnCompletedAlive: (int tid) { ++completions; },
		));
	app.handleUserMessage(fixture.socket, testBrowserSubmission(fixture.tid,
		"browser message refused", "00000000-0000-4000-8000-00000000005a"));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && pumps == 0);

	fixture.session.reject(0, "native refusal");
	drainNextTicks();

	assert(pumps == 1 && completions == 0);
	assert(app.tasks[fixture.tid].turns.quiescent);
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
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
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].projectPath = root;
	app.tasks[tid].taskType = "caller";
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, configPath, &isKnownPromptParityAgent);
	auto types = app.taskTypeCatalog.getTaskTypesForProject(root);
	auto caller = types.byName("caller");
	auto worker = types.byName("worker");
	assert(caller !is null && worker !is null);

	app.tasks[tid].agentName = "claude";
	assert(app.taskSystemPromptForMessage(&app.tasks[tid], caller, app.tasks[tid].overrides.system_prompt_template) is null);
	write(rolePath, `{{ read_file("relative.md") }}`);
	auto error = collectException(app.taskSystemPromptForMessage(&app.tasks[tid], caller, app.tasks[tid].overrides.system_prompt_template));
	assert(error !is null && error.msg.canFind("relative.md"));

	write(rolePath, "Role marker");
	app.tasks[tid].agentName = "test";
	auto callerPrompt = app.taskSystemPromptForMessage(&app.tasks[tid], caller, app.tasks[tid].overrides.system_prompt_template);
	assert(callerPrompt.canFind("Role marker"));
	assert(callerPrompt.canFind("Singleton guidance marker"));
	auto workerPrompt = app.taskSystemPromptForMessage(&app.tasks[tid], worker, app.tasks[tid].overrides.system_prompt_template);
	assert(workerPrompt.canFind("Role marker"));
	assert(!workerPrompt.canFind("Singleton guidance marker"));
	assert(app.tasks[tid].taskType == "caller");
}

@("Browser submissions and compaction reject broken system prompts before sending")
unittest
{
	import std.algorithm : any, find;
	import std.array : replicate;
	import std.exception : collectException;
	import std.process : execute;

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

	enum Sender { create, message, compaction }
	void checkSender(string agentName, Sender sender, string role, string reason, bool unexpected = false)
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(root);
		auto app = fixture.app;
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, configPath, (string name) => true);
		write(roleFile, "Valid role");
		assert(app.taskTypeCatalog.getTaskTypesForProject(project).byName("test") !is null);
		write(roleFile, role);
		if (unexpected)
			app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
				workspaces: () => app.config.workspaces,
				taskDirTemplate: delegate string() { throw new Exception(reason); },
			));
		app.worktreeAllocator = new WorktreeAllocator(WorktreeAllocatorHost(
			getTask: (int tid) => tid in app.tasks,
			taskDirFor: &app.taskPathResolver.resolveTaskDirForTask,
			persistWorktreeTid: &app.persistence.setWorktreeTid,
		), new TreeTurns);
		auto tid = fixture.tid;
		int launches;
		auto runner = new GatedSubmissionRunner(fixture.session, fixture.app, sender != Sender.compaction);
		runner.onLaunch = (int launchedTid) { launches++; };
		app.taskSessionRunner = runner;
		auto td = &app.tasks[tid];
		td.agentName = agentName;
		td.projectPath = project;
		size_t stops;
		if (unexpected)
		{
			td.status = TaskStatus.completed;
			app.persistence.setStatus(tid, "completed");
			td.processQueue = new TaskProcessQueue((ProcessState state) {
				if (state == ProcessState.Dead)
					stops++;
				return resolve(state);
			}, ProcessState.Alive);
			assert(td.turns.quiescent && app.taskAlive(tid));
		}

		string subject;
		onNextTick(socketManager, {
			final switch (sender)
			{
			case Sender.create:
				auto message = testBrowserSubmission(0, "first message", "00000000-0000-4000-8000-0000000000f3");
				message.type = "create_task";
				message.agent_name = agentName;
				message.project_path = project;
				message.workspace = "local";
				message.entry_point = "direct";
				app.handleCreateTaskMsg(fixture.socket, message);
				tid = fixture.tid + 1;
				subject = "Failed to submit initial message";
				break;
			case Sender.message:
				td.description = "";
				td.firstSubmissionAccepted = false;
				td.entryPoint = "direct";
				app.handleUserMessage(fixture.socket,
					testBrowserSubmission(tid, "browser message", "00000000-0000-4000-8000-0000000000f3"));
				subject = "Failed to submit message";
				break;
			case Sender.compaction:
				assert(!app.maybeSendCompactionReminderSteering(tid));
				subject = "Failed to deliver post-compaction reminder";
				break;
			}
		});
		auto escaped = collectException(drainNextTicks());
		assert(escaped is null, escaped is null ? "" : escaped.msg);
		assert(launches == 0 && fixture.session.sendCalls == 0);
		auto task = &app.tasks[tid];
		auto diagnostic = task.history.lastEventContents();
		assert(diagnostic.canFind(subject) && diagnostic.canFind(reason), diagnostic);
		assert(!task.compactionReminderInFlight);
		auto row = app.persistence.loadTasks().find!(row => row.tid == tid)[0];
		if (sender == Sender.create)
		{
			assert(task.status == TaskStatus.failed && task.resultText.canFind(reason));
			assert(!task.processQueue.deadPending && !task.processQueue.alivePending);
			assert(app.sessionForTask(tid) is null);
			assert(task.worktreeTid == 0 && row.worktreeTid == 0);
			assert(!exists(worktreePathForTaskDir(app.taskPathResolver.taskDir(task))));
		}
		else if (unexpected)
		{
			assert(task.status == TaskStatus.completed && row.status == "completed");
			assert(task.turns.quiescent && stops == 0 && !task.processQueue.deadPending);
			assert(app.taskAlive(tid) && app.sessionForTask(tid) is fixture.session);
		}
		else
			assert(task.status == TaskStatus.active);
		if (sender == Sender.message)
			assert(task.description.length == 0 && row.description.length == 0);
		if (sender == Sender.compaction)
			assert(submissionRejectionCount(fixture.socket.sent) == 0);
		else
		{
			assert(submissionRejectionCount(fixture.socket.sent) == 1);
			assert(fixture.socket.sent.any!(frame => frame.canFind("cydo/submission_rejected")
				&& frame.canFind("00000000-0000-4000-8000-0000000000f3") && frame.canFind(reason)));
		}
	}

	auto brokenRoles = [
		`{{ read_file("relative.md") }}`: "relative.md",
		"\xff": "role.md: invalid: ",
		"{{ missing_var }}": "Unknown template variable: missing_var",
		`{{ read_file("` ~ invalidFile ~ `") }}`: "invalid-utf8.md",
		`{% include "` ~ invalidFile ~ `" %}`: "Invalid UTF-8 in prompt template",
		"{{ 9223372036854775808 }}": "Invalid numeric literal",
		"{{ " ~ "9".replicate(500) ~ ".0 }}": "Invalid numeric literal",
	];
	foreach (role, reason; brokenRoles)
		foreach (agentName; ["claude", "test"])
			foreach (sender; [Sender.create, Sender.message, Sender.compaction])
				checkSender(agentName, sender, role, reason);
	checkSender("claude", Sender.compaction, "Valid role",
		"Unexpected task directory failure during compaction", true);
}

version (unittest) private void testUnexpectedFirstPromptFailure(bool savedDraft)
{
	import std.algorithm : filter, find;

	enum nonce = "00000000-0000-4000-8000-0000000000f4";
	enum reason = "Unexpected task directory failure during prompt preparation";
	enum prompt = "first message";

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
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
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, scratch.path, definitions, (string name) => true);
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
		assert(task.status == TaskStatus.pending);
		app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "set_draft",
			tid: tid, content: JSONFragment(toJson(prompt)))));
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

@("Unexpected first prompt preparation failure marks a newly submitted task failed")
unittest { testUnexpectedFirstPromptFailure(false); }

@("Unexpected first prompt preparation failure leaves a saved draft retryable")
unittest { testUnexpectedFirstPromptFailure(true); }

@("Stopped task type writes preserve the entry point and carry compatible overrides")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	app.config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	app.config.workspaces = [WorkspaceConfig(name: "local", root: tempDir())];
	auto defs = repositoryTestPath("defs");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, buildPath(defs, "task-types.yaml"),
		(string name) => true);
	app.taskTypeCatalog.reloadGlobal();
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int id) => id in app.tasks,
		entryPointsForProject: &app.taskTypeCatalog.getEntryPointsForProject,
		validateStoredTemplateOverrides: &app.validateStoredTemplateOverrides,
		validateContinuationLaunch: &app.validateContinuationLaunch,
	));
	auto runner = new GatedSubmissionRunner(fixture.session, app, true);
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

	auto observer = new SubmissionCaptureWebSocket();
	scope (exit) observer.disconnect("test complete", DisconnectType.requested);
	app.clientHub.add(observer);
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

	app.taskSessionRunner = new GatedSubmissionRunner(fixture.session, app);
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
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, config, (string name) => true);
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
	app.config.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
	auto refusal = privilegedTaskOverrideError(task.overrides, task.agentName, task.workspace, false,
		usesPromptTemplate: false);
	assert(refusal.length > 0);
	unchanged(request, refusal);
	app.config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	task.overrides = saved;
	app.persistence.setOverrides(tid, toJson(saved));

	unchanged(WsMessage(type: "set_entry_point", tid: tid, correlation_id: "entry-change", entry_point: "agentic"),
		"The entry point is fixed once the task has started; change its type instead", null);

	auto destinationType = app.taskTypeCatalog.getTaskTypesForProject(task.projectPath)
		.byName(request.task_type);
	auto workspaceConfig = &app.config.workspaces[0];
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
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto defs = repositoryTestPath("defs");
	app.config.workspaces = [WorkspaceConfig(name: "local", root: scratch.path)];
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, buildPath(defs, "task-types.yaml"),
		(string name) => true);
	app.taskTypeCatalog.reloadGlobal();

	auto parent = &app.tasks[tid];
	parent.agentName = "claude";
	parent.status = TaskStatus.completed;
	parent.taskType = "conversation";
	parent.entryPoint = "agentic";
	app.persistence.setTaskType(tid, parent.taskType);
	app.persistence.setEntryPoint(tid, parent.entryPoint);
	app.persistence.setStatus(tid, cast(string) parent.status);
	auto runner = new GatedSubmissionRunner(fixture.session, app, true);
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
		broadcastTaskUpdate: &app.broadcastTaskUpdate,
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
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto task = &fixture.app.tasks[fixture.tid];
	task.agentName = "test";
	task.taskType = "removed-type";
	task.entryPoint = "removed-entry";
	task.status = TaskStatus.pending;
	task.description = "";
	task.firstSubmissionAccepted = false;
	auto app = fixture.app;
	app.config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	app.config.workspaces = [WorkspaceConfig(name: "local", root: tempDir())];
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		workspaces: () => app.config.workspaces,
		taskDirTemplate: () => "{{ workspace_root }}/cydo-prompt-override/{{ tid }}",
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
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, definitions, (string name) => name == "claude");
	app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
		taskTypeCatalog: app.taskTypeCatalog,
		currentConfig: () => &app.config,
	));
	app.config.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
	app.config.workspaces = [WorkspaceConfig(name: "local", root: root)];
	enum tid = 41;
	app.tasks[tid] = TaskData(tid, "local", root);
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	task.taskType = "reader";
	task.worktreeTid = 42;
	app.config.workspaces = [];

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
	app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) {
			assert(id == tid && !task.archived, "Archived Git reads must be refused before launch");
			return task;
		},
		agentForTask: delegate Agent(int id) {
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
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto task = &fixture.app.tasks[fixture.tid];
	fixture.app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(getTask: (int tid) => withTestProcessQueue(tid in fixture.app.tasks)));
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
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto task = &fixture.app.tasks[fixture.tid];
		task.agentSessionId = "resume";
		fixture.app.taskSessionRunner = new GatedSubmissionRunner(null, fixture.app);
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
	resolveConfig(app.config);
	foreach (overridePath; [null, buildPath(scratch.path, "missing-pi")])
	{
		auto missing = ScopedEnv(["CYDO_PI_BIN": overridePath, "PATH": scratch.path]);
		auto pi = app.snapshotAgentEntries().find!(agent => agent.name == "pi");
		assert(pi.length > 0);
		assert(pi[0].driver == "pi" && !pi[0].is_available);
		assert(app.config.default_agent == "claude");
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
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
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
		auto runner = new TaskSessionRunner(host);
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
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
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
			app.config.agents["pi"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.pi, true));
			app.agentsByName["pi"] = agent;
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
			runner = new TaskSessionRunner(host);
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
					app.taskSessionRunner = new GatedSubmissionRunner(replacement, app);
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

version (unittest) private final class GatedModelChangeSession : GatedSubmissionSession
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
		scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(tempDir());
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.agentName = supported ? "claude" : "copilot";
		if (!supported)
			app.config.agents["copilot"] = AgentConfig(
				driver: SetInfo!AgentDriver(AgentDriver.copilot, true));

		auto session = new GatedModelChangeSession;
		app.taskSessionRunner = new GatedSubmissionRunner(session, app, false,
			TaskSessionRunnerHost(agentForTask: &app.agentForTask,
				taskTypeCatalog: app.taskTypeCatalog));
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto scratch = TestDir("a");
	auto root = scratch.path;
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto defs = repositoryTestPath("defs");
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions, "task_types:\n  source-mode:\n    model_class: model-a\n"
		~ "  destination-mode:\n    model_class: model-b\n");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string) => true);
	app.taskTypeCatalog.reloadGlobal();
	auto session = new GatedModelChangeSession;
	auto runner = new GatedSubmissionRunner(session, app, false,
		TaskSessionRunnerHost(agentForTask: &app.agentForTask,
			taskTypeCatalog: app.taskTypeCatalog));
	app.taskSessionRunner = runner;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto scratch = TestDir("a");
	auto root = scratch.path;
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto defs = repositoryTestPath("defs");
	auto definitions = buildPath(root, "task-types.yaml");
	enum prefix = "task_types:\n  current-mode:\n    model_class: ";
	write(definitions, prefix ~ "model-a\n");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string) => true);
	app.taskTypeCatalog.reloadGlobal();
	auto session = new GatedModelChangeSession;
	auto runner = new GatedSubmissionRunner(session, app, false,
		TaskSessionRunnerHost(agentForTask: &app.agentForTask,
			taskTypeCatalog: app.taskTypeCatalog));
	app.taskSessionRunner = runner;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto scratch = TestDir("a");
	auto root = scratch.path;
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto defs = repositoryTestPath("defs");
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions, "task_types:\n  source-mode:\n    model_class: model-a\n"
		~ "  destination-mode:\n    model_class: alias-high\n");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string) => true);
	app.taskTypeCatalog.reloadGlobal();
	app.agentsByName["claude"].setModelAliases(["alias-high": ModelSpec(ModelSpecFields("model-a", "high"))]);
	auto session = new GatedModelChangeSession;
	auto runner = new GatedSubmissionRunner(session, app, false,
		TaskSessionRunnerHost(agentForTask: &app.agentForTask,
			taskTypeCatalog: app.taskTypeCatalog));
	app.taskSessionRunner = runner;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto scratch = TestDir("a");
	auto root = scratch.path;
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto defs = repositoryTestPath("defs");
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions, "task_types:\n  fallback-mode:\n    model_class: \"\"\n");
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, definitions, (string) => true);
	app.taskTypeCatalog.reloadGlobal();
	auto task = &app.tasks[tid];
	auto session = new GatedModelChangeSession;
	app.taskSessionRunner = new GatedSubmissionRunner(session, app, false,
		TaskSessionRunnerHost(agentForTask: &app.agentForTask,
			taskTypeCatalog: app.taskTypeCatalog));
	task.agentName = "test";
	task.taskType = "fallback-mode";
	app.agentsByName["test"].setModelAliases(["with-effort": ModelSpec(ModelSpecFields("resolved", "high"))]);
	assert(app.taskSessionRunner.resolveTaskModel(task).model == "codex-mini-latest");

	void apply(string id, TaskOverrides overrides, ModelChange expected)
	{
		auto count = session.requests.length;
		auto request = WsMessage(type: "set_task_overrides", tid: tid, correlation_id: id,
			overrides: overrides);
		app.handleWsMessage(fixture.socket, toJson(request));
		assert(session.requests.length == count + 1);
		assert(session.requests[$ - 1] == expected);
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
	apply("both-keys", low, ModelChange(Nullable!string("codex-mini-latest"), low.effort));
	apply("model-only-with-effort", explicitModel, ModelChange(Nullable!string("resolved"), low.effort));
	apply("reset-model", low, ModelChange(Nullable!string("codex-mini-latest"), low.effort));
	apply("effort-only-with-fallback", empty, ModelChange(effort: Nullable!string("")));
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
		scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(tempDir());
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.agentName = "claude";
		app.agentsByName["claude"].setModelAliases([
			"bad-alias": ModelSpec(ModelSpecFields("some-model", "invalid-effort-probe")),
		]);
		auto session = new GatedModelChangeSession;
		app.taskSessionRunner = new GatedSubmissionRunner(session, app, false,
			TaskSessionRunnerHost(agentForTask: &app.agentForTask,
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(tempDir());
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].agentName = "claude";
	app.agentsByName["claude"].setModelAliases([
		"padded-effort": ModelSpec(ModelSpecFields("some-model", " low ")),
	]);
	auto session = new GatedModelChangeSession;
	app.taskSessionRunner = new GatedSubmissionRunner(session, app, false,
		TaskSessionRunnerHost(agentForTask: &app.agentForTask,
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(tempDir());
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].agentName = "test";
	auto session = new GatedModelChangeSession;
	app.taskSessionRunner = new GatedSubmissionRunner(session, app, false,
		TaskSessionRunnerHost(agentForTask: &app.agentForTask,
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(tempDir());
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto session = new GatedModelChangeSession;
	app.taskSessionRunner = new GatedSubmissionRunner(session, app, false,
		TaskSessionRunnerHost(agentForTask: &app.agentForTask,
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(tempDir());
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto session = new GatedModelChangeSession;
	app.taskSessionRunner = new GatedSubmissionRunner(session, app, false,
		TaskSessionRunnerHost(agentForTask: &app.agentForTask,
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(tempDir());
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto session = new GatedModelChangeSession;
	app.taskSessionRunner = new GatedSubmissionRunner(session, app, false,
		TaskSessionRunnerHost(agentForTask: &app.agentForTask,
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

version (unittest) private final class AgentChangeFixture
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
		app = base.app;
		base.socket.handleDisconnect = (string reason, DisconnectType type) {
			app.onWebSocketDisconnected(base.socket, reason, type);
		};
		tid = base.tid;
		task = tid in app.tasks;
		task.projectPath = root;
		task.taskType = "blank";
		app.persistence.setTaskType(tid, task.taskType);
		task.agentName = "claude";
		task.agentSessionId = sessionId;
		task.status = TaskStatus.completed;
		app.persistence.setAgentName(tid, task.agentName);
		app.config.workspaces = [WorkspaceConfig(name: "local", root: root)];
		app.config.sandbox.isolate_filesystem = SetInfo!bool(false);
		app.config.sandbox.isolate_processes = SetInfo!bool(false);
		app.config.sandbox.isolate_environment = SetInfo!bool(false);
		profileRoot = buildPath(root, "profile");
		transcript = buildPath(profileRoot, "projects", "checkout", sessionId ~ ".jsonl");
		app.config.agents["claude"].sandbox.env = ["HOME": root, "CLAUDE_CONFIG_DIR": profileRoot];
		app.config.agents["target"] = app.config.agents["claude"];
		app.agentsByName["claude"] = new ClaudeCodeAgent;
		target = new ClaudeCodeAgent;
		app.agentsByName["target"] = target;
		app.taskSessionRunner = new TaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int id) => id in app.tasks,
			currentConfig: () => &app.config,
			currentAgentScopeHost: () => app.agentScopeHost_,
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

@("Changing Claude agents keeps history reachable after a stale target scan")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new AgentChangeFixture(root);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto profile = NativeHistoryProfile(AgentDriver.claude, fixture.profileRoot);
	assert(fixture.target.historyPath(fixture.sessionId, profile) is null);
	fixture.writeTranscript();
	assert(fixture.target.historyPath(fixture.sessionId, profile) is null);
	assert(fixture.app.resolveTaskHistory(fixture.tid).requireAccess().path == fixture.transcript);

	auto request = fixture.changeAgent("target");
	fixture.send(request);
	assert(fixture.base.socket.sent.length == 2);
	auto update = jsonParse!TaskUpdatedMessage(fixture.base.socket.sent[0]);
	assert(update.type == "task_updated" && update.task.tid == fixture.tid && update.task.agent_name == "target");
	assertTaskWriteResult(fixture.base.socket.sent[1], request);
	assert(fixture.app.persistence.loadTasks()[0].agentName == "target");
	auto access = fixture.app.resolveTaskHistory(fixture.tid).requireAccess();
	assert(access.agent is fixture.target && access.path == fixture.transcript
		&& access.profile.sameHistory(profile));
	drainNextTicks();
}

@("A started task refuses agent changes that cannot keep its native history")
unittest
{
	foreach (reason; ["profile", "driver", "orphan", "missing", "alive", "policy"])
	{
		auto scratch = TestDir("a");
		auto root = scratch.path;
		auto fixture = new AgentChangeFixture(root);
		scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
		if (reason != "missing")
			fixture.writeTranscript();

		auto request = fixture.changeAgent("target");
		string[] details;
		string field = "agent";
		switch (reason)
		{
		case "profile":
			auto otherRoot = buildPath(root, "other-profile");
			fixture.app.config.agents["target"].sandbox.env = ["HOME": root, "CLAUDE_CONFIG_DIR": otherRoot];
			details = ["Agent 'target' keeps native history in a different location."
				~ "\nProposed location: " ~ otherRoot ~ "\nSession location: " ~ fixture.profileRoot];
			break;
		case "driver":
			request.agent_name = "test";
			details = ["same driver", "claude", "codex"];
			break;
		case "policy":
			fixture.app.config.workspaces[0].allowed_agents = SetInfo!(string[])(["claude"], true);
			details = ["cannot use agent 'target'", "allowed agents: [claude]"];
			break;
		case "orphan":
			fixture.app.config.agents.remove("claude");
			details = ["'claude' is no longer configured"];
			break;
		case "missing":
			details = [fixture.app.resolveTaskHistory(fixture.tid).requireUnavailable().detail];
			break;
		case "alive":
			fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.base.session, fixture.app);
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
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	fixture.task.status = TaskStatus.pending;
	fixture.task.agentSessionId = null;
	fixture.task.firstSubmissionAccepted = false;
	fixture.task.overrides.effort = "high";
	fixture.app.persistence.setOverrides(fixture.tid, toJson(fixture.task.overrides));
	fixture.app.config.agents["test"].driver = SetInfo!AgentDriver(AgentDriver.copilot, true);
	fixture.app.agentsByName["test"] = new TestCopilotPromptAgent;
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
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto profileEnv = ScopedEnv(["CLAUDE_CONFIG_DIR": fixture.profileRoot]);
	fixture.app.config.agents["claude"].sandbox.env = ["HOME": root];
	fixture.app.config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	fixture.writeTranscript();
	assert(fixture.app.resolveTaskHistory(fixture.tid).requireAccess().path == fixture.transcript);

	auto persisted = fixture.app.persistence.loadTasks()[0].overrides;
	foreach (combined; [false, true])
	{
		fixture.base.socket.sent = null;
		auto overrides = TaskOverrides(isolate_environment: Nullable!bool(true));
		if (combined)
			overrides.isolate_filesystem = Nullable!bool(true);
		auto request = WsMessage(type: "set_task_overrides", tid: fixture.tid,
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
	scope(exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	task.agentSessionId = "source";
	auto agent = app.agentsByName["claude"];
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, dir), "source", path);
	auto resolveHistory = (int) => TaskHistoryResolution.access(access);
	fixture.resolveHistoryWith(resolveHistory);
	auto service = new TaskMutationService(TaskMutationServiceHost(
		taskCreationRefusal: (const TaskData* td) => app.taskCreationRefusal(td.workspace, td.projectPath),
		historySourceAgent: (const TaskData* task) => app.taskAgent(task, true),
		getTask: (int id) => id in app.tasks,
		putTask: (int id, TaskData task) { app.tasks[id] = move(task); },
		persistence: () => &app.persistence,
		resolveTaskHistory: resolveHistory,
		readHistorySnapshot: &app.historyPipeline.readHistorySnapshot,
		nativeSessionState: (int) => NativeSessionState.dead,
		prepareHistoryForkDestination: (int) {
			write(path, complete.replace("reply", "reply changed after validation") ~ torn);
			return destination;
		},
		makeProcessQueueSF: delegate (int) { return delegate (ProcessState state) { return resolve(state); }; },
		broadcastTaskCreated: (TaskCreatedMessage) {},
		broadcastTaskUpdate: (int) {},
		broadcastFocusHint: (int, int) {},
	));
	app.config.workspaces = [];
	auto beforeFork = app.persistence.loadTasks().length;
	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket, data), WsMessage(type: "fork_task", tid: tid, anchor: "M"));
	auto refusal = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(refusal.tid == tid && refusal.message == "Fork failed: " ~ app.taskLaunchRefusal(*task));
	assert(!exists(destination.path) && app.persistence.loadTasks().length == beforeFork);
	task.agentSessionId = "";
	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket, data), WsMessage(type: "fork_task", tid: tid, anchor: "M"));
	refusal = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(refusal.tid == tid && refusal.message == "Fork failed: " ~ App.outsideWorkspaceReason);
	assert(!exists(destination.path) && app.persistence.loadTasks().length == beforeFork);
	task.agentSessionId = "source";
	fixture.configureInitialSubmission(projectScratch.path);

	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket, data), WsMessage(type: "fork_task", tid: tid,
		anchor: "00000000-0000-4000-8000-000000000003"));
	assert(!exists(destination.path) && readText(path) == complete ~ torn);
	assert(jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]).message
		== "Fork failed: message UUID not found in task history");

	service.handleForkTaskMsg((Data data) => app.clientHub.sendTo(fixture.socket, data), WsMessage(type: "fork_task", tid: tid, anchor: "M"));
	assert(readText(destination.path) == complete.replace(`"sessionId":"source"`, `"sessionId":"child"`));
}

@("Resume refuses a stopped task outside configured workspace roots")
unittest
{
	auto project = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentSessionId = "stopped-session";
	task.status = TaskStatus.completed;
	task.needsAttention = true;
	app.persistence.setStatus(tid, "completed");
	app.persistence.setNeedsAttention(tid, true);
	app.config.workspaces = [];
	app.taskSessionRunner = new GatedSubmissionRunner(null, app);
	size_t launches;
	task.processQueue = new TaskProcessQueue((ProcessState state) {
		launches++;
		return resolve(state);
	}, ProcessState.Dead);

	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "resume", tid: tid)));
	drainNextTicks();

	auto error = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(error.tid == tid && error.message == App.outsideWorkspaceReason);
	assert(task.status == TaskStatus.completed && task.needsAttention);
	assert(launches == 0 && !task.processQueue.alivePending && task.turns.quiescent);
	auto row = app.persistence.loadTasks()[0];
	assert(row.status == "completed" && row.needsAttention);
}

@("a connected client sees a browser claim before the live session accepts it")
unittest
{
	import std.algorithm : any;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission("/tmp");
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.taskSessionRunner = new GatedSubmissionRunner(fixture.session, app, false,
		TaskSessionRunnerHost(publishTaskSnapshot: &app.broadcastTaskUpdate));
	app.broadcastTaskUpdate(tid);
	assert(!jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.isProcessing);
	fixture.socket.sent = null;

	app.handleUserMessage(fixture.socket, testBrowserSubmission(tid,
		"hold the receipt", "00000000-0000-4000-8000-000000000250"));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && app.tasks[tid].processing);
	assert(fixture.socket.sent.any!(frame =>
		jsonParse!TestPublicationProbe(frame).type == "task_updated"
			&& jsonParse!TaskUpdatedMessage(frame).task.isProcessing));

	fixture.session.reject(0, "test refusal");
	drainNextTicks();
	assert(!app.tasks[tid].processing);
	assert(!jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.isProcessing);
}

@("Verifier: End replays a cancelled delivery even with an observed turn")
unittest { testSubmissionThroughExit("cancelled delivery during observed work"); }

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
	import cydo.runtime.config.memory : MemorySize;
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
	auto runner = new TaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) => id == tid ? task : null,
		publishTaskSnapshot: (int id) { assert(id == tid); },
		shuttingDown: () => true,
	));
	app.workflowTools = new WorkflowToolsBackend(WorkflowToolsHost(
		resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent) => agent,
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
	auto total = &app.config.total_agent_memory.max;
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
		auto claim = task.turns.claim(TurnPurpose.mainWork);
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
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.memoryKillResumes = 3;

	foreach (index, source; [MessageSource.harness, MessageSource.user, MessageSource.user])
	{
		auto claim = task.turns.claim(TurnPurpose.mainWork);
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
		task.turns.closeTurnForTest();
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
		foreach (ref entry; td.history)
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

	enum first = `{"type":"user","uuid":"shared","message":{"role":"user","content":"first"}}` ~ "\n";
	enum second = `{"type":"user","uuid":"shared","message":{"role":"user","content":"second"}}` ~ "\n";

	foreach (transcript; [first, first ~ second])
		withDeferredBrowserTranscript(transcript, "claude", (fixture) {
			auto td = &fixture.app.tasks[fixture.tid];
			td.history.reset(Watermark.atBytes(first.length));
			fixture.app.historyPipeline.ensureHistoryLoaded(fixture.tid);
			assert(td.history.length == 1);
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
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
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
	app.config.default_agent = "claude";
	app.config.agents["copilot"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.copilot, true));
	app.agentsByName["copilot"] = new TestCopilotPromptAgent;
	app.config.workspaces = [WorkspaceConfig(name: "local", root: scratch.path,
		allowed_agents: SetInfo!(string[])(["claude"], true))];
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"),
		definitions, name => isConfiguredAgentName(app.config, name));

	auto snapshot = parseJSON(app.taskTypesSnapshot("local", project));
	auto noticeId = "task-types:entry-agents:" ~ encodeNoticeProjectPath("local")
		~ ":" ~ encodeNoticeProjectPath(project);
	auto notice = noticeId in app.activeNotices;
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
	app.taskSessionRunner = new GatedSubmissionRunner(null, app);
	auto blank = app.taskTypeCatalog.getTaskTypesForProject(project).byName("blank");
	blank.agent = "{{ missing_agent_variable }}";

	fixture.socket.sent = null;
	auto request = WsMessage(type: "set_entry_point", tid: task.tid,
		entry_point: "empty_default", correlation_id: "preserve-saved-agent");
	app.handleWsMessage(fixture.socket, toJson(request));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	assert(task.agentName == "claude" && task.entryPoint == "empty_default");

	app.config.workspaces[0].allowed_agents = SetInfo!(string[])(["claude", "test"], true);
	request.entry_point = "empty_intersection";
	request.correlation_id = "redefault-disallowed-agent";
	app.handleWsMessage(fixture.socket, toJson(request));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	assert(task.agentName == "test" && task.entryPoint == "empty_intersection");

	app.config.workspaces[0].allowed_agents = SetInfo!(string[])(["claude"], true);
	request = WsMessage(type: "set_agent_name", tid: task.tid, agent_name: "test",
		correlation_id: "reject-disallowed-noop");
	app.handleWsMessage(fixture.socket, toJson(request));
	auto rejected = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
	assert(rejected.error_field == "agent" && rejected.error.canFind("cannot use agent 'test'"));
	fixture.socket.sent = null;
	request = WsMessage(type: "set_draft_selection", tid: task.tid, entry_point: "disallowed_default",
		correlation_id: "reject-disallowed-draft-selection");
	app.handleWsMessage(fixture.socket, toJson(request));
	rejected = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
	assert(rejected.error.canFind("resolved to 'test'")
		&& rejected.error.canFind("allowed agents: [claude]"));
	assert(task.taskType == "empty_intersection" && task.entryPoint == "empty_intersection");
	assert(app.persistence.loadTasks()[0].taskType == "empty_intersection");

	task.overrides.effort = "high";
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	app.config.workspaces[0].allowed_agents = SetInfo!(string[])(["copilot"], true);
	request = WsMessage(type: "set_entry_point", tid: task.tid, entry_point: "no_effort",
		correlation_id: "redefault-and-drop-effort");
	app.config.agents["test"].sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	task.overrides.prompt_template = "Stored prompt";
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	app.handleWsMessage(fixture.socket, toJson(request));
	auto refused = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
	assert(refused.error.canFind("sandbox.allow_privileged_task_overrides")
		&& refused.error.canFind("copilot"));
	assert(task.agentName == "test" && task.entryPoint == "empty_intersection");
	assert(task.overrides.prompt_template.get == "Stored prompt");

	task.overrides.prompt_template.nullify();
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	fixture.socket.sent = null;
	app.handleWsMessage(fixture.socket, toJson(request));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	auto result = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
	assert(result.notice.canFind("Agent switched to copilot") && result.notice.canFind("Reset overrides: Effort"));
	auto published = jsonParse!TaskUpdatedMessage(fixture.socket.sent[0]);
	assert(published.task.agent_name == "copilot" && published.task.overrides.effort.isNull);
	auto stored = app.persistence.loadTasks()[0];
	assert(stored.agentName == "copilot" && stored.entryPoint == "no_effort" && stored.taskType == "no_effort");
	assert(jsonParse!TaskOverrides(stored.overrides).effort.isNull && task.overrides.effort.isNull);
	auto destination = app.taskTypeCatalog.getTaskTypesForProject(project).byName("no_effort");
	assert(TaskSessionRunner.resolveTaskModel(task, app.agentsByName["copilot"], *destination, task.overrides).effort.length == 0);
	fixture.socket.sent = null;
	auto draftDestination = app.taskTypeCatalog.getTaskTypesForProject(project).byName("empty_default");
	auto previousDefault = draftDestination.agent;
	draftDestination.agent = "copilot";
	request.type = "set_draft_selection";
	request.entry_point = "empty_default";
	request.correlation_id = "change-draft-type";
	app.handleWsMessage(fixture.socket, toJson(request));
	assertTaskWriteResult(fixture.socket.sent[$ - 1], request);
	assert(task.taskType == "empty_default" && task.entryPoint == "empty_default" && task.agentName == "copilot");
	auto pendingUpdate = jsonParse!TaskUpdatedMessage(fixture.socket.sent[0]);
	assert(pendingUpdate.task.task_type == "empty_default" && pendingUpdate.task.agent_name == "copilot");
	stored = app.persistence.loadTasks()[0];
	assert(stored.taskType == "empty_default" && stored.entryPoint == "empty_default" && stored.agentName == "copilot");
	draftDestination.agent = previousDefault;
	auto omitted = jsonParse!WsMessage(`{"type":"set_draft_selection"}`);
	auto reset = jsonParse!WsMessage(`{"type":"set_draft_selection","selection_overrides":{}}`);
	auto effort = jsonParse!WsMessage(`{"type":"set_draft_selection","selection_overrides":{"effort":"high"}}`);
	assert(omitted.selection_overrides.isNull && !reset.selection_overrides.isNull
		&& reset.selection_overrides.get == TaskOverrides.init
		&& effort.selection_overrides.get.effort.get == "high");
	app.config.workspaces[0].allowed_agents = SetInfo!(string[])(["test", "copilot"], true);

	WsMessage select(string entry, string agent = null,
		Nullable!TaskOverrides overrides = Nullable!TaskOverrides.init)
	{
		return WsMessage(type: "set_draft_selection", tid: task.tid,
			entry_point: entry, agent_name: agent, correlation_id: "atomic-selection",
			selection_overrides: overrides);
	}

	void checkSelection(WsMessage msg, string expectedAgent, string expectedEffort,
		string errorPart = null, string errorField = null, string noticePart = null,
		bool publishes = true)
	{
		auto before = app.persistence.loadTasks()[0];
		fixture.socket.sent = null;
		app.handleWsMessage(fixture.socket, toJson(msg));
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
			auto update = jsonParse!TaskUpdatedMessage(fixture.socket.sent[0]);
			assert(update.type == "task_updated" && update.task.entry_point == after.entryPoint
				&& update.task.agent_name == expectedAgent);
		}
	}

	checkSelection(select("empty_intersection", "test", effort.selection_overrides), "test", "high");
	checkSelection(select("no_effort", "", reset.selection_overrides), null, null, "Unknown agent:", "agent");

	checkSelection(select("empty_intersection", "copilot"), null, null, "cannot use agent", "agent");
	checkSelection(select("empty_default"), null, null, "resolved to ''", "agent");
	checkSelection(select(""), null, null, "Unknown entry point", "entry_point");

	task.overrides.isolate_environment = false;
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	checkSelection(select("empty_intersection", "test"), "test", "high", publishes: false);
	app.config.workspaces[0].allowed_agents = SetInfo!(string[])(["copilot"], true);
	checkSelection(select("empty_intersection", "test"), null, null, "cannot use agent", "agent");

	checkSelection(select("no_effort"), null, null, "sandbox.allow_privileged_task_overrides", "isolate_environment");
	task.overrides.isolate_environment.nullify();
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
	app.handleWsMessage(fixture.socket, toJson(missingId));
	assert(jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]).message.canFind("requires correlation_id"));

	task.status = TaskStatus.pending;
	app.commitTaskSelection(task, "no_effort", "no_effort", "", TaskOverrides.init);
	assertThrown!Exception(app.agentForTask(task.tid));
	checkSelection(select("no_effort", null, effort.selection_overrides), null, null, "Unknown configured agent");
	checkSelection(select("no_effort", "copilot"), "copilot", null);

	// The catalog can retarget the saved entry without changing its name.
	app.taskTypeCatalog.getEntryPointsForProject(project).byName("no_effort").task_type = "empty_intersection";
	app.config.workspaces[0].allowed_agents = SetInfo!(string[])(["test", "copilot"], true);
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
	app.taskTypeCatalog.getEntryPointsForProject(project).byName("no_effort").task_type = "no_effort";
	app.commitTaskSelection(task, "no_effort", "no_effort", "copilot", replacement);
	checkSelection(select("different_prompt"), "copilot", null, noticePart: "Reset overrides: First message template");
	assert(task.taskType == "no_effort" && task.overrides.prompt_template.isNull);
	assert(jsonParse!TaskOverrides(app.persistence.loadTasks()[0].overrides).prompt_template.isNull);
	checkSelection(select("empty_intersection", "test"), "test", null);

	// Same-driver stopped switches validate the candidate against the saved prompt.
	app.config.agents["limited"] = app.config.agents["test"];
	app.config.agents["limited"].sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
	app.config.workspaces[0].allowed_agents = SetInfo!(string[])(["test", "limited"], true);
	app.taskTypeCatalog.getTaskTypesForProject(project).byName("empty_intersection").allowed_agents = SetInfo!(string[])(["test", "limited"], true);
	task.overrides.system_prompt_template = "Stored system prompt";
	app.persistence.setOverrides(task.tid, toJson(task.overrides));
	checkSelection(select(null, "limited"), null, null, "sandbox.allow_privileged_task_overrides", "system_prompt_template");
	task.status = TaskStatus.completed;
	auto stoppedAgentChange = WsMessage(type: "set_agent_name", tid: task.tid,
		agent_name: "limited", correlation_id: "stopped-restricted-agent");
	fixture.socket.sent = null;
	app.handleWsMessage(fixture.socket, toJson(stoppedAgentChange));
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
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto socket = fixture.base.socket;
	app.importableScanGeneration_++;
	auto rows = app.persistence.loadTasks();

	app.handlePromoteTaskMsg(socket, WsMessage(type: "promote_task", tid: tid, workspace: "missing"));
	assert(socket.sent.length == 2, toJson(socket.sent));
	auto error = jsonParse!ErrorMessage(socket.sent[0]);
	auto update = jsonParse!TaskUpdatedMessage(socket.sent[1]);
	assert(update.task.tid == tid && update.task.import_workspaces.get.length == 0);
	assert(error.tid == tid && error.message == App.outsideWorkspaceReason);
	assert(app.tasks[tid].status == TaskStatus.importable && app.persistence.loadTasks() == rows);

	socket.sent = null;
	app.handlePromoteTaskMsg(socket, WsMessage(type: "promote_task", tid: tid, workspace: "local"));
	assert(socket.sent.length == 1, toJson(socket.sent));
	error = jsonParse!ErrorMessage(socket.sent[0]);
	assert(error.tid == tid && error.message == "This importable session offer is no longer current");
}

version (unittest) private enum removedTestAgentReason = "Unknown configured agent: removed";
version (unittest) private void configureUnavailableAgentTaskType(GatedSubmissionFixture fixture, string root)
{
	auto definitions = buildPath(root, "task-types.yaml");
	write(definitions, "task_types:\n  test:\n    model_class: large\n");
	fixture.app.taskTypeCatalog = new TaskTypeCatalog(fixture.app.configDir,
		repositoryTestPath("defs"), definitions, (string name) => true);
	fixture.app.tasks[fixture.tid].projectPath = root;
	assert(fixture.app.taskTypeCatalog.getTaskTypesForProject(root).byName("test") !is null);
	fixture.configureInitialSubmission(root);
}

version (unittest) private void testRemovedAgentFirstMessage(bool browser)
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
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		configureUnavailableAgentTaskType(fixture, scratch.path);
		auto app = fixture.app;
		auto task = fixture.tid in app.tasks;
		task.agentName = "removed";
		task.status = TaskStatus.pending;
		task.description = null;
		task.firstSubmissionAccepted = false;
		task.overrides = overrides;
		app.taskSessionRunner = new GatedSubmissionRunner(fixture.session, app, true,
			TaskSessionRunnerHost(
				transitionTaskFrom: &app.transitionTask,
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
		assert(task.status == TaskStatus.failed && task.error.canFind(removedTestAgentReason));
		auto diagnostic = task.history.lastEventContents();
		assert(diagnostic.canFind("Failed to resume session") && diagnostic.canFind(removedTestAgentReason));
		assert(fixture.session.sendCalls == 0);
		if (browser)
		{
			assert(submissionRejectionCount(fixture.socket.sent) == 1);
			auto receipt = fixture.socket.sent.map!(jsonParse!SubmissionRejectionProbe)
				.find!(frame => frame.type == "cydo/submission_rejected").front;
			assert(receipt.tid == fixture.tid && receipt.correlation_id == nonce
				&& receipt.reason.canFind(removedTestAgentReason));
		}
		else
			assert(cast(TaskAgentUnavailable) rejection && rejection.msg == removedTestAgentReason);
	}
}

@("A first harness message records a failed launch when the concrete agent was removed")
unittest { testRemovedAgentFirstMessage(false); }

@("A first browser message records a failed launch and rejects the submission when the agent was removed")
unittest { testRemovedAgentFirstMessage(true); }

@("A live task with an unaccepted first submission rejects a removed agent without failing the task")
unittest
{
	import std.algorithm : find, map;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	configureUnavailableAgentTaskType(fixture, scratch.path);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	task.agentName = "test";
	task.status = TaskStatus.active;
	task.firstSubmissionAccepted = false;
	task.launch.nativeHistoryProfile.root = scratch.path;

	auto first = testBrowserSubmission(fixture.tid, "hold the first receipt",
		"00000000-0000-4000-8000-000000000079");
	app.handleUserMessage(fixture.socket, first);
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && !task.firstSubmissionAccepted);
	assert(app.taskAlive(fixture.tid));

	app.config.agents.remove("test");
	auto second = testBrowserSubmission(fixture.tid, "send before the first receipt",
		"00000000-0000-4000-8000-00000000007a");
	app.handleUserMessage(fixture.socket, second);
	drainNextTicks();
	assert(submissionRejectionCount(fixture.socket.sent) == 1);
	auto receipt = fixture.socket.sent.map!(jsonParse!SubmissionRejectionProbe)
		.find!(frame => frame.type == "cydo/submission_rejected").front;
	assert(receipt.tid == fixture.tid && receipt.correlation_id == second.correlation_id);
	assert(receipt.reason.canFind("Unknown configured agent: test"));
	assert(task.history.lastEventContents().canFind("Unknown configured agent: test"));
	assert(task.status == TaskStatus.active && app.taskAlive(fixture.tid));
	assert(fixture.session.sendCalls == 1 && !task.firstSubmissionAccepted);

	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(task.firstSubmissionAccepted && first.correlation_id in task.recentNonces);
}
