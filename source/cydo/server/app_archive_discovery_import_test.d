module cydo.server.app_archive_discovery_import_test;

version (unittest):

import cydo.foundation.testing.websocket : TestWebSocket;

import cydo.server.drafts : DraftTestLogger;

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
import cydo.workflow.discovery.service : DiscoveryService, DiscoveryServiceHost, ImportFailure, NativeSessionKey,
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
import cydo.protocol : ErrorOperation, TaskHistoryEndMessage, AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, CompactOperation, CompactionMechanism, ErrorMessage, HistoryOperations, TaskDeletedMessage, TaskStatus, TaskUpdatedMessage, ImportUnavailableReason, WsMessage;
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

@("Malformed Claude transcript attachments leave the native submission pending")
unittest
{
	enum uuid = "00000000-0000-4000-8000-000000000001";
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.agentsByName["claude"];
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.config.system_keyword = "SYSTEM";
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.agentsByName["claude"];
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto td = &app.tasks[fixture.tid];
	// Use the fixture's Codex agent, which receives task instructions as user messages.
	td.agentName = "test";
	td.projectPath = root;
	app.config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	app.config.workspaces = [WorkspaceConfig(name: "local", root: root)];
	app.config.system_keyword = "SYSTEM";
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, definitions, (string name) => [name]);
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
		workspaces: () => [WorkspaceConfig(name: "local", root: root)],
		taskDirTemplate: () => parsePromptTemplateText("{{ workspace_root }}/tasks/{{ tid }}"),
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

// A turn that ends without result text becomes alive at once; only the
// notification text waits for the history read.
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new DriverHistoryTurnFixture(projectScratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.agentsByName["claude"];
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
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.agentsByName["claude"];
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.base.app;
	app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, definitions, (string name) => [name]);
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

@("A notification awaiting history survives a same-lineage exit reload")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new DriverHistoryTurnFixture(projectScratch.path);
	scope(exit) fixture.base.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.base.app;
	auto td = fixture.td;
	app.onTaskTurnCompletedAlive(fixture.base.tid);
	assert(td.needsAttention && td.notificationBody.length == 0 && fixture.reads.length == 1);

	td.history.reload(Watermark.driverServed());
	fixture.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();
	assert(fixture.reads.length == 2);

	auto updates = fixture.base.publicationOrder.length;
	fixture.reads[1].fulfill(DriverHistory([TranslatedEvent(
		`{"type":"item/started","item_id":"a","item_type":"text","text":"last words"}`, null)], 0));
	drainNextTicks();
	assert(td.notificationBody == "last words");
	assert(fixture.base.publicationOrder[updates .. $] == ["task_update"]);
}

// A new lineage makes both the pending read and its replacement stale for the
// earlier notification.
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new DriverHistoryTurnFixture(projectScratch.path);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	import cydo.protocol : HistoryOperationsMessage;
	import cydo.protocol : HistoryOperationMechanism;

	auto configScratch = TestDir("a");
	auto app = new App(configScratch.path);
	auto runner = new GatedSubmissionRunner(app, null);
	auto agent = new TestCodexPromptAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, "/unused-profile"), "driver-session");
	runner.resolveTaskHistoryOverride = (int tid) => TaskHistoryResolution.access(access);
	app.taskSessionRunner = runner;
	enum tid = 42;
	app.tasks[tid] = TaskData(tid, "local", "/tmp");
	auto task = &app.tasks[tid];
	task.agentName = "codex";
	app.config.agents[task.agentName] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.codex, true));
	app.agentsByName[task.agentName] = agent;
	auto ws = new TestWebSocket;
	scope (exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, ws);
	app.clientHub.subscribe(ws, tid, Nullable!HistoryOperations(
		app.historyOperationsForTask(tid)));

	task.beginConfirmedNativeUndo((int) {});
	app.scheduleHistoryOperations(tid);
	drainNextTicks();
	assert(ws.sent.length == 1);
	auto busy = jsonParse!HistoryOperationsMessage(ws.sent[0]);
	assert(busy.history_operations.fork.agent_turn == HistoryOperationMechanism.none);

	task.completeVerifiedNativeUndoCleanup((int) {});
	app.scheduleHistoryOperations(tid);
	task.beginConfirmedNativeUndo((int) {});
	app.scheduleHistoryOperations(tid);
	assert(ws.sent.length == 1, "A compound transition cannot publish synchronously");
	drainNextTicks();
	assert(ws.sent.length == 1, "A release and reacquisition must not advertise Fork");

	task.completeVerifiedNativeUndoCleanup((int) {});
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto agent = new DriverHistoryTestAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, "/unused-profile"), "driver-session");
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto agent = new CopilotAgent;
	agent.setSystemKeyword(app.config.system_keyword);
	auto access = HistoryAccess(agent,
		NativeHistoryProfile(agent.driver, tempDir()), "copilot-session", path);
	AgentConfig config;
	config.driver = SetInfo!AgentDriver(AgentDriver.copilot, true);
	app.config.agents["copilot"] = config;
	app.agentsByName["copilot"] = agent;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "copilot";
	task.agentSessionId = access.sessionId;
	task.history.reset(watermarkFromPath(path));
	auto runner = new GatedSubmissionRunner(app, null);
	runner.resolveTaskHistoryOverride = (int) => TaskHistoryResolution.access(access);
	app.taskSessionRunner = runner;
	app.taskMutationService = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: &app.lookupTask,
		admitTaskAction: &app.admitTaskAction,
		historyOwner: (int) => HistoryOwner.none,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		ensureHistoryLoaded: (int id) { app.historyPipeline.ensureHistoryLoaded(id); },
		invalidateJsonlLineage: (int) {},
		unsubscribeTaskHistorySubscribers: (int) {},
		emitTaskReload: (int, TaskReloadReason, string) {},
		broadcastTaskUpdate: (int) {},
	));

	auto caps = app.currentTaskCapabilities(*task);
	assert(!caps.edit_message && caps.edit_raw_event);
	auto repliesBefore = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "edit_message", tid: tid,
		anchor: "user-id", content: JSONFragment(toJson("replacement")))));
	assert(fixture.socket.sent.length == repliesBefore + 1);
	auto reply = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(reply.type == "error" && reply.tid == tid
		&& reply.message == "This task does not support edit_message");
	assert(readText(path) == original);

	enum replacement = `{"type":"user.message","id":"user-id","data":{"content":"replacement"}}`;
	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "edit_raw_event", tid: tid,
		seq: 0, content: JSONFragment(toJson(replacement)))));
	assert(parseJSON(readText(path)) == parseJSON(replacement), toJson(fixture.socket.sent));
	drainNextTicksAndDueTimers();
}

unittest
{
	import cydo.agent.contract : ResourceLiveState;
	import cydo.protocol : TaskResourceKind;

	static final class CapabilityTestAgent : ClaudeCodeAgent
	{
		TaskCapabilities caps;

		override TaskCapabilities capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
		{
			return caps;
		}
	}

	enum tid = 1;
	auto scratch = TestDir("a");
	auto app = new App(buildPath(scratch.path, "config"));
	auto agent = new CapabilityTestAgent;
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(getTask: (int tid) => tid in app.tasks, taskAgent: &app.taskAgent));
	app.historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(getTask: (int tid) => tid in app.tasks));
	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, socket);
	AgentConfig testConfig;
	testConfig.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	app.config.agents["test"] = testConfig;
	app.agentsByName["test"] = agent;
	app.tasks[tid] = TaskData(tid, "local", scratch.path);
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.status = TaskStatus.active;
	task.title = "original title";
	task.draft = "original draft";
	task.needsAttention = true;

	const supported = TaskCapabilities(
		send: true, interrupt: true, stop: true, resume: true, fork: true,
		undo: true, edit_message: true, edit_raw_event: true, unsend: true, draft: true, configure: true,
		respond: true, manage: true, promote: true, ask_target: true,
		file_revert: true, background_tool_call: true,
	);

	void assertRefused(string command, bool preview = false)
	{
		import std.algorithm : canFind;

		const settingWrite = ["set_entry_point", "set_agent_name", "set_task_title",
			"set_task_type", "set_task_overrides"].canFind(command);
		auto message = WsMessage(type: command, tid: tid, workspace: "local",
			title: "new title", content: JSONFragment(`"new draft"`),
			dry_run: preview, correlation_id: preview ? "capability-preview"
				: settingWrite ? "capability-write" : null);
		auto before = socket.sent.length;
		app.handleWsMessage(socket, toJson(message));
		assert(socket.sent.length == before + 1, command);
		if (settingWrite)
		{
			assertTaskWriteResult(socket.sent[$ - 1], message,
				"This task does not support " ~ command);
			return;
		}
		auto error = jsonParse!ErrorMessage(socket.sent[$ - 1]);
		assert(error.type == "error" && error.tid == tid
			&& error.message == "This task does not support " ~ command, command);
		if (preview)
			assert(error.operation == "undo_preview"
				&& error.correlation_id == "capability-preview", command);
		else
			assert(error.operation == ErrorOperation.none && error.correlation_id.length == 0, command);
	}

	void assertDenied(string capability)(string[] commands)
	{
		agent.caps = supported;
		__traits(getMember, agent.caps, capability) = false;
		foreach (command; commands)
			assertRefused(command);
	}

	agent.caps = supported;
	agent.caps.send = false;
	enum nonce = "00000000-0000-4000-8000-000000000093";
	app.handleWsMessage(socket, toJson(WsMessage(type: "message", tid: tid,
		correlation_id: nonce, content: JSONFragment(`[{"type":"text","text":"not admitted"}]`))));
	assert(socket.sent.length == 1);
	auto denied = jsonParse!SubmissionRejectionProbe(socket.sent[0]);
	assert(denied.type == "cydo/submission_rejected" && denied.tid == tid);
	assert(denied.correlation_id == nonce && denied.reason == "This task does not support message");
	assert(denied.kind == "delivery_failed");
	assertDenied!"interrupt"(["interrupt"]);
	assertDenied!"stop"(["kill", "close_stdin"]);
	assertDenied!"resume"(["resume"]);
	assertDenied!"fork"(["fork_task"]);
	assertDenied!"undo"(["undo_task"]);
	assertRefused("undo_task", true);
	assertDenied!"edit_message"(["edit_message"]);
	assertDenied!"edit_raw_event"(["edit_raw_event"]);
	assertDenied!"unsend"(["unsend_message"]);
	assertDenied!"draft"(["set_draft"]);
	assertDenied!"configure"(["set_task_type", "set_entry_point", "set_agent_name",
		"set_task_overrides"]);
	assertDenied!"respond"(["permission_prompt_response", "permission_prompt_cancel_timeout",
		"ask_user_response", "approve_retry"]);
	assertDenied!"manage"(["set_archived", "set_task_title", "dismiss_attention",
		"suggestion_feedback", "delete_task"]);
	assertDenied!"promote"(["promote_task"]);
	assertDenied!"background_tool_call"(["background_tool_call"]);

	assert((tid in app.tasks) !is null);
	assert(task.status == TaskStatus.active && task.needsAttention && !task.archived);
	assert(task.title == "original title" && task.draft == "original draft");
}

@("An import offer cannot be promoted while another task owns its live or saved session")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	foreach (live; [true, false])
	{
		auto scratch = TestDir("owned-import-offer");
		auto fixture = new CodexOfferFixture(scratch.path);
		scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto socket = fixture.base.socket;
		auto task = &app.tasks[fixture.base.tid];
		task.agentName = "test";
		task.projectPath = app.tasks[fixture.tid].projectPath;
		task.history.reset(Watermark.none());
		auto key = fixture.specFor(1).scanRecord.key;
		NativeSessionCandidates candidates;
		candidates.sessions[key.sessionId][key.driver] = true;
		assert(app.snapshotNativeSessionOwners(candidates).length == 0);
		assert(app.resolveImportPreview(app.tasks[fixture.tid], "").sessionId == fixture.sessionId);

		bool shuttingDown;
		if (live)
		{
			auto agent = app.taskAgent(task).require();
			auto profile = NativeHistoryProfile(AgentDriver.codex, fixture.profileRoot);
			TaskSessionRunnerHost host = TaskSessionRunnerHost(getTask: (int tid) => tid in app.tasks);
			configureControllableSessionHost(host, agent);
			host.shuttingDown = () => shuttingDown;
			auto runner = makeTestTaskSessionRunner(host);
			app.taskSessionRunner = runner;
			task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(task.tid), ProcessState.Alive);
			runner.installControllableSession(task.tid, fixture.base.session, agent, profile, "");
			fixture.base.session.emitNativeSessionStarted(fixture.sessionId);
			assert(task.agentSessionId.length == 0);
		}
		else
			task.agentSessionId = fixture.sessionId;

		auto snapshot = app.snapshotNativeSessionOwners(candidates);
		assert(snapshot.length == 1 && snapshot[key] == task.tid);

		auto refusal = format!"This conversation is already open in task %d"(task.tid);
		socket.sent = null;
		app.handlePromoteTaskMsg(socket, WsMessage(type: "promote_task", tid: fixture.tid, workspace: "local"));
		assert(jsonParse!ErrorMessage(socket.sent[0]).message
			== refusal);
		assert(app.tasks[fixture.tid].status == TaskStatus.importable);
		auto stored = app.persistence.loadImportableIdentities();
		assert(stored.length == 1 && stored[0].tid == fixture.tid);
		auto entry = jsonParse!TaskUpdatedMessage(socket.sent[$ - 1]).task;
		assert(entry.tid == fixture.tid && entry.import_workspaces.get.length == 0
			&& entry.import_unavailable_reason == "owned");

		foreach (workspace; ["", "local"])
		{
			socket.sent = null;
			fixture.requestHistory(workspace);
			assert(socket.sent.length == 1 && fixture.driverReads == 0);
			auto error = jsonParse!ErrorMessage(socket.sent[0]);
			assert(error.message == refusal && error.operation == "request_history");
		}

		// File-backed offers also refuse replay when the history is already loaded.
		app.tasks[fixture.tid].history.reset(Watermark.none());
		socket.sent = null;
		fixture.requestHistory("");
		assert(socket.sent.length == 1 && jsonParse!ErrorMessage(socket.sent[0]).message == refusal);
		bool rawRefused;
		app.lookupRawSource(fixture.tid, 0, (RawSourceLookupResult result) {
			assert(result.status == RawSourceLookupStatus.importOfferOwned);
			rawRefused = true;
		});
		assert(rawRefused);

		if (live)
		{
			shuttingDown = true;
			fixture.base.session.exitsOnClose = true;
			app.taskSessionRunner.shutdownSessions();
			drainNextTicks();
			assert(app.taskSessionRunner.sessionForTask(task.tid) is null);
			assert(app.snapshotNativeSessionOwners(candidates).length == 0);
		}
	}
}

@("Live native ownership updates an existing import offer through bind, save and exit")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	foreach (persisted; [false, true])
	{
		auto scratch = TestDir("import-ownership-publication");
		auto fixture = new CodexOfferFixture(scratch.path);
		scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto socket = fixture.base.socket;
		auto task = &app.tasks[fixture.base.tid];
		task.agentName = "test";
		auto agent = app.taskAgent(task).require();
		auto host = app.taskSessionRunner.host_;
		configureControllableSessionHost(host, agent);
		host.setAgentSessionId = &app.persistence.setAgentSessionId;
		host.nativeSessionOwnershipChanged = &app.publishImportOwnershipChange;
		host.hasPendingChildQuestion = (int) => false;
		host.transitionTaskFrom = &app.transitionTask;
		host.recordChildTerminal = (int) => false;
		host.appendTaskDiagnostic = (int tid, string subject, string body) {};
		auto runner = makeTestTaskSessionRunner(host);
		app.taskSessionRunner = runner;
		task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(task.tid), ProcessState.Alive);
		auto session = fixture.base.session;
		runner.installControllableSession(task.tid, session, agent,
			NativeHistoryProfile(AgentDriver.codex, fixture.profileRoot), "");

		assert((*app.taskList.publishedAvailability(fixture.tid)).importDestinations.get == ["local"]);
		session.emitNativeSessionStarted(fixture.sessionId);
		assert(task.agentSessionId.length == 0);
		fixture.assertTaskFrames([CodexOfferFixture.TaskFrame("task_updated", fixture.tid)]);
		auto bound = jsonParse!TaskUpdatedMessage(socket.sent[0]).task;
		assert(bound.import_workspaces.get.length == 0 && bound.import_unavailable_reason == "owned");

		socket.sent = null;
		if (persisted)
		{
			session.emitNativeSessionPersisted(fixture.sessionId);
			assert(task.agentSessionId == fixture.sessionId);
			assert(socket.sent.length == 0);
		}

		bool exitSettled;
		task.killPromise = new Promise!ProcessState;
		task.killPromise.then((ProcessState state) {
			assert(state == ProcessState.Dead);
			exitSettled = true;
		}).ignoreResult();
		session.deliverServerExit(1);
		drainNextTicks();
		assert(exitSettled);
		assert(runner.sessionForTask(task.tid) is null);
		auto availability = (*app.taskList.publishedAvailability(fixture.tid));
		if (persisted)
			assert(availability.importUnavailableReason == "owned");
		else
		{
			auto released = jsonParse!TaskUpdatedMessage(socket.sent[0]).task;
			assert(released.tid == fixture.tid && released.import_workspaces.get == ["local"]);
			assert(released.import_unavailable_reason == ImportUnavailableReason.none);
		}
	}
}

@("An unchanged importable rescan preserves the task and history silently")
unittest
{
	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	fixture.firstRead = new Promise!DriverHistory;
	auto disconnected = new TestWebSocket;
	scope (exit)
		disconnected.disconnectIfConnected("test complete", DisconnectType.requested);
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
	assert(disconnected.state == ConnectionState.connected);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
		scope (exit)
		{
			first.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
			first.app.persistence = Persistence.init;
		}
		tid = first.tid;
		spec = first.specFor(1);
	}
	auto fixture = new CodexOfferFixture(root, path, true);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	fixture.reconcile(2, [fixture.specFor(2)]);
	auto rows = app.persistence.loadTasks();
	auto tid = fixture.tid;
	auto original = app.importableScanRecords_[tid];
	auto originalTitle = app.tasks[tid].title;
	auto stale = fixture.specFor(1);
	stale.title = "Stale title";

	app.withTaskMutationTransaction(() {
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
	import cydo.protocol : TaskHistoryEndMessage, TaskHistoryStartMessage;
	import std.json : parseJSON;


	foreach (invalid; [`"max_events":"bad"`, `"max_events":-1`, `"start_before":-1`])
	{
		auto scratch = TestDir("a");
		auto root = scratch.path;
		auto fixture = new CodexOfferFixture(root);
		scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto reader = fixture.base.socket;
		auto origin = new TestWebSocket();
		scope (exit) origin.disconnectIfConnected("test complete", DisconnectType.requested);
		auto rejected = new TestWebSocket();
		scope (exit) rejected.disconnectIfConnected("test complete", DisconnectType.requested);
		auto subscriber = new TestWebSocket();
		scope (exit) subscriber.disconnectIfConnected("test complete", DisconnectType.requested);
		auto liveSubscriber = new TestWebSocket();
		scope (exit) liveSubscriber.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		foreach (socket; [origin, rejected, subscriber, liveSubscriber])
			registerTestWebSocket(app, socket);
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
		assert(origin.sent.length >= 5);
		assert(jsonParse!ErrorMessage(origin.sent[0]).operation == "request_history");
		assert(jsonParse!TaskHistoryStartMessage(origin.sent[1]).type == "task_history_start");
		auto receipt = jsonParse!UnconfirmedUserEventEnvelope(origin.sent[2]);
		assert(receipt.agent_acked && receipt.browser_nonce == nonce);
		assert(parseJSON(origin.sent[2])["seq"].integer == 0);
		assert(subscriber.sent[1] == origin.sent[2]);
		assert(parseJSON(subscriber.sent[2])["seq"].integer == 1);
		assert(parseJSON(subscriber.sent[2])["event"]["item_id"].str == "retained");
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
		scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto reader = fixture.base.socket;
		auto subscriber = new TestWebSocket();
		scope (exit) subscriber.disconnectIfConnected("test complete", DisconnectType.requested);
		auto observer = new TestWebSocket();
		scope (exit) observer.disconnectIfConnected("test complete", DisconnectType.requested);
		auto outsider = new TestWebSocket();
		scope (exit) outsider.disconnectIfConnected("test complete", DisconnectType.requested);
		auto origin = new TestWebSocket();
		scope (exit) origin.disconnectIfConnected("test complete", DisconnectType.requested);
		foreach (socket; [subscriber, observer, outsider, origin])
			registerTestWebSocket(app, socket);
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
		assert(origin.sent.length == 0);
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
	import cydo.protocol : TaskHistoryEndMessage;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto socket = fixture.base.socket;
	auto app = fixture.app;
	fixture.blockedRead = new Promise!DriverHistory;
	socket.sent.length = 0;
	auto request = format!`{"type":"request_history","tid":%d,"workspace":"local"}`(fixture.tid);
	app.handleWsMessage(socket, request);
	app.handleWsMessage(socket, request);
	assert(fixture.driverReads == 1 && socket.sent.length == 0);

	ImportableReconciliationCommit publish;
	app.withTaskMutationTransaction(() {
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
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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

	assertThrown!AbortReconciliation(app.withTaskMutationTransaction(() {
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
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;

	ImportableReconciliationCommit publish;
	app.withTaskMutationTransaction(() {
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
	import cydo.protocol : HistoryOperationsMessage;
	import cydo.protocol : HistoryOperationMechanism;

	auto rootScratch = TestDir("a");
	auto root = rootScratch.path;
	auto fixture = new CodexOfferFixture(root);
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto socket = fixture.base.socket;
	auto tid = fixture.tid;
	auto agent = app.taskSessionRunner.taskAgent(tid);
	auto operations = app.historyOperationsForTask(tid);
	assert(operations == HistoryOperations.init);
	app.clientHub.subscribe(socket, tid, Nullable!HistoryOperations(operations));

	app.handleWsMessage(socket, toJson(WsMessage(type: "promote_task",
		tid: tid, workspace: "local")));
	drainNextTicks();

	auto updated = jsonParse!HistoryOperationsMessage(socket.sent[$ - 1]);
	assert(updated.type == "history_operations" && updated.tid == tid);
	assert(updated.history_operations.undo.user == HistoryOperationMechanism.codex_native);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	auto socket = fixture.base.socket;
	auto message = WsMessage(tid: fixture.tid, workspace: "local");
	enum sendNonce = "00000000-0000-4000-8000-000000000094";
	auto beforeSend = socket.sent.length;
	app.handleWsMessage(socket, toJson(WsMessage(type: "message", tid: fixture.tid,
		correlation_id: sendNonce)));
	assert(socket.sent.length == beforeSend + 1);
	auto denied = jsonParse!SubmissionRejectionProbe(socket.sent[$ - 1]);
	assert(denied.type == "cydo/submission_rejected" && denied.correlation_id == sendNonce
		&& denied.kind == "delivery_failed"
		&& denied.reason == "Import this session before using task commands");
	foreach (command; ["create_task", "message", "resume", "interrupt", "unsend_message",
		"background_tool_call", "compact_task", "close_stdin", "kill", "dismiss_attention", "fork_task", "undo_task",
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
				assert("operation" !in fields && error.correlation_id == message.correlation_id, command);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
		assert(availability.importUnavailableReason == "profile_mismatch_only");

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
	scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
		snapshotNativeSessionOwners: &app.snapshotNativeSessionOwners,
		broadcastScanStatus: (bool) {},
		broadcastWorkspaces: &app.broadcastDiscoveryWorkspaces,
		workspacesDiscovered: () {},
		reportDiscoveryFailures: (string[string]) {},
		reportImportFailures: (ImportFailure[]) {},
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
		scope (exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto socket = fixture.base.socket;
		auto observer = new TestWebSocket;
		scope (exit) observer.disconnectIfConnected("test complete", DisconnectType.requested);
		registerTestWebSocket(app, observer);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.base.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	size_t editLoads;
	app.taskMutationService = makeTestTaskMutationService(TaskMutationServiceHost(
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
