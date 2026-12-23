module cydo.server.app_sandbox_git_content_test;

version (unittest) import cydo.workflow.history.pipeline : taskDetailsFrameForTest;

version (unittest):

version (unittest) import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner, withTestAdmissionDefaults;
version (unittest) import cydo.runtime.launch.types : LinuxLaunchRecipe, testLaunch, testLaunchVariant;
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
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, CompactOperation, CompactionMechanism, ErrorMessage, HistoryOperations, TaskStatus, WsMessage, WsRequestType;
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

unittest // Live-file lookup reads through the task's existing launch.
{
	import cydo.workflow.show : shownFileTag;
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
	{
		// A scoped spawn would miss the wrapper below and fail here.
		task.installLaunch(testLaunch(profile: NativeHistoryProfile(AgentDriver.claude, buildPath(tmp, "live-profile")),
			recipe: LinuxLaunchRecipe(scopeArgs: ["false", "--"])));
	}
	scope (exit) task.releaseLaunch();
	// Skip the inner launcher and the runner executable before forwarding CLI arguments.
	{
		task.installLaunch(testLaunchVariant(task.launch, null, unscopedWrapper:
			["/bin/sh", "-c", `cli="$1"; while [ "$1" != -- ]; do shift; done; shift 2; exec "$cli" "$@"`, "cydo", cli]));
	}
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: (int id, out ArchiveTaskSnapshot snapshot) {
			assert(id == tid);
			snapshot.tid = id;
			snapshot.archiving = task.archiving;
			return true;
		},
	), new TreeTurns);
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) {
			assert(id == tid);
			return task;
		},
		taskAgent: delegate TaskAgent(const TaskData*) {
			assert(0, "A live-file read must reuse the existing launch");
		},
	));

	SandboxReadResult lookup(string path)
	{
		Nullable!SandboxReadResult result;
		app.makeSandboxFiles().lookupLiveFile(tid, path, (SandboxReadResult value) { result = value; });
		socketManager.loop();
		assert(!result.isNull, "Live-file lookup did not settle for " ~ path);
		return result.get;
	}

	auto missingResult = lookup(missing);
	assert(missingResult.status == SandboxReadStatus.fileNotFound, missingResult.reason);

	auto binaryResult = lookup(binary);
	assert(binaryResult.status == SandboxReadStatus.ok, binaryResult.reason);
	assert(binaryResult.mediaType == "application/octet-stream");
	assert(binaryResult.bytes == [cast(ubyte) 0xFF]);

	auto markdownResult = lookup(markdown);
	assert(markdownResult.status == SandboxReadStatus.ok, markdownResult.reason);
	assert(markdownResult.mediaType == "text/plain; charset=utf-8");
	assert(markdownResult.bytes == cast(immutable(ubyte)[]) markdownText);
	assert(markdownResult.etag == shownFileTag(markdownResult.bytes));

	auto pngResult = lookup(png);
	assert(pngResult.status == SandboxReadStatus.ok, pngResult.reason);
	assert(pngResult.mediaType == "image/png");
	assert(pngResult.bytes == pngBytes);

	auto directoryResult = lookup(directory);
	assert(directoryResult.status == SandboxReadStatus.ok, directoryResult.reason);
	assert(directoryResult.mediaType == "application/json");
	assert(directoryResult.etag is null);
	auto listing = jsonParse!DirectoryListing(cast(string) directoryResult.bytes);
	assert(listing.total == 1);
	assert(listing.entries == [DirectoryEntry("readme.md", DirectoryEntryKind.file, null, false, Nullable!ulong(5))]);

	void injectSandboxOutput(string output)
	{
		{
			task.installLaunch(testLaunchVariant(task.launch, null, unscopedWrapper:
				["/bin/sh", "-c", `printf '%s' "$1"`, "cydo", output]));
		}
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

unittest // The internal CLI distinguishes missing paths from unsupported file types.
{
	import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
	import cydo.foundation.testing : externalTestsEnabled, requiredPin;
	import std.exception : errnoEnforce;
	import std.string : toStringz;

	if (!externalTestsEnabled("read-shown-file CLI exit statuses"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto scratch = TestDir("a");
	auto missing = buildPath(scratch.path, "missing");
	auto fifo = buildPath(scratch.path, "fifo");
	errnoEnforce(mkfifo(fifo.toStringz, S_IRUSR | S_IWUSR) == 0, fifo);

	auto missingResult = execute([cli, "read-shown-file", "--", missing]);
	assert(missingResult.status == 2, missingResult.output);
	auto fifoResult = execute([cli, "read-shown-file", "--", fifo]);
	assert(fifoResult.status == 1, fifoResult.output);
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
		sendTo: &app.clientHub.sendTo,
		sendTaskDetails: (Client socket, int tid) => app.clientHub.sendTo(socket, taskDetailsFrameForTest(tid)),
		clientConnected: &app.clientHub.isConnected,
		getTask: (int id) => id in app.tasks,
		resolveTaskHistory: delegate TaskHistoryResolution(int id) {
			assert(0, "An archived live-file read must not resolve cold history");
		},
	));
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		taskAgent: delegate TaskAgent(const TaskData*) {
			assert(0, "An archived live-file read must not build a launch");
		},
	));

	Nullable!SandboxReadResult result;
	app.makeSandboxFiles().lookupLiveFile(tid, "/tmp/file.md", (SandboxReadResult value) { result = value; });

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
	{
		// A scoped spawn would miss the wrapper below and fail here.
		task.installLaunch(testLaunch(profile: NativeHistoryProfile(AgentDriver.claude, buildPath(fixture.root, "profile")),
			recipe: LinuxLaunchRecipe(scopeArgs: ["false", "--"])));
	}
	scope (exit) task.releaseLaunch();
	app.archiveManager = new ArchiveManager(ArchiveManagerHost(
		tryGetTask: (int id, out ArchiveTaskSnapshot snapshot) {
			assert(id == tid);
			snapshot.tid = id;
			return true;
		},
	), new TreeTurns);
	bool allowLaunch = true;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) {
			assert(id == tid && allowLaunch, "Archived Git reads must be refused before launch");
			return task;
		},
		taskAgent: delegate TaskAgent(const TaskData*) {
			assert(0, "Git reads must reuse the existing launch");
		},
	));

	void useGitPath(string path)
	{
		// Skip the runner's executable and invoke the freshly built test binary.
		task.installLaunch(testLaunchVariant(task.launch, null, unscopedWrapper:
			["/bin/sh", "-c",
			`export PATH="$2" GIT_DIR="$3" GIT_CONFIG_PARAMETERS="$4" HOME="$5"; cli="$1"; shift 5; while [ "$1" != -- ]; do shift; done; shift 2; exec "$cli" "$@"`,
			"cydo", cli, path, buildPath(other.repo, ".git"), "'core.fsmonitor'='" ~ helper ~ "'", fixture.root]));
	}

	SandboxReadResult lookup(bool file)
	{
		Nullable!SandboxReadResult result;
		SandboxReadReady ready = (SandboxReadResult value) { result = value; };
		if (file)
			app.makeSandboxFiles().lookupGitCommitFile(tid, fixture.fileQuery(hash, "file"), ready);
		else
			app.makeSandboxFiles().lookupGitCommit(tid, GitCommitQuery(hash[0 .. 8], [fixture.repo]), ready);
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	auto socket = fixture.socket;
	task.agentName = "test";
	task.status = TaskStatus.pending;
	task.description = "";
	task.firstSubmissionAccepted = false;
	app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.set_task_title, correlation_id: "settings-test",
		tid: fixture.tid, title: "Preset title")));
	app.handleWsMessage(socket.client, toJson(testSealDraft(app, fixture.tid, "First prompt", "10000000-0000-4000-8000-000000000014")));
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && task.description == "");
	app.handleWsMessage(socket.client, toJson(WsMessage(type: WsRequestType.set_task_title, correlation_id: "settings-test",
		tid: fixture.tid, title: "")));
	assert(task.title == "" && !task.titleGenDone);
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(task.description == "First prompt");
	assert(task.title == "First prompt");
	assert(app.persistence.loadTasks()[0].title == task.title);
	assert(fixture.titlePromptReads == 1);
}
