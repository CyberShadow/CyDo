module cydo.workflow.tools.task_mutations_test;

import cydo.domain.tasks.model : OwnHistoryLease, TurnLedger;

version (unittest) import cydo.agent.resolver : testTaskAgent;

version (unittest):

import cydo.runtime.config : ModelSpec;

import cydo.runtime.launch.types : MemoryKill;
import cydo.foundation.testing : TestDir;
import core.lifetime : move;
import std.file : readText;
import std.typecons : Nullable;
import ae.net.asockets : onNextTick;
import ae.sys.data : Data;
import cydo.foundation.json : jsonParse, toJson;
import ae.utils.promise : Promise, resolve;
import cydo.agent.contract : SessionConfig;
import cydo.workflow.sessions.task_runner : TaskAction, TaskActionDecision;
import cydo.workflow.sessions.task_runner : HistoryOperationLaunchContext;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.session : ImageInputCapability, unsupportedImageInput, InputState, AgentSession, ResourceSessionCallbacks, EndingCause, EndMode, SessionEnding, SessionSubmissionCancelled, SubmissionOutcome;
import cydo.domain.storage.persistence : Durability, Persistence;
import cydo.domain.tasks.model : TaskData, TaskProcessQueue, TaskWakeWrite, watermarkFromPath;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.protocol : CydoMeta, TaskReloadReason, TaskCreatedMessage, TaskStatus, UndoPreviewMessage, UndoResultMessage, WsMessage, WsRequestType;
import cydo.protocol : ContentBlock, TranslatedEvent;
import cydo.domain.tasks.history_operations : NativeSessionState;
import cydo.workflow.history.jsonl_store : HistoryForkDestination;
import cydo.agent.contract : HistoryAccess, TaskHistoryResolution;
import cydo.runtime.launch.types : ProcessLaunch;
import cydo.workflow.tasks.mutations : MutationTestRunner, makeTestTaskMutationService, TaskMutationServiceHost;

unittest
{
	import std.algorithm : canFind;
	import std.conv : to;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.process : thisProcessID;
	import std.typecons : Nullable;

	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.process : ExecFailure;
	import cydo.agent.session : AgentSubmissionReceipt, BackgroundWork, MessageSource,
		SessionSubmissionCancelled;
	import cydo.domain.storage.persistence : PersistedBatch, QuestionRecord, QuestionState;
	import cydo.domain.task_types.catalog : TaskTypeCatalog;
	import cydo.domain.tasks.model : TurnClaim;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TranslatedEvent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : TaskSessionRunner, TaskSessionRunnerHost;
	import cydo.workflow.tools.backend : makeTestWorkflowToolsBackend, WorkflowToolsHost;

	static class DeferredSession : AgentSession
	{
		mixin ResourceSessionCallbacks;

		import cydo.agent.session : ModelChange;

		Promise!ModelSpec setModel(ModelChange change) { assert(false, "Live model changes are unsupported"); }
		int stops;
		int closes;
		void delegate(int) exitCallback;

		void finish(int status)
		{
			if (ending_.begin(EndingCause.exited))
				ending_.notify("test exit");
			exitCallback(status);
		}

		Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[], string, bool,
			string, MessageSource) { assert(false, "unexpected submission"); }
		void invalidatePendingSubmittedMessages() {}
		@property ImageInputCapability imageInputCapability() { return ImageInputCapability.refused(unsupportedImageInput); }
		void interrupt() {}

		bool kill() { ++stops; return true; }
		EndMode endMode;
		void end(EndMode mode)
		{
			endMode = mode;
			++closes;
			if (ending_.begin(EndingCause.requested))
				ending_.notify("test end");
		}
		SessionEnding ending_;
		@property bool frozen() const { return false; }
		@property void onHeldReaped(void delegate() callback) {}
		@property void onReaped(void delegate() callback) {}
		@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }
		@property bool canKill() const { return false; }
		@property string pauseUnavailable() const { return "Agent scope unavailable"; }
		void setFrozen(bool frozen) { assert(0, "Test session has no freezer"); }

		void signalScopeKill() {}
		@property string killScope() const { return "test process"; }
		@property void onNativeSessionStarted(void delegate(string)) {}
		@property void onOutput(void delegate(TranslatedEvent)) {}
		@property bool startupSettled() { return true; }
	@property string startupFailure() { return null; }
		@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
		@property void onNativeSessionPersisted(void delegate(string)) {}
		@property Nullable!MemoryKill memoryKill() { return Nullable!MemoryKill.init; }
		@property Nullable!ExecFailure execFailure() { return Nullable!ExecFailure.init; }
		@property void onStderr(void delegate(string)) {}
		@property void onExit(void delegate(int) callback) { exitCallback = callback; }
		@property void onToolCallsAbandoned(void delegate() callback) {}
		@property bool toolCallsSurviveStdinClose() { return false; }
		@property bool inputClosed() { return closes != 0; }
		@property InputState inputState() { return inputClosed ? InputState.busy : InputState.ready; }
		@property InputState publishedInputState() { return inputState; }
		@property bool modelChangeReady() { return !inputClosed; }
		@property void onModelChangeReady(void delegate() callback) {}

		@property void onPublishedStateChanged(void delegate() callback) {}
		@property bool alive() { return true; }
		@property bool backgroundWorkObservable() { return false; }
		@property bool toolCallWaitUnbounded() { return true; }
	@property const(BackgroundWork)[] backgroundWork() { return null; }
	}

	static class TestAgent : ClaudeCodeAgent
	{
		DeferredSession[] sessions;
		string historyPath;
		string[] historyAtLaunch;

		override string createHistoryForkDestination(string, string sourceHistoryPath,
			const ref NativeHistoryProfile)
		{
			import std.path : dirName;
			return buildPath(dirName(sourceHistoryPath), "backup.jsonl");
		}

		override AgentSession createSession(int, string, ProcessLaunch, SessionConfig)
		{
			auto session = new DeferredSession;
			sessions ~= session;
			historyAtLaunch ~= readText(historyPath);
			return session;
		}
	}

	enum Ordering { wakeBeforeUndo, wakeAfterUndo, mailboxAfterUndo, endBeforeUndo, coldMailboxBeforeUndo }
	foreach (ordering; [Ordering.wakeBeforeUndo, Ordering.wakeAfterUndo,
		Ordering.mailboxAfterUndo, Ordering.endBeforeUndo, Ordering.coldMailboxBeforeUndo])
	{
		bool cold = ordering == Ordering.coldMailboxBeforeUndo;
		auto scratch = TestDir("mu");
		auto root = scratch.path;

		auto db = Persistence(buildPath(root, "tasks.sqlite"), Durability.fast);
		auto tid = db.createTask("local", root, "claude");
		auto task = TaskData(tid, "local", root);
		task.taskType = "runner";
		task.description = "Exercise undo ordering";
		task.firstSubmissionAccepted = true;
		task.agentName = "claude";
		task.agentSessionId = "session";
		task.status = TaskStatus.active;
		TaskData backup;

		auto agent = new TestAgent;
		auto yaml = buildPath(root, "task-types.yaml");
		write(yaml, "task_types:\n  runner:\n    model_class: large\n");
		auto catalog = new TaskTypeCatalog(buildPath(root, "config"), root, yaml, (string name) => (name == "claude") ? [name] : null);
		auto path = buildPath(root, "history.jsonl");
		enum retained = `{"type":"user","uuid":"first","message":{"content":"first prompt"}}` ~ "\n";
		enum removed = `{"type":"user","uuid":"second","message":{"content":"second prompt"}}` ~ "\n";
		write(path, retained ~ removed);
		agent.historyPath = path;
		auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, root),
			task.agentSessionId, path);

		TaskData* getTask(int id)
		{
			if (id == tid)
				return &task;
			return id == backup.tid ? &backup : null;
		}
		auto runner = new MutationTestRunner(root, TaskSessionRunnerHost(
			getTask: &getTask,
			agentForTask: (int) => agent,
			taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
			taskTypeCatalog: catalog,
			shuttingDown: () => false,
			catalogChanged: (int) {},
			touchAndPersistLastActive: (int) {},
			broadcastTask: (int, TranslatedEvent) {},
			openToolCalls: (int) {},
			closeToolCalls: (int) {},
			hasPendingChildQuestion: (int) => false,
			ensureHistoryLoadedForExit: (int) => Nullable!TaskHistoryResolution.init,
			finalReconcileJsonlIfPresent: (int, Nullable!TaskHistoryResolution) {},
			stopJsonlWatch: (int) {},
			failSessionQuestionsOnExit: (int, bool) {},
			failPendingPermissionPromptOnExit: (int) {},
			hasLiveBatchOwner: (int) => false,
			persistFailureText: (int tid, string failureText) {},
			persistResultText: (int, string) {},
			transitionTaskFrom: (int, TaskStatus[], TaskStatus status, TaskNotificationChange) { task.status = status; },
			resetHistoryWatermarkAfterExit: (int) {
				task.history.reload(watermarkFromPath(path));
			},
		));
		import cydo.workflow.history.native_history : prepareHistoryIndexForTest;
		runner.testLaunchProfile = access.profile;
		prepareHistoryIndexForTest(agent, runner.testLaunchProfile);
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid)));
		DeferredSession original;
		if (!cold)
		{
			runner.resumeTask(tid).ignoreResult();
			drainNextTicks();
			assert(agent.sessions.length == 1);
			original = agent.sessions[0];
		}

		import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
		auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: &getTask));
		int reloads;
		string[] replies;
		auto service = makeTestTaskMutationService(TaskMutationServiceHost(
			taskCreationRefusal: (const TaskData*) => cast(string) null,
			historySourceAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
			getTask: &getTask,
			putTask: (int, TaskData data) { move(data, backup); },
			sessionForTask: &runner.sessionForTask,
			writableSession: &runner.writableSession,
			historyOwner: &runner.historyOwner,

			holdTaskDead: (int id, Promise!void delegate() granted, EndMode mode) => runner.requestDead(id, granted, mode),
			wakeSession: (int id, TaskWakeWrite write) => runner.wakeSession(id, write),
			makeProcessQueueSF: &runner.makeProcessQueueSF,
			persistence: () => &db,
			setRelationType: &db.setRelationType,
			setTitle: &db.setTitle,
			transitionTaskFrom: (int, TaskStatus[], TaskStatus, TaskNotificationChange) {},
			resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
			nativeSessionState: (int) => runner.writableSession(tid) is null
				? NativeSessionState.dead : ordering == Ordering.endBeforeUndo
					? NativeSessionState.liveReady : NativeSessionState.liveBusy,

			requireLiveHistoryLaunch: (int, const ref HistoryAccess) => ProcessLaunch.init,
			readHistorySnapshot: &pipeline.readHistorySnapshot,
			prepareHistoryForkDestination: (int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) =>
				HistoryForkDestination("backup", buildPath(root, "backup.jsonl")),
			admitTaskAction: (int id, TaskAction action, OwnHistoryLease own) =>
				TaskActionDecision(action, launchTid: id, sourceProfile: access.profile, fileRevert: true,
					destination: HistoryOperationLaunchContext(typeof(HistoryOperationLaunchContext.history)(agent,
						typeof(HistoryOperationLaunchContext.history.sandbox).init,
						typeof(HistoryOperationLaunchContext.history.rule).init, access.profile))),
			invalidateJsonlLineage: (int) {},
			historyOperationsChanged: (int) {},

			emitTaskReload: (int, TaskReloadReason, string) { ++reloads; },
			broadcastTaskCreated: (TaskCreatedMessage) {},
		));

		AgentSession[] deliveries;
		int[] acknowledgedQuestions;
		int mailboxWakes;
		auto mailbox = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: &getTask,
			shuttingDown: () => false,
			loadTaskDeps: () => cast(PersistedBatch[]) null,
			loadQuestions: () => [QuestionRecord(1, tid, tid + 1, "question",
				"mailbox reply", QuestionState.answered)],
			wakeSession: (int id, TaskWakeWrite write) {
				++mailboxWakes;
				return runner.wakeSession(id, write);
			},
			systemKeyword: () => "CYDO",
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject, string[string] vars,
				string bodyVar, int tid) => CydoMeta.init,
			sendPreparedKnownSystemMessage: (int, AgentSession target, TurnClaim claim,
				const(ContentBlock)[] blocks, const(CydoMeta)[], string nonce, void delegate(TaskData*) commit) {
				assert(nonce == "answer:1" && blocks.length == 1);
				assert(blocks[0].text.canFind("mailbox reply"));
				assert(readText(path) == retained);
				deliveries ~= target;
				if (commit !is null) commit(&task);
				task.acceptTurn(claim);
				return resolve(SubmissionOutcome());
			},
			persistDeleteQuestion: (int qid) { acknowledgedQuestions ~= qid; },
			onNextTick: (void delegate() callback) { callback(); },
		));

		Exception cancelled;
		AgentSession target;
		auto originalLineage = task.history.lineage;
		string historyAtGrant;
		void queueSubmission()
		{
			runner.wakeSession(tid, (AgentSession granted) {
				target = granted;
				historyAtGrant = readText(path);
				return resolve();
			}).except((Exception e) { cancelled = e; }).ignoreResult();
		}

		if (cold)
		{
			mailbox.rebuildWaits();
			assert(mailbox.pump(tid));
		}
		if (ordering == Ordering.wakeBeforeUndo)
			queueSubmission();
		if (ordering == Ordering.endBeforeUndo)
		{
			runner.endTask(tid);
			assert(original.closes == 0);
		}
		void reply(Data data) { replies ~= cast(string) data.toGC(); }
		auto undo = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "second",
			dry_run: true, revert_conversation: true);
		service.handleUndoTaskMsg(&reply, undo);
		assert(replies.length == 1);
		undo.expected_scope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
		undo.dry_run = false;
		replies = null;
		service.handleUndoTaskMsg(&reply, undo);
		if (ordering == Ordering.wakeAfterUndo)
			queueSubmission();
		if (ordering == Ordering.mailboxAfterUndo)
		{
			mailbox.rebuildWaits();
			assert(!mailbox.pump(tid));
		}
		if (cold)
			assert(agent.sessions.length == 0 && deliveries.length == 0);
		else
		{
			drainNextTicks();
			assert(original.stops == 0 && task.undoStopInProgress);
			assert(original.closes == 1 && original.endMode == EndMode.cancelTurn);
			assert(agent.sessions.length == 1 && target is null);
			assert(deliveries.length == 0);
			assert(replies.length == 0 && reloads == 0 && readText(path) == retained ~ removed);
			if (ordering == Ordering.wakeBeforeUndo)
				assert(cast(SessionSubmissionCancelled) cancelled);

			original.finish(0);
		}
		drainNextTicks();

		assert(replies.length == 1 && jsonParse!UndoResultMessage(replies[0]).type == "undo_result",
			ordering.to!string ~ ": " ~ toJson(replies));
		assert(reloads == 1 && readText(path) == retained);
		assert(agent.sessions.length == (cold ? 1 : 2));
		auto replacement = agent.sessions[$-1];
		assert(agent.historyAtLaunch[$-1] == retained);
		if (ordering == Ordering.wakeAfterUndo)
		{
			assert(cancelled is null && target is replacement);
			assert(historyAtGrant == retained && task.history.lineage > originalLineage);
		}

		if (ordering == Ordering.mailboxAfterUndo || cold)
		{
			assert(deliveries == [cast(AgentSession) replacement]);
			assert(acknowledgedQuestions == [1] && !mailbox.pump(tid));
			assert(mailboxWakes == (cold ? 2 : 1));
		}

		bool granted;
		runner.wakeSession(tid, (AgentSession current) {
			assert(current is replacement);
			granted = true;
			return resolve();
		}).ignoreResult();
		drainNextTicks();
		assert(granted);
	}
}
