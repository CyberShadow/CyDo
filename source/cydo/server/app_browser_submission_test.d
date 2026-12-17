module cydo.server.app_browser_submission_test;

version (unittest):

import cydo.foundation.platform.process : ProcessSpec;
import cydo.foundation.testing.websocket : TestWebSocket;

import cydo.server.drafts : DraftTestLogger;

version (unittest) import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner, withTestAdmissionDefaults;
import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
version (unittest) import cydo.foundation.testing : ScopedEnv, initTestRepo, repositoryTestPath, testGitEnvironment, checkedTestGit, TestDir;
import core.lifetime : move;
import core.time : MonoTime, seconds;
import std.algorithm : any, sort, uniq;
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
import cydo.workflow.discovery.service : DiscoveryService, DiscoveryServiceHost, NativeSessionKey,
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
import cydo.agent.contract : HistoryTarget, Agent, ResourceLiveState;
import cydo.protocol : KillScope;
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraftAnswer, GitCommitSubjectsRequest, PermissionDraftUpdatedMessage, PermissionPromptDraft, PermissionPromptTimeoutCancelledMessage, RequestHistory, TaskWriteResultMessage, CompactOperation, CompactionMechanism, DraftUpdatedMessage, ErrorMessage, HistoryOperations, TaskCreatedMessage, TaskStatus, TaskUpdatedMessage, WsMessage;
import cydo.protocol : ProjectInfo, TaskReloadMessage, TaskReloadReason, TaskTypeChangeChoice, WorkspaceInfo;
import cydo.protocol : BatchResultEnvelope, FailedQuestionResult,
	BrowserSubmissionDuplicateEvent, BrowserSubmissionRejectedEvent, BrowserSubmissionRejectionKind, ContentBlock,
	HistoryBoundary, ItemStartedEvent, SessionRateLimitEvent, TaskCapabilities, TaskDiagnosticEvent, TaskResourceKind,
	TaskDiagnosticSeverity, TaskEventEnvelope, TaskEventSeqEnvelope, historyFrame,
	TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage, TaskSettingsDefaults, TaskSettingsMessage, TranslatedEvent, UnconfirmedUserEventEnvelope, UserMessageConsumedEvent,
	extractContentText, translatedEventAs;
import cydo.agent.process : ExecFailure, SandboxInitLaunch;
import cydo.agent.session : ResourceSessionCallbacks, AbortedToolCallCorrection, AgentSession, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
	MessageSource, ModelChange, SessionSubmissionCancelled, SubmissionHistoryCancelled, SubmissionOutcome, TaskWakeFailed, betweenTurnsRejection;
import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, normalizeClaudeEffort;
import cydo.agent.drivers.codex : CodexAgent, CodexSession;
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

@("Codex undo scope covers every native turn the revert removes")
unittest
{
	import ae.utils.array : as;
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode, JsonRpcResponse;
	import cydo.agent.drivers.codex : deliverCodexUserEchoForTest, RouteOwnerKind, SO, SessionThreadStartResult, TestCodexConnection;
	import cydo.agent.drivers.codex.rpc : Sourced, ThreadRevertParams;
	import cydo.agent.drivers.codex.history : CodexHistoryMode;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.domain.tasks.model : parseTaskEnvelope;
	import cydo.protocol : UndoPreviewMessage, UndoResultMessage;
	import cydo.workflow.history.operations : HistoryBoundaryEvent;

	foreach (rejectedStartOnly; [true, false])
	{
		auto scratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(scratch.path);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.agentName = "test";
		task.agentSessionId = "submission-thread";
		auto agent = cast(CodexAgent) app.runtimeState.registeredAgent("test");
		agent.setSystemKeyword("SYSTEM");
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = agent.makeSession(server, tid, SessionConfig.init, RouteOwnerKind.task);
		SessionThreadStartResult started;
		started.thread.id = task.agentSessionId;
		started.model = "model";
		session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, scratch.path);
		app.taskSessionRunner = new GatedSubmissionRunner(app, session);
		auto access = HistoryAccess.driverServed(agent,
			NativeHistoryProfile(agent.driver, scratch.path), task.agentSessionId);
		fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(access));
		task.history.reset(Watermark.driverServed());
		LoadedHistory loaded;
		task.history.completeDriverLoad(task.history.beginDriverLoad(), move(loaded), CodexHistoryMode.paginated);
		task.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0, JSONFragment(
			`{"type":"item/started","item_type":"user_message","history_boundary":{"anchor":"before:earlier","kind":"user"}}`))).representation), null);
		session.onLiveTurn = (string) {};
		session.onOutput = (TranslatedEvent event) => app.historyPipeline.broadcastTask(tid, event);

		app.taskMutationService = makeTestTaskMutationService(TaskMutationServiceHost(
			taskCreationRefusal: (const TaskData* task) => app.taskLaunchRefusal(*task),
			getTask: (int lookupTid) => lookupTid in app.tasks,
			historySourceAgent: (const TaskData* task) => app.taskAgent(task, true),

			resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
			whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { ready(); },
			servedHistoryMode: (int) => CodexHistoryMode.paginated,
			nativeSessionState: (int) => session.threadIdle
				? NativeSessionState.liveReady : NativeSessionState.liveBusy,
			sessionForTask: (int) => session,
			writableSession: (int) => session,
			historyOperationsChanged: (int) {},

			emitTaskReload: (int, TaskReloadReason reason, string anchor) {
				assert(reason == TaskReloadReason.undo && anchor == "before:earlier");
			},
			broadcastTaskUpdate: (int) {},
		));

		auto undo = WsMessage(type: "undo_task", tid: tid, anchor: "before:earlier",
			dry_run: true, revert_conversation: true, correlation_id: "preview");
		UndoPreviewMessage preview()
		{
			auto request = undo;
			request.dry_run = true;
			app.handleUndoTaskMsg(fixture.socket, request);
			return jsonParse!UndoPreviewMessage(fixture.socket.sent[$ - 1]);
		}

		auto original = preview();
		assert(original.messages_removed == 1);
		undo.dry_run = false;
		undo.expected_scope = original.scope_;
		void assertUndoRefused()
		{
			auto before = fixture.socket.sent.length;
			app.handleUndoTaskMsg(fixture.socket, undo);
			assert(fixture.socket.sent.length == before + 1);
			auto error = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
			assert(error.type == "error" && error.tid == tid
				&& error.message.canFind("The conversation changed since Undo was opened"));
			assert(task.nativeUndoState == NativeUndoState.idle && connection.sentMessages.length == 0);
		}

		enum rejectedNonce = "00000000-0000-4000-8000-000000000033";
		auto rejectedClaim = task.turns.claim(TurnPurpose.mainWork);
		bool rejected;
		app.sendPreparedTaskMessage(tid, session, rejectedClaim,
			[ContentBlock("text", "rejected prompt")], nonce: rejectedNonce,
			source: MessageSource.user, browserOriginated: true).then((SubmissionOutcome outcome) {
				assert(outcome.rejection !is null && outcome.rejection.msg.canFind("submission rejected"));
				task.turns.release(rejectedClaim);
				rejected = true;
			}).ignoreResult();
		auto rejectedStart = connection.takeRequest("turn/start");
		auto transitional = preview();
		assert(transitional.messages_removed == original.messages_removed && transitional.scope_.length == 0);
		assertUndoRefused();
		undo.expected_scope = transitional.scope_;
		assertUndoRefused();
		undo.expected_scope = original.scope_;
		JsonRpcResponse rejection;
		rejection.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "submission rejected");
		connection.respond(rejectedStart, rejection);
		drainNextTicksAndDueTimers();
		string openTurn;
		assert(rejected && session.openNativeTurn(openTurn) && openTurn is null);
		assert(preview().scope_ == original.scope_);

		if (!rejectedStartOnly)
		{
			enum kind = KnownSystemMessageKind.backgroundWorkReminder;
			enum body = "Remember the background work";
			auto prompt = wrapKnownSystemMessage(app.config.system_keyword, kind, body);
			bool committed;
			app.sendKnownSystemMessage(tid, session, task.turns.claim(TurnPurpose.mainWork), kind, body)
				.then((SubmissionOutcome outcome) {
					assert(outcome.rejection is null);
					committed = true;
				}).ignoreResult();
			auto start = connection.takeRequest("turn/start");
			assert(!committed);
			assertUndoRefused();
			connection.respond(start, JsonRpcResponse(result: jsonParse!SO(`{"turn":{"id":"internal"}}`)));
			UndoPreviewMessage running;
			onNextTick(socketManager, {
				running = preview();
				assert(running.messages_removed == 2 && running.scope_ != original.scope_);
				assertUndoRefused();

				connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"submission-thread",`
					~ `"turn":{"id":"internal","rootTurnId":"internal"}}}`);
				deliverCodexUserEchoForTest(session, prompt, "internal");
				enum item = `"threadId":"submission-thread","turnId":"internal","item":{"id":"reply","type":"agentMessage","text":"Done"}`;
				connection.receiveNotification(`{"method":"item/started","params":{` ~ item ~ "}}");
				connection.receiveNotification(`{"method":"item/completed","params":{` ~ item ~ "}}");
				connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"submission-thread",`
					~ `"turn":{"id":"internal","status":"completed"}}}`);
				assert(!session.openNativeTurn(openTurn));
				assert(preview().scope_.length == 0);
				assertUndoRefused();
			});
			drainNextTicksAndDueTimers();
			assert(committed);

			bool completedBoundary;
			foreach (ref const(Data) stored; task.history)
				stored.enter((scope const(ubyte)[] bytes) {
					auto event = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
					if (!event.isUnconfirmed)
					{
						auto anchor = event.event.history_boundary.anchor;
						assert(anchor != "before:internal");
						completedBoundary = completedBoundary || anchor == "through:internal";
					}
				});
			assert(completedBoundary);
			auto fresh = preview();
			assert(fresh.messages_removed == 2 && fresh.scope_ == running.scope_);
			assertUndoRefused();
			undo.expected_scope = fresh.scope_;
		}
		app.handleUndoTaskMsg(fixture.socket, undo);
		auto revert = connection.takeRequest("thread/revert");
		assert(jsonParse!ThreadRevertParams(toJson(revert.params)).beforeTurnId == "earlier");
		connection.respond(revert, JsonRpcResponse(result: jsonParse!SO(`{"thread":{"id":"submission-thread"}}`)));
		drainNextTicksAndDueTimers();
		assert(jsonParse!UndoResultMessage(fixture.socket.sent[$ - 1]).type == "undo_result");
		server.shutdown();
		drainNextTicksAndDueTimers();
	}
}

@("History operations publish a counted append with unchanged capabilities")
unittest
{
	import cydo.protocol : HistoryOperationsMessage;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;

	HistoryOperationsMessage nextUpdate(bool append)
	{
		auto start = fixture.socket.sent.length;
		app.historyOperationsPublisher.schedule(tid);
		if (append)
			app.historyOperationsPublisher.scheduleUndoHistoryAppended(tid);
		drainNextTicksAndDueTimers();
		auto frames = fixture.socket.sent[start .. $];
		assert(frames.length == 1);
		return jsonParse!HistoryOperationsMessage(frames[0]);
	}

	auto baseline = nextUpdate(false);
	auto appended = nextUpdate(true);
	assert(baseline.type == "history_operations" && baseline.tid == tid);
	assert(appended.type == baseline.type && appended.tid == baseline.tid);
	assert(appended.history_operations == baseline.history_operations);
	assert(!baseline.undo_history_appended && appended.undo_history_appended);
	auto published = fixture.socket.sent.length;
	app.historyOperationsPublisher.schedule(tid);
	drainNextTicksAndDueTimers();
	assert(fixture.socket.sent.length == published);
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
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(scratch.path);
		auto app = fixture.app;
		app.runtimeState.testConfig.system_keyword = "SYSTEM";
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
		app.workflowTools = makeAppDispatchTestBackend(app, WorkflowToolsHost(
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
			resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) => agent,
			taskProducesCommitOutput: (string project, string taskType) => false,
			outputPath: (const TaskData*) => "",
			taskSystemPromptForMessage: (const TaskData*, TaskTypeDef*, Nullable!string) => "",
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars, string bodyVar) => "",
			systemKeyword: () => app.config.system_keyword,
			broadcastTaskCreated: (TaskCreatedMessage) {},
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
		app.workflowTools.dispatchTool("Task", tid.to!string, "task-call",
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

@("Compact refuses a writable Claude session before its native history is bound")
unittest
{
	import cydo.agent.drivers.claude : killAndAwaitExit;

	auto scratch = TestDir("a");
	auto session = new ClaudeCodeSession("true",
		wrapperPrefix: ["sh", "-c", "exec sleep 60", "hold-open"]);
	scope (exit) killAndAwaitExit(session);
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);

	auto app = fixture.app;
	auto tid = fixture.tid;
	app.taskSessionRunner = new GatedSubmissionRunner(app, session);
	app.tasks[tid].status = TaskStatus.alive;
	assert(session.idle && app.taskSessionRunner.canWrite(tid, session));
	assert(app.taskSessionRunner.historyOwner(tid) == HistoryOwner.unbound);
	auto operations = app.historyOperationsPublisher.forTask(tid);
	assert(operations.compact.mechanism == CompactionMechanism.claude_command);
	assert(!operations.compact.ready);

	app.sessionSteering.compactTask(fixture.socket, WsMessage(type: "compact_task", tid: tid));
	auto error = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(error.type == "error" && error.tid == tid);
	assert(error.message == "Context can only be compacted while the agent is running and idle");
	assert(app.tasks[tid].turns.quiescent);
}

@("Compact refuses an idle bound Claude session after its transcript disappears")
unittest
{
	import std.file : remove, write;
	import cydo.agent.drivers.claude : ClaudeUndoTestSession;
	import cydo.protocol : HistoryOperationsMessage;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	enum sessionId = "compact-session";
	auto scratch = TestDir("a");
	auto driver = ClaudeUndoTestSession(sessionId, ["sh", "-c", "exec sleep 60", "hold-open"]);
	scope (exit) driver.close();
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit)
	{
		fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		fixture.app.tasks.remove(fixture.tid);
	}
	auto app = fixture.app;
	auto tid = fixture.tid;

	auto task = &app.tasks[tid];
	task.status = TaskStatus.alive;
	task.agentName = "claude";
	task.agentSessionId = sessionId;
	auto agent = app.runtimeState.registeredAgent("claude");
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	auto transcript = buildPath(scratch.sub("projects"), sessionId ~ ".jsonl");
	write(transcript, "");
	agent.registerHistoryPath(sessionId, transcript, profile);
	auto host = TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentNativeHistoryEnv: () => &app.runtimeState.nativeHistoryEnv,
		taskTypeCatalog: app.taskTypeCatalog,
	);
	configureControllableSessionHost(host, agent);
	auto runner = makeTestTaskSessionRunner(host);
	app.taskSessionRunner = runner;
	runner.installControllableSession(tid, driver.session, agent, profile, sessionId);

	auto sent = fixture.socket.sent.length;
	app.historyOperationsPublisher.schedule(tid);
	drainNextTicks();
	assert(fixture.socket.sent.length == sent + 1);
	auto ready = jsonParse!HistoryOperationsMessage(fixture.socket.sent[sent++]);
	assert(ready.type == "history_operations" && ready.tid == tid);
	assert(ready.history_operations.compact.ready);

	task.paused = true;
	assert(runner.canWrite(tid, driver.session));
	app.historyOperationsPublisher.schedule(tid);
	drainNextTicks();
	assert(fixture.socket.sent.length == sent + 1);
	auto paused = jsonParse!HistoryOperationsMessage(fixture.socket.sent[sent++]);
	assert(paused.history_operations.compact.mechanism == CompactionMechanism.claude_command);
	assert(!paused.history_operations.compact.ready);

	task.paused = false;
	app.historyOperationsPublisher.schedule(tid);
	drainNextTicks();
	assert(fixture.socket.sent.length == sent + 1);
	auto unpaused = jsonParse!HistoryOperationsMessage(fixture.socket.sent[sent++]);
	assert(unpaused.history_operations.compact.ready);

	remove(transcript);
	assert(driver.session.idle && runner.canWrite(tid, driver.session));
	assert(runner.liveHistoryBinding(tid, driver.session) !is null);
	assert(task.turns.quiescent);
	app.historyOperationsPublisher.schedule(tid);
	drainNextTicks();
	assert(fixture.socket.sent.length == sent + 1);
	auto unavailable = jsonParse!HistoryOperationsMessage(fixture.socket.sent[sent++]);
	assert(unavailable.type == "history_operations" && unavailable.tid == tid);
	assert(unavailable.history_operations.compact == CompactOperation.init);

	app.sessionSteering.compactTask(fixture.socket, WsMessage(type: "compact_task", tid: tid));
	assert(fixture.socket.sent.length == sent + 1);
	auto error = jsonParse!ErrorMessage(fixture.socket.sent[sent]);
	assert(error.type == "error" && error.tid == tid);
	assert(error.message == "Context can only be compacted while the agent is running and idle");
	assert(task.turns.quiescent);
}

@("Codex compaction accepts native work while ending and releases an unstarted claim")
unittest
{
	import cydo.agent.drivers.codex : failedCodexCompactTrace, makeCodexCompactSessionForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : TurnResultEvent;

	@JSONPartial static struct EventType { @JSONOptional string type; }
	enum Scenario { nativeTurnThenEof, endBeforeTurn, ack }
	foreach (scenario; [Scenario.nativeTurnThenEof, Scenario.endBeforeTurn, Scenario.ack])
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.status = TaskStatus.alive;

		void delegate(string[], bool) receive;
		void delegate() eof;
		auto session = makeCodexCompactSessionForTest(tid, receive, eof);
		app.taskSessionRunner = new GatedSubmissionRunner(app, session);
		int[] exits;
		session.onExit = (int status) {
			exits ~= status;
			app.taskSessionRunner = new GatedSubmissionRunner(app, null);
		};
		TurnResultEvent[] results;
		session.onOutput = (TranslatedEvent event) {
			if (translatedEventAs!EventType(event.translated).type != "turn/result")
				return;
			assert(task.turns.turnOpen && task.turns.turnPurpose == TurnPurpose.aside);
			assert(task.status == TaskStatus.alive && exits.length == 0);
			results ~= translatedEventAs!TurnResultEvent(event.translated);
		};
		auto claim = app.taskSessionRunner.claimTurn(tid, TurnPurpose.aside);
		app.sessionSteering.startCodexCompaction(tid, session, claim, (string message) {
			WebSocketAdapter ws = fixture.socket;
			ws.send(Data(toJson(ErrorMessage("error", message, tid)).representation));
		});

		final switch (scenario)
		{
		case Scenario.nativeTurnThenEof:
			receive(failedCodexCompactTrace.dup, false);
			task.ending = true;
			eof();
			break;
		case Scenario.endBeforeTurn:
			assert(!claim.accepted && !task.turns.quiescent);
			receive(null, false);
			task.ending = true;
			session.end(EndMode.finishTurn);
			eof();
			break;
		case Scenario.ack:
			receive(null, true);
			break;
		}
		drainNextTicksAndDueTimers();
		ErrorMessage[] errors;
		foreach (line; fixture.socket.sent)
			if (jsonParse!EventType(line).type == "error")
				errors ~= jsonParse!ErrorMessage(line);
		final switch (scenario)
		{
		case Scenario.nativeTurnThenEof:
			assert(claim.accepted && task.turns.turnPurpose == TurnPurpose.aside);
			assert(results.length == 1 && results[0].is_error);
			assert(task.status == TaskStatus.alive && exits == [0] && errors.length == 0);
			break;
		case Scenario.endBeforeTurn:
			assert(!claim.accepted && task.turns.quiescent && results.length == 0);
			assert(errors.length == 1 && errors[0].tid == tid);
			assert(errors[0].message == "Codex session closed during compaction" && exits == [0]);
			break;
		case Scenario.ack:
			assert(claim.accepted && task.turns.turnPurpose == TurnPurpose.aside);
			assert(task.status == TaskStatus.active && errors.length == 0 && exits.length == 0);
			break;
		}
	}
}

unittest
{
	foreach (mode; 0 .. 3)
	{
		auto projectScratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto td = &app.tasks[tid];
		td.agentName = "claude";
		(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
			fixture.app.runtimeState.registeredAgent("claude");
		auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
		bool boundClaude = mode != 2;
		runner.binding.agent = boundClaude ? app.runtimeState.registeredAgent("claude") : app.runtimeState.registeredAgent("test");
		if (mode == 0)
		{
			app.runtimeState.testAgentsByName.remove("claude");
			app.runtimeState.testConfig.agents.remove("claude");
		}
		else if (mode == 1)
			app.runtimeState.testAgentsByName["claude"] = app.runtimeState.registeredAgent("test");

		if (mode == 2)
		{
			import cydo.agent.drivers.codex.history : CodexHistoryMode;

			td.history.reset(Watermark.driverServed());
			LoadedHistory loaded;
			td.history.completeDriverLoad(td.history.beginDriverLoad(), move(loaded), CodexHistoryMode.paginated);
			app.clientHub.subscribe(fixture.socket, tid, Nullable!HistoryOperations.init, td.history.deliveryGeneration);
		}

		auto caps = app.currentTaskCapabilities(*td);
		assert(caps.send == (mode != 0) && !caps.fork);
		assert(caps.respond == (mode != 0) && caps.unsend == (mode == 1));
		enum nonce = "00000000-0000-4000-8000-000000000077";
		app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "bound agent send", nonce));
		drainNextTicks();
		if (mode == 0)
			assert(fixture.session.sendCalls == 0);
		else
		{
			assert(fixture.session.sendCalls == 1);
			assert(fixture.session.nativeSubmissionUuids == [boundClaude ? nonce : null]);
			assert(td.nativeSubmissionCount == (boundClaude ? 1 : 0));
			fixture.session.accept(0, boundClaude
				? AgentSubmissionReceipt.localEnqueued : AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			if (!boundClaude)
			{
				assert(nonce in td.recentNonces);
				app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "bound agent send", nonce));
				assert(fixture.session.sendCalls == 1);
				assert(fixture.socket.sent[$ - 1].canFind("duplicate"));
			}
		}

		if (mode == 0)
		{
			fixture.configureInitialSubmission(projectScratch.path);
			app.runtimeState.testConfig.suggestions = false;
			app.workflowTools.onTaskTurnCompletedAlive(tid);
			drainNextTicks();
			assert(td.needsAttention && td.notificationBody == "Awaiting input");

			runner.binding = typeof(runner.binding).init;
			assert(runner.taskAgent(tid) is null);
			assert(app.currentTaskCapabilities(*td) == TaskCapabilities(manage: true, configure: true));
		}
		else if (mode == 1)
		{
			auto promptScratch = TestDir("a");
			auto root = promptScratch.path;
			mkdirRecurse(buildPath(root, "system_prompts"));
			mkdirRecurse(buildPath(root, "prompts"));
			write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
			write(buildPath(root, "system_prompts", "master.md"), "{{role_prompt}}");
			write(buildPath(root, "system_prompts", "role.md"), "Role marker");
			auto definitions = buildPath(root, "task-types.yaml");
			write(definitions, "task_types:\n  test:\n    model_class: large\n"
				~ "    system_prompt_template: system_prompts/role.md\n");
			fixture.configureInitialSubmission(root);
			td.projectPath = root;
			app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, definitions, (string name) => [name]);
			auto typeDef = app.taskTypeCatalog.getTaskTypesForProject(root).byName("test");
			assert(typeDef !is null);
			assert(app.taskPrompts.taskSystemPromptForMessage(&app.tasks[tid], typeDef, app.tasks[tid].overrides.system_prompt_template) is null,
				"The live Claude session supplies the developer prompt after the driver swap");
			runner.binding.agent = app.runtimeState.registeredAgent("claude");
			assert(app.taskPrompts.taskSystemPromptForMessage(&app.tasks[tid], typeDef, app.tasks[tid].overrides.system_prompt_template).canFind("Role marker"),
				"A live Codex session needs the same prompt in the message");
		}
	}
}

@("live Claude middle-turn undo requires a compatible configured alias")
unittest
{
	import cydo.protocol : HistoryBoundaryKind;
	import cydo.domain.tasks.history_operations : HistoryOperation;
		import cydo.workflow.history.operations : allowsOperation;

	auto workspaceScratch = TestDir("a");
	auto workspace = workspaceScratch.path;
	auto fixture = new GatedSubmissionFixture(":memory:", workspace);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	task.agentSessionId = "undo-session";
	auto claude = app.runtimeState.registeredAgent("claude");
	fixture.configureInitialSubmission(workspace);
	app.runtimeState.testConfig.sandbox = SandboxConfig(
		isolate_filesystem: SetInfo!bool(false),
		isolate_processes: SetInfo!bool(false),
		isolate_environment: SetInfo!bool(false),
	);
	app.runtimeState.testConfig.sandbox.env["HOME"] = workspace;
	auto profile = buildPath(workspace, "claude-profile");
	app.runtimeState.testConfig.agents["claude"].sandbox.env["CLAUDE_CONFIG_DIR"] = profile;
	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	runner.binding.agent = claude;
	runner.binding.profile = NativeHistoryProfile(AgentDriver.claude, profile);
	app.taskMutationService = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: delegate TaskData*(int) {
			assert(0, "An incompatible destination must be refused before entering Undo");
		},
	));

	const boundary = HistoryBoundary("before:middle", HistoryBoundaryKind.user, "");
	assert(app.taskAlive(tid));
	assert(runner.resolveHistoryChildDestination(*task, claude, runner.binding.profile)
		.profile.sameHistory(runner.binding.profile));
	assert(app.currentTaskCapabilities(*task).undo);
	assert(allowsOperation(boundary, false, app.historyOperationsPublisher.forTask(tid),
		HistoryOperation.undo));

	void assertUndoRefused(string reason, bool diagnostic = false)
	{
		assert(app.taskSessionRunner.taskAgent(tid) is claude);
		assert(!app.currentTaskCapabilities(*task).undo);
		assert(!allowsOperation(boundary, false, app.historyOperationsPublisher.forTask(tid),
			HistoryOperation.undo));
		foreach (preview; [true, false])
		{
			auto before = fixture.socket.sent.length;
			app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "undo_task", tid: tid,
				anchor: boundary.anchor, dry_run: preview, revert_conversation: true,
				correlation_id: preview ? "middle-undo-preview" : null)));
			assert(fixture.socket.sent.length > before);
			auto error = jsonParse!ErrorMessage(fixture.socket.sent[before]);
			assert(error.type == "error" && error.tid == tid
				&& error.message == reason);
			assert(diagnostic == (fixture.socket.sent.length > before + 1));
			if (preview)
				assert(error.operation == "undo_preview" && error.correlation_id == "middle-undo-preview");
		}
	}

	app.runtimeState.testConfig.agents["claude"].sandbox.env["CLAUDE_CONFIG_DIR"] = profile ~ "-changed";
	assertUndoRefused("Undo failed: History children cannot move between native history profiles");

	app.runtimeState.testAgentsByName.remove("claude");
	app.runtimeState.testConfig.agents.remove("claude");
	assertUndoRefused("Unknown configured agent: claude", true);

	app.runtimeState.testConfig.agents["claude"] = app.runtimeState.testConfig.agents["test"];
	app.runtimeState.testAgentsByName["claude"] = app.runtimeState.registeredAgent("test");
	assertUndoRefused("Undo failed: History children cannot convert between native history drivers");
}

// A turn/start reply received just before EOF must commit and ACK while
// the application can still use the session and its history generation.
unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	void delegate(int) replyThenExit;
	auto session = makeCodexSubmissionSessionForTest(fixture.tid, replyThenExit);
	fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, session);
	auto task = &fixture.app.tasks[fixture.tid];
	auto generation = task.history.generation;
	enum nonce = "last-turn-nonce";
	int[] exits;
	session.onExit = (int status) {
		assert(nonce in task.recentNonces);
		assert(task.history.generation == generation);
		assert(fixture.publicationOrder == ["unconfirmed", "task_update"]);
		exits ~= status;
		fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, null);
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
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest, retireCodexResourceOwnerForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	void delegate(int) replyThenExit;
	auto session = makeCodexSubmissionSessionForTest(fixture.tid, replyThenExit);
	fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, session);
	auto task = &fixture.app.tasks[fixture.tid];
	bool cancelled;
	session.onExit = (int status) {
		fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, null);
	};
	fixture.app.sendPreparedTaskMessage(fixture.tid, session, fixture.app.tasks[fixture.tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "pending")]).then((SubmissionOutcome outcome) {
		assert(fixture.app.sessionForTask(fixture.tid) is null);
		cancelled = outcome.cancelled;
	}).ignoreResult();
	session.end(EndMode.finishTurn);
	drainNextTicksAndDueTimers();
	assert(fixture.app.sessionForTask(fixture.tid) is session && !cancelled);
	retireCodexResourceOwnerForTest(session);
	drainNextTicksAndDueTimers();
	assert(fixture.app.sessionForTask(fixture.tid) is null && cancelled);
}

unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto source = fixture.session;
	auto replacement = new GatedSubmissionSession;
	fixture.app.tasks[fixture.tid].agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, replacement);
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

@("Claude retires a browser resend of a persisted user UUID")
unittest
{
	verifyPersistedBrowserDuplicate(canonicalBrowserTranscript, persistedBrowserNonce);
}

@("A persisted Claude nonce gets the same duplicate reply before and after subscribing")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		auto app = fixture.app;
		auto task = &app.tasks[fixture.tid];
		assert(task.recentNonces.length == 0 && task.cancelledNonces.length == 0);
		app.clientHub.unsubscribeAll(fixture.tid);
		submitBrowserTestMessage(fixture, persistedBrowserNonce);
		assertBrowserDuplicate(fixture, persistedBrowserNonce);
		assert(!app.clientHub.isSubscribed(fixture.socket, fixture.tid));
		assert(persistedBrowserNonce !in task.cancelledNonces);

		app.handleRequestHistory(fixture.socket, RequestHistory(tid: fixture.tid));
		assert(app.clientHub.isSubscribed(fixture.socket, fixture.tid));
		fixture.socket.sent = null;
		submitBrowserTestMessage(fixture, persistedBrowserNonce);
		assertBrowserDuplicate(fixture, persistedBrowserNonce);
		assert(fixture.session.sendCalls == 0);
	});
}

@("Pause preserves a persisted browser nonce's duplicate disposition")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		auto app = fixture.app;
		auto task = &app.tasks[fixture.tid];
		task.paused = true;
		assert(!task.history.isLoaded && persistedBrowserNonce !in task.recentNonces);
		auto observer = new TestWebSocket;
		registerTestWebSocket(app, observer);
		app.clientHub.subscribe(observer, fixture.tid, Nullable!HistoryOperations.init, app.tasks[fixture.tid].history.deliveryGeneration);
		scope (exit) observer.disconnectIfConnected("test complete", DisconnectType.requested);

		app.handleWsMessage(fixture.socket, toJson(
			testBrowserSubmission(fixture.tid, "browser submission", persistedBrowserNonce)));
		assertBrowserDuplicate(fixture, persistedBrowserNonce);
		assert(observer.sent.length == 0 && fixture.session.sendCalls == 0);
	});
}

@("Claude retires browser resends of both UUIDs in a persisted merge")
unittest
{
	import cydo.agent.drivers.claude_queue : claudeTwoSendMergeFixture;

	verifyPersistedBrowserDuplicate(claudeTwoSendMergeFixture, persistedBrowserNonce);
	verifyPersistedBrowserDuplicate(claudeTwoSendMergeFixture, "00000000-0000-4000-8000-000000000002");
}

@("Nested legacy merge metadata cannot acknowledge a browser resend")
unittest
{
	import std.algorithm : any;
	import std.array : array, replace;
	import cydo.agent.drivers.claude_queue : claudeTwoSendMergeFixture;
	import cydo.foundation.text.jsonl : jsonlRows;

	auto recordedEcho = claudeTwoSendMergeFixture.jsonlRows.array[$ - 1];
	auto nestedEcho = recordedEcho.replace(`"mergedSendUuids":`,
		`"parent_tool_use_id":"toolu_nested","mergedSendUuids":`);
	withDeferredBrowserTranscript(nestedEcho ~ "\n", "claude", (fixture) {
		submitBrowserTestMessage(fixture, persistedBrowserNonce);
		auto td = &fixture.app.tasks[fixture.tid];
		assert(td.history.isLoaded && td.history.length == 1);
		assert(td.history.rawAt(0) == nestedEcho);
		assert(!fixture.socket.sent.any!(payload =>
			jsonParse!TestPublicationProbe(payload).type == "cydo/submission_duplicate"));
		acceptClaudeBrowserTestMessage(fixture, persistedBrowserNonce);
	});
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
			import cydo.protocol : BoundaryPatchEvent;

			auto envelope = jsonParse!TaskEventEnvelope(task.history.lastEventContents());
			auto patch = jsonParse!BoundaryPatchEvent(envelope.event.json);
			assert(patch.type == "cydo/boundary_patch" && patch.boundary.get.anchor == uuid);
			auto target = task.history.baseAt(task.history.length - 1).primary;
			auto echo = jsonParse!ItemStartedEvent(parseRawTaskEnvelope(
				cast(string) task.history[target].toGC()).event);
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

@("JSON ingress 1: browser image submission IDs own their bytes")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		fixture.session.acceptsImages = true;
		auto image = fixture.uploadTestDraftPng(fixture.tid, "00000000-0000-4000-8000-000000000201");
		auto text = 'x'.repeat(1024 * 1024).array.idup;
		auto message = testBrowserSubmission(fixture.tid, text, freshBrowserNonce);
		message.content = JSONFragment(toJson([ContentBlock("text", text),
			ContentBlock(type: "draft_image", id: image.id)]));
		auto frame = toJson(message);
		auto frameBlock = GC.addrOf(frame.ptr);
		assert(frameBlock !is null);
		fixture.app.handleWsMessage(fixture.socket, frame);
		drainNextTicks();
		acceptClaudeBrowserTestMessage(fixture, freshBrowserNonce);

		auto task = &fixture.app.tasks[fixture.tid];
		auto uuid = fixture.session.nativeSubmissionUuids[0];
		auto submission = task.nativeSubmission(uuid);
		assert(submission.correlationId == freshBrowserNonce);
		assert(freshBrowserNonce in task.recentNonces);
		auto trace = task.nativeSendTraceForTest();
		assert(trace.length > 0);
		foreach (ref entry; trace)
		{
			assert(entry.uuid == uuid && entry.correlationId == freshBrowserNonce);
			assert(GC.addrOf(entry.uuid.ptr) !is frameBlock, "trace UUID aliases the frame");
			assert(GC.addrOf(entry.correlationId.ptr) !is frameBlock, "trace correlation ID aliases the frame");
		}
		assert(GC.addrOf(submission.correlationId.ptr) !is frameBlock, "submission correlation ID aliases the frame");
		foreach (nonce, accepted; task.recentNonces)
		{
			assert(nonce == freshBrowserNonce && accepted);
			assert(GC.addrOf(nonce.ptr) !is frameBlock, "recent nonce key aliases the frame");
		}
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
		fixture.app.clientHub.subscribe(fixture.socket, fixture.tid, Nullable!HistoryOperations.init, fixture.app.tasks[fixture.tid].history.deliveryGeneration);
		fixture.socket.sent = null;
		submitBrowserTestMessage(fixture, freshBrowserNonce);
		assert(fixture.session.sendCalls == 0 && fixture.socket.sent == [first]);
	});
}

private void appendTestHistoryEvent(App app, int tid, string translated)
{
	import std.datetime : Clock;
	import ae.utils.time.types : AbsTime;

	app.historyPipeline.appendAndBroadcastTaskEvent(tid,
		TranslatedEvent(translated, null, AbsTime(Clock.currStdTime)));
}

@("Claude sends a browser nonce matching a cancelled consumed event")
unittest
{
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		appendTestHistoryEvent(fixture.app, fixture.tid,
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
		appendTestHistoryEvent(fixture.app, fixture.tid,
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
	td.history.reset(watermarkFromPath(path));
	assert(!td.history.isLoaded);
	auto agent = fixture.app.runtimeState.registeredAgent("claude");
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

@("Claude rejects a persisted browser nonce when the detached transcript suffix becomes unreadable")
unittest
{
	import std.file : getSize, symlink;

	auto unreadable = TestDir("a");
	foreach (i; 0 .. 64)
		write(buildPath(unreadable.path, format("entry-%02d", i)), "");
	withDeferredBrowserTranscript(canonicalBrowserTranscript, "claude", (fixture) {
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto access = app.resolveTaskHistory(tid).requireAccess();
		auto resolution = TaskHistoryResolution.access(access);
		app.historyPipeline.ensureHistoryLoaded(tid);
		assert(app.tasks[tid].history.hasPersistedUserIdentity(persistedBrowserNonce));

		fixture.resolveHistoryWith((int lookupTid) {
			assert(lookupTid == tid);
			// Stat still reports growth, but reading the directory fails even under root.
			remove(access.path);
			symlink(unreadable.path, access.path);
			assert(getSize(access.path) > canonicalBrowserTranscript.length);
			return resolution;
		});

		submitBrowserTestMessage(fixture, persistedBrowserNonce);
		assert(fixture.session.sendCalls == 0);
		assertBrowserRejection(fixture.socket, persistedBrowserNonce, tid,
			BrowserSubmissionRejectionKind.delivery_failed);
	});
}

@("A message rejects an inline image after a draft image reference")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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

@("A subscribed Claude browser and its observer receive one local-enqueue receipt")
unittest
{
	import std.algorithm : filter;
	import std.array : array;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].agentName = "claude";
	app.tasks[tid].agentSessionId = "claude-session";

	auto observer = new TestWebSocket;
	scope(exit) observer.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, observer);
	app.clientHub.subscribe(observer, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);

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

@("Driver history ends before deferred browser receipts, preserving send order and deduplication")
unittest { testDeferredBrowserSubmission(HistorySubmissionCase.ordered); }

@("An initial asynchronous history error settles the deferred nonce for every tab")
unittest { testDeferredBrowserSubmission(HistorySubmissionCase.invalidWindow); }

@("A disconnected browser's deferred submission is dropped")
unittest { testDeferredBrowserSubmission(HistorySubmissionCase.disconnected); }

@("A deferred browser submission is refused while paused and can reuse its nonce after Unpause")
unittest { testDeferredBrowserSubmission(HistorySubmissionCase.paused); }

@("An unsubscribed browser submission is rejected before agent dispatch or storage")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	app.clientHub.unsubscribeAll(tid);

	auto observer = new TestWebSocket;
	scope(exit) observer.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, observer);
	app.clientHub.subscribe(observer, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);

	enum nonce = "00000000-0000-4000-8000-000000000051";
	app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "prompt", nonce));
	drainNextTicks();
	assert(fixture.session.sendCalls == 0 && task.history.length == 0);
	assert(fixture.socket.sent.length == 1 && observer.sent.length == 0);
	auto rejection = jsonParse!BrowserSubmissionRejectedEvent(fixture.socket.sent[0]);
	assert(rejection.tid == tid && rejection.correlation_id == nonce
		&& rejection.kind == BrowserSubmissionRejectionKind.validation
		&& rejection.reason == "Request task history before sending a message");
}

private void testBrowserSubmissionAfterReload(bool changeLineage, bool rejectHistory,
	string invalidWireSuffix = null)
{
	import cydo.protocol : ErrorOperation;
	import std.algorithm : canFind, filter;
	import std.array : array;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	app.clientHub.unsubscribeAll(tid);
	app.handleRequestHistory(fixture.socket, RequestHistory(tid: tid));
	assert(app.clientHub.isSubscribed(fixture.socket, tid));
	const lineage = task.history.lineage;
	if (changeLineage)
		app.historyLineage.resetSubmissionLineage(tid, Watermark.none(), TaskReloadReason.history_lineage);
	else
		app.historyLineage.resetHistoryWatermarkAfterExit(tid);
	assert(!app.clientHub.isSubscribed(fixture.socket, tid));
	assert((task.history.lineage != lineage) == changeLineage);
	if (rejectHistory || invalidWireSuffix.length)
	{
		fixture.socket.sent = null;
		if (invalidWireSuffix.length)
			app.handleWsMessage(fixture.socket,
				format!`{"type":"request_history","tid":%d,%s}`(tid, invalidWireSuffix));
		else
			app.handleRequestHistory(fixture.socket, RequestHistory(tid: tid, max_events: -1));
		assert(fixture.socket.sent.length == 1);
		auto err = jsonParse!ErrorMessage(fixture.socket.sent[0]);
		assert(err.type == "error" && err.tid == tid && err.operation == ErrorOperation.request_history);
		assert(err.message == (invalidWireSuffix.length
			? "Invalid history request" : "History max_events must be non-negative"));
	}

	fixture.socket.sent = null;
	enum nonce = "00000000-0000-4000-8000-000000000051";
	app.handleUserMessage(fixture.socket, testBrowserSubmission(tid, "prompt", nonce));
	drainNextTicks();
	if (changeLineage || rejectHistory || invalidWireSuffix.length)
	{
		assert(fixture.session.sendCalls == 0 && nonce in task.cancelledNonces);
		assert(fixture.socket.sent.length == 1);
		auto rejection = jsonParse!BrowserSubmissionRejectedEvent(fixture.socket.sent[0]);
		assert(rejection.correlation_id == nonce
			&& rejection.kind == BrowserSubmissionRejectionKind.validation
			&& rejection.reason == "Request task history before sending a message");
		return;
	}

	assert(fixture.session.sendCalls == 1, toJson(fixture.socket.sent));
	assert(nonce !in task.cancelledNonces);
	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(nonce !in task.cancelledNonces);
	assert(!fixture.socket.sent.any!(frame => "unconfirmedUserEvent" in parseJSON(frame)));
	assert(!fixture.socket.sent.any!(frame => frame.canFind("cydo/submission_rejected")));

	fixture.socket.sent = null;
	app.handleRequestHistory(fixture.socket, RequestHistory(tid: tid));
	assert(app.clientHub.isSubscribed(fixture.socket, tid));
	auto receipts = fixture.socket.sent.filter!(frame => "unconfirmedUserEvent" in parseJSON(frame)).array;
	assert(receipts.length == 1);
	auto receipt = jsonParse!UnconfirmedUserEventEnvelope(receipts[0]);
	assert(receipt.tid == tid && receipt.browser_nonce == nonce && !receipt.agent_acked);
}

@("A submission before replacement replay survives a continuing exit reload")
unittest { testBrowserSubmissionAfterReload(false, false); }

@("A submission after a lineage change requires a fresh replay")
unittest { testBrowserSubmissionAfterReload(true, false); }

@("A rejected replacement replay closes the continuing exit admission window")
unittest { testBrowserSubmissionAfterReload(false, true); }

@("An early-rejected replacement request_history frame closes the continuing exit admission window")
unittest
{
	testBrowserSubmissionAfterReload(false, false, `"start_before":null`);
	testBrowserSubmissionAfterReload(false, false,
		`"start_before":1,"resume":{"generation":1,"length":0,"window_start":0,"hash":"0"}`);
	testBrowserSubmissionAfterReload(false, false, `"max_events":"bad"`);
}

@("Delayed acceptance preserves draft edits saved after submission")
unittest
{
	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto task = &fixture.app.tasks[fixture.tid];
	task.agentName = "test";
	fixture.session.acceptsImages = true;
	enum submittedDraft = "draft being submitted";
	enum newerDraft = "new draft saved before acceptance";

	void saveDraft(string draft)
	{
		fixture.app.draftSync.setDraft(fixture.socket, WsMessage(type: "set_draft",
			tid: fixture.tid, base_rev: Nullable!long(task.draftRev), content: JSONFragment(toJson(draft))));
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
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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

@("A legacy message cannot submit a sealed outbox image")
unittest
{
	auto scratch = TestDir("outbox-sealed-image");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].agentName = "test";
	fixture.session.acceptsImages = true;
	fixture.session.starting = true;
	auto stored = fixture.uploadTestDraftPng(tid, "00000000-0000-4000-8000-000000000201");
	app.handleWsMessage(fixture.socket, format!`{"type":"seal_draft","tid":%d,"base_rev":0,"item_id":"5918f840-5977-46be-add3-6cd803747609","text":"","image_ids":["%s"],"composer":"","correlation_id":"seal-image"}`(tid, stored.id));
	assert(app.tasks[tid].outbox.length == 1 && app.tasks[tid].outbox[0].images == [stored]);
	assert(app.tasks[tid].draftImages.length == 0);
	assert(!app.persistence.loadDraftImage(tid, stored.id).isNull);

	fixture.socket.sent = null;
	auto message = testBrowserSubmission(tid, "photo", "00000000-0000-4000-8000-000000000054");
	message.content = JSONFragment(toJson([ContentBlock(type: "draft_image", id: stored.id)]));
	app.handleUserMessage(fixture.socket, message);
	drainNextTicks();
	auto rejection = assertBrowserRejection(fixture.socket, message.correlation_id, tid,
		BrowserSubmissionRejectionKind.attachment_rejected);
	assert(rejection["attachment"].integer == 0);
	assert(rejection["reason"].str == "image is no longer in the draft");
	assert(fixture.session.sendCalls == 0);
	assert(app.tasks[tid].outbox.length == 1 && app.tasks[tid].outbox[0].images == [stored]);
	assert(app.persistence.loadOutbox()[tid] == app.tasks[tid].outbox);
}

@("A rejected delivery keeps its referenced draft images")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
		scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto task = &fixture.app.tasks[fixture.tid];
		task.agentName = "test";
		if (undo)
			task.beginConfirmedNativeUndo((int) {});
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
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto gate = new Promise!(immutable(ubyte)[]);
	fixture.app.runtimeState.testHeicConverter = makeGatedStartupConverter(gate, &fixture.app.runtimeState.broadcastServerStatus);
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
	auto first = new TestWebSocket;
	scope (exit) first.disconnectIfConnected("test complete", DisconnectType.requested);
	auto second = new TestWebSocket;
	scope (exit) second.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, first);
	registerTestWebSocket(app, second);
	auto gate = new Promise!(immutable(ubyte)[]);
	app.runtimeState.testHeicConverter = makeGatedStartupConverter(gate, &app.runtimeState.broadcastServerStatus);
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

	import cydo.agent.drivers.claude : ClaudeCodeAgent;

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
	app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(getTask: (int tid) => tid in app.tasks, taskAgent: &app.taskAgent));
	auto agent = new ClaudeCodeAgent;
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		validateContinuationLaunch: &app.taskSettings.validateContinuationLaunch,
		validateStoredTemplateOverrides: &app.taskSettings.validateStoredTemplateOverrides,
		getTask: (int tid) => withTestProcessQueue(tid in app.tasks),
		afterWorkspacesSettled: lookup => resolve().then(lookup),
		canReceiveAsk: (int tid) => true,
		placementsShareWorkspace: (aWorkspace, aProjectPath, bWorkspace, bProjectPath) => true,
		shuttingDown: () => false,
		persistInsertQuestion: &app.persistence.insertQuestion,
		persistDeleteQuestion: &app.persistence.deleteQuestion,
		broadcastFocusHint: (int, int) {},
	));

	McpResult[] results;
	app.workflowTools.handleAsk(asker.to!string, new RecordingEnricher, "question for pending task", target, new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	assert(results.length == 1 && results[0].isError
		&& results[0].text.canFind("cannot receive questions until its first message is accepted"));
	assert(app.persistence.loadQuestions().length == 0);

	results = null;
	app.tasks[target].status = TaskStatus.completed;
	app.tasks[target].firstSubmissionAccepted = true;
	app.tasks[target].paused = true;
	app.workflowTools.handleAsk(asker.to!string, new RecordingEnricher, "question for stopped task", target, new ToolCallCancellation)
		.then((McpResult result) { results ~= result; }).ignoreResult();
	drainNextTicks();
	auto questions = app.persistence.loadQuestions();
	assert(questions.length == 1);
	assert(questions[0].askerTid == asker && questions[0].answererTid == target);
	assert(questions[0].text == "question for stopped task");
	assert(results.length == 0);

	app.deleteWorkflowTask(target);
	drainNextTicks();

	assert(target !in app.tasks);
	auto remaining = app.persistence.loadTasks();
	assert(remaining.length == 1 && remaining[0].tid == asker);
	assert(results.length == 1, "Deleting the target must settle the blocked Ask once");
	assert(results[0].isError);
	assert(parseMailboxIncomingEvent!FailedQuestionResult(results[0])
		== FailedQuestionResult("failed", target, questions[0].qid, "Question " ~ questions[0].qid.to!string
			~ ": Session ended while waiting for Ask response"));
	assert(app.persistence.loadQuestions().length == 0);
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
		app.runtimeState.testConfig.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
		app.runtimeState.testConfig.workspaces = [WorkspaceConfig(name: "local")];
		auto defs = repositoryTestPath("defs");
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, defs, buildPath(defs, "task-types.yaml"),
			(string name) => [name]);
		app.taskTypeCatalog.reloadGlobal();

		auto agent = new TestClaudePromptAgent;
		string diagnostic;
		app.taskSessionRunner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int id) => id in app.tasks,
			snapshotTaskIds: () => [f.deleted],
			isSingletonTask: (const TaskData*) => false,
			hasOutstandingWork: &app.workflowTools.hasOutstandingWork,
			hasLiveBatchOwner: &app.workflowTools.hasLiveBatchOwner,
			pump: &app.workflowTools.pump,
			publishTaskSnapshot: (int id) {},
			agentForTask: (int id) => agent,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
			currentConfig: () => &app.runtimeState.testConfig(),
			shuttingDown: () => false,
			taskTypeCatalog: app.taskTypeCatalog,
			resetHistoryWatermarkOnly: (int id) {},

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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	AgentConfig config;
	config.driver = typeof(config.driver)(AgentDriver.claude, true);
	fixture.app.runtimeState.testConfig.agents["work-claude"] = config;
	fixture.app.runtimeState.testAgentsByName["work-claude"] = new TestClaudePromptAgent;
	auto aliasTid = fixture.app.persistence.createTask();
	fixture.app.tasks[aliasTid] = TaskData(aliasTid, "local", "/tmp/alias");
	auto task = &fixture.app.tasks[aliasTid];
	task.taskType = "test";
	task.agentName = "work-claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent(task.agentName);
	task.status = TaskStatus.active;
	task.history.reset(Watermark.none());
	task.processQueue = new TaskProcessQueue(
		(ProcessState state) { return resolve(state); }, ProcessState.Alive);
	fixture.app.clientHub.subscribe(fixture.socket, aliasTid, Nullable!HistoryOperations.init, fixture.app.tasks[aliasTid].history.deliveryGeneration);

	fixture.app.sendTaskMessage(aliasTid, fixture.app.sessionForTask(aliasTid), fixture.app.tasks[aliasTid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "alias prompt")])
		.ignoreResult();
	assert(fixture.session.gates.length == 1);
	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(task.nativeSubmissionCount == 1);
}

unittest
{
	import cydo.domain.policy.permissions : ToolCallDecision;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	enum agentName = "work-claude";
	auto agent = new TestClaudePromptAgent;
	AgentConfig agentConfig;
	agentConfig.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	agentConfig.permissions.policy = SetInfo!string("ask");
	app.runtimeState.testConfig.agents[agentName] = agentConfig;
	app.runtimeState.testConfig.workspaces = [WorkspaceConfig(task.workspace, task.projectPath)];
	app.runtimeState.testAgentsByName[agentName] = agent;
	task.agentName = agentName;

	auto runner = cast(GatedSubmissionRunner) app.taskSessionRunner;
	runner.binding.agent = agent;
	runner.binding.sessionConfig.permissions = resolvePermissionSettings(app.config, task.agentName, task.workspace);
	app.workflowTools = new WorkflowToolsBackend(WorkflowToolsHost(
		resolveTaskAgentChoice: (const TaskTypeDef* type, string workspace, lazy string agent, TaskAgentCheck check) => agent,
		appendTaskDiagnostic: (int id, string subject, string reason) {},
		canReceiveAsk: (int tid) => true,
		getTask: (int id) => id in app.tasks,
		taskTypesForProject: (string path) => TaskTypeDef[].init,
		entryPointsForProject: (string path) => UserEntryPointDef[].init,
		permissionSettings: &app.permissionSettings,
	));

	app.runtimeState.testConfig.agents[agentName].permissions.policy = SetInfo!string("allow");
	auto ruling = app.workflowTools.decidePreToolUse(tid, "Bash",
		JSONFragment(`{"command":"echo hello"}`));
	assert(ruling.decision == ToolCallDecision.ask);

	app.runtimeState.testConfig.agents.remove(agentName);
	app.runtimeState.testAgentsByName.remove(agentName);
	ruling = app.workflowTools.decidePreToolUse(tid, "Bash",
		JSONFragment(`{"command":"echo hello"}`));
	assert(ruling.decision == ToolCallDecision.deny);
	auto caps = app.currentTaskCapabilities(*task);
	assert(caps.stop && !caps.send && !caps.respond);
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-submission-transaction.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto app = new App(buildPath(dbPathScratch.path, "config"));
	app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost.init);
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
	app.runtimeState.testConfig.agents["test"] = testConfig;
	app.runtimeState.testAgentsByName["test"] = new TestCodexPromptAgent;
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
		sendToSubscribed: (int broadcastTid, Data data, Nullable!ulong generation, scope void delegate() onEnqueued) {
			assert(broadcastTid == tid);
			userEventBroadcasts++;
		},
	));
	app.derivedTextJobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int lookupTid) {
			auto task = lookupTid in app.tasks;
			return task is null ? null : task;
		},
		suggestionsEnabled: () => app.config.suggestions,
		devMode: () => app.config.dev_mode,
	));
	auto session = new GatedSubmissionSession;
	app.taskSessionRunner = new GatedSubmissionRunner(app, session);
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
		scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		app.tasks[tid].agentName = "claude";
		(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
			fixture.app.runtimeState.registeredAgent("claude");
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
			if (type == "cydo/task_diagnostic")
				diagnostics ~= jsonParse!TaskEventSeqEnvelope(payload);
		}
		assert(diagnostics.length == 1);
		auto publication = diagnostics[0];
		size_t storedDiagnostics;
		foreach (seq, ref const(Data) entry; app.tasks[tid].history)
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

@("Unavailable deferred Claude history cancels a browser submission before writing")
unittest
{
	enum nonce = "00000000-0000-4000-8000-00000000000e";
	auto fixture = deferredClaudeHistoryFixture();
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto td = &app.tasks[tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");

	bool accepted;
	app.sendPreparedTaskMessage(tid, fixture.session, app.tasks[tid].turns.claim(TurnPurpose.mainWork), [ContentBlock("text", "accepted prompt")]).then((SubmissionOutcome outcome) {
		assert(outcome.rejection is null);
		accepted = true;
	}).ignoreResult();
	assert(fixture.session.sendCalls == 1 && td.nativeSubmissionCount == 1);
	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	assert(fixture.submissionMessages.length == 0);

	app.historyLineage.resetSubmissionLineage(tid, Watermark.none(), TaskReloadReason.history_lineage);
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.app.tasks[fixture.tid].agentName = "claude";
	(cast(GatedSubmissionRunner) fixture.app.taskSessionRunner).binding.agent =
		fixture.app.runtimeState.registeredAgent("claude");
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

@("Deleting a draft during its Git probe silently retires the browser submission")
unittest
{
	import cydo.workflow.sessions.task_runner : DeferredExitTestAgent, GitMetadataLaunchFixture,
		LaunchGitProbes, withGitMetadataLaunchFixture;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "delete-draft-during-probe", (GitMetadataLaunchFixture git) {
		auto fixture = new GatedSubmissionFixture(":memory:", git.root);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		fixture.configureInitialSubmission(git.root);
		auto app = fixture.app;
		const tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.projectPath = git.primaryRepo;
		task.agentName = "claude";
		task.status = TaskStatus.pending;
		task.firstSubmissionAccepted = false;

		auto agent = new DeferredExitTestAgent;
		app.runtimeState.testAgentsByName["claude"] = agent;
		LaunchGitProbes delegate() job;
		auto gate = new Promise!LaunchGitProbes;
		string[] transitionFailures;
		auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: &app.lookupTask,
			taskAgent: &app.taskAgent,
			shuttingDown: () => false,
			publishTaskSnapshot: (int) {},
			runLaunchProbe: (LaunchGitProbes delegate() probe) {
				assert(job is null);
				job = probe;
				return gate;
			},
			taskLaunchFailed: (int failedTid, string reason) {
				assert(failedTid == tid);
				transitionFailures ~= reason;
			},
		));
		app.taskSessionRunner = runner;
		auto queue = task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid));

		submitBrowserTestMessage(fixture, freshBrowserNonce);
		drainNextTicks();
		assert(job !is null && queue.alivePending && !task.agentBound);
		assert(agent.sessions.length == 0 && runner.sessionForTask(tid) is null);

		app.handleDeleteTaskMsg(WsMessage(type: "delete_task", tid: tid));
		assert(queue.taskDeleted && tid !in app.tasks);
		auto sentBeforeRelease = fixture.socket.sent.length;
		gate.fulfill(job());
		drainNextTicks();
		assert(transitionFailures == ["Task not found"]);
		assert(agent.sessions.length == 0 && runner.sessionForTask(tid) is null);
		assert(!queue.alivePending && fixture.socket.sent.length == sentBeforeRelease);
		assert(submissionRejectionCount(fixture.socket.sent) == 0);
	});
}

@("Deleting an unpublished fork audits and removes its persisted draft")
unittest
{
	import cydo.domain.storage.persistence : createForkTask;
	import std.algorithm : any;
	import std.conv : to;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(canReceiveAsk: (int tid) => true, getTask: (int tid) => withTestProcessQueue(tid in app.tasks)));
	auto childTid = createForkTask(app.persistence, fixture.tid, "fork-session",
		app.tasks[fixture.tid].projectPath, "local", "Fork source");
	app.persistence.writeDraft(childTid, "fork draft");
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
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].agentName = "test";
	app.discoveryService = new DiscoveryService(DiscoveryServiceHost.init);
	app.runtimeState.testHeicConverter = new UnavailableHeicConverter("not configured");

	auto previousLogger = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLogger;
	auto logger = new DraftTestLogger;
	stdThreadLocalLog = logger;

	{
		auto peer = new TestWebSocket;
		scope (exit) peer.disconnectIfConnected("test complete", DisconnectType.requested);
		registerTestWebSocket(app, peer, "frontend-test", true);

		void save(string draft, string rawTrigger)
		{
			app.handleWsMessage(peer, format!`{"type":"set_draft","tid":%d,"base_rev":%d,"content":%s,"trigger":%s}`(
				tid, app.tasks[tid].draftRev, toJson(draft), rawTrigger));
			assert(app.persistence.loadTasks()[0].draft == draft);
		}

		save("seed", `"controlled_edit"`);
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
			format!"draft-write tid=%d status=active site=browser old_len=0 old_hash=e3b0c442 new_len=4 new_hash=19b25856 conn=2 build=frontend-test trigger=controlled_edit"(tid),
			format!"draft-write tid=%d status=active site=acceptance-clear old_len=4 old_hash=19b25856 new_len=0 new_hash=e3b0c442"(tid),
			format!"draft-write tid=%d status=active site=browser old_len=0 old_hash=e3b0c442 new_len=4 new_hash=262121c5 conn=2 build=frontend-test trigger=edit"(tid),
			format!"draft-write tid=%d status=active site=browser old_len=4 old_hash=262121c5 new_len=4 new_hash=19b25856 conn=2 build=frontend-test trigger=blur"(tid),
			format!"draft-write tid=%d status=active site=browser old_len=4 old_hash=19b25856 new_len=4 new_hash=262121c5 conn=2 build=frontend-test trigger=unknown"(tid),
		], logger.writes.to!string);
		assert(logger.warnings == [
			format!"draft-writeback tid=%d status=active conn=2 build=frontend-test trigger=blur"(tid),
		], logger.warnings.to!string);
	}
	assert(logger.connections == [
		"draft-connection event=open conn=2 build=frontend-test",
		"draft-connection event=close conn=2 build=frontend-test type=requested reason=test complete",
	], logger.connections.to!string);
}

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-browser-acceptance.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto td = &fixture.app.tasks[fixture.tid];
	td.agentName = "test";
	auto draftSender = new TestWebSocket;
	scope(exit) draftSender.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(fixture.app, draftSender);
	assert(td.draft == "");
	WsMessage setDraft;
	setDraft.type = "set_draft";
	setDraft.tid = fixture.tid;
	setDraft.base_rev = td.draftRev;
	setDraft.content = JSONFragment(toJson("first draft"));
	fixture.app.draftSync.setDraft(draftSender, setDraft);
	assert(draftSender.sent.length == 1 && draftSender.sent[0] == fixture.socket.sent[0]);
	assert(fixture.socket.sent.length == 1);
	auto firstDraft = jsonParse!DraftUpdatedMessage(fixture.socket.sent[0]);
	assert(firstDraft.type == "draft_updated" && firstDraft.tid == fixture.tid
		&& firstDraft.rev == 1 && firstDraft.text == "first draft");
	setDraft.base_rev = td.draftRev;
	setDraft.content = JSONFragment(toJson("recovered draft"));
	setDraft.correlation_id = "draft-write";
	fixture.app.draftSync.setDraft(draftSender, setDraft);
	assert(draftSender.sent.length == 3 && draftSender.sent[1] == fixture.socket.sent[1]);
	assertTaskWriteResult(draftSender.sent[2], setDraft);
	assert(fixture.socket.sent.length == 2);
	auto recoveryFrame = parseJSON(fixture.socket.sent[1]);
	assert(recoveryFrame["type"].str == "draft_updated" && recoveryFrame["tid"].integer == fixture.tid
		&& recoveryFrame["rev"].integer == 2 && recoveryFrame["text"].str == "recovered draft"
		&& recoveryFrame["correlation_id"].str == setDraft.correlation_id);
	fixture.socket.sent = null;
	fixture.publicationOrder = null;
	td.status = TaskStatus.waiting;
	fixture.app.persistence.setStatus(fixture.tid, cast(string) td.status);
	td.description = "";
	td.firstSubmissionAccepted = false;
	td.title = "";
	td.draft = "saved retry draft";
	++td.draftRev;
	fixture.app.persistence.writeDraft(fixture.tid, td.draft);
	td.suggestionTraceId = "pending-trace";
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
	assert(td.suggestionTraceId == "pending-trace"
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
	assert(td.suggestionTraceId == "pending-trace"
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
	assert(td.suggestionTraceId.length == 0 && td.suggestGenHandle is suggestionHandle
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
			assert(draft.rev == td.draftRev && draft.text.length == 0);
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
	scope (exit)
		fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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

	assert(fixture.socket.state == ConnectionState.connected);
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

unittest
{
	auto dbPathScratch = TestDir("a");
	auto dbPath = buildPath(dbPathScratch.path, "cydo-app-browser-history-cancelled.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(dbPath, projectScratch.path);
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto message = testBrowserSubmission(fixture.tid, "cancelled browser submission",
		"00000000-0000-4000-8000-000000000006");
	fixture.app.handleUserMessage(fixture.socket, message);
	fixture.app.historyLineage.resetHistoryWatermarkOnly(fixture.tid);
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
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		void delegate() echo, reply;
		auto session = makeCopilotSubmissionSessionForTest(echo, reply);
		app.runtimeState.testAgentsByName["test"] = new CopilotAgent;
		app.taskSessionRunner = new GatedSubmissionRunner(app, session);
		app.jsonlTracker.onLineageInvalidated = &app.historyLineage.handleHistoryLineageInvalidated;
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
		{
			reply();
			drainNextTicks();
			echo();
			assert(userEchoes == 1 && nonce in app.tasks[tid].recentNonces);
		}
		else
		{
			echo();
			assert(userEchoes == 0 && nonce in app.tasks[tid].inFlightUiNonceLineage);
		}

		app.jsonlTracker.onLineageInvalidated(tid);
		drainNextTicks();
		if (!echoed)
		{
			reply();
			drainNextTicks();
		}
		assert(userEchoes == (echoed ? 1 : 0));
		assert(submissionRejectionCount(fixture.socket.sent) == (echoed ? 0 : 1));
		if (echoed)
		{
			import std.algorithm : filter;
			import std.array : array;

			auto receipts = fixture.socket.sent
				.filter!(frame => "unconfirmedUserEvent" in parseJSON(frame))
				.filter!(frame => jsonParse!UnconfirmedUserEventEnvelope(frame).browser_nonce == nonce).array;
			assert(nonce in app.tasks[tid].recentNonces && receipts.length == 1);
		}
		else
		{
			auto receipt = jsonParse!SubmissionRejectionProbe(fixture.socket.sent[$ - 1]);
			assert(receipt.type == "cydo/submission_rejected" && receipt.correlation_id == nonce
				&& receipt.tid == tid && receipt.kind == "history_cancelled");
			app.clientHub.subscribe(fixture.socket, tid, Nullable!HistoryOperations.init, app.tasks[tid].history.deliveryGeneration);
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	AgentSession[] sessions = [
		cast(AgentSession) new CodexSession(null, fixture.tid, SessionConfig.init, "SYSTEM"),
		new CopilotSession(null, "copilot-undo", "", "."),
	];
	foreach (i, session; sessions)
	{
		// Both drivers buffer messages before app-server readiness. Undo
		// invalidates those messages before stopping the session.
		fixture.app.taskSessionRunner = new GatedSubmissionRunner(fixture.app, session);
		fixture.app.clientHub.subscribe(fixture.socket, fixture.tid, Nullable!HistoryOperations.init,
			fixture.app.tasks[fixture.tid].history.deliveryGeneration);
		fixture.socket.sent = null;
		auto nonce = ["00000000-0000-4000-8000-000000000007",
			"00000000-0000-4000-8000-000000000008"][i];
		fixture.app.handleWsMessage(fixture.socket,
			toJson(testBrowserSubmission(fixture.tid, "queued before undo", nonce)));
		drainNextTicks();
		assert(submissionRejectionCount(fixture.socket.sent) == 0);
		assert(nonce in fixture.app.tasks[fixture.tid].inFlightUiNonceLineage);

		fixture.app.historyLineage.resetHistoryWatermarkOnly(fixture.tid);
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	enum nonce = "00000000-0000-4000-8000-000000000008";
	fixture.app.handleUserMessage(fixture.socket,
		testBrowserSubmission(fixture.tid, "queued before undo", nonce));
	fixture.app.tasks[fixture.tid].beginConfirmedNativeUndo((int) {});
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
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
	scope(exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto bystander = new TestWebSocket();
	scope(exit) bystander.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(fixture.app, bystander);
	fixture.app.clientHub.subscribe(bystander, fixture.tid, Nullable!HistoryOperations.init, fixture.app.tasks[fixture.tid].history.deliveryGeneration);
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

@("Paused task requests receive their normal rejection frames")
unittest
{
	auto project = TestDir("paused-requests");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].status = TaskStatus.active;
	app.tasks[tid].paused = true;
	auto caps = app.currentTaskCapabilities(app.tasks[tid]);
	assert(caps.actions_paused && !caps.send && !caps.stop && !caps.interrupt && !caps.resume
		&& !caps.fork && !caps.undo && !caps.edit_message && !caps.edit_raw_event
		&& !caps.unsend && !caps.background_tool_call && !caps.approve_retry);
	enum reason = "Task is paused";
	enum nonce = "00000000-0000-4000-8000-000000000022";

	foreach (type; ["message", "resume", "interrupt", "close_stdin", "unsend_message",
		"background_tool_call", "compact_task", "undo_task", "fork_task", "edit_message", "edit_raw_event",
		"set_archived", "set_task_overrides", "approve_retry"])
	{
		auto request = WsMessage(type: type, tid: tid, correlation_id: nonce);
		if (type == "message")
			request.content = JSONFragment(toJson([ContentBlock("text", "paused prompt")]));
		auto before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket, toJson(request));
		assert(fixture.socket.sent.length == before + 1, type);
		auto reply = fixture.socket.sent[before];
		switch (type)
		{
			case "message":
				auto rejection = jsonParse!BrowserSubmissionRejectedEvent(reply);
				assert(rejection.type == "cydo/submission_rejected" && rejection.tid == tid
					&& rejection.correlation_id == nonce && rejection.reason == reason
					&& rejection.kind == BrowserSubmissionRejectionKind.validation, reply);
				break;
			case "resume", "set_task_overrides":
				assertTaskWriteResult(reply, request, reason);
				break;
			default:
				auto error = jsonParse!ErrorMessage(reply);
				assert(error.type == "error" && error.tid == tid && error.message == reason, reply);
				if (type == "undo_task")
					assert(error.operation == "undo" && error.correlation_id == nonce, reply);
				break;
		}
	}
	assert(fixture.session.sendCalls == 0 && !app.tasks[tid].browserSubmissionInFlight);
}

@("Published Send capability agrees with seal admission during pause and archive transitions")
unittest
{
	auto project = TestDir("seal-admission");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	task.status = TaskStatus.active;
	assert(app.currentTaskCapabilities(*task).send);

	auto request = WsMessage(type: "seal_draft", tid: tid,
		base_rev: Nullable!long(task.draftRev), item_id: "00000000-0000-4000-8000-000000000022",
		text: "blocked prompt", correlation_id: "seal-admission");
	foreach (state; ["paused", "archived", "archiving"])
	{
		task.paused = state == "paused";
		task.archived = state == "archived";
		task.archiving = state == "archiving";
		auto capabilities = app.currentTaskCapabilities(*task);
		assert(capabilities.draft && !capabilities.send, state);
		auto before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket, toJson(request));
		assert(fixture.socket.sent.length == before + 1, state);
		assertTaskWriteResult(fixture.socket.sent[before], request, task.paused ? "paused" : "archived");
		assert(!task.outbox.length && task.draftRev == request.base_rev.get, state);
	}
}

@("Virtual tasks refuse Pause and inherit the owner's request guard")
unittest
{
	auto project = TestDir("paused-virtual-requests");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto owner = fixture.tid;
	auto tid = app.persistence.createTask("", project.path);
	app.tasks[tid] = TaskData(tid, "", project.path);
	auto task = &app.tasks[tid];
	task.parentTid = owner;
	task.resource = TaskResource(TaskResourceKind.codex_thread, "child-thread");
	task.status = TaskStatus.active;

	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "pause", tid: tid)));
	auto error = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(error.tid == tid && error.message == "Pause the owning task" && !task.paused);

	app.tasks[owner].paused = true;
	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "fork_task", tid: tid)));
	error = jsonParse!ErrorMessage(fixture.socket.sent[$ - 1]);
	assert(error.tid == tid && error.message == "Task is paused" && !task.paused);

	task.status = TaskStatus.completed;
	task.resourceMissing = true;
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.missingResource());
	auto before = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket, toJson(RequestHistory(tid: tid)));
	drainNextTicks();
	assert(fixture.socket.sent[before .. $].any!(
		frame => jsonParse!TestPublicationProbe(frame).type == "task_history_end"));
}

private final class NoStopAgent : CodexAgent
{
	override TaskCapabilities capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		auto caps = super.capabilities(kind, state);
		caps.stop = false;
		return caps;
	}
}

@("WebSocket Kill admission matches the published capability")
unittest
{
	struct Row
	{
		TaskStatus status;
		bool mapped;
		bool stopSupported;
		bool ending;
	}
	foreach (row; [
		Row(TaskStatus.pending, false, true, false),
		Row(TaskStatus.completed, false, true, false),
		Row(TaskStatus.failed, false, true, false),
		Row(TaskStatus.active, true, false, false),
		Row(TaskStatus.active, true, true, false),
		Row(TaskStatus.active, true, true, true),
	])
	{
		auto project = TestDir("kill-admission");
		auto fixture = new GatedSubmissionFixture(":memory:", project.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.agentName = "test";
		task.status = row.status;
		auto session = row.mapped ? fixture.session : null;
		auto runner = new GatedSubmissionRunner(app, session, host: TaskSessionRunnerHost(
			publishTaskSnapshot: &app.taskList.broadcastTaskUpdate,
			failPendingPermissionPromptOnExit: (int) {},
			closeToolCalls: (int) {},
		));
		if (!row.stopSupported)
			runner.binding.agent = new NoStopAgent;
		app.taskSessionRunner = runner;
		task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid),
			row.mapped ? ProcessState.Alive : ProcessState.Dead);
		app.persistence.setLifecycleStatus(tid, row.status, "");
		if (row.ending)
			runner.endTask(tid);

		app.taskList.broadcastTaskUpdate(tid);
		auto snapshot = jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task;
		assert(snapshot.tid == tid && snapshot.status == row.status && snapshot.alive == row.mapped);
		assert(snapshot.capabilities.stop == row.stopSupported);
		assert(snapshot.canKill == (row.mapped && row.stopSupported));

		auto before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task))));
		drainNextTicks();
		if (snapshot.canKill)
		{
			assert(session.stops == 1 && task.wasKilledByUser);
			assert(!fixture.socket.sent[before .. $].any!(
				frame => jsonParse!TestPublicationProbe(frame).type == "error"));
			assert(!jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.canKill);
		}
		else
		{
			assert(fixture.socket.sent.length == before + 1);
			auto error = jsonParse!ErrorMessage(fixture.socket.sent[before]);
			assert(error.type == "error" && error.tid == tid
				&& error.message == "This task does not support kill");
			assert(!task.wasKilledByUser && !task.sessionKilled && fixture.session.stops == 0);
		}
		assert(task.status == row.status && app.persistence.loadTasks()[0].status == row.status);
	}
}

@("WebSocket Kill defers synchronous queue updates until frozen reads are released")
unittest
{
	auto project = TestDir("frozen-kill-publication");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	task.paused = true;
	app.persistence.setTaskPaused(tid, true);
	size_t queuedUpdates, framesBeforeRelease;

	class FrozenSession : GatedSubmissionSession
	{
		bool held = true;
		override @property bool frozen() const { return held; }
		override bool kill()
		{
			assert(held && task.processQueue.deadPending);
			framesBeforeRelease = fixture.socket.sent.length;
			held = false;
			return super.kill();
		}
	}

	auto session = new FrozenSession;
	auto runner = new GatedSubmissionRunner(app, session, host: TaskSessionRunnerHost(
		publishTaskSnapshot: &app.taskList.broadcastTaskUpdate,
		persistTaskPaused: &app.persistence.setTaskPaused,
		pauseAvailabilityChanged: (int id) {
			++queuedUpdates;
			// Exercise the batch publication path for an indirect update.
			app.publishTaskConfigChanges(null, [id: true]);
		},
		failPendingPermissionPromptOnExit: (int) {},
		closeToolCalls: (int) {},
	));
	app.taskSessionRunner = runner;
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive);
	app.taskList.broadcastTaskUpdate(tid);
	auto snapshot = jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task;
	assert(snapshot.tid == tid && snapshot.paused && snapshot.canKill);

	auto before = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task))));
	assert(queuedUpdates == 1 && session.stops == 1 && !session.frozen);
	assert(framesBeforeRelease == before && fixture.socket.sent.length == before + 1);
	snapshot = jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task;
	assert(snapshot.tid == tid && !snapshot.paused && !snapshot.canKill);

	drainNextTicks();
}

@("WebSocket refuses Kill on a mapped Codex route once its shared server is killed")
unittest
{
	import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	auto project = TestDir("shared-codex-kill");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	auto agent = app.taskAgent(task).require();
	TaskSessionRunnerHost host = TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentNativeHistoryEnv: () => &app.runtimeState.nativeHistoryEnv,
		taskTypeCatalog: app.taskTypeCatalog,
		transitionTaskFrom: &app.taskLifecycle.transitionTask,
		recordChildTerminal: (int) => false,
	);
	configureControllableSessionHost(host, agent);
	host.publishTaskSnapshot = &app.taskList.broadcastTaskUpdate;
	host.pauseAvailabilityChanged = &app.taskList.broadcastTaskUpdate;
	host.shuttingDown = () => app.shuttingDown;
	auto runner = makeTestTaskSessionRunner(host);
	app.taskSessionRunner = runner;
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive);

	void delegate(int) confirmedExit;
	auto session = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
	runner.installControllableSession(tid, session, agent,
		NativeHistoryProfile(agent.driver, project.path), "");
	auto server = __traits(getMember, session, "server");
	assert(jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.canKill);

	// Killing the owner directly exercises server fanout without marking the
	// task killed through the WebSocket request handler.
	assert(server.kill());
	assert(runner.sessionForTask(tid) is session && session.canKill && !task.wasKilledByUser);
	assert(!jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.canKill);
	auto before = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task))));
	assert(fixture.socket.sent.length == before + 1);
	auto error = jsonParse!ErrorMessage(fixture.socket.sent[before]);
	assert(error.type == "error" && error.tid == tid && error.message == "This task does not support kill");
	assert(session.canKill && !task.wasKilledByUser);

	app.shuttingDown = true;
	confirmedExit(-9);
	drainNextTicksAndDueTimers();
	assert(runner.sessionForTask(tid) is null);
}

@("WebSocket refuses Kill after Claude reaps while startup stdout is still held")
unittest
{
	import cydo.agent.drivers.claude : claudeStartupRefusalAfterReapForTest;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;
	import std.file : write;
	import std.path : buildPath;

	auto project = TestDir("startup-reap-kill");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "claude";
	auto agent = app.taskAgent(task).require();
	auto release = buildPath(project.path, "release");
	auto session = claudeStartupRefusalAfterReapForTest(release);
	void releaseStdout()
	{
		app.shuttingDown = true;
		fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		write(release, "");
	}
	auto guard = HangGuard("Claude startup reap before Kill admission", &releaseStdout);
	scope (exit) guard.cancel();

	TaskSessionRunnerHost host = TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentNativeHistoryEnv: () => &app.runtimeState.nativeHistoryEnv,
		taskTypeCatalog: app.taskTypeCatalog,
	);
	configureControllableSessionHost(host, agent);
	host.publishTaskSnapshot = &app.taskList.broadcastTaskUpdate;
	host.shuttingDown = () => app.shuttingDown;
	host.stopJsonlWatch = (int) { guard.cancel(); };
	auto runner = makeTestTaskSessionRunner(host);
	app.taskSessionRunner = runner;
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive);
	runner.installControllableSession(tid, session, agent,
		NativeHistoryProfile(agent.driver, project.path), "");
	assert(jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.canKill);

	bool reapedBeforeEnding;
	string lastUpdate;
	string[] replies;
	auto process = __traits(getMember, session, "process");
	auto publishReap = process.onReaped;
	session.onReaped = {
		publishReap();
		onNextTick(socketManager, {
			reapedBeforeEnding = !task.ending && !exists(release) && session.inputClosed && !session.canKill;
			lastUpdate = fixture.socket.sent[$ - 1];
			auto before = fixture.socket.sent.length;
			app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task))));
			replies = fixture.socket.sent[before .. $];
			releaseStdout();
		});
	};
	socketManager.loop();
	guard.assertNotFired();

	assert(reapedBeforeEnding && runner.sessionForTask(tid) is null && !task.wasKilledByUser);
	auto snapshot = jsonParse!TaskUpdatedMessage(lastUpdate).task;
	assert(snapshot.tid == tid && snapshot.alive && !snapshot.ending && !snapshot.canKill);
	assert(replies.length == 1);
	auto error = jsonParse!ErrorMessage(replies[0]);
	assert(error.type == "error" && error.tid == tid && error.message == "This task does not support kill");
}

@("Mapped Antigravity input is closed at ACP reap before ending")
unittest
{
	import cydo.agent.drivers.agy : AgyAgent;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.launch.sandbox : resolveExecutablePath;
	import cydo.runtime.launch.types : NativeHistoryProfile, ProcessLaunch;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;
	import std.conv : octal;
	import std.file : setAttributes, write;
	import std.path : buildPath;

	auto project = TestDir("agy-startup-reap");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	auto agent = new AgyAgent;
	auto peer = buildPath(project.path, "acp-peer");
	auto release = buildPath(project.path, "release");
	// Exit after receiving initialize while a descendant keeps the pipes open.
	write(peer, "#!" ~ resolveExecutablePath("sh", null) ~ "\n" ~
		`IFS= read -r line || exit 1
exec 3<&0
(
  while [ ! -e release ]; do sleep 0.01; done
) <&3 &
exit 0
`);
	setAttributes(peer, octal!700);
	void releasePipes()
	{
		app.shuttingDown = true;
		fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		write(release, "");
	}
	auto guard = HangGuard("Antigravity ACP reap before ending", &releasePipes);
	scope (exit) guard.cancel();
	auto profile = NativeHistoryProfile(AgentDriver.agy, project.path);
	auto session = agent.createSession(tid, "", ProcessLaunch(
		nativeHistoryProfile: profile, core: ProcessSpec(cwd: project.path), executablePath: peer));

	TaskSessionRunnerHost host = TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentNativeHistoryEnv: () => &app.runtimeState.nativeHistoryEnv,
		taskTypeCatalog: app.taskTypeCatalog,
	);
	configureControllableSessionHost(host, agent);
	host.shuttingDown = () => app.shuttingDown;
	host.stopJsonlWatch = (int) { guard.cancel(); };
	bool wasWritable, observedReap, closedAtReap;
	TaskSessionRunner runner;
	host.publishTaskSnapshot = (int id) {
		if (id != tid || runner.sessionForTask(tid) !is session || task.ending)
			return;
		if (session.canKill)
			wasWritable = !session.inputClosed;
		else if (wasWritable)
		{
			observedReap = !exists(release);
			closedAtReap = session.inputClosed;
			releasePipes();
		}
	};
	runner = makeTestTaskSessionRunner(host);
	app.taskSessionRunner = runner;
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive);
	runner.installControllableSession(tid, session, agent, profile, "");
	socketManager.loop();
	guard.assertNotFired();

	assert(observedReap && runner.sessionForTask(tid) is null);
	assert(closedAtReap, "Mapped Antigravity input must be closed before ACP announces ending");
}

@("WebSocket Kill closes the private Codex fork source without settling its task")
unittest
{
	import cydo.agent.drivers.codex : CodexForkSourceOwner, makeUnattachedCodexSessionForTest;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.workflow.sessions.task_runner : CodexForkSourceOperation;

	auto project = TestDir("fork-source-kill");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	task.status = TaskStatus.waiting;
	app.persistence.setLifecycleStatus(tid, task.status, "");
	auto runner = new GatedSubmissionRunner(app, null, host: TaskSessionRunnerHost(
		pauseAvailabilityChanged: &app.taskList.broadcastTaskUpdate,
		broadcastHistoryOperations: (int) {},
	));
	app.taskSessionRunner = runner;
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid));

	void delegate(int) confirmedExit;
	auto source = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
	__traits(getMember, source, "startupOutstanding_") = true;
	auto operation = new CodexForkSourceOperation(ProcessLaunch.init);
	operation.attachOwner(new CodexForkSourceOwner(source, "source-thread"));
	string routeRefusal;
	operation.routeReady.except((Exception error) { routeRefusal = error.msg; }).ignoreResult();
	assert(source.alive && !source.inputClosed);
	runner.registerForkSourceOperation(tid, operation);
	auto snapshot = jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task;
	assert(snapshot.tid == tid && snapshot.status == "waiting" && !snapshot.alive && snapshot.canKill);

	auto before = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task))));
	drainNextTicks();
	assert(!fixture.socket.sent[before .. $].any!(
		frame => jsonParse!TestPublicationProbe(frame).type == "error"));
	assert(source.inputClosed && source.alive && !__traits(getMember, source, "server").dead);
	assert(routeRefusal == "Codex fork source owner closed before its route was ready");
	assert(!jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.canKill);
	before = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task))));
	drainNextTicks();
	assert(fixture.socket.sent.length == before + 1);
	auto error = jsonParse!ErrorMessage(fixture.socket.sent[before]);
	assert(error.type == "error" && error.tid == tid
		&& error.message == "This task does not support kill");
	assert(source.alive && runner.nativeHistorySourceOperationInProgress(tid));

	confirmedExit(0);
	drainNextTicksAndDueTimers();
	snapshot = jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task;
	assert(snapshot.status == "waiting" && !source.alive);
	assert(task.status == TaskStatus.waiting && app.persistence.loadTasks()[0].status == "waiting");
}

@("WebSocket Kill settles a dormant task whose configured agent is unavailable")
unittest
{
	foreach (paused; [false, true])
	{
		auto project = TestDir("paused-kill-removed-agent");
		auto fixture = new GatedSubmissionFixture(":memory:", project.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = &app.tasks[tid];
		task.status = TaskStatus.active;
		task.agentName = "removed-agent";
		task.agentSessionId = "interrupted-session";
		task.paused = paused;
		app.persistence.setTaskPaused(tid, paused);
		auto runner = new GatedSubmissionRunner(app, null, host: TaskSessionRunnerHost(
			snapshotTaskIds: () => [tid],
			publishTaskSnapshot: &app.taskList.broadcastTaskUpdate,
			persistTaskPaused: &app.persistence.setTaskPaused,
			transitionTaskFrom: &app.taskLifecycle.transitionTask,
			recordChildTerminal: (int id) => false,
		));
		app.taskSessionRunner = runner;
		task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid));
		runner.onLaunch = (int id) { assert(false, "A killed task must never launch"); };
		assert(!app.admitTaskAction(tid, TaskAction.stop).admitted);

		app.taskList.broadcastTaskUpdate(tid);
		auto snapshot = jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task;
		assert(snapshot.tid == tid && snapshot.paused == paused && !snapshot.alive && snapshot.canKill
			&& !snapshot.capabilities.stop);

		auto before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task))));
		// The lifecycle transition and the Kill handler both publish synchronously.
		assert(fixture.socket.sent.length == before + 1);
		auto persisted = app.persistence.loadTasks()[0];
		assert(!task.paused && !persisted.paused);
		assert(task.status == TaskStatus.failed && persisted.status == "failed");
		assert(task.resultText == "Killed by the user" && persisted.resultText == task.resultText);
		snapshot = jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task;
		assert(snapshot.status == "failed" && !snapshot.paused && !snapshot.canKill);

		runner.resumeInFlightTasks();
		drainNextTicks();
		assert(runner.sessionForTask(tid) is null && task.status == TaskStatus.failed);
	}
}

@("WebSocket Kill during mapped startup remains terminal when shutdown reaps a zero exit")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	auto project = TestDir("startup-kill-shutdown");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	auto session = fixture.session;
	session.reapedForTest = true; // Startup has a mapped session but no killable scope yet.
	auto agent = app.taskAgent(task).require();
	int[] terminalChildren;
	int recoverySelections;
	TaskSessionRunnerHost host = TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentNativeHistoryEnv: () => &app.runtimeState.nativeHistoryEnv,
		taskTypeCatalog: app.taskTypeCatalog,
		snapshotTaskIds: () => [tid],
		transitionTaskFrom: &app.taskLifecycle.transitionTask,
		recordChildTerminal: (int id) {
			terminalChildren ~= id;
			return true;
		},
		hasOutstandingWork: (int) { ++recoverySelections; return false; },
	);
	configureControllableSessionHost(host, agent);
	host.publishTaskSnapshot = &app.taskList.broadcastTaskUpdate;
	host.shuttingDown = () => app.shuttingDown;
	auto runner = makeTestTaskSessionRunner(host);
	app.taskSessionRunner = runner;
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive);
	runner.installControllableSession(tid, session, agent,
		NativeHistoryProfile(agent.driver, project.path), "");
	assert(runner.sessionForTask(tid) is session && !session.canKill && !session.inputClosed);

	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task))));
	drainNextTicks();
	assert(session.endMode == EndMode.terminate && session.closes == 1);
	assert(task.status == TaskStatus.active && terminalChildren.length == 0);
	assert(!jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.canKill);

	app.shuttingDown = true;
	task.processQueue.refuseWakesOnShutdown();
	runner.shutdownSessions();
	session.deliverServerExit(0);
	drainNextTicks();
	assert(task.status == TaskStatus.failed && app.persistence.loadTasks()[0].status == "failed");
	assert(terminalChildren == [tid]);

	app.shuttingDown = false;
	app.taskList.broadcastTaskUpdate(tid);
	assert(!jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.canKill);
	runner.resumeInFlightTasks();
	drainNextTicks();
	assert(recoverySelections == 0 && runner.sessionForTask(tid) is null
		&& task.status == TaskStatus.failed);
}

@("WebSocket Kill cancels an admitted queued wake")
unittest
{
	auto project = TestDir("queued-kill-admission");
	auto fixture = new GatedSubmissionFixture(":memory:", project.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = &app.tasks[tid];
	task.agentName = "test";
	task.status = TaskStatus.active;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		taskAgent: &app.taskAgent,
		shuttingDown: delegate bool() { assert(false, "Kill must cancel the wake before launch"); },
		publishTaskSnapshot: &app.taskList.broadcastTaskUpdate,
		pauseAvailabilityChanged: &app.schedulePauseAvailability,
		transitionTaskFrom: &app.taskLifecycle.transitionTask,
		recordChildTerminal: (int id) => false,
	));
	app.taskSessionRunner = runner;
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid));
	Exception rejection;
	runner.resumeTask(tid).except((Exception e) { rejection = e; }).ignoreResult();
	assert(task.processQueue.alivePending && runner.sessionForTask(tid) is null);
	app.taskList.broadcastTaskUpdate(tid);
	assert(jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task.canKill);

	auto before = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: tid, scope_: Nullable!KillScope(KillScope.task))));
	drainNextTicks();
	assert(cast(SessionSubmissionCancelled) rejection);
	assert(!fixture.socket.sent[before .. $].any!(
		frame => jsonParse!TestPublicationProbe(frame).type == "error"));
	auto snapshot = jsonParse!TaskUpdatedMessage(fixture.socket.sent[$ - 1]).task;
	assert(snapshot.status == "failed" && !snapshot.canKill && !snapshot.alive);
}

@("WebSocket Kill scope controls which tasks are stopped")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;

	foreach (requestedScope; [Nullable!KillScope.init, Nullable!KillScope(KillScope.task),
		Nullable!KillScope(KillScope.subtree)])
	{
		auto project = TestDir("ws-kill-scope");
		auto fixture = new GatedSubmissionFixture(":memory:", project.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto root = fixture.tid;
		auto child = app.persistence.createTask();
		app.tasks[child] = TaskData(child, "local", app.tasks[root].projectPath);
		app.tasks[child].parentTid = root;
		app.tasks[child].relationType = "subtask";
		const terminalRoot = !requestedScope.isNull && requestedScope.get == KillScope.subtree;
		auto rootStatus = terminalRoot ? TaskStatus.completed : TaskStatus.active;
		foreach (tid; [root, child])
		{
			auto task = &app.tasks[tid];
			task.status = tid == root ? rootStatus : TaskStatus.active;
			task.agentName = "test";
			task.taskType = "test";
			app.persistence.setLifecycleStatus(tid, task.status, "");
		}
		auto host = TaskSessionRunnerHost(
			getTask: (int tid) => tid in app.tasks,
			snapshotTaskIds: () => [root, child],
			currentConfig: () => &app.runtimeState.testConfig(),
			currentNativeHistoryEnv: () => &app.runtimeState.nativeHistoryEnv,
			taskTypeCatalog: app.taskTypeCatalog,
			taskAgent: &app.taskAgent,
			transitionTaskFrom: &app.taskLifecycle.transitionTask,
			hasPendingChildQuestion: &app.workflowTools.hasPendingChildQuestion,
			hasLiveBatchOwner: &app.workflowTools.hasLiveBatchOwner,
			recordChildTerminal: &app.workflowTools.recordChildTerminal,
		);
		auto agent = app.taskAgent(&app.tasks[child]).require();
		configureControllableSessionHost(host, agent);
		host.publishTaskSnapshot = &app.taskList.broadcastTaskUpdate;
		auto runner = makeTestTaskSessionRunner(host);
		app.taskSessionRunner = runner;
		foreach (tid; [root, child])
			app.tasks[tid].processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid));

		GatedSubmissionSession childSession;
		if (terminalRoot)
		{
			childSession = new GatedSubmissionSession;
			app.tasks[child].processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(child), ProcessState.Alive);
			runner.installControllableSession(child, childSession, new NoStopAgent,
				NativeHistoryProfile(agent.driver, project.path), "");
			assert(!app.currentTaskCapabilities(app.tasks[child]).stop);

			auto beforeSingle = fixture.socket.sent.length;
			app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: child,
				scope_: Nullable!KillScope(KillScope.task))));
			assert(fixture.socket.sent.length == beforeSingle + 1);
			auto refused = jsonParse!ErrorMessage(fixture.socket.sent[beforeSingle]);
			assert(refused.message == "This task does not support kill" && refused.tid == child);
			assert(childSession.stops == 0 && !app.tasks[child].treeKilled);

			app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: child,
				scope_: Nullable!KillScope(KillScope.subtree))));
			assert(childSession.stops == 0 && app.tasks[child].treeKilled);
			assert(runner.sessionForTask(child) is childSession && childSession.alive);
			assert(app.tasks[child].status == TaskStatus.active);
		}
		const before = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket, toJson(WsMessage(type: "kill", tid: root, scope_: requestedScope)));
		if (terminalRoot)
		{
			assert(childSession.stops == 1 && app.tasks[child].treeKilled);
			childSession.deliverServerExit(-9);
		}
		drainNextTicks();
		if (requestedScope.isNull)
		{
			assert(fixture.socket.sent.length == before + 1);
			auto error = jsonParse!ErrorMessage(fixture.socket.sent[before]);
			assert(error.type == "error" && error.tid == root && error.message == "Kill requires a scope");
			assert(app.tasks[root].status == TaskStatus.active && app.tasks[child].status == TaskStatus.active);
		}
		else
		{
			assert(!fixture.socket.sent[before .. $].any!(
				frame => jsonParse!TestPublicationProbe(frame).type == "error"));
			assert(app.tasks[root].status == (terminalRoot ? TaskStatus.completed : TaskStatus.failed));
			assert(app.tasks[child].status == (terminalRoot ? TaskStatus.failed : TaskStatus.active));
		}
	}
}

@("A failed accepted Copilot submission is cancelled and recovered once to the persisted draft")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	foreach (draft; ["", "already editing"])
	{
		auto scratch = TestDir("a");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		app.taskSessionRunner = new GatedSubmissionRunner(app, fixture.session, false,
			TaskSessionRunnerHost(
				touchAndPersistLastActive: &app.touchAndPersistLastActive,
				onTaskTurnCompletedAlive: tid => app.workflowTools.onTaskTurnCompletedAlive(tid),
			));
		auto task = fixture.tid in app.tasks;
		task.history.reset(Watermark.none());
		task.updateComposer(draft, "test");
		app.persistence.writeDraft(fixture.tid, draft);

		auto observer = new TestWebSocket;
		app.clientHub.add(observer);
		app.clientHub.subscribe(observer, fixture.tid, Nullable!HistoryOperations.init,
			app.tasks[fixture.tid].history.deliveryGeneration);
		scope (exit) {
			app.clientHub.remove(observer);
			observer.disconnect("test complete", DisconnectType.requested);
		}
		enum nonce = "blocked-browser-prompt";
		task.reserveAppServerAcceptedCorrelation(nonce, task.history.generation, true);
		app.historyPipeline.appendUnconfirmedUserMessage(fixture.tid,
			[ContentBlock("text", "blocked prompt")], null, null, nonce,
			null, nonce, true, copilot: true);
		observer.sent = null;
		fixture.submissionMessages = null;
		task.turns.accept(task.turns.claim(TurnPurpose.userWork));
		assert(task.turns.turnOpen && task.turns.busy);

		app.recoverFailedCopilotSubmission(fixture.tid, nonce);
		app.taskSessionRunner.settleUndeliveredTurn(fixture.tid);
		assert(!task.turns.turnOpen && !task.turns.busy);
		assert(task.status == TaskStatus.alive && task.needsAttention);
		const expected = draft.length ? draft ~ "\n\nblocked prompt" : "blocked prompt";
		assert(task.draft == expected && app.persistence.loadTasks()[0].draft == expected);
		assert(task.pendingSubmissions.length == 0);
		assert(observer.sent.length >= 1 && fixture.submissionMessages.length == 1);
		auto settlement = parseRawTaskEnvelope(fixture.submissionMessages[0]);
		auto consumed = jsonParse!UserMessageConsumedEvent(settlement.event);
		assert(consumed.uuid == nonce && consumed.correlation_id == nonce && consumed.consumed_as == "cancelled");
		const broadcast = jsonParse!DraftUpdatedMessage(observer.sent[0]);
		assert(broadcast.rev == task.draftRev && broadcast.text == expected);
		assertThrown!AssertError(app.recoverFailedCopilotSubmission(fixture.tid, nonce));
		assert(app.persistence.loadTasks()[0].draft == expected);
	}
}

@("A failed Copilot browser send followed by an RPC rejection leaves the task idle")
unittest { testQueuedCopilotSubmissionFailure(false); }

@("Copilot EOF while a browser receipt is pending still allows recovery of the accepted prompt")
unittest { testCopilotBrowserReceipt(CopilotBrowserReceiptCase.eof); }

@("Stopping Copilot while a browser receipt is pending still allows recovery of the accepted prompt")
unittest { testCopilotBrowserReceipt(CopilotBrowserReceiptCase.userStop); }

@("Resetting history before the Copilot reply continuation cancels the unaccepted browser prompt")
unittest { testCopilotBrowserReceipt(CopilotBrowserReceiptCase.resetBeforeReply); }

@("Resetting history after the Copilot reply and buffered terminal preserves exactly one draft recovery")
unittest { testCopilotBrowserReceipt(CopilotBrowserReceiptCase.resetAfterReply); }

@("A Copilot browser acceptance exception propagates and leaves confirmed exit deliverable")
unittest { testCopilotBrowserReceipt(CopilotBrowserReceiptCase.acceptanceException); }

@("The App accepts a Pi browser opener rewritten in the same stdout read")
unittest
{
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.agent.drivers.pi.rpc : classify, Prompt, RecordType;
	import cydo.agent.drivers.pi.session : FakePi;
	import cydo.protocol : translatedEventHead;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;
	import std.algorithm : countUntil, startsWith;
	import std.array : array;
	import std.string : lineSplitter;

	auto scratch = TestDir("pi-browser-acceptance");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "pi";
	task.status = TaskStatus.alive;
	auto agent = new PiAgent;
	app.runtimeState.testAgentsByName["pi"] = agent;
	AgentConfig config;
	config.driver = SetInfo!AgentDriver(AgentDriver.pi, true);
	app.runtimeState.testConfig.agents["pi"] = config;
	auto host = TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		taskTypeCatalog: app.taskTypeCatalog,
		currentConfig: () => &app.runtimeState.testConfig(),
		setAgentSessionId: &app.persistence.setAgentSessionId,
		transitionTaskFrom: &app.taskLifecycle.transitionTask,
		hasLiveBatchOwner: (int id) => false,
	);
	configureControllableSessionHost(host, agent);
	host.touchAndPersistLastActive = &app.touchAndPersistLastActive;
	host.shuttingDown = () => app.shuttingDown;
	string[] publications;
	host.broadcastTask = (int id, TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "cydo/task_diagnostic")
			publications ~= fixture.submissionMessages.length == 1 ? "after acceptance" : "before acceptance";
	};
	auto runner = makeTestTaskSessionRunner(host);
	app.taskSessionRunner = runner;
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive);

	auto peer = new FakePi(SessionConfig.init, buildPath(scratch.path, "new.jsonl"));
	runner.installControllableSession(tid, peer.session, agent, NativeHistoryProfile(AgentDriver.pi, scratch.path), "");
	peer.finishStartup();
	auto lines = import("pi/rpc-rewrite-started.ndjson").lineSplitter.array;
	auto prompt = jsonParse!Prompt(lines[0]);
	auto echo = lines.countUntil!(line => line.startsWith(`{"type":"message_start"`)
		&& classify(line).record.message.role == "user");
	assert(echo > 1);
	auto claim = task.turns.claim(TurnPurpose.userWork);
	SubmissionOutcome[] outcomes;
	app.sendTaskMessage(tid, peer.session, claim, [ContentBlock("text", prompt.message)],
		nonce: "pi-rewrite-opener", source: MessageSource.user, browserOriginated: true, submitter: fixture.socket)
		.then((SubmissionOutcome outcome) {
			outcomes ~= outcome;
		}).ignoreResult();
	drainNextTicks();
	assert(peer.command.type == "prompt" && peer.command.message == prompt.message,
		outcomes.length && outcomes[0].rejection ? outcomes[0].rejection.msg : "Pi prompt was not sent");
	peer.receiveBatch([FakePi.replyLine(peer.command, classify(lines[1]).record.data.json)] ~ lines[2 .. echo + 2],
		(index) {});
	drainNextTicks();

	assert(outcomes.length == 1 && outcomes[0].rejection is null,
		outcomes.length && outcomes[0].rejection ? outcomes[0].rejection.msg : "missing browser submission outcome");
	assert(claim.accepted && runner.sessionEnding(tid));
	assert(fixture.submissionMessages.length == 1 && fixture.submissionMessages[0].canFind(`"agent_acked":true`));
	assert(publications == ["after acceptance"]);
	app.shuttingDown = true;
	peer.exit(0);
}

@("A Copilot native echo retires the accepted browser prompt before the turn finishes")
unittest { testCopilotBrowserReceipt(CopilotBrowserReceiptCase.delivered); }

@("Confirmed Copilot exit retires an accepted browser prompt still awaiting its native echo")
unittest { testCopilotBrowserReceipt(CopilotBrowserReceiptCase.exitBeforeEcho); }

version (unittest) private enum CopilotBrowserReceiptCase
{
	eof, userStop, resetBeforeReply, resetAfterReply, acceptanceException, delivered, exitBeforeEcho,
}

version (unittest) private void testCopilotBrowserReceipt(CopilotBrowserReceiptCase scenario)
{
	import ae.net.asockets : onNextTick, socketManager;
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost;
	import std.algorithm : count;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.status = TaskStatus.alive;
	auto agent = new TestCopilotPromptAgent;
	app.runtimeState.testAgentsByName["test"] = agent;
	app.runtimeState.testConfig.agents["test"].driver = SetInfo!AgentDriver(AgentDriver.copilot, true);

	auto copilot = new TestCopilotEchoOrder(false);
	// The initial fixture request is not owned by the App.
	copilot.reject();
	drainNextTicksAndDueTimers();
	auto host = TaskSessionRunnerHost(
		getTask: (int id) => id in app.tasks,
		taskTypeCatalog: app.taskTypeCatalog,
		currentConfig: () => &app.runtimeState.testConfig(),
		setAgentSessionId: &app.persistence.setAgentSessionId,
		hasLiveBatchOwner: (int id) => false,
	);
	configureControllableSessionHost(host, agent);
	if (scenario == CopilotBrowserReceiptCase.delivered)
		host.broadcastTask = (int id, TranslatedEvent event) => app.historyPipeline.broadcastTask(id, event);
	host.touchAndPersistLastActive = &app.touchAndPersistLastActive;
	bool shuttingDown;
	host.shuttingDown = () => shuttingDown;
	host.pump = (int ignored) => true;
	auto runner = makeTestTaskSessionRunner(host);
	app.taskSessionRunner = runner;
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive);
	runner.installControllableSession(tid, copilot.session, agent,
		NativeHistoryProfile(AgentDriver.copilot, scratch.path), null);

	enum nonce = "ending-browser-prompt";
	enum draft = "already editing";
	enum prompt = "blocked prompt";
	enum recovered = draft ~ "\n\n" ~ prompt;
	task.updateComposer(draft, "test");
	app.persistence.writeDraft(tid, draft);
	const lastActive = task.lastActive;
	auto claim = task.turns.claim(TurnPurpose.userWork);
	SubmissionOutcome[] outcomes;
	auto acceptanceError = new Exception("App acceptance mutation failed");
	Exception rejected;
	void delegate(TaskData*) mutation;
	if (scenario == CopilotBrowserReceiptCase.acceptanceException)
		mutation = (TaskData*) { throw acceptanceError; };
	app.sendPreparedTaskMessage(tid, copilot.session, claim, [ContentBlock("text", prompt)],
		nonce: nonce, acceptedSubmissionMutation: mutation, source: MessageSource.user,
		browserOriginated: true, submitter: fixture.socket)
		.then((SubmissionOutcome outcome) {
			outcomes ~= outcome;
			runner.settleClaim(tid, claim, outcome);
		}, (Exception error) { rejected = error; }).ignoreResult();
	auto request = copilot.connection.takeRequest("session.send");
	if (scenario == CopilotBrowserReceiptCase.userStop)
	{
		WsMessage stop;
		stop.tid = tid;
		stop.scope_ = Nullable!KillScope(KillScope.task);
		app.sessionSteering.killTask(fixture.socket, stop);
		assert(task.wasKilledByUser);
	}

	void terminal()
	{
		copilot.event("session.error", "failed-first",
			`{"originatingMessageId":"blocked-id","message":"First prompt failed"}`);
	}

	// Buffer the terminal before the reply continuation in the recovery case.
	if (scenario == CopilotBrowserReceiptCase.resetAfterReply)
		terminal();
	auto reply = copilot.success();
	reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"blocked-id"}`);
	copilot.connection.respond(request, reply);

	if (scenario == CopilotBrowserReceiptCase.resetBeforeReply)
	{
		assert(outcomes.length == 0 && !claim.accepted);
		app.historyLineage.resetSubmissionLineage(tid, Watermark.none());
	}
	if (scenario == CopilotBrowserReceiptCase.delivered || scenario == CopilotBrowserReceiptCase.exitBeforeEcho)
	{
		drainNextTicksAndDueTimers();
		assert(rejected is null && outcomes.length == 1 && outcomes[0].rejection is null);
		assert(claim.accepted && task.pendingSubmissions.length == 1);
		assert(task.pendingSubmissions[0].browserCorrelation == nonce);
		assert(task.pendingSubmissions[0].text == prompt);

		if (scenario == CopilotBrowserReceiptCase.exitBeforeEcho)
		{
			shuttingDown = true;
			copilot.confirmedExit(0);
			drainNextTicksAndDueTimers();
			assert(runner.sessionForTask(tid) is null && task.turns.quiescent);
			assert(task.pendingSubmissions.length == 0);
			return;
		}

		const beforeEcho = fixture.submissionMessages.length;
		copilot.event("user.message", "native-browser-prompt",
			`{"content":"blocked prompt","messageId":"blocked-id"}`);
		drainNextTicksAndDueTimers();
		assert(fixture.submissionMessages.length == beforeEcho + 1);
		auto envelope = parseRawTaskEnvelope(fixture.submissionMessages[$ - 1]);
		auto echo = jsonParse!ItemStartedEvent(envelope.event);
		assert(echo.item_type == "user_message" && echo.uuid == "native-browser-prompt");
		assert(echo.browser_nonce == nonce && extractContentText(echo.content) == prompt);
		assert(task.pendingSubmissions.length == 0);
		assert(!task.hasAppServerAcceptedCorrelationForTest(nonce));

		copilot.idle("native-browser-prompt");
		drainNextTicksAndDueTimers();
		assert(task.hadTurnResult && task.turns.quiescent && copilot.session.nativeHistoryIdle);
		assert(task.pendingSubmissions.length == 0);
		assert(task.draft == draft && app.persistence.loadTasks()[0].draft == draft);
		assert(!fixture.publicationOrder.canFind("draft_updated"));
		return;
	}
	if (scenario != CopilotBrowserReceiptCase.resetAfterReply)
		terminal();
	if (scenario == CopilotBrowserReceiptCase.eof)
		copilot.connection.disconnect("stdout EOF", DisconnectType.graceful);

	bool outcomePendingAtReset;
	bool recoveredBeforeReset;
	if (scenario == CopilotBrowserReceiptCase.resetAfterReply)
		onNextTick(socketManager, {
			outcomePendingAtReset = outcomes.length == 0;
			recoveredBeforeReset = claim.accepted && task.draft == recovered
				&& task.pendingSubmissions.length == 0;
			app.historyLineage.resetSubmissionLineage(tid, Watermark.none());
		});

	if (scenario == CopilotBrowserReceiptCase.eof || scenario == CopilotBrowserReceiptCase.userStop)
	{
		assert(task.ending && runner.sessionEnding(tid));
		assert(runner.sessionForTask(tid) is copilot.session && copilot.session.alive);
		assert(outcomes.length == 0 && !claim.accepted);
	}
	drainNextTicksAndDueTimers();

	if (scenario == CopilotBrowserReceiptCase.acceptanceException)
	{
		assert(rejected is acceptanceError && outcomes.length == 0 && !claim.accepted);
		assert(!task.hasAppServerAcceptedCorrelationForTest(nonce));
		assert(task.pendingSubmissions.length == 0 && fixture.submissionMessages.length == 0);
		assert(task.draft == draft && app.persistence.loadTasks()[0].draft == draft);
		assert(!fixture.publicationOrder.canFind("draft_updated"));
		// The runner's shutdown path still requires the session's exit callback to detach it.
		shuttingDown = true;
		copilot.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(!copilot.session.alive);
		assert(runner.sessionForTask(tid) is null, "Confirmed exit did not reach the App session runner");
		return;
	}

	assert(rejected is null && outcomes.length == 1);
	if (scenario == CopilotBrowserReceiptCase.resetAfterReply)
	{
		assert(outcomePendingAtReset, "The App outcome has already run");
		assert(recoveredBeforeReset,
			"The reply must accept and recover the prompt before the lineage reset");
	}
	if (scenario != CopilotBrowserReceiptCase.resetBeforeReply)
	{
		assert(claim.accepted && outcomes[0].rejection is null);
		assert(task.draft == recovered && app.persistence.loadTasks()[0].draft == recovered);
		assert(fixture.publicationOrder.count("draft_updated") == 1);
		assert(task.pendingSubmissions.length == 0 && task.turns.quiescent);
		assert(!task.hasAppServerAcceptedCorrelationForTest(nonce));
		return;
	}
	assert(!claim.accepted);
	assert(cast(SubmissionHistoryCancelled) outcomes[0].rejection);
	assert(nonce !in task.recentNonces && !task.hasAppServerAcceptedCorrelationForTest(nonce));
	assert(task.pendingSubmissions.length == 0 && fixture.submissionMessages.length == 0);
	assert(task.draft == draft && app.persistence.loadTasks()[0].draft == draft);
	assert(!fixture.publicationOrder.canFind("draft_updated"));
	assert(task.turns.quiescent && !task.hadTurnResult && task.lastActive == lastActive);
}

@("A failed Copilot browser send followed by a pre-echo internal failure leaves the task idle")
unittest { testQueuedCopilotSubmissionFailure(true); }

@("Copilot rejection after the SDK reply returns an outbox item before settlement")
unittest
{
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : DraftUpdatedMessage;
	import std.typecons : nullable;

	foreach (warning; [false, true])
	{
		auto scratch = TestDir("copilot-outbox-rejection");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto task = fixture.tid in app.tasks;
		auto copilot = new TestCopilotEchoOrder(false);
		copilot.reject();
		drainNextTicksAndDueTimers();
		app.taskSessionRunner = new GatedSubmissionRunner(app, copilot.session, false,
			TaskSessionRunnerHost(
				touchAndPersistLastActive: &app.touchAndPersistLastActive,
				onTaskTurnCompletedAlive: &app.workflowTools.onTaskTurnCompletedAlive,
			));
		task.agentName = "test";
		app.runtimeState.testConfig.agents["test"].driver = SetInfo!AgentDriver(AgentDriver.copilot, true);
		app.runtimeState.testAgentsByName["test"] = new TestCopilotPromptAgent;

		enum item = "521faa1a-fcb0-46c7-b817-cf90fffc0ccd";
		app.handleWsMessage(fixture.socket, toJson(WsMessage(
			type: "seal_draft", tid: task.tid, item_id: item, text: "blocked prompt",
			base_rev: nullable(task.draftRev))));
		drainNextTicksAndDueTimers();
		auto reply = copilot.success();
		reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"blocked-id"}`);
		copilot.connection.respond(copilot.connection.takeRequest("session.send"), reply);
		drainNextTicksAndDueTimers();
		assert(task.sending.get.id == item && app.persistence.loadOutbox().length == 1);
		assert(fixture.submissionMessages.length == 0 && !task.draft.length);

		copilot.event(warning ? "session.warning" : "session.error", "failed",
			`{"warningType":"policy_blocked","originatingMessageId":"blocked-id","message":"Blocked"}`,
			warning);
		drainNextTicksAndDueTimers();
		assert(task.sending.isNull && app.persistence.loadOutbox().length == 0);
		assert(task.draft == "blocked prompt" && fixture.submissionMessages.length == 0);
		string[] operations;
		foreach (frame; fixture.socket.sent)
			if (jsonParse!TestPublicationProbe(frame).type == "draft_updated")
				operations ~= jsonParse!DraftUpdatedMessage(frame).op.json.idup;
		assert(operations == [`"seal"`, `"drain"`, `"return"`]);
	}
}

@("Invalidating a Copilot receipt settles once without recovering its later terminal as a draft")
unittest { testQueuedCopilotSubmissionFailure(false, true); }

version (unittest) private void testQueuedCopilotSubmissionFailure(bool internalSuccessor,
	bool invalidateReceipt = false)
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto copilot = new TestCopilotEchoOrder(false);
	// Retire the helper's initial request so the app owns the browser receipt.
	copilot.reject();
	drainNextTicksAndDueTimers();
	app.taskSessionRunner = new GatedSubmissionRunner(app, copilot.session, false,
		TaskSessionRunnerHost(
			touchAndPersistLastActive: &app.touchAndPersistLastActive,
			onTaskTurnCompletedAlive: tid => app.workflowTools.onTaskTurnCompletedAlive(tid),
		));
	auto task = tid in app.tasks;
	task.agentName = "test";
	app.runtimeState.testConfig.agents["test"].driver = SetInfo!AgentDriver(AgentDriver.copilot, true);
	app.runtimeState.testAgentsByName["test"] = new TestCopilotPromptAgent;

	enum nonce = "blocked";
	enum prompt = "blocked prompt";
	auto browserClaim = task.turns.claim(TurnPurpose.userWork);
	app.sendPreparedTaskMessage(tid, copilot.session, browserClaim, [ContentBlock("text", prompt)],
		nonce: nonce, source: MessageSource.user, browserOriginated: true)
		.then((SubmissionOutcome outcome) {
			app.taskSessionRunner.settleClaim(tid, browserClaim, outcome);
		}).ignoreResult();
	auto first = copilot.connection.takeRequest("session.send");
	auto reply = copilot.success();
	reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"blocked-id"}`);
	copilot.connection.respond(first, reply);
	drainNextTicksAndDueTimers();
	assert(browserClaim.accepted && task.pendingSubmissions.length == 1);
	assert(task.pendingSubmissions[0].browserCorrelation == nonce);
	assert(task.pendingSubmissions[0].text == prompt);

	if (invalidateReceipt)
	{
		size_t settlements;
		auto settleTurn = copilot.session.onUndeliveredTurn;
		copilot.session.onUndeliveredTurn = () {
			++settlements;
			settleTurn();
		};
		app.historyLineage.resetSubmissionLineage(tid, Watermark.none());
		drainNextTicksAndDueTimers();
		assert(settlements == 1 && task.turns.quiescent && !task.draft.length);
		assert(task.pendingSubmissions.length == 0);
		assert(!copilot.session.nativeUndoScopeBound);
		copilot.event("session.error", "failed-first",
			`{"originatingMessageId":"blocked-id","message":"First prompt failed"}`);
		drainNextTicksAndDueTimers();
		assert(settlements == 1 && task.turns.quiescent && !task.draft.length);
		assert(task.pendingSubmissions.length == 0);
		assert(!app.persistence.loadTasks()[0].draft.length && copilot.session.nativeHistoryIdle);
		return;
	}

	auto claim = task.turns.claim(internalSuccessor ? TurnPurpose.mainWork : TurnPurpose.userWork);
	bool successorSettled;
	Exception successorError;
	app.sendPreparedTaskMessage(tid, copilot.session, claim, [ContentBlock("text", "second prompt")],
		nonce: internalSuccessor ? null : "second",
		source: internalSuccessor ? MessageSource.harness : MessageSource.user,
		browserOriginated: !internalSuccessor)
		.then((SubmissionOutcome outcome) {
			successorSettled = true;
			successorError = outcome.rejection;
			app.taskSessionRunner.settleClaim(tid, claim, outcome);
		}).ignoreResult();

	copilot.event("session.error", "failed-first",
		`{"originatingMessageId":"blocked-id","message":"First prompt failed"}`);
	drainNextTicksAndDueTimers();
	assert(task.draft == prompt && task.pendingSubmissions.length == 0);
	assert(task.turns.turnOpen && !task.hadTurnResult && !successorSettled);

	auto second = copilot.connection.takeRequest("session.send");
	assert(task.turns.turnOpen && !task.hadTurnResult && !successorSettled);
	if (internalSuccessor)
	{
		reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"second-id"}`);
		copilot.connection.respond(second, reply);
		drainNextTicksAndDueTimers();
		assert(task.turns.turnOpen && !task.hadTurnResult && !successorSettled,
			"The internal send still needs a native echo or a terminal failure");
		copilot.event("session.error", "failed-second",
			`{"originatingMessageId":"second-id","message":"Second prompt rejected"}`);
	}
	else
	{
		auto rejected = copilot.success();
		rejected.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "Second prompt rejected");
		copilot.connection.respond(second, rejected);
	}
	drainNextTicksAndDueTimers();
	assert(successorSettled && successorError !is null && successorError.msg == "Second prompt rejected");
	assert(copilot.session.nativeHistoryIdle);
	assert(task.pendingSubmissions.length == 0);
	assert(task.draft == prompt && app.persistence.loadTasks()[0].draft == prompt);
	assert(task.turns.quiescent, "The task is still busy after both Copilot sends failed");
}
@("Task state includes cached status only while processing")
unittest
{
	auto scratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	enum tid = 1;
	app.tasks[tid] = TaskData(tid, "local", scratch.path);
	auto task = tid in app.tasks;
	task.setLastSessionStatus(`{"type":"session/status","status":"compacting"}`, 1234);
	assert(task.hasLastSessionStatus && !task.processing);
	import std.json : parseJSON;
	auto state = parseJSON(toJson(app.taskState(tid)));
	assert(state["session_status"].isNull && state["session_status_ts"].isNull);
	assert(task.turns.observeTurn());
	state = parseJSON(toJson(app.taskState(tid)));
	assert(state["session_status"]["type"].str == "session/status");
	assert(state["session_status"]["status"].str == "compacting");
	assert(state["session_status_ts"].integer == 1234);
}

@("Task state publishes permission mode while idle")
unittest
{
	auto scratch = TestDir("idle-permission-mode");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	assert(!app.tasks[tid].processing);

	import std.json : parseJSON;
	auto state = parseJSON(toJson(app.taskState(tid)));
	assert(state["permission_mode"].isNull);

	app.historyPipeline.broadcastTask(tid,
		TranslatedEvent(`{"type":"session/status","status":null,"permission_mode":"acceptEdits"}`, null));
	state = parseJSON(toJson(app.taskState(tid)));
	assert(state["session_status"].isNull && state["session_status_ts"].isNull);
	assert(state["permission_mode"].str == "acceptEdits");
}

@("Attention WebSocket sends only its snapshot and task attention updates")
unittest
{
	import cydo.protocol : AttentionSnapshotMessage, TaskAttentionMessage;
	import cydo.protocol : TaskHistoryEndMessage, TitleUpdateMessage;
	import cydo.web.transport : WebSocketFeed;

	auto projectScratch = TestDir("a");
	auto fixture = new GatedSubmissionFixture(":memory:", projectScratch.path);
	scope (exit) fixture.socket.disconnect("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.tasks[tid].needsAttention = true;
	app.tasks[tid + 1] = TaskData(tid + 1, "local", projectScratch.path);
	app.tasks[tid + 2] = TaskData(tid + 2, "local", projectScratch.path);
	app.tasks[tid + 2].needsAttention = true;

	auto peer = new TestWebSocket;
	peer.handleDisconnect = (string reason, DisconnectType type) {
		app.onWebSocketDisconnected(peer, reason, type);
	};
	app.onWebSocketAccepted(peer, "frontend-test", WebSocketFeed.attention);

	assert(peer.sent.length == 1);
	auto snapshot = jsonParse!AttentionSnapshotMessage(peer.sent[0]);
	assert(snapshot.type == "attention_snapshot");
	assert(snapshot.tids.dup.sort().release == [tid, tid + 2]);

	auto normalFrameCount = fixture.socket.sent.length;
	app.broadcastTitleUpdate(tid, "Updated title");
	auto history = toJson(TaskHistoryEndMessage("task_history_end", tid));
	app.clientHub.sendToSubscribed(tid, Data(history.representation));
	assert(fixture.socket.sent.length == normalFrameCount + 2);
	assert(jsonParse!TitleUpdateMessage(fixture.socket.sent[normalFrameCount]).type == "title_update");
	assert(fixture.socket.sent[$ - 1] == history);
	assert(peer.sent.length == 1);

	app.tasks[tid].title = "Updated title";
	app.tasks[tid].notificationBody = "Ready for review";
	app.taskList.broadcastTaskUpdate(tid);
	assert(peer.sent.length == 2);
	auto update = jsonParse!TaskAttentionMessage(peer.sent[1]);
	assert(update.type == "task_attention" && update.tid == tid && update.needsAttention);
	assert(update.title == "Updated title" && update.notificationBody == "Ready for review");

	app.tasks[tid].needsAttention = false;
	app.taskList.broadcastTaskUpdate(tid);
	assert(peer.sent.length == 3);
	auto cleared = jsonParse!TaskAttentionMessage(peer.sent[2]);
	assert(cleared.type == "task_attention" && cleared.tid == tid && !cleared.needsAttention);

	peer.disconnect("test complete", DisconnectType.requested);
	app.taskList.broadcastTaskUpdate(tid);
	assert(peer.sent.length == 3);
}

@("Omitting set_draft content clears the composer")
unittest
{
	auto scratch = TestDir("draft-clear");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	app.handleWsMessage(fixture.socket, format!`{"type":"set_draft","tid":%d,"base_rev":0,"content":"keep editing"}`(tid));
	app.handleWsMessage(fixture.socket, format!`{"type":"set_draft","tid":%d,"base_rev":1}`(tid));

	auto row = app.persistence.loadTasks()[0];
	assert(row.draftRev == 2 && row.draft == "");
	assert(app.tasks[tid].draftRev == 2 && app.tasks[tid].draft == "");
}

@("Startup returns every persisted item to the composer before any task resumes")
unittest
{
	import std.algorithm : find;

	auto scratch = TestDir("outbox-startup");
	auto fixture = new GatedSubmissionFixture(buildPath(scratch.path, "tasks.sqlite"), scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;

	int[] tids;
	foreach (index, status; ["pending", "pending", "waiting", "alive"])
	{
		auto tid = app.persistence.createTask("local", scratch.path, "test");
		tids ~= tid;
		app.persistence.setStatus(tid, status);
		if (index == 1)
			app.persistence.setArchived(tid, true);
		if (index == 2)
		{
			app.persistence.setTaskPaused(tid, true);
			app.persistence.setAgentSessionId(tid, "unaccepted-legacy-session");
		}
		if (status == "alive")
		{
			app.persistence.recordFirstSubmission(tid, "accepted");
			app.persistence.setAgentSessionId(tid, "startup-test-session");
		}
		app.persistence.writeDraft(tid, "composer");
		app.persistence.insertOutboxItem(tid, format!"first-%d"(tid), "a");
		auto seq = app.persistence.insertOutboxItem(tid, format!"second-%d"(tid), "b");
		app.persistence.addDraftImage(tid, "photo", "photo.png", "image/png", [1]);
		app.persistence.sealDraftImage(tid, "photo", seq);
	}

	app.tasks = null;
	auto runner = new GatedSubmissionRunner(app, fixture.session, true, TaskSessionRunnerHost(
		snapshotTaskIds: () => tids,
		isSingletonTask: (const TaskData*) => false,
	));
	app.taskSessionRunner = runner;
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		loadTaskDeps: &app.persistence.loadTaskDeps,
		loadQuestions: &app.persistence.loadQuestions,
	));
	int[] resumed;
	runner.onLaunch = (int tid) {
		resumed ~= tid;
		assert(app.persistence.loadOutbox().length == 0);
		foreach (loadedTid; tids)
		{
			auto task = &app.tasks[loadedTid];
			assert(task.draft == "a\n\nb\n\ncomposer" && task.draftRev == 2);
			assert(task.outbox.length == 0 && task.draftImages.length == 1);
			assert(task.draftImages[0].id == "photo");
			auto diagnostic = parseJSON(task.history.lastEventContents())["event"];
			assert(diagnostic["subject"].str == "Message returned to the composer");
			assert(diagnostic["body"].str == "The server restarted before the message was sent");
		}
	};

	fixture.socket.sent = null;
	import cydo.server.outbox : restorePersistedTasks;
	restorePersistedTasks(&app.loadPersistedTasks, {
		assert(fixture.socket.sent.length == 0);
		assert(resumed.length == 0);
	}, () => app.resumeInFlightTasks(false));
	drainNextTicks();
	assert(resumed == [tids[$ - 1]]);
	auto normalized = &app.tasks[tids[2]];
	assert(normalized.status == TaskStatus.pending && normalized.agentSessionId.length == 0);
	auto row = app.persistence.loadTasks().find!(row => row.tid == normalized.tid)[0];
	assert(row.status == "pending" && row.agentSessionId.length == 0);
	foreach (tid; tids[0 .. $ - 1])
	{
		assert(!app.tasks[tid].processQueue.alivePending);
		assert(runner.sessionForTask(tid) is null);
	}
}

@("Incoming acceptance delivers one wait cancellation and its acceptance leaves a new wait armed")
unittest
{
	import std.algorithm : canFind;
	import cydo.domain.tasks.model : ConditionWaitSpec, PendingContinuation;
	import cydo.workflow.sessions.condition_waits : ConditionWaits;

	auto scratch = TestDir("waituntil-acceptance");
	auto f = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) f.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	f.configureInitialSubmission(scratch.path);
	auto td = &f.app.tasks[f.tid];
	td.status = TaskStatus.active;
	(cast(GatedSubmissionRunner) f.app.taskSessionRunner).host_.conditionWaits = delegate ConditionWaits() {
		assert(false, "Acceptance rendered the pending cancellation again");
	};
	td.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.waitUntil,
		null, null, null, ConditionWaitSpec("old marker", "exit 1", 60), "The incoming message ended the wait.");

	auto claim = f.app.taskSessionRunner.claimTurn(f.tid, TurnPurpose.mainWork);
	f.app.sendPreparedTaskMessage(f.tid, f.session, claim, [ContentBlock("text", "incoming")]).ignoreResult();
	drainNextTicks();
	assert(f.session.sendCalls == 1 && f.submissionMessages.length == 0);
	assert(td.acceptedSubmissionCount == 0);
	f.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(td.pendingContinuation is null);
	assert(f.session.sendCalls == 2 && f.submissionMessages.length == 1);
	assert(f.session.contents[0][0].text == "incoming");
	assert(f.session.contents[1][0].text.canFind("[SYSTEM: Wait ended]"));
	assert(f.session.contents[1][0].text.canFind("The incoming message ended the wait."));
	auto next = new PendingContinuation(PendingContinuation.Kind.waitUntil,
		null, null, null, ConditionWaitSpec("new marker", "exit 1", 60));
	td.pendingContinuation = next;
	f.session.accept(1, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(td.pendingContinuation is next);
	assert(f.session.sendCalls == 2 && td.acceptedSubmissionCount == 2);
}

@("Archive treats a wait pending at process reap as running")
unittest
{
	import cydo.domain.tasks.model : PendingContinuation;

	auto scratch = TestDir("waituntil-archive");
	auto f = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) f.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	f.session.deliverServerExit(0);
	assert(!f.app.taskAlive(f.tid));
	auto task = &f.app.tasks[f.tid];
	task.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.waitUntil);
	ArchiveTaskSnapshot snapshot;
	assert(f.app.tryGetArchiveTask(f.tid, snapshot) && snapshot.running);
	assert(f.app.snapshotArchiveTasks()[f.tid].running);
}

@("Browser submissions preserve a sleeping wait until the launched agent confirms")
unittest
{
	import std.algorithm : canFind;
	import cydo.workflow.sessions.task_runner : DeferredExitTestSession, SleepingExitFixture;

	foreach (outcome; ["launch refusal", "render failure", "first write refusal", "local enqueue then exit", "native confirmation", "app-server confirmation"])
	{
		auto scratch = TestDir("browser-confirmed-wake");
		auto f = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) f.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		f.configureInitialSubmission(scratch.path);
		auto sleeper = new SleepingExitFixture(scratch.path);
		assert(f.tid == sleeper.task.tid);
		auto td = &f.app.tasks[f.tid];
		td.status = TaskStatus.sleeping;
		td.agentName = "claude";
		td.taskType = sleeper.task.taskType;
		td.agentSessionId = sleeper.task.agentSessionId;
		td.processQueue = sleeper.task.processQueue;
		td.conditionWait = sleeper.task.conditionWait;
		sleeper.session.tasks = f.app.tasks;
		f.app.persistence = sleeper.database;
		f.app.taskLifecycle.onSleepEnded = &sleeper.waits.onSleepEnded;
		f.app.taskSessionRunner = sleeper.runner;
		f.app.taskTypeCatalog = sleeper.runner.host_.taskTypeCatalog;
		sleeper.waits.schedule(f.tid);
		sleeper.assertIntact();
		scope (exit) sleeper.waits.suspend(f.tid);

		string submittedUuid;
		int writes;
		auto receipt = new Promise!AgentSubmissionReceipt;
		sleeper.agent.configureSession = (DeferredExitTestSession target) {
			target.submit = (const(ContentBlock)[] content, string uuid) {
				assert(content.length == 1 && content[0].text == "browser submission");
				++writes;
				submittedUuid = uuid;
				return receipt;
			};
		};
		sleeper.renderFails = outcome == "render failure";
		if (outcome == "launch refusal")
			sleeper.agent.createFailure = "Agent launcher is unavailable";
		enum nonce = "76df47fb-6dd1-4709-93be-f0a5510ba557";
		bool mutationRan;
		const appServer = outcome == "app-server confirmation";
		if (appServer)
		{
			auto claim = sleeper.runner.claimTurn(f.tid, TurnPurpose.mainWork);
			sleeper.runner.wakeSession(f.tid, target =>
				f.app.sendPreparedTaskMessage(f.tid, target, claim, [ContentBlock("text", "browser submission")],
					acceptedSubmissionMutation: (TaskData* accepted) {
						assert(accepted.status == TaskStatus.active && accepted.conditionWait.isNull);
						assert(sleeper.database.loadConditionWaits().length == 0);
						mutationRan = true;
					}).then((SubmissionOutcome submission) {
						assert(submission.rejection is null);
						sleeper.runner.settleClaim(f.tid, claim, submission);
					})).ignoreResult();
			drainNextTicks();
		}
		else
			submitBrowserTestMessage(f, nonce);

		void assertRejected(string reason)
		{
			assert(submissionRejectionCount(f.socket.sent) == 1);
			assert(f.socket.sent.any!((line) {
				auto refusal = jsonParse!SubmissionRejectionProbe(line);
				return refusal.type == "cydo/submission_rejected" && refusal.correlation_id == nonce
					&& refusal.reason.canFind(reason);
			}));
		}
		if (outcome == "launch refusal" || outcome == "render failure")
		{
			assertRejected(sleeper.renderFails ? "undefined wake variable" : sleeper.agent.createFailure);
			sleeper.assertIntact();
			assert(sleeper.agent.createCalls == (sleeper.renderFails ? 0 : 1));
			assert(sleeper.runner.sessionForTask(f.tid) is null && writes == 0);
			assert(sleeper.notices.length == 0);
			continue;
		}

		sleeper.assertIntact(false);
		assert(sleeper.agent.createCalls == 1 && writes == 1 && submittedUuid.length > 0);
		auto target = sleeper.agent.sessions[0];
		if (appServer)
		{
			assert(!mutationRan && td.status == TaskStatus.sleeping);
			receipt.fulfill(AgentSubmissionReceipt.appServerAccepted);
			drainNextTicks();
			assert(mutationRan && td.acceptedSubmissionCount == 1);
			assert(sleeper.notices == ["cancelled_by_message marker previous output"]);
			continue;
		}
		if (outcome == "first write refusal")
		{
			receipt.reject(new Exception("first write rejected"));
			drainNextTicks();
			assertRejected("first write rejected");
			assert(td.processQueue.deadPending);
		}
		else
		{
			receipt.fulfill(AgentSubmissionReceipt.localEnqueued);
			drainNextTicks();
			assert(td.acceptedSubmissionCount == 1);
			sleeper.assertIntact(false);
			assert(sleeper.notices.length == 0);
			if (outcome == "native confirmation")
			{
				f.app.planHistoryBroadcast(f.tid,
					f.session.nativeUserEcho("browser submission", null, submittedUuid));
				drainNextTicks();
				assert(td.status == TaskStatus.active && sleeper.database.loadConditionWaits().length == 0);
				assert(sleeper.notices == ["cancelled_by_message marker previous output"]);
				continue;
			}
			target.failureAtExit = "Launcher could not execute";
		}
		target.exit(outcome == "first write refusal" ? 0 : 127);
		drainNextTicks();
		sleeper.assertIntact();
		assert(sleeper.runner.sessionForTask(f.tid) is null && sleeper.notices.length == 0);
	}
}

@("A child finishing with its wake echo holds settlement until its cancellation notice")
unittest
{
	import std.algorithm : canFind;
	import cydo.protocol : TurnResultEvent;
	import cydo.workflow.sessions.task_runner : DeferredExitTestSession, SleepingExitFixture;

	enum NoticeDelivery { accepted, unwritable, rejected }
	foreach (delivery; [NoticeDelivery.accepted, NoticeDelivery.unwritable, NoticeDelivery.rejected])
	{
		auto scratch = TestDir("browser-confirmed-wake");
		auto f = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) f.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		f.configureInitialSubmission(scratch.path);
		auto sleeper = new SleepingExitFixture(scratch.path);
		assert(f.tid == sleeper.task.tid);
		auto td = &f.app.tasks[f.tid];
		td.status = TaskStatus.sleeping;
		td.agentName = "claude";
		td.taskType = sleeper.task.taskType;
		td.agentSessionId = sleeper.task.agentSessionId;
		td.processQueue = sleeper.task.processQueue;
		td.conditionWait = sleeper.task.conditionWait;
		sleeper.session.tasks = f.app.tasks;
		td.relationType = "subtask";
		sleeper.forwardNotice = &f.app.sessionSteering.queueWaitEndedNotice;
		sleeper.runner.host_.startJsonlWatch = (int) {};
		sleeper.runner.host_.broadcastHistoryOperations = (int) {};
		sleeper.runner.host_.finalizeCompletedSubTask = (id) {
			sleeper.lifecycle.transitionTask(id, TaskStatus.active, TaskStatus.completed);
			return sleeper.runner.host_.recordChildTerminal(id);
		};
		f.app.persistence = sleeper.database;
		f.app.taskLifecycle.onSleepEnded = &sleeper.waits.onSleepEnded;
		f.app.taskSessionRunner = sleeper.runner;
		f.app.taskTypeCatalog = sleeper.runner.host_.taskTypeCatalog;
		sleeper.waits.schedule(f.tid);
		sleeper.assertIntact();
		scope (exit) sleeper.waits.suspend(f.tid);


		string submittedUuid;
		string[] writes;
		auto receipt = new Promise!AgentSubmissionReceipt;
		auto noticeReceipt = new Promise!AgentSubmissionReceipt;
		sleeper.agent.configureSession = (DeferredExitTestSession target) {
			target.submit = (const(ContentBlock)[] content, string uuid) {
				assert(content.length == 1);
				writes ~= content[0].text;
				if (writes.length > 1)
					return noticeReceipt;
				submittedUuid = uuid;
				return receipt;
			};
		};
		enum nonce = "76df47fb-6dd1-4709-93be-f0a5510ba557";
		enum notice = "cancelled_by_message marker previous output";
		submitBrowserTestMessage(f, nonce);
		assert(writes == ["browser submission"] && submittedUuid.length > 0);
		auto target = sleeper.agent.sessions[0];
		receipt.fulfill(AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		sleeper.assertIntact(false);

		void result()
		{
			target.emit(TranslatedEvent(toJson(TurnResultEvent(subtype: "success", result: "done")), null));
		}
		f.app.planHistoryBroadcast(f.tid, f.session.nativeUserEcho("browser submission", null, submittedUuid));
		result();
		assert(writes.length == 1 && td.status == TaskStatus.active);
		assert(!td.processQueue.deadPending && td.turns.submissionPending);
		assert(sleeper.notices == [notice] && sleeper.database.loadConditionWaits().length == 0);

		if (delivery == NoticeDelivery.unwritable)
			sleeper.runner.requestDead(f.tid).ignoreResult();
		drainNextTicks();
		if (delivery == NoticeDelivery.unwritable)
			assert(writes.length == 1);
		else
		{
			assert(writes.length == 2 && writes[1].canFind("[SYSTEM: Wait ended]") && writes[1].canFind(notice));
			assert(td.turns.submissionPending);
			assert(!td.processQueue.deadPending && sleeper.terminalResults.length == 0);
			if (delivery == NoticeDelivery.accepted)
				noticeReceipt.fulfill(AgentSubmissionReceipt.localEnqueued);
			else
				noticeReceipt.reject(new Exception("Wait notice write rejected"));
			drainNextTicks();
		}
		if (delivery == NoticeDelivery.accepted)
		{
			assert(!td.processQueue.deadPending && sleeper.terminalResults.length == 0);
			result();
		}
		else
		{
			assert(!td.turns.submissionPending);
			assert(f.socket.sent.any!(frame =>
				frame.canFind("Wait ended, but the notice could not be delivered") && frame.canFind(notice)));
		}
		assert(td.processQueue.deadPending);
		td.naggedYieldGates.mark(YieldGate.outputs);
		td.naggedYieldGates.mark(YieldGate.worktreeBranch);
		td.naggedYieldGates.mark(YieldGate.diskCleanup);
		target.exit(0);
		drainNextTicks();
		assert(td.status == TaskStatus.completed && sleeper.terminalResults == ["done"]);
	}
}
